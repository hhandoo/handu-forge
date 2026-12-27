import 'dart:async';

import 'package:data_grid/data_grid.dart';
import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart' show describeTime;
import '../app/scope.dart';
import '../connections/connection_dialogs.dart' show confirmAction;
import '../engine/engine.dart';
import '../explorer/workspace_parts.dart';
import '../source_control/source_control_dialogs.dart' show askFields;
import '../updates/update_dialog.dart' show formatBytes;
import 'warehouse_controller.dart';
import 'warehouse_dialogs.dart';

String _ident(String s) => '"${s.replaceAll('"', '""')}"';

/// Warehouse workspace: local DuckDB warehouses with managed and external
/// tables, loads, SCD2, a SQL console, backups and storage usage.
class WarehousePage extends StatefulWidget {
  const WarehousePage({super.key});

  @override
  State<WarehousePage> createState() => _WarehousePageState();
}

class _WarehousePageState extends State<WarehousePage> {
  WarehouseController? _ctl;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ctl = AppScope.of(context).warehouse;
    if (!identical(ctl, _ctl)) {
      _ctl = ctl;
      unawaited(ctl.ensureLoaded());
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctl = AppScope.of(context).warehouse;
    return ListenableBuilder(
      listenable: ctl,
      builder: (BuildContext context, _) {
        final c = context.hds;
        if (!ctl.listLoaded) {
          return Material(
            color: c.canvas,
            child: Center(
              child: ctl.loading ? const HdsSpinner(size: 28) : OutlinedButton(onPressed: ctl.refreshList, child: const Text('Try again')),
            ),
          );
        }
        if (ctl.warehouses.isEmpty) {
          return Material(
            color: c.canvas,
            child: EmptyState(
              icon: Icons.warehouse_outlined,
              title: 'No warehouses yet',
              message:
                  'A warehouse is a DuckDB database on this computer for curated tables: load files and query results '
                  'into it, keep history with SCD2, query Parquet files in place, and back it up. Nothing leaves this computer.',
              actions: <Widget>[
                FilledButton(
                  key: const ValueKey<String>('wh-new'),
                  onPressed: ctl.busy == null ? () => _newWarehouse(context, ctl) : null,
                  child: const Text('New warehouse'),
                ),
              ],
            ),
          );
        }
        return _Workspace(controller: ctl);
      },
    );
  }
}

Future<void> _newWarehouse(BuildContext context, WarehouseController ctl) async {
  final v = await askFields(
    context,
    title: 'New warehouse',
    confirm: 'Create warehouse',
    fields: const <String>['Name'],
    message: 'Letters, digits, "-" and "_". It is stored in the app\'s data folder on this computer.',
  );
  if (v != null && v[0].trim().isNotEmpty) {
    await ctl.create(v[0]);
  }
}

Future<void> _newSchema(BuildContext context, WarehouseController ctl) async {
  final v = await askFields(context, title: 'New schema', confirm: 'Create schema', fields: const <String>['Name']);
  if (v != null && v[0].trim().isNotEmpty) {
    await ctl.createSchema(v[0]);
  }
}

Future<void> _newTable(BuildContext context, WarehouseController ctl, {required bool view}) async {
  final schema = ctl.selected?.$1 ?? 'main';
  final v = await askFields(
    context,
    title: view ? 'New view' : 'New table from a query',
    confirm: view ? 'Create view' : 'Create table',
    fields: const <String>['Schema', 'Name', 'Query'],
    initial: <String>[schema, '', ''],
    message: view ? 'A view stores the query, not its rows.' : 'The table is created with the query\'s columns and filled with its rows.',
  );
  if (v == null || v[1].trim().isEmpty || v[2].trim().isEmpty) {
    return;
  }
  if (view) {
    await ctl.createView(v[0].trim(), v[1], v[2]);
  } else {
    await ctl.createTable(v[0].trim(), v[1], v[2]);
  }
}

Future<void> _load(BuildContext context, WarehouseController ctl) async {
  final sel = ctl.selectedObject;
  final req = await showLoadDialog(context, schemas: ctl.schemas, schema: sel?.schema, table: sel?.kind == 'table' ? sel?.name : null);
  if (req != null) {
    await ctl.load(req);
  }
}

