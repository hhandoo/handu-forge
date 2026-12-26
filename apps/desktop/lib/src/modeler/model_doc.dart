import 'dart:convert';

/// "1 table", "3 tables".
String countOf(int n, String noun) => '$n $noun${n == 1 ? '' : 's'}';

/// Dart view of the `hds_modeler::DataModel` JSON document. The engine owns
/// the format (validation, DDL, storage); the app edits this mirror and
/// sends it back as JSON. Field names match the Rust serde names. What this
/// view does not know (native types, keys, indexes and checks of an imported
/// model, …) is kept in `extra` at each level and sent back unchanged.
class ModelDoc {
  ModelDoc({
    this.formatVersion = 1,
    required this.id,
    required this.name,
    this.description = '',
    this.kind = 'physical',
    this.dialect = 'sqlite',
    List<EntityDoc>? entities,
    List<RelationshipDoc>? relationships,
    Map<String, Object?>? extra,
  }) : entities = entities ?? <EntityDoc>[],
       relationships = relationships ?? <RelationshipDoc>[],
       extra = extra ?? <String, Object?>{};

  int formatVersion;
  String id;
  String name;
  String description;

  /// `logical` or `physical`.
  String kind;

  /// `sqlite`, `postgres`, `mysql` or `duckdb`.
  String dialect;
  final List<EntityDoc> entities;
  final List<RelationshipDoc> relationships;
  final Map<String, Object?> extra;

  static const List<String> _keys = <String>['format_version', 'id', 'name', 'description', 'kind', 'dialect', 'entities', 'relationships'];

  static const List<String> dialects = <String>['sqlite', 'postgres', 'mysql', 'duckdb'];

  static String dialectLabel(String d) => switch (d) {
    'sqlite' => 'SQLite',
    'postgres' => 'PostgreSQL',
    'mysql' => 'MySQL / MariaDB',
    'duckdb' => 'DuckDB',
    _ => d,
  };

  /// Portable type names the engine maps to each dialect. Any other
  /// syntactically valid type is passed through unchanged.
  static const List<String> portableTypes = <String>[
    'integer',
    'bigint',
    'smallint',
    'decimal(18,2)',
    'real',
    'double',
    'varchar(255)',
    'char(1)',
    'text',
    'boolean',
    'date',
    'time',
    'timestamp',
    'timestamptz',
    'uuid',
    'json',
    'blob',
  ];

  factory ModelDoc.fromJson(String json) {
    final decoded = jsonDecode(json);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('A data model must be a JSON object');
    }
    return ModelDoc.fromMap(decoded);
  }

  factory ModelDoc.fromMap(Map<String, Object?> m) => ModelDoc.fromParts(
    m,
    _list(m['entities']).map(EntityDoc.fromMap).toList(),
    _list(m['relationships']).map(RelationshipDoc.fromMap).toList(),
  );

  /// The model with the fields of [m], and these tables and relationships.
  factory ModelDoc.fromParts(Map<String, Object?> m, List<EntityDoc> entities, List<RelationshipDoc> relationships) => ModelDoc(
    formatVersion: _int(m['format_version'], 1),
    id: _str(m['id']),
    name: _str(m['name']),
    description: _str(m['description']),
    kind: _str(m['kind'], 'physical'),
    dialect: _str(m['dialect'], 'sqlite'),
    entities: entities,
    relationships: relationships,
    extra: _others(m, _keys),
  );

  /// The model's own fields that it knows, without tables and relationships.
  Map<String, Object?> headMap() => <String, Object?>{
    'format_version': formatVersion,
    'id': id,
    'name': name,
    'description': description,
    'kind': kind,
    'dialect': dialect,
  };

  Map<String, Object?> toMap() => <String, Object?>{
    ...headMap(),
    'entities': <Object?>[for (final e in entities) e.toMap()],
    'relationships': <Object?>[for (final r in relationships) r.toMap()],
    ...extra,
  };

  String toJson() => jsonEncode(toMap());

  /// The database an import read (`database`, `schemas`, `imported_at`), or
  /// null.
  Map<String, Object?>? get source => extra['source'] is Map<String, Object?> ? extra['source']! as Map<String, Object?> : null;

  /// The schemas of [source]; empty for engines without them.
  List<String> get sourceSchemas => switch (source?['schemas']) {
    final List<Object?> l => l.whereType<String>().toList(),
    _ => const <String>[],
  };

  ModelDoc copy() => ModelDoc.fromMap(jsonDecode(toJson()) as Map<String, Object?>);

  EntityDoc? entity(String id) {
    for (final e in entities) {
      if (e.id == id) {
        return e;
      }
    }
    return null;
  }

  RelationshipDoc? relationship(String id) {
    for (final r in relationships) {
      if (r.id == id) {
        return r;
      }
    }
    return null;
  }

  /// An id with [prefix] not used by any entity, column or relationship.
  String freshId(String prefix) => freshIds(prefix)();

  /// The same for many ids: each call gives another one.
  String Function() freshIds(String prefix) {
    final taken = <String>{
      for (final e in entities) ...<String>[e.id, for (final c in e.columns) c.id],
      for (final r in relationships) r.id,
    };
    var n = taken.length + 1;
    return () {
      while (!taken.add('$prefix$n')) {
        n++;
      }
      return '$prefix$n';
    };
  }

  /// A table name not used by another entity, based on [base].
  String freshEntityName(String base) {
    final names = <String>{for (final e in entities) e.name.toLowerCase()};
    if (!names.contains(base.toLowerCase())) {
      return base;
    }
    var n = 2;
    while (names.contains('${base}_$n'.toLowerCase())) {
      n++;
    }
    return '${base}_$n';
  }

  /// Remove an entity and every relationship that touches it.
  void removeEntity(String id) => removeEntities(<String>{id});

  void removeEntities(Set<String> ids) {
    entities.removeWhere((EntityDoc e) => ids.contains(e.id));
    relationships.removeWhere((RelationshipDoc r) => ids.contains(r.parent) || ids.contains(r.child));
  }

  /// Remove a column, the relationship column pairs that use it and the
  /// table's unique keys and indexes with it. Relationships left without
  /// pairs are kept (they show up as issues).
  void removeColumn(String entityId, String columnId) {
    entity(entityId)?.removeColumn(columnId);
    for (final r in relationships) {
      r.columns.removeWhere((ColumnPairDoc p) => p.parent == columnId || p.child == columnId);
    }
  }
}

