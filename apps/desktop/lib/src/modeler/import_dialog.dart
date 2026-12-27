import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart' show describeError, describeTime;
import '../app/scope.dart';
import '../connections/connections_controller.dart';
import '../engine/engine.dart';
import '../explorer/workspace_parts.dart' show groupDigits;
import 'model_doc.dart';
import 'model_index.dart';
import 'modeler_controller.dart';
import 'suggestions_dialog.dart';

/// Import tables of a connected database as a new model.
Future<void> importFromDatabaseFlow(BuildContext context, ModelerController ctl) => _import(context, ctl, refresh: false);

/// Read tables of the open model again, or add others, and take the changes
/// over after they were shown.
Future<void> refreshModelFlow(BuildContext context, ModelerController ctl) => _import(context, ctl, refresh: true);

Future<void> _import(BuildContext context, ModelerController ctl, {required bool refresh}) async {
  final scope = AppScope.of(context);
  final review = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (BuildContext context) => ModelImportDialog(
      controller: ctl,
      connections: scope.connections,
      engine: scope.engine,
      project: scope.app.project?.path,
      refresh: refresh,
    ),
  );
  if ((review ?? false) && context.mounted) {
    await suggestRelationshipsFlow(context, ctl);
  }
}

/// The tables of one schema, or of the database when it has no schemas.
class _Schema {
  _Schema(this.name);

  final String? name;

  /// Null until they have been read.
  List<String>? tables;
  final Set<String> chosen = <String>{};
  bool loading = false;
  bool open = false;
  String? error;

  /// For a checkbox: all, none, or null for some.
  bool? get all => chosen.isEmpty
      ? false
      : chosen.length == tables?.length
      ? true
      : null;
}

enum _Step { choose, read, result }

/// Chooses tables, reads them, and says what came of it. Returns true when
/// the suggested relationships are to be looked at next.
class ModelImportDialog extends StatefulWidget {
  const ModelImportDialog({
    super.key,
    required this.controller,
    required this.connections,
    required this.engine,
    required this.project,
    required this.refresh,
  });

  final ModelerController controller;
  final ConnectionsController connections;
  final Engine engine;

  /// The project the import was asked for in.
  final String? project;

  /// Into the open model instead of a new one.
  final bool refresh;

  @override
  State<ModelImportDialog> createState() => _ModelImportDialogState();
}

class _ModelImportDialogState extends State<ModelImportDialog> {
  final TextEditingController _query = TextEditingController();
  final TextEditingController _name = TextEditingController();

  /// The name follows the choice until the person types one.
  bool _named = false;
  _Step _step = _Step.choose;
  String? _connection;
  List<String> _databases = const <String>[];
  String? _database;
  List<_Schema> _schemas = <_Schema>[];
  bool _loading = false;
  String? _error;

  /// Counts the choices: an answer for an earlier one is dropped.
  int _choice = 0;

  int? _job;
  int _done = 0;
  int _total = 0;
  bool _cancelling = false;
  ModelImportResultDto? _result;

  /// The model the result was made from.
  Object? _before;

  ModelerController get _ctl => widget.controller;

  @override
  void initState() {
    super.initState();
    final fits = <String>[
      for (final id in widget.connections.sessions.keys)
        if (_refusal(id) == null) id,
    ];
    if (fits.length == 1) {
      unawaited(_pick(fits.single));
    }
  }

  @override
  void dispose() {
    if (_job case final int job when _step == _Step.read) {
      // The app goes on without this dialog, but the import must not.
      unawaited(_ctl.cancelImport(job, _connection!));
    }
    _query.dispose();
    _name.dispose();
    super.dispose();
  }

  DriverInfoDto? _driver(String id) => widget.connections.driver(widget.connections.profile(id)?.settings?.driver ?? '');