Future<void> _scd2(BuildContext context, WarehouseController ctl) async {
  final sel = ctl.selectedObject;
  final req = await showScd2Dialog(context, schemas: ctl.schemas, schema: sel?.schema, table: sel?.kind == 'table' ? sel?.name : null);
  if (req != null) {
    await ctl.scd2(req);
  }
}

Future<void> _external(BuildContext context, WarehouseController ctl) async {
  final r = await showExternalDialog(context, schemas: ctl.schemas, schema: ctl.selected?.$1);
  if (r != null) {
    await ctl.registerExternal(r.schema, r.name, location: r.location, format: r.format, hivePartitioning: r.hive);
  }
}

Future<void> _drop(BuildContext context, WarehouseController ctl, WarehouseObjectDto o) async {
  final what = switch (o.kind) {
    'external' => 'external table',
    'view' => 'view',
    _ => 'table',
  };
  final ok = await confirmAction(
    context,
    title: 'Drop $what ${o.schema}.${o.name}?',
    message: switch (o.kind) {
      'external' => 'Only the definition is removed. The files at ${o.location ?? 'its location'} are not touched.',
      'view' => 'The view\'s query is removed. Its tables keep their rows.',
      _ => 'The table and all its rows are deleted from the warehouse. Take a backup first if you may need them.',
    },
    confirm: 'Drop',
    destructive: true,
  );
  if (ok) {
    await ctl.dropObject(o.schema, o.name);
  }
}

Future<void> _retire(BuildContext context, WarehouseController ctl) async {
  final name = ctl.current;
  if (name == null) {
    return;
  }
  final ok = await confirmAction(
    context,
    title: 'Remove warehouse "$name"?',
    message:
        'It is closed and its folder, with its backups, is moved to "warehouses/.deleted" in the app\'s data folder. '
        'Nothing is erased; move the folder back to restore it.',
    confirm: 'Remove',
    destructive: true,
  );
  if (ok) {
    await ctl.retire();
  }
}

class _Workspace extends StatelessWidget {
  const _Workspace({required this.controller});

