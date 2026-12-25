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

  Future<void> _pick(String id) async {
    setState(() {
      _id = id;
      _loading = true;
      _error = null;
      _databases = const <String>[];
      _database = null;
      _schemas = const <String>[];
      _schema = null;
      _tables = const <String>[];
      _table = null;
    });
    try {
      final dbs = await widget.engine.listDatabases(id);
      if (!mounted) {
        return;
      }
      final current = widget.connections.sessions[id]?.currentDatabase;
      setState(() {
        _databases = dbs;
        _database = dbs.contains(current) ? current : dbs.firstOrNull;
      });
      await _loadSchemas();
    } catch (e) {
      if (mounted) {
        setState(() => _error = describeError(e));
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _loadSchemas() async {
    final id = _id;
    final db = _database;
    if (!widget.askSchema || id == null || db == null || widget.connections.capabilitiesOf(id)?.schemas != true) {
      await _loadTables();
      return;
    }
    final schemas = await widget.engine.listSchemas(id, db);
    if (!mounted) {
      return;
    }
    setState(() {
      _schemas = schemas;
      _schema = schemas.contains('public') ? 'public' : schemas.firstOrNull;
    });
    await _loadTables();
  }

  Future<void> _loadTables() async {
    final id = _id;
    final db = _database;
    if (!widget.askTable || id == null || db == null) {
      return;
    }
    final objects = await widget.engine.listDbObjects(id, db, _schemas.isEmpty ? null : _schema);
    if (!mounted) {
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

  void _guard(Future<void> f) {
    unawaited(
      f.catchError((Object e) {
        if (mounted) {
          setState(() => _error = describeError(e));
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sessions = widget.connections.sessions;
    final ready = _id != null && _database != null && !_loading && (!widget.askTable || _table != null);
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
                _choice(
                  label: 'Database',
                  key: 'target-database-${_id ?? ''}-${_databases.length}',
                  values: _databases,
                  value: _database,
                  onChanged: (String? v) {
                    setState(() => _database = v);
                    _guard(_loadSchemas());
                  },
                ),
                if (_schemas.isNotEmpty)
                  _choice(
                    label: 'Schema',
                    key: 'target-schema-${_database ?? ''}',
                    values: _schemas,
                    value: _schema,
                    onChanged: (String? v) {
                      setState(() => _schema = v);
                      _guard(_loadTables());
                    },
                  ),
                if (widget.askTable)
                  _choice(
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

  Widget _choice({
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