  /// Why a connection cannot be read from, or null when it can.
  String? _refusal(String id) {
    final d = _driver(id);
    final dialect = d?.modeling.dialect;
    if (dialect == null) {
      return '${d?.label ?? 'this database'} is not supported';
    }
    final wanted = _ctl.model?.dialect;
    if (widget.refresh && wanted != null && dialect != wanted) {
      return 'the model is for ${_ctl.dialect(wanted)?.label ?? ModelDoc.dialectLabel(wanted)}';
    }
    return null;
  }

  String _connectionName(String id) => widget.connections.profile(id)?.name ?? id;

  // ---- what there is ---------------------------------------------------------------

  Future<void> _pick(String id) => _ask(
    () {
      _connection = id;
      _databases = const <String>[];
      _database = null;
    },
    (bool Function() current) async {
      final found = await widget.engine.listDatabases(id);
      if (!current()) {
        return;
      }
      final open = widget.connections.sessions[id]?.currentDatabase;
      final from = widget.refresh ? _ctl.model?.source : null;
      final source = from?['database'];
      _databases = found;
      _database = found.contains(source) ? source! as String : (found.contains(open) ? open : found.firstOrNull);
      await _loadSchemas(current);
    },
  );

  Future<void> _pickDatabase(String database) => _ask(() => _database = database, _loadSchemas);

  Future<void> _ask(VoidCallback change, Future<void> Function(bool Function() current) load) async {
    final mine = ++_choice;
    bool current() => mounted && mine == _choice;
    setState(() {
      change();
      _schemas = <_Schema>[];
      _loading = true;
      _error = null;
    });
    try {
      await load(current);
    } catch (e) {
      if (current()) {
        _error = describeError(e);
      }
    } finally {
      if (current()) {
        setState(() => _loading = false);
        _suggestName();
      }
    }
  }

  /// The schema a table without one is in.
  String? get _defaultSchema {
    final names = <String?>[for (final s in _schemas) s.name];
    return names.contains('public')
        ? 'public'
        : names.contains('main')
        ? 'main'
        : names.firstOrNull;
  }

  Future<void> _loadSchemas(bool Function() current) async {
    final id = _connection;
    final db = _database;
    if (id == null || db == null) {
      return;
    }
    final named = widget.connections.capabilitiesOf(id)?.schemas ?? false;
    final found = named ? await widget.engine.listSchemas(id, db) : const <String>[];
    if (!current()) {
      return;
    }
    _schemas = named ? <_Schema>[for (final s in found) _Schema(s)] : <_Schema>[_Schema(null)];
    // The current schema with all its tables, or those the model has.
    final wanted = widget.refresh
        ? <String?>{for (final e in _ctl.model?.entities ?? const <EntityDoc>[]) _schemaOf(e)}
        : <String?>{_defaultSchema};
    for (final s in _schemas.where((_Schema s) => wanted.contains(s.name)).toList()) {
      s.open = true;
      await _loadTables(s, choose: true);
      if (!current()) {
        return;
      }
    }
  }

  String? _schemaOf(EntityDoc e) =>
      _schemas.length == 1 && _schemas.single.name == null ? null : (e.schema == null || e.schema!.isEmpty ? _defaultSchema : e.schema);

  Future<void> _loadTables(_Schema s, {bool choose = false}) async {
    final id = _connection!;
    final db = _database!;
    setState(() {
      s.loading = true;
      s.error = null;
    });
    try {
      final found = await widget.engine.listDbObjects(id, db, s.name);
      s.tables = <String>[
        for (final o in found)
          if (o.kind == 'table') o.name,
      ];
      if (choose) {
        final had = <String>{
          for (final e in widget.refresh ? _ctl.model?.entities ?? const <EntityDoc>[] : const <EntityDoc>[])
            if (_schemaOf(e) == s.name) e.name.toLowerCase(),
        };
        s.chosen.addAll(widget.refresh ? s.tables!.where((String t) => had.contains(t.toLowerCase())) : s.tables!);
      }
    } catch (e) {
      s.error = describeError(e);
    } finally {
      s.loading = false;
      if (mounted) {
        setState(() {});
      }
    }
  }