  final WarehouseController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ctl = controller;
    final idle = ctl.busy == null;
    final open = ctl.current != null;
    return Material(
      color: c.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          FittedToolbar(
            minWidth: 540,
            builder: (BuildContext context, double width) {
              final labels = width >= 760;
              return <Widget>[
                const SizedBox(width: HdsSpace.xs),
                Icon(Icons.warehouse_outlined, size: HdsSize.iconMd, color: c.textMuted),
                const SizedBox(width: HdsSpace.sm),
                DropdownButton<String>(
                  key: const ValueKey<String>('wh-select'),
                  value: ctl.current,
                  isDense: true,
                  underline: const SizedBox.shrink(),
                  items: <DropdownMenuItem<String>>[
                    for (final w in ctl.warehouses)
                      DropdownMenuItem<String>(
                        value: w.name,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: labels ? 180 : 90),
                          child: Text(w.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                      ),
                  ],
                  onChanged: idle
                      ? (String? v) {
                          if (v != null) {
                            unawaited(ctl.open(v));
                          }
                        }
                      : null,
                ),
                ToolbarIconButton(
                  key: const ValueKey<String>('wh-new'),
                  icon: Icons.add,
                  tooltip: 'New warehouse',
                  onPressed: idle ? () => _newWarehouse(context, ctl) : null,
                ),
                const ToolbarSeparator(),
                ToolbarButton(
                  key: const ValueKey<String>('wh-load'),
                  icon: Icons.download_outlined,
                  label: 'Load data',
                  showLabel: labels,
                  onPressed: idle && open ? () => _load(context, ctl) : null,
                ),
                ToolbarButton(
                  key: const ValueKey<String>('wh-scd2'),
                  icon: Icons.history_toggle_off,
                  label: 'SCD2',
                  showLabel: labels,
                  tooltip: 'Keep every version of a row (slowly changing dimension, type 2)',
                  onPressed: idle && open ? () => _scd2(context, ctl) : null,
                ),
                ToolbarIconButton(
                  key: const ValueKey<String>('wh-external'),
                  icon: Icons.link,
                  tooltip: 'Register external files',
                  onPressed: idle && open ? () => _external(context, ctl) : null,
                ),
                ToolbarIconButton(
                  key: const ValueKey<String>('wh-new-table'),
                  icon: Icons.table_chart_outlined,
                  tooltip: 'New table from a query',
                  onPressed: idle && open ? () => _newTable(context, ctl, view: false) : null,
                ),
                ToolbarIconButton(
                  key: const ValueKey<String>('wh-new-view'),
                  icon: Icons.visibility_outlined,
                  tooltip: 'New view',
                  onPressed: idle && open ? () => _newTable(context, ctl, view: true) : null,
                ),
                ToolbarIconButton(
                  key: const ValueKey<String>('wh-new-schema'),
                  icon: Icons.create_new_folder_outlined,
                  tooltip: 'New schema',
                  onPressed: idle && open ? () => _newSchema(context, ctl) : null,
                ),
                const ToolbarSeparator(),
                ToolbarIconButton(
                  key: const ValueKey<String>('wh-backup'),
                  icon: Icons.backup_outlined,
                  tooltip: 'Back up now',
                  onPressed: idle && open ? ctl.backup : null,
                ),
                ToolbarIconButton(icon: Icons.refresh, tooltip: 'Refresh', onPressed: idle ? ctl.refreshList : null),
                ToolbarIconButton(
                  key: const ValueKey<String>('wh-retire'),
                  icon: Icons.delete_outline,
                  tooltip: 'Remove warehouse',
                  onPressed: idle && open ? () => _retire(context, ctl) : null,
                ),
                const SizedBox(width: HdsSpace.md),
                Expanded(
                  child: Text(
                    ctl.busy ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: context.text.bodySmall?.copyWith(color: c.textMuted),
                  ),
                ),
                if (ctl.busy != null)
                  TextButton(key: const ValueKey<String>('wh-cancel'), onPressed: ctl.cancel, child: const Text('Cancel')),
              ];
            },
          ),
          if (ctl.busy != null || ctl.loading) const HdsActivityBar() else const SizedBox(height: HdsSpace.xxs),
          Expanded(
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints box) => ResizableSplit(
                axis: Axis.horizontal,
                initialExtent: box.maxWidth < 900 ? 240 : 300,
                minFirst: 200,
                minSecond: 360,
                first: Material(
                  color: c.panel,
                  child: _ObjectTree(controller: ctl),
                ),
                second: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _Tabs(controller: ctl),
                    Expanded(
                      child: switch (ctl.tab) {
                        WarehouseTab.data => _DataTab(controller: ctl),
                        WarehouseTab.sql => _SqlTab(controller: ctl),
                        WarehouseTab.loads => _LoadsTab(controller: ctl),
                        WarehouseTab.backups => _BackupsTab(controller: ctl),
                        WarehouseTab.storage => _StorageTab(controller: ctl),
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---- object tree --------------------------------------------------------------------------

IconData _kindIcon(String kind) => switch (kind) {
  'external' => Icons.link,
  'view' => Icons.visibility_outlined,
  _ => Icons.table_chart_outlined,
};

String _rowsLabel(int? n) => n == null ? '' : countLabel(n, 'row');

class _ObjectTree extends StatelessWidget {
  const _ObjectTree({required this.controller});

  final WarehouseController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ctl = controller;
    if (ctl.schemas.isEmpty) {
      return const SizedBox.shrink();
    }
    return ListView(
      children: <Widget>[
        for (final schema in ctl.schemas) ...<Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.md, HdsSpace.xs, HdsSpace.xs),
            child: HdsSectionLabel(
              schema,
              trailing: schema != 'main' && !ctl.objects.any((WarehouseObjectDto o) => o.schema == schema)
                  ? ToolbarIconButton(
                      key: ValueKey<String>('wh-drop-schema-$schema'),
                      icon: Icons.close,
                      tooltip: 'Drop empty schema',
                      onPressed: ctl.busy == null ? () => ctl.dropSchema(schema) : null,
                    )
                  : null,
            ),
          ),
          for (final o in ctl.objects.where((WarehouseObjectDto o) => o.schema == schema)) _ObjectRow(controller: ctl, object: o),
          if (!ctl.objects.any((WarehouseObjectDto o) => o.schema == schema))
            Padding(
              padding: const EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.xs, HdsSpace.md, HdsSpace.sm),
              child: Text('No tables yet', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
            ),
        ],
      ],
    );
  }
}

class _ObjectRow extends StatelessWidget {
  const _ObjectRow({required this.controller, required this.object});