class EntityDoc {
  EntityDoc({
    required this.id,
    required this.name,
    this.schema,
    this.role = 'table',
    this.description = '',
    List<ColumnDoc>? columns,
    this.x = 0,
    this.y = 0,
    Map<String, Object?>? extra,
  }) : columns = columns ?? <ColumnDoc>[],
       extra = extra ?? <String, Object?>{};

  String id;
  String name;
  String? schema;

  /// `table`, `fact`, `dimension` or `bridge`.
  String role;
  String description;
  final List<ColumnDoc> columns;
  double x;
  double y;
  final Map<String, Object?> extra;

  static const List<String> _keys = <String>['id', 'name', 'schema', 'role', 'description', 'columns', 'position'];

  static const List<String> roles = <String>['table', 'fact', 'dimension', 'bridge'];

  factory EntityDoc.fromMap(Map<String, Object?> m) {
    final pos = m['position'];
    final p = pos is Map<String, Object?> ? pos : const <String, Object?>{};
    return EntityDoc(
      id: _str(m['id']),
      name: _str(m['name']),
      schema: m['schema'] is String ? m['schema']! as String : null,
      role: _str(m['role'], 'table'),
      description: _str(m['description']),
      columns: _list(m['columns']).map(ColumnDoc.fromMap).toList(),
      x: _double(p['x']),
      y: _double(p['y']),
      extra: _others(m, _keys),
    );
  }

  Map<String, Object?> toMap() => <String, Object?>{
    'id': id,
    'name': name,
    'schema': schema,
    'role': role,
    'description': description,
    'columns': <Object?>[for (final c in columns) c.toMap()],
    'position': <String, Object?>{'x': x, 'y': y},
    ...extra,
  };

  /// The parts of format 2, as the engine writes them: `uniques` and
  /// `indexes` have a `name` and `columns` (ids), indexes also `unique`, and
  /// `checks` a `name` and an `expression`.
  List<Map<String, Object?>> parts(String key) => _list(extra[key]).toList();

  /// Put [part] at [index] of the list [key], or at its end. What it does not
  /// say is kept from the one that was there.
  void setPart(String key, int? index, Map<String, Object?> part) {
    final all = <Object?>[...?_plain(extra[key])];
    if (index == null || index >= all.length) {
      all.add(part);
    } else {
      final old = all[index];
      all[index] = <String, Object?>{...?(old is Map<String, Object?> ? old : null), ...part};
    }
    extra[key] = all;
  }

  void removePart(String key, int index) {
    final all = <Object?>[...?_plain(extra[key])];
    if (index < all.length) {
      all.removeAt(index);
      _set(extra, key, all.isEmpty ? null : all);
    }
  }