  void _toggleOpen(_Schema s) {
    setState(() => s.open = !s.open);
    if (s.open && s.tables == null && !s.loading) {
      unawaited(_loadTables(s));
    }
  }

  Future<void> _chooseSchema(_Schema s, bool on) async {
    if (!on) {
      setState(s.chosen.clear);
    } else if (s.tables == null) {
      await _loadTables(s, choose: !widget.refresh);
      if (widget.refresh && s.tables != null) {
        s.chosen.addAll(s.tables!);
      }
    } else {
      setState(() => s.chosen.addAll(s.tables!));
    }
    if (mounted) {
      setState(_suggestName);
    }
  }

  void _suggestName() {
    if (_named || _connection == null) {
      return;
    }
    final from = <String?>[
      for (final s in _schemas)
        if (s.chosen.isNotEmpty) s.name,
    ];
    final schema = from.length == 1 ? from.single : null;
    _name.text = '${_connectionName(_connection!)} ${_database ?? ''}${schema == null ? '' : '.$schema'}'.trim();
  }

  bool _shows(String table) => table.toLowerCase().contains(_query.text.trim().toLowerCase());

  List<TableRefDto> get _chosen => <TableRefDto>[
    for (final s in _schemas)
      for (final t in s.tables ?? const <String>[])
        if (s.chosen.contains(t)) TableRefDto(schema: s.name, name: t),
  ];

  // ---- reading ---------------------------------------------------------------------