  final WarehouseController controller;
  final WarehouseObjectDto object;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final o = object;
    final selected = controller.selected == (o.schema, o.name);
    return HdsPressable(
      key: ValueKey<String>('wh-object-${o.schema}.${o.name}'),
      onPressed: () => controller.select(o.schema, o.name),
      selected: selected,
      marker: true,
      radius: 0,
      padding: const EdgeInsets.only(left: HdsSpace.lg, right: HdsSpace.xs),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: HdsSize.rowHeight),
        child: Row(
          children: <Widget>[
            Icon(_kindIcon(o.kind), size: HdsSize.iconSm, color: c.textMuted),
            const SizedBox(width: HdsSpace.sm),
            Expanded(child: Text(o.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
            if (o.estimatedRows != null) ...<Widget>[
              const SizedBox(width: HdsSpace.sm),
              Text(_rowsLabel(o.estimatedRows), style: context.text.bodySmall?.copyWith(color: c.textMuted)),
            ],
            ToolbarIconButton(
              key: ValueKey<String>('wh-drop-${o.schema}.${o.name}'),
              icon: Icons.delete_outline,
              tooltip: 'Drop',
              onPressed: controller.busy == null ? () => _drop(context, controller, o) : null,
            ),
          ],
        ),
      ),
    );
  }
}

// ---- tabs ---------------------------------------------------------------------------------

class _Tabs extends StatelessWidget {
  const _Tabs({required this.controller});

  final WarehouseController controller;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: context.hds.panel,
      child: HdsViewTabs(
        key: const ValueKey<String>('wh-tabs'),
        labels: <String>[
          for (final t in WarehouseTab.values)
            switch (t) {
              WarehouseTab.data => 'Data',
              WarehouseTab.sql => 'SQL',
              WarehouseTab.loads => 'Load history',
              WarehouseTab.backups => 'Backups',
              WarehouseTab.storage => 'Storage',
            },
        ],
        selected: controller.tab.index,
        onChanged: (int i) => controller.setTab(WarehouseTab.values[i]),
      ),
    );
  }
}

/// A grid over rows already in memory (at most the preview or SQL row limit).
class _RowsGrid extends StatefulWidget {
  const _RowsGrid({required this.rows});

  final RowSetDto rows;

  @override
  State<_RowsGrid> createState() => _RowsGridState();
}

class _RowsGridState extends State<_RowsGrid> {
  PagedGridSource? _source;
  RowSetDto? _for;

  PagedGridSource _sourceFor(RowSetDto rs) {
    if (!identical(rs, _for) || _source == null) {
      _source?.dispose();
      final rows = rs.rows;
      _for = rs;
      _source = PagedGridSource(
        columns: <GridColumn>[for (final col in rs.columns) GridColumn(name: col.name, dataType: col.dataType)],
        rowCount: rows.length,
        loader: (int offset, int limit) async => GridPage(
          offset: offset,
          rows: rows.sublist(offset.clamp(0, rows.length), (offset + limit).clamp(0, rows.length)),
          totalRows: rows.length,
        ),
      );
    }
    return _source!;
  }

  @override
  void dispose() {
    _source?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DataGrid(source: _sourceFor(widget.rows));
}

class _DataTab extends StatelessWidget {
  const _DataTab({required this.controller});