  /// What an import found and the model cannot hold.
  List<String> get notes => _plain(extra['notes'])?.whereType<String>().toList() ?? const <String>[];

  /// Remove a column, and the unique keys and indexes with it: without it
  /// they would say something else.
  void removeColumn(String id) {
    columns.removeWhere((ColumnDoc c) => c.id == id);
    for (final key in const <String>['uniques', 'indexes']) {
      final all = extra[key];
      if (all is List<Object?>) {
        extra[key] = <Object?>[
          for (final k in all)
            if (k is! Map<String, Object?> || !(k['columns'] is List<Object?> && (k['columns']! as List<Object?>).contains(id))) k,
        ];
      }
    }
  }

  ColumnDoc? column(String id) {
    for (final c in columns) {
      if (c.id == id) {
        return c;
      }
    }
    return null;
  }

  List<ColumnDoc> get primaryKey => columns.where((ColumnDoc c) => c.primaryKey).toList();

  String get qualifiedName => schema == null || schema!.isEmpty ? name : '$schema.$name';
}

class ColumnDoc {
  ColumnDoc({
    required this.id,
    required this.name,
    required this._dataType,
    this.nullable = true,
    this.primaryKey = false,
    this.unique = false,
    this.defaultValue,
    this.expression,
    this.description = '',
    Map<String, Object?>? extra,
  }) : extra = extra ?? <String, Object?>{};

  String id;
  String name;
  String _dataType;
  bool nullable;
  bool primaryKey;
  bool unique;
  String? defaultValue;

  /// Set for a calculated (generated) column.
  String? expression;
  String description;
  final Map<String, Object?> extra;

  static const List<String> _keys = <String>[
    'id',
    'name',
    'data_type',
    'nullable',
    'primary_key',
    'unique',
    'default_value',
    'expression',
    'description',
  ];

  String get dataType => _dataType;

  /// Another type is no longer the spelling an import read from the database.
  set dataType(String v) {
    if (v != _dataType) {
      _dataType = v;
      extra.remove('native');
    }
  }

  /// Choose [type]; with [dialect] it is that dialect's own spelling, which
  /// its DDL keeps as it is.
  void setType(String type, {String? dialect}) {
    _dataType = type;
    _set(extra, 'native', dialect);
  }

  /// Set when [dataType] is the spelling a database reported: its dialect.
  String? get native => _text(extra['native']);

  /// Whether the database numbers new rows itself.
  bool get isIdentity => extra['identity'] is Map<String, Object?>;

  set isIdentity(bool v) {
    if (v != isIdentity) {
      _set(extra, 'identity', v ? <String, Object?>{} : null);
    }
  }

  Map<String, Object?> get _identity => isIdentity ? extra['identity']! as Map<String, Object?> : const <String, Object?>{};

  /// A value given for the column is refused (`GENERATED ALWAYS`).
  bool get identityAlways => _identity['always'] == true;
  set identityAlways(bool v) => _setIdentity('always', v ? true : null);

  /// The first number and the step; null: what the database does.
  int? get identityStart => _identity['start'] is int ? _identity['start']! as int : null;
  set identityStart(int? v) => _setIdentity('start', v);
  int? get identityIncrement => _identity['increment'] is int ? _identity['increment']! as int : null;
  set identityIncrement(int? v) => _setIdentity('increment', v);

  void _setIdentity(String key, Object? value) {
    if (isIdentity) {
      final all = <String, Object?>{..._identity};
      _set(all, key, value);
      extra['identity'] = all;
    }
  }

  /// Whether a calculated column is kept in the table (true) or computed when
  /// it is read; null: what the database prefers.
  bool? get stored => extra['stored'] is bool ? extra['stored']! as bool : null;
  set stored(bool? v) => _set(extra, 'stored', v);

  /// As SQL names it.
  String? get collation => _text(extra['collation']);
  set collation(String? v) => _set(extra, 'collation', v);

  /// MySQL and MariaDB: `CURRENT_TIMESTAMP` when the row changes.
  String? get onUpdate => _text(extra['on_update']);
  set onUpdate(String? v) => _set(extra, 'on_update', v);

  factory ColumnDoc.fromMap(Map<String, Object?> m) => ColumnDoc(
    id: _str(m['id']),
    name: _str(m['name']),
    dataType: _str(m['data_type']),
    nullable: m['nullable'] is bool ? m['nullable']! as bool : true,
    primaryKey: m['primary_key'] == true,
    unique: m['unique'] == true,
    defaultValue: m['default_value'] is String ? m['default_value']! as String : null,
    expression: m['expression'] is String ? m['expression']! as String : null,
    description: _str(m['description']),
    extra: _others(m, _keys),
  );

