import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../engine/engine.dart';
import 'connections_controller.dart';

/// A place in a connected database: a database, and optionally a schema
/// and a table or view.
class DatabaseLocation {
  const DatabaseLocation({required this.connectionId, required this.database, this.schema, this.table});

  final String connectionId;
  final String database;
  final String? schema;
  final String? table;
}

/// Chooses an open connection and a database, and optionally a schema
/// ([askSchema]) and a table or view ([askTable]).
class DatabaseLocationDialog extends StatefulWidget {
  const DatabaseLocationDialog({
    super.key,
    required this.connections,
    required this.engine,
    required this.title,
    required this.confirm,
    required this.writable,
    this.askSchema = false,
    this.askTable = false,
  });

  final ConnectionsController connections;
  final Engine engine;
  final String title;
  final String confirm;
  final bool writable;
  final bool askSchema;
  final bool askTable;

  @override
  State<DatabaseLocationDialog> createState() => _DatabaseLocationDialogState();
}

class _DatabaseLocationDialogState extends State<DatabaseLocationDialog> {
  String? _id;
  List<String> _databases = const <String>[];
  String? _database;
  List<String> _schemas = const <String>[];
  String? _schema;
  List<String> _tables = const <String>[];
  String? _table;
  bool _loading = false;
  String? _error;

  /// Counts the choices: an answer for an earlier one is dropped, so a
  /// database is never shown with the schemas or tables of another.
  int _choice = 0;

  /// Runs [load] for the choice just made in [change].
  void _ask(VoidCallback change, Future<void> Function(bool Function() current) load) {
    final mine = ++_choice;
    bool current() => mounted && mine == _choice;
    setState(() {
      change();
      _tables = const <String>[];
      _table = null;
      _loading = true;
      _error = null;
    });
    unawaited(() async {
      try {
        await load(current);
      } catch (e) {
        if (current()) {
          _error = describeError(e);
        }
      } finally {
        if (current()) {
          setState(() => _loading = false);
        }
      }
    }());
  }

  void _pick(String id) => _ask(
    () {
      _id = id;
      _databases = const <String>[];
      _database = null;
      _schemas = const <String>[];
      _schema = null;
    },
    (bool Function() current) async {
      final dbs = await widget.engine.listDatabases(id);
      if (!current()) {
        return;
      }
      final open = widget.connections.sessions[id]?.currentDatabase;
      setState(() {
        _databases = dbs;
        _database = dbs.contains(open) ? open : dbs.firstOrNull;
      });
      await _loadSchemas(current);
    },
  );

  void _pickDatabase(String? database) => _ask(() {
    _database = database;
    _schemas = const <String>[];
    _schema = null;
  }, _loadSchemas);

  void _pickSchema(String? schema) => _ask(() => _schema = schema, _loadTables);

  Future<void> _loadSchemas(bool Function() current) async {
    final id = _id;
    final db = _database;
    if (!widget.askSchema || id == null || db == null || widget.connections.capabilitiesOf(id)?.schemas != true) {
      await _loadTables(current);
      return;
    }
    final schemas = await widget.engine.listSchemas(id, db);
    if (!current()) {
      return;
    }
    setState(() {
      _schemas = schemas;
      _schema = schemas.contains('public') ? 'public' : schemas.firstOrNull;
    });
    await _loadTables(current);
  }

  Future<void> _loadTables(bool Function() current) async {
    final id = _id;
    final db = _database;
    if (!widget.askTable || id == null || db == null) {
      return;
    }
    final objects = await widget.engine.listDbObjects(id, db, _schemas.isEmpty ? null : _schema);
    if (!current()) {
      return;
    }
    setState(() {
      _tables = <String>[
        for (final o in objects)
          if (o.isRelation) o.name,
      ];
      _table = _tables.firstOrNull;
    });
  }

  @override
  Widget build(BuildContext context) {
    final sessions = widget.connections.sessions;
    final ready = _id != null && _database != null && !_loading && _error == null && (!widget.askTable || _table != null);
    return HdsDialog(
      title: widget.title,
      actions: <Widget>[
        OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          onPressed: ready
              ? () => Navigator.of(context).pop(
                  DatabaseLocation(
                    connectionId: _id!,
                    database: _database!,
                    schema: widget.askSchema && _schemas.isNotEmpty ? _schema : null,
                    table: widget.askTable ? _table : null,
                  ),
                )
              : null,
          child: Text(widget.confirm),
        ),
      ],
      content: sessions.isEmpty
          ? const Text('No database is connected. Connect one in Connections first.')
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: HdsSpace.lg,
              children: <Widget>[
                HdsField(
                  label: 'Connection',
                  child: DropdownButtonFormField<String>(
                    key: const ValueKey<String>('target-connection'),
                    isExpanded: true,
                    initialValue: _id,
                    items: <DropdownMenuItem<String>>[
                      for (final s in sessions.values)
                        DropdownMenuItem<String>(
                          value: s.profileId,
                          enabled: !(widget.writable && s.readOnly),
                          child: Text(
                            '${widget.connections.profile(s.profileId)?.name ?? s.profileId}'
                            '${widget.writable && s.readOnly ? ' (read-only)' : ''}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (String? v) {
                      if (v != null) {
                        _pick(v);
                      }
                    },
                  ),
                ),
                _dropdown(
                  label: 'Database',
                  key: 'target-database-${_id ?? ''}-${_databases.length}',
                  values: _databases,
                  value: _database,
                  onChanged: _pickDatabase,
                ),
                if (_schemas.isNotEmpty)
                  _dropdown(
                    label: 'Schema',
                    key: 'target-schema-${_database ?? ''}',
                    values: _schemas,
                    value: _schema,
                    onChanged: _pickSchema,
                  ),
                if (widget.askTable)
                  _dropdown(
                    label: 'Table or view',
                    key: 'target-table-${_database ?? ''}-${_schema ?? ''}-${_tables.length}',
                    helper: _id != null && _database != null && !_loading && _tables.isEmpty ? 'There are no tables here' : null,
                    values: _tables,
                    value: _table,
                    onChanged: (String? v) => setState(() => _table = v),
                  ),
                if (_loading) const HdsActivityBar(),
                if (_error != null) Text(_error!, style: TextStyle(color: context.hds.danger)),
              ],
            ),
    );
  }

  Widget _dropdown({
    required String label,
    required String key,
    required List<String> values,
    required String? value,
    required ValueChanged<String?> onChanged,
    String? helper,
  }) => HdsField(
    label: label,
    helper: helper,
    child: DropdownButtonFormField<String>(
      key: ValueKey<String>(key),
      isExpanded: true,
      initialValue: value,
      items: <DropdownMenuItem<String>>[
        for (final v in values)
          DropdownMenuItem<String>(
            value: v,
            child: Text(v, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: onChanged,
    ),
  );
}