  final WarehouseController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ctl = controller;
    final o = ctl.selectedObject;
    if (o == null) {
      return EmptyState(
        icon: Icons.table_chart_outlined,
        title: ctl.objects.isEmpty ? 'This warehouse is empty' : 'Select a table or view',
        message: ctl.objects.isEmpty
            ? 'Load a file or a query result, register external Parquet files, or create a table from a query.'
            : 'Its columns and first rows appear here.',
        actions: ctl.objects.isEmpty
            ? <Widget>[
                FilledButton(onPressed: ctl.busy == null ? () => _load(context, ctl) : null, child: const Text('Load data')),
                OutlinedButton(onPressed: ctl.busy == null ? () => _external(context, ctl) : null, child: const Text('Register files')),
              ]
            : const <Widget>[],
      );
    }
    final p = ctl.preview;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.md, HdsSpace.md, 0),
          child: Row(
            children: <Widget>[
              Icon(_kindIcon(o.kind), size: HdsSize.iconMd, color: c.textMuted),
              const SizedBox(width: HdsSpace.md),
              // Object names keep their case: DuckDB matches them case-insensitively but stores them as written.
              Expanded(
                child: Text('${o.schema}.${o.name}', maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
              ),
              StatusBadge(
                key: const ValueKey<String>('wh-kind'),
                label: switch (o.kind) {
                  'external' => 'External ${o.format ?? ''}'.trim(),
                  'view' => 'View',
                  _ => 'Table',
                },
              ),
              const SizedBox(width: HdsSpace.sm),
              TextButton(
                key: const ValueKey<String>('wh-query-object'),
                onPressed: () {
                  ctl.setSql('SELECT * FROM ${_ident(o.schema)}.${_ident(o.name)} LIMIT 100');
                  ctl.setTab(WarehouseTab.sql);
                },
                child: const Text('Query'),
              ),
            ],
          ),
        ),
        // A wide table must not push its rows off the pane.
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 84),
          child: SingleChildScrollView(
            primary: false,
            padding: const EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.xs, HdsSpace.lg, HdsSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (o.location != null) Text('Reads ${o.location}', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                Wrap(
                  spacing: HdsSpace.xl,
                  runSpacing: HdsSpace.xxs,
                  children: <Widget>[
                    for (final col in ctl.columns)
                      Text.rich(
                        TextSpan(
                          text: col.name,
                          children: <InlineSpan>[
                            TextSpan(
                              text: ' ${col.dataType.toLowerCase()}',
                              style: TextStyle(color: c.textMuted),
                            ),
                          ],
                        ),
                        style: context.mono.copyWith(fontSize: HdsType.small),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ctl.previewError != null
              ? EmptyState(icon: Icons.error_outline, title: 'Could not read rows', message: ctl.previewError)
              : p == null
              ? const HdsLoadingView()
              : _RowsGrid(rows: p.result),
        ),
        if (p != null)
          InfoLine(
            key: const ValueKey<String>('wh-preview-count'),
            parts: <String>[
              p.truncated ? 'First ${countLabel(WarehouseController.previewLimit, 'row')}' : countLabel(p.result.rows.length, 'row'),
            ],
          ),
      ],
    );
  }
}

class _SqlTab extends StatefulWidget {
  const _SqlTab({required this.controller});

  final WarehouseController controller;

  @override
  State<_SqlTab> createState() => _SqlTabState();
}

class _SqlTabState extends State<_SqlTab> {
  late final TextEditingController _text = TextEditingController(text: widget.controller.sql);