  Map<String, Object?> toMap() => <String, Object?>{
    'id': id,
    'name': name,
    'data_type': dataType,
    'nullable': nullable,
    'primary_key': primaryKey,
    'unique': unique,
    'default_value': defaultValue,
    'expression': expression,
    'description': description,
    ...extra,
  };
}

class ColumnPairDoc {
  ColumnPairDoc({required this.parent, required this.child});

  /// Column id on the parent (referenced) entity.
  String parent;

  /// Column id on the child (referencing) entity.
  String child;

  factory ColumnPairDoc.fromMap(Map<String, Object?> m) => ColumnPairDoc(parent: _str(m['parent']), child: _str(m['child']));

  Map<String, Object?> toMap() => <String, Object?>{'parent': parent, 'child': child};
}

/// Points from the parent (the "one" side, whose key is referenced) to the
/// child (the side holding the foreign key).
class RelationshipDoc {
  RelationshipDoc({
    required this.id,
    this.name = '',
    required this.parent,
    required this.child,
    this.cardinality = 'one_to_many',
    List<ColumnPairDoc>? columns,
    this.onDelete = 'no_action',
    Map<String, Object?>? extra,
  }) : columns = columns ?? <ColumnPairDoc>[],
       extra = extra ?? <String, Object?>{};

  String id;
  String name;
  String parent;
  String child;

  /// `one_to_one`, `one_to_many` or `many_to_many`.
  String cardinality;
  final List<ColumnPairDoc> columns;

  /// `no_action`, `restrict`, `cascade`, `set_null` or `set_default`.
  String onDelete;
  final Map<String, Object?> extra;

  /// What happens to the children when the parent's key changes; the same
  /// values as [onDelete].
  String get onUpdate => _str(extra['on_update'], 'no_action');
  set onUpdate(String v) => _set(extra, 'on_update', v == 'no_action' ? null : v);

  /// `manual`, `declared` (a foreign key of the database) or `suggested`.
  String get origin => _str(extra['origin'], 'manual');

  static const List<String> _keys = <String>['id', 'name', 'parent', 'child', 'cardinality', 'columns', 'on_delete'];

  static const List<String> cardinalities = <String>['one_to_one', 'one_to_many', 'many_to_many'];
  static const List<String> actions = <String>['no_action', 'restrict', 'cascade', 'set_null', 'set_default'];

  static String cardinalityLabel(String c) => switch (c) {
    'one_to_one' => 'One to one',
    'one_to_many' => 'One to many',
    'many_to_many' => 'Many to many',
    _ => c,
  };

  static String actionLabel(String a) => switch (a) {
    'no_action' => 'No action',
    'restrict' => 'Restrict',
    'cascade' => 'Cascade',
    'set_null' => 'Set null',
    'set_default' => 'Set default',
    _ => a,
  };

  factory RelationshipDoc.fromMap(Map<String, Object?> m) => RelationshipDoc(
    id: _str(m['id']),
    name: _str(m['name']),
    parent: _str(m['parent']),
    child: _str(m['child']),
    cardinality: _str(m['cardinality'], 'one_to_many'),
    columns: _list(m['columns']).map(ColumnPairDoc.fromMap).toList(),
    onDelete: _str(m['on_delete'], 'no_action'),
    extra: _others(m, _keys),
  );

  Map<String, Object?> toMap() => <String, Object?>{
    'id': id,
    'name': name,
    'parent': parent,
    'child': child,
    'cardinality': cardinality,
    'columns': <Object?>[for (final p in columns) p.toMap()],
    'on_delete': onDelete,
    ...extra,
  };
}

Map<String, Object?> _others(Map<String, Object?> m, List<String> known) => <String, Object?>{
  for (final MapEntry(:key, :value) in m.entries)
    if (!known.contains(key)) key: value,
};

/// The engine leaves out what is not set, so null removes the key.
void _set(Map<String, Object?> m, String key, Object? value) {
  if (value == null) {
    m.remove(key);
  } else {
    m[key] = value;
  }
}

List<Object?>? _plain(Object? v) => v is List<Object?> ? v : null;

String? _text(Object? v) => v is String ? v : null;

String _str(Object? v, [String fallback = '']) => v is String ? v : fallback;

int _int(Object? v, int fallback) => v is int ? v : fallback;

double _double(Object? v) => v is num && v.isFinite ? v.toDouble() : 0;

Iterable<Map<String, Object?>> _list(Object? v) =>
    v is List<Object?> ? v.whereType<Map<String, Object?>>() : const <Map<String, Object?>>[];