  Future<void> _start() async {
    final job = _job = nextOperation();
    final tables = _chosen;
    setState(() {
      _step = _Step.read;
      _error = null;
      _cancelling = false;
      _done = 0;
      _total = tables.length;
    });
    void progress(int done, int total) {
      if (mounted) {
        setState(() {
          _done = done;
          _total = total;
        });
      }
    }

    ModelImportResultDto? r;
    String? error;
    try {
      if (widget.refresh) {
        _before = _ctl.state;
        r = await _ctl.readAgain(job: job, connectionId: _connection!, database: _database!, tables: tables, onProgress: progress);
      } else {
        r = await _ctl.importTables(
          job: job,
          connectionId: _connection!,
          database: _database!,
          tables: tables,
          name: _name.text.trim(),
          project: widget.project,
          onProgress: progress,
        );
      }
    } catch (e) {
      error = describeError(e);
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _result = r;
      _error = error;
      _step = r == null ? _Step.choose : _Step.result;
    });
  }

  void _cancel() {
    setState(() => _cancelling = true);
    unawaited(_ctl.cancelImport(_job!, _connection!));
  }

  // ---- what came of it -------------------------------------------------------------

  static String _ends(ModelIndex m, RelationshipDoc r) =>
      '${m.entity(r.child)?.qualifiedName ?? '?'} → ${m.entity(r.parent)?.qualifiedName ?? '?'}';

  static bool _lacksColumn(ModelIndex m, RelationshipDoc r) {
    final p = m.entity(r.parent);
    final c = m.entity(r.child);
    return p != null && c != null && r.columns.any((ColumnPairDoc x) => p.column(x.parent) == null || c.column(x.child) == null);
  }

  /// Relationships that name a column which [next] no longer has.
  List<String> _broken(ModelIndex now, ModelIndex next) => <String>[
    for (final r in next.model.relationships)
      if (_lacksColumn(next, r))
        if (now.relationship(r.id) case final before when before == null || !_lacksColumn(now, before)) _ends(next, r),
  ];

  /// Foreign keys that the database no longer has.
  List<String> _removed(ModelIndex now, ModelIndex next) => <String>[
    for (final r in now.model.relationships)
      if (next.relationship(r.id) == null) _ends(now, r),
  ];

  /// Keys, indexes and checks of the open model that [next] does not have,
  /// not even under another name or, for a check, in another spelling.
  List<String> _removedParts(ModelIndex now, ModelIndex next) {
    final out = <String>[];
    for (final e in now.model.entities) {
      final after = next.entity(e.id);
      if (after == null) {
        continue;
      }
      String columns(Map<String, Object?> k) => k['columns'] is List<Object?>
          ? (k['columns']! as List<Object?>).map((Object? id) => e.column('$id')?.name ?? '$id').join(', ')
          : '';
      String named(Object? name) => name is String && name.isNotEmpty ? ' $name' : '';
      // A database tells a unique key, a unique index and a unique column
      // apart less strictly than a model does.
      final unique = <String>{
        for (final c in after.columns)
          if (c.unique) '${<Object?>[c.id]}',
        for (final k in after.parts('uniques')) '${k['columns']}',
        for (final k in after.parts('indexes'))
          if (k['unique'] == true) '${k['columns']}',
      };
      final plain = <String>{
        for (final k in after.parts('indexes'))
          if (k['unique'] != true) '${k['columns']}',
      };
      for (final (list, what) in const <(String, String)>[('uniques', 'unique key'), ('indexes', 'index')]) {
        for (final k in e.parts(list)) {
          if (!(list == 'uniques' || k['unique'] == true ? unique : plain).contains('${k['columns']}')) {
            out.add('${e.qualifiedName}: $what${named(k['name'])} (${columns(k)})');
          }
        }
      }
      final checks = after.parts('checks');
      for (final k in e.parts('checks')) {
        if (!checks.any(
          (Map<String, Object?> x) => x['expression'] == k['expression'] || named(x['name']) != '' && x['name'] == k['name'],
        )) {
          out.add('${e.qualifiedName}: check${named(k['name'])} ${k['expression']}');
        }
      }
    }
    return out;
  }

  late final Widget _resultView = _buildResult();

  bool get _changes {
    final r = _result!;
    return r.added.isNotEmpty || r.changed.isNotEmpty || r.removedColumns.isNotEmpty;
  }

  Widget _buildResult() {
    final r = _result!;
    final m = ModelDoc.fromJson(r.modelJson);
    final next = ModelIndex(m);
    final now = widget.refresh ? _ctl.index : next;
    final groups = <(String, List<String>, bool)>[
      if (widget.refresh) ...<(String, List<String>, bool)>[
        ('Columns that are removed from the model', r.removedColumns, true),
        ('Relationships that are removed from the model', _removed(now, next), true),
        ('Relationships that lose a column', _broken(now, next), true),
        ('Keys, indexes and checks that are not in the database, and are removed', _removedParts(now, next), true),
        ('New tables', r.added, false),
        ('Changed tables', r.changed, false),
      ],
      ('Left out', <String>[for (final t in r.skipped) '${t.table}: ${t.reason}'], true),
      ('Foreign keys to tables that were not imported', r.unresolvedForeignKeys, false),
      ('Notes', r.warnings, false),
      if (widget.refresh) ('Not read, and kept as they are', r.missing, false),
    ];
    final rows = <Object>[
      for (final (label, lines, alarm) in groups)
        if (lines.isNotEmpty) ...<Object>[(label, lines.length), for (final l in lines) (l, alarm)],
    ];
    return _ResultList(
      summary: widget.refresh
          ? _changes
                ? 'Nothing has changed yet. Columns, keys, indexes and checks become those of the database; descriptions, places and your own '
                      'relationships stay. '
                      'Undo brings the model back as it was.'
                : 'The model already has these tables as they are in the database.'
          : 'Imported ${countOf(m.entities.length, 'table')} and ${countOf(m.relationships.length, 'relationship')} as "${m.name}".',
      rows: rows,
    );
  }

  // ---- widgets ---------------------------------------------------------------------

  Widget _where(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: HdsSpace.lg,
    children: <Widget>[
      Expanded(
        child: HdsField(
          label: 'Connection',
          child: DropdownButtonFormField<String>(
            key: const ValueKey<String>('target-connection'),
            isExpanded: true,
            initialValue: _connection,
            items: <DropdownMenuItem<String>>[
              for (final id in widget.connections.sessions.keys)
                DropdownMenuItem<String>(
                  value: id,
                  enabled: _refusal(id) == null,
                  child: Text(
                    _refusal(id) == null ? _connectionName(id) : '${_connectionName(id)} (${_refusal(id)})',
                    overflow: TextOverflow.ellipsis,
                    style: _refusal(id) == null ? null : TextStyle(color: context.hds.textMuted),
                  ),
                ),
            ],
            onChanged: (String? id) {
              if (id != null) {
                unawaited(_pick(id));
              }
            },
          ),
        ),
      ),
      Expanded(
        child: HdsField(
          label: 'Database',
          child: DropdownButtonFormField<String>(
            key: ValueKey<String>('import-database-${_connection ?? ''}-${_databases.length}'),
            isExpanded: true,
            initialValue: _database,
            items: <DropdownMenuItem<String>>[
              for (final d in _databases)
                DropdownMenuItem<String>(
                  value: d,
                  child: Text(d, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (String? d) {
              if (d != null) {
                unawaited(_pickDatabase(d));
              }
            },
          ),
        ),
      ),
    ],
  );

  /// Schemas and, below the open ones, their tables.
  Widget _tree(BuildContext context) {
    final c = context.hds;
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    final filtering = _query.text.trim().isNotEmpty;
    final rows = <(_Schema, String?)>[
      for (final s in _schemas) ...<(_Schema, String?)>[
        if (s.name != null) (s, null),
        if (s.open || s.name == null)
          for (final t in s.tables ?? const <String>[])
            if (_shows(t)) (s, t),
      ],
    ];
    final empty = _schemas.isNotEmpty && _schemas.every((_Schema s) => s.name == null && (s.tables?.isEmpty ?? false));
    Widget message(String text, {bool error = false}) => Padding(
      padding: const EdgeInsets.all(HdsSpace.lg),
      child: Text(text, style: error ? quiet?.copyWith(color: c.danger) : quiet),
    );
    return Container(
      decoration: BoxDecoration(
        color: c.canvas,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(HdsRadius.md),
      ),
      clipBehavior: Clip.antiAlias,
      child: _connection == null
          ? message('Choose a connection to see its tables.')
          : empty
          ? message('This database has no tables.')
          : rows.isEmpty && filtering
          ? message('No table has this name.')
          : _schemas.length == 1 && _schemas.single.error != null
          ? message(_schemas.single.error!, error: true)
          : ListView.builder(
              key: const ValueKey<String>('import-tables'),
              itemCount: rows.length,
              itemBuilder: (BuildContext context, int i) {
                final (s, table) = rows[i];
                if (table != null) {
                  return _TreeRow(
                    key: ValueKey<String>('import-${s.name ?? ''}.$table'),
                    indent: s.name == null ? 0 : 1,
                    label: table,
                    value: s.chosen.contains(table),
                    onChanged: (bool on) => setState(() {
                      on ? s.chosen.add(table) : s.chosen.remove(table);
                      _suggestName();
                    }),
                  );
                }
                return _TreeRow(
                  key: ValueKey<String>('import-schema-${s.name}'),
                  label: s.name!,
                  detail: s.error ?? (s.tables == null ? null : '${s.chosen.length} of ${groupDigits(s.tables!.length)}'),
                  alarm: s.error != null,
                  busy: s.loading,
                  value: s.all,
                  open: s.open,
                  onOpen: () => _toggleOpen(s),
                  onChanged: s.loading ? null : (bool on) => unawaited(_chooseSchema(s, on)),
                );
              },
            ),
    );
  }

  void _setShown(bool on) => setState(() {
    for (final s in _schemas) {
      if (s.open || s.name == null) {
        final shown = (s.tables ?? const <String>[]).where(_shows).toList();
        on ? s.chosen.addAll(shown) : s.chosen.removeAll(shown);
      }
    }
    _suggestName();
  });

  Widget _choose(BuildContext context) {
    final c = context.hds;
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    final untested = _connection != null && !(_driver(_connection!)?.modeling.importTested ?? true);
    final unread = _query.text.trim().isNotEmpty && _schemas.any((_Schema s) => s.name != null && !s.open);
    final source = widget.refresh ? _ctl.model?.source : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: HdsSpace.lg,
      children: <Widget>[
        if (source != null)
          Text(
            'The model was read from ${source['database']}'
            '${_ctl.model!.sourceSchemas.isEmpty ? '' : ' (${_ctl.model!.sourceSchemas.join(', ')})'}'
            '${source['imported_at'] is String && source['imported_at'] != '' ? ', ${describeTime(source['imported_at']! as String)}' : ''}.',
            style: quiet,
          ),
        _where(context),
        if (untested)
          Text('Importing from this kind of database has not been tested against a server.', style: quiet?.copyWith(color: c.warning)),
        Row(
          spacing: HdsSpace.md,
          children: <Widget>[
            Expanded(
              child: TextField(
                key: const ValueKey<String>('import-filter'),
                controller: _query,
                decoration: const InputDecoration(hintText: 'Filter tables'),
                onChanged: (_) => setState(() {}),
              ),
            ),
            TextButton(
              key: const ValueKey<String>('import-select-shown'),
              onPressed: _schemas.isEmpty ? null : () => _setShown(true),
              child: const Text('Select shown'),
            ),
            TextButton(
              key: const ValueKey<String>('import-clear-shown'),
              onPressed: _schemas.isEmpty ? null : () => _setShown(false),
              child: const Text('Clear shown'),
            ),
          ],
        ),
        Expanded(child: _tree(context)),
        if (unread) Text('Schemas that are closed are not searched.', style: quiet),
        if (_loading) const HdsActivityBar(),
        if (_error != null)
          Text(
            _error!,
            key: const ValueKey<String>('import-error'),
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: c.danger),
          ),
        if (!widget.refresh)
          HdsField(
            label: 'Name of the model',
            child: TextField(
              key: const ValueKey<String>('import-name'),
              controller: _name,
              onChanged: (_) => setState(() => _named = true),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final count = _step == _Step.choose ? _chosen.length : 0;
    void close([bool? review]) => Navigator.of(context).pop(review);
    if (widget.connections.sessions.isEmpty && _step == _Step.choose) {
      return HdsDialog(
        title: widget.refresh ? 'Refresh from a database' : 'Import a model from a database',
        content: const Text('No database is connected. Connect one in Connections first.'),
        actions: <Widget>[TextButton(onPressed: close, child: const Text('Close'))],
      );
    }
    return HdsDialog(
      title: switch (_step) {
        _Step.result when widget.refresh => _changes ? 'Changes to the model' : 'Nothing to change',
        _Step.result => 'Model imported',
        _ => widget.refresh ? 'Refresh from a database' : 'Import a model from a database',
      },
      width: 640,
      scrollable: false,
      closable: _step != _Step.read,
      content: switch (_step) {
        _Step.choose => SizedBox(height: 520, child: _choose(context)),
        _Step.read => HdsProgress(
          key: const ValueKey<String>('import-progress'),
          value: _total == 0 ? null : _done / _total,
          label: _cancelling ? 'Stopping…' : 'Reading ${groupDigits(_done)} of ${groupDigits(_total)} tables',
        ),
        _Step.result => _resultView,
      },
      actions: switch (_step) {
        _Step.choose => <Widget>[
          TextButton(onPressed: close, child: const Text('Cancel')),
          FilledButton(
            key: const ValueKey<String>('import-start'),
            onPressed: count == 0 || _loading || (!widget.refresh && _name.text.trim().isEmpty) ? null : () => unawaited(_start()),
            child: Text(
              count == 0
                  ? widget.refresh
                        ? 'Read'
                        : 'Import'
                  : '${widget.refresh ? 'Read' : 'Import'} ${groupDigits(count)} ${count == 1 ? 'table' : 'tables'}',
            ),
          ),
        ],
        _Step.read => <Widget>[
          OutlinedButton(
            key: const ValueKey<String>('import-cancel'),
            onPressed: _cancelling ? null : _cancel,
            child: const Text('Cancel'),
          ),
        ],
        _Step.result when widget.refresh => <Widget>[
          TextButton(onPressed: close, child: Text(_changes ? 'Leave as it is' : 'Close')),
          if (_changes)
            FilledButton(
              key: const ValueKey<String>('import-apply'),
              onPressed: () {
                if (_ctl.apply(_result!.modelJson, _before)) {
                  close();
                }
              },
              child: const Text('Apply to the model'),
            ),
        ],
        _Step.result => <Widget>[
          OutlinedButton(
            key: const ValueKey<String>('import-review'),
            onPressed: () => close(true),
            child: const Text('Suggest relationships'),
          ),
          FilledButton(key: const ValueKey<String>('import-done'), onPressed: close, child: const Text('Done')),
        ],
      },
    );
  }
}

/// A line of the tree: a schema that opens, or a table.
class _TreeRow extends StatelessWidget {
  const _TreeRow({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.detail,
    this.alarm = false,
    this.busy = false,
    this.indent = 0,
    this.open,
    this.onOpen,
  });

  final String label;

  /// Null: some of what is below it.
  final bool? value;
  final ValueChanged<bool>? onChanged;
  final String? detail;
  final bool alarm;
  final bool busy;
  final int indent;
  final bool? open;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    // Some chosen: a click chooses all.
    void toggle() => onChanged?.call(value != true);
    return HdsPressable(
      radius: 0,
      onPressed: onOpen ?? (onChanged == null ? null : toggle),
      padding: EdgeInsets.only(left: HdsSpace.sm + indent * 44, right: HdsSpace.lg),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: HdsSize.rowHeight),
        child: Row(
          children: <Widget>[
            if (open case final bool open) Icon(open ? Icons.expand_more : Icons.chevron_right, size: HdsSize.iconMd, color: c.textMuted),
            // Where the row does the same, one stop of the Tab key is enough.
            ExcludeFocus(
              excluding: onOpen == null,
              child: Checkbox(
                value: value,
                tristate: value == null,
                semanticLabel: onOpen == null ? null : 'All tables of $label',
                onChanged: onChanged == null ? null : (_) => toggle(),
              ),
            ),
            const SizedBox(width: HdsSpace.xs),
            Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis)),
            if (busy) const HdsSpinner(size: 14),
            if (!busy && detail != null)
              Flexible(
                // A reason needs room; a count keeps to the right.
                flex: alarm ? 3 : 0,
                child: Text(
                  detail!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.bodySmall?.copyWith(color: alarm ? c.danger : c.textMuted),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ResultList extends StatelessWidget {
  const _ResultList({required this.summary, required this.rows});

  final String summary;

  /// A heading with its count, or a line and whether something is lost.
  final List<Object> rows;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Column(
      key: const ValueKey<String>('import-notes'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(summary),
        if (rows.isNotEmpty) const SizedBox(height: HdsSpace.md),
        if (rows.isNotEmpty)
          Flexible(
            child: ListView.builder(
              shrinkWrap: rows.length < 40,
              itemCount: rows.length,
              itemBuilder: (BuildContext context, int i) => switch (rows[i]) {
                (final String label, final int count) => Padding(
                  padding: const EdgeInsets.only(top: HdsSpace.lg, bottom: HdsSpace.xs),
                  child: HdsSectionLabel(label, count: count),
                ),
                (final String line, final bool alarm) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: HdsSpace.xxs),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.only(top: 3, right: HdsSpace.md),
                        child: Icon(
                          alarm ? Icons.warning_amber_outlined : Icons.info_outline,
                          size: HdsSize.iconSm,
                          color: alarm ? c.warning : c.textMuted,
                        ),
                      ),
                      Expanded(child: Text(line)),
                    ],
                  ),
                ),
                _ => const SizedBox.shrink(),
              },
            ),
          ),
      ],
    );
  }
}