  @override
  void didUpdateWidget(_SqlTab old) {
    super.didUpdateWidget(old);
    if (_text.text != widget.controller.sql) {
      _text.text = widget.controller.sql;
    }
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ctl = widget.controller;
    final r = ctl.sqlResult;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.lg, HdsSpace.lg, HdsSpace.md),
          child: TextField(
            key: const ValueKey<String>('wh-sql'),
            controller: _text,
            minLines: 4,
            maxLines: 10,
            style: context.mono,
            decoration: const InputDecoration(hintText: 'SELECT … FROM main.orders'),
            onChanged: ctl.setSql,
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg),
          child: Row(
            children: <Widget>[
              FilledButton.icon(
                key: const ValueKey<String>('wh-run'),
                onPressed: ctl.sqlRunning ? null : ctl.runSql,
                icon: const Icon(Icons.play_arrow),
                label: const Text('Run'),
              ),
              const SizedBox(width: HdsSpace.md),
              if (ctl.sqlRunning) OutlinedButton(onPressed: ctl.cancel, child: const Text('Cancel')),
              const SizedBox(width: HdsSpace.md),
              Expanded(
                child: Text(
                  r == null
                      ? ''
                      : '${r.truncated ? 'First ${countLabel(WarehouseController.sqlRowLimit, 'row')}' : countLabel(r.result.rows.length, 'row')}, '
                            '${r.elapsedMs} ms',
                  key: const ValueKey<String>('wh-sql-count'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: context.text.bodySmall?.copyWith(color: c.textMuted),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: HdsSpace.md),
        const Divider(height: 1),
        Expanded(
          child: ctl.sqlError != null
              ? SingleChildScrollView(
                  primary: false,
                  padding: const EdgeInsets.all(HdsSpace.lg),
                  child: SelectableText(
                    ctl.sqlError!,
                    key: const ValueKey<String>('wh-sql-error'),
                    style: context.mono.copyWith(color: c.danger),
                  ),
                )
              : r == null || r.result.columns.isEmpty
              ? Center(
                  child: Text(r == null ? 'Run a query against this warehouse.' : 'Done.', style: TextStyle(color: c.textMuted)),
                )
              : _RowsGrid(rows: r.result),
        ),
      ],
    );
  }
}

class _LoadsTab extends StatelessWidget {
  const _LoadsTab({required this.controller});

  final WarehouseController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final h = controller.history;
    if (h.isEmpty) {
      return const EmptyState(icon: Icons.history, title: 'No loads yet', message: 'Every load and SCD2 run is recorded here.');
    }
    return ListView.separated(
      itemCount: h.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (BuildContext context, int i) {
        final l = h[i];
        final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
        final changes = <String>[
          if (l.rowsInserted > 0) '${groupDigits(l.rowsInserted)} inserted',
          if (l.rowsUpdated > 0) '${groupDigits(l.rowsUpdated)} updated',
          if (l.rowsDeleted > 0) '${groupDigits(l.rowsDeleted)} deleted',
          if (l.watermark != null) '${l.operation == 'scd2' ? 'as of' : 'watermark'} ${l.watermark}',
        ];
        return Padding(
          key: ValueKey<String>('wh-history-${l.id}'),
          padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.md),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SizedBox(
                width: 96,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: StatusBadge(label: l.operation),
                ),
              ),
              const SizedBox(width: HdsSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(l.target.replaceAll('"', '')),
                    Text(changes.isEmpty ? 'No rows changed' : changes.join(', '), style: quiet),
                    Text(l.source, maxLines: 2, overflow: TextOverflow.ellipsis, style: quiet),
                  ],
                ),
              ),
              const SizedBox(width: HdsSpace.md),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Text(describeTime(l.at), style: quiet),
                  Text('${groupDigits(l.elapsedMs)} ms', style: quiet),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _BackupsTab extends StatelessWidget {
  const _BackupsTab({required this.controller});

  final WarehouseController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ctl = controller;
    final idle = ctl.busy == null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.all(HdsSpace.lg),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'A backup is a complete copy of the warehouse file. Restoring one first backs up the current state, so it can be undone.',
                  style: context.text.bodySmall?.copyWith(color: c.textMuted),
                ),
              ),
              const SizedBox(width: HdsSpace.xl),
              FilledButton.icon(
                key: const ValueKey<String>('wh-backup-now'),
                onPressed: idle ? ctl.backup : null,
                icon: const Icon(Icons.backup_outlined),
                label: const Text('Back up now'),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ctl.backups.isEmpty
              ? const EmptyState(icon: Icons.backup_outlined, title: 'No backups', message: 'Back up before large loads or schema changes.')
              : ListView.separated(
                  itemCount: ctl.backups.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (BuildContext context, int i) {
                    final b = ctl.backups[i];
                    return Padding(
                      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm),
                      child: Row(
                        children: <Widget>[
                          Icon(b.beforeRestore ? Icons.restore : Icons.inventory_2_outlined, size: HdsSize.iconMd, color: c.textMuted),
                          const SizedBox(width: HdsSpace.md),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(b.createdAt),
                                Text(
                                  b.id,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.text.bodySmall?.copyWith(color: c.textMuted),
                                ),
                                if (b.beforeRestore)
                                  Text('Taken before a restore', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                              ],
                            ),
                          ),
                          const SizedBox(width: HdsSpace.md),
                          Text(formatBytes(b.sizeBytes), style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                          const SizedBox(width: HdsSpace.md),
                          TextButton(
                            key: ValueKey<String>('wh-restore-${b.id}'),
                            onPressed: idle
                                ? () async {
                                    final ok = await confirmAction(
                                      context,
                                      title: 'Restore the backup of ${b.createdAt}?',
                                      message:
                                          'The warehouse goes back to that state. Its current state is backed up first, '
                                          'so you can return to it from this list.',
                                      confirm: 'Restore',
                                    );
                                    if (ok) {
                                      await ctl.restore(b.id);
                                    }
                                  }
                                : null,
                            child: const Text('Restore'),
                          ),
                          ToolbarIconButton(
                            key: ValueKey<String>('wh-delete-backup-${b.id}'),
                            icon: Icons.delete_outline,
                            tooltip: 'Delete backup',
                            onPressed: idle
                                ? () async {
                                    final ok = await confirmAction(
                                      context,
                                      title: 'Delete the backup of ${b.createdAt}?',
                                      message: 'The file ${b.id} is deleted permanently.',
                                      confirm: 'Delete',
                                    );
                                    if (ok) {
                                      await ctl.deleteBackup(b.id);
                                    }
                                  }
                                : null,
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _StorageTab extends StatelessWidget {
  const _StorageTab({required this.controller});

  final WarehouseController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final u = controller.usage;
    if (u == null) {
      return const HdsLoadingView();
    }
    Widget tile(String label, String value, IconData icon, {Key? key}) => SizedBox(
      key: key,
      width: 190,
      child: StatTile(label: label, value: value, icon: icon),
    );
    final total = u.blockSize * (u.usedBlocks + u.freeBlocks);
    return ListView(
      padding: const EdgeInsets.all(HdsSpace.lg),
      children: <Widget>[
        Wrap(
          spacing: HdsSpace.md,
          runSpacing: HdsSpace.md,
          children: <Widget>[
            tile('Database file', formatBytes(u.databaseBytes), Icons.storage_outlined, key: const ValueKey<String>('wh-usage-db')),
            tile('Write-ahead log', formatBytes(u.walBytes), Icons.receipt_long_outlined),
            tile(
              'Backups (${u.backupCount})',
              formatBytes(u.backupBytes),
              Icons.backup_outlined,
              key: const ValueKey<String>('wh-usage-backups'),
            ),
            tile('Free space in file', total == 0 ? '0 B' : formatBytes(u.blockSize * u.freeBlocks), Icons.pie_chart_outline),
          ],
        ),
        const SizedBox(height: HdsSpace.xxl),
        const HdsSectionLabel('Tables'),
        const SizedBox(height: HdsSpace.xs),
        if (u.tables.isEmpty) Text('No managed tables.', style: TextStyle(color: c.textMuted)),
        for (final t in u.tables)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: HdsSpace.xxs),
            child: Row(
              children: <Widget>[
                Expanded(child: Text('${t.schema}.${t.name}', maxLines: 1, overflow: TextOverflow.ellipsis)),
                SizedBox(
                  width: 120,
                  child: Text(
                    _rowsLabel(t.estimatedRows),
                    textAlign: TextAlign.right,
                    style: TextStyle(color: c.textMuted),
                  ),
                ),
                SizedBox(width: 100, child: Text('≈ ${formatBytes(t.approxBytes)}', textAlign: TextAlign.right)),
              ],
            ),
          ),
        const SizedBox(height: HdsSpace.md),
        Text(
          'Table sizes count the storage blocks each table uses and are approximate. Deleted rows leave free space in the file, '
          'which later loads reuse.',
          style: context.text.bodySmall?.copyWith(color: c.textMuted),
        ),
      ],
    );
  }
}
