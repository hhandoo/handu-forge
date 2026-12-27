import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'model_canvas.dart';
import 'model_doc.dart';
import 'modeler_controller.dart';

/// The tables of [m] whose name, or schema and name, contains [query], by
/// schema and name.
List<EntityDoc> tablesMatching(ModelDoc m, String query) {
  final q = query.trim().toLowerCase();
  int order(EntityDoc a, EntityDoc b) {
    final s = (a.schema ?? '').toLowerCase().compareTo((b.schema ?? '').toLowerCase());
    return s != 0 ? s : a.name.toLowerCase().compareTo(b.name.toLowerCase());
  }

  return <EntityDoc>[
    for (final e in m.entities)
      if (q.isEmpty || e.qualifiedName.toLowerCase().contains(q)) e,
  ]..sort(order);
}

/// A search field for a list of tables. Enter takes the first match.
class _TableSearch extends StatelessWidget {
  const _TableSearch({super.key, required this.controller, required this.onChanged, required this.onSubmitted, this.autofocus = false});

  final TextEditingController controller;
  final VoidCallback onChanged;
  final VoidCallback onSubmitted;
  final bool autofocus;

  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    autofocus: autofocus,
    style: context.text.bodySmall,
    decoration: InputDecoration(
      hintText: 'Filter tables',
      hintStyle: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
      prefixIcon: const Icon(Icons.search, size: HdsSize.iconSm),
      prefixIconConstraints: const BoxConstraints(minWidth: HdsSize.iconButton),
      contentPadding: const EdgeInsets.fromLTRB(0, HdsSpace.sm, HdsSpace.md, HdsSpace.sm),
    ),
    onChanged: (_) => onChanged(),
    onSubmitted: (_) => onSubmitted(),
  );
}

/// Every table of the open model. Tables out of view have no card on the
/// canvas, so this is also how the keyboard and a screen reader get to them.
class ModelTableList extends StatefulWidget {
  const ModelTableList({super.key, required this.controller, required this.onOpen, required this.onClose});

  final ModelerController controller;

  /// Bring the table into view.
  final ValueChanged<EntityDoc> onOpen;
  final VoidCallback onClose;

  @override
  State<ModelTableList> createState() => _ModelTableListState();
}

class _ModelTableListState extends State<ModelTableList> {
  final TextEditingController _query = TextEditingController();

  /// The rows shown and what they were made for: a schema's name with its
  /// tables, or a table.
  List<Object> _rows = const <Object>[];
  int _tables = 0;
  (Object?, String)? _rowsFor;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _look(ModelDoc m) {
    final wanted = (widget.controller.state, _query.text);
    if (wanted == _rowsFor) {
      return;
    }
    _rowsFor = wanted;
    final tables = tablesMatching(m, _query.text);
    _tables = tables.length;
    final counts = <String, int>{};
    for (final e in tables) {
      counts.update(e.schema ?? '', (int n) => n + 1, ifAbsent: () => 1);
    }
    final rows = <Object>[];
    String? schema;
    for (final e in tables) {
      // One schema needs no heading.
      if (counts.length > 1 && (e.schema ?? '') != schema) {
        schema = e.schema ?? '';
        rows.add((schema, counts[schema]!));
      }
      rows.add(e);
    }
    _rows = rows;
  }

  void _open(EntityDoc e) {
    widget.controller.selectEntity(e.id, additive: HardwareKeyboard.instance.isShiftPressed);
    widget.onOpen(e);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ctl = widget.controller;
    final m = ctl.model;
    if (m == null) {
      return const SizedBox.shrink();
    }
    _look(m);
    return Material(
      color: c.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          PanelHeader(
            title: _tables == m.entities.length ? 'Tables ($_tables)' : 'Tables ($_tables of ${m.entities.length})',
            actions: <Widget>[ToolbarIconButton(icon: Icons.close, tooltip: 'Hide the list of tables', onPressed: widget.onClose)],
          ),
          Padding(
            padding: const EdgeInsets.all(HdsSpace.md),
            child: _TableSearch(
              key: const ValueKey<String>('table-filter'),
              controller: _query,
              onChanged: () => setState(() {}),
              onSubmitted: () {
                final first = _rows.whereType<EntityDoc>().firstOrNull;
                if (first != null) {
                  _open(first);
                }
              },
            ),
          ),
          Expanded(
            child: _rows.isEmpty
                ? Center(
                    child: Text(
                      m.entities.isEmpty ? 'No tables yet' : 'No table has this name',
                      style: context.text.bodySmall?.copyWith(color: c.textMuted),
                    ),
                  )
                : ListView.builder(
                    key: const ValueKey<String>('table-list'),
                    padding: const EdgeInsets.fromLTRB(HdsSpace.xs, 0, HdsSpace.xs, HdsSpace.md),
                    itemCount: _rows.length,
                    itemBuilder: (BuildContext context, int i) => switch (_rows[i]) {
                      (final String schema, final int count) => Padding(
                        padding: const EdgeInsets.fromLTRB(HdsSpace.md, HdsSpace.md, HdsSpace.md, HdsSpace.xs),
                        child: HdsSectionLabel(schema.isEmpty ? 'Default schema' : schema, count: count),
                      ),
                      final EntityDoc e => _TableRow(
                        key: ValueKey<String>('table-${e.id}'),
                        entity: e,
                        issues: ctl.issuesOf(e.id),
                        selected: ctl.selectedEntities.contains(e.id),
                        onPressed: () => _open(e),
                      ),
                      _ => const SizedBox.shrink(),
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _TableRow extends StatelessWidget {
  const _TableRow({super.key, required this.entity, required this.onPressed, this.selected = false, this.issues, this.showSchema = false});

  final EntityDoc entity;
  final VoidCallback onPressed;
  final bool selected;
  final ({int count, bool error})? issues;
  final bool showSchema;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return HdsPressable(
      onPressed: onPressed,
      selected: selected,
      marker: true,
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: HdsSize.rowHeight),
        child: Row(
          children: <Widget>[
            Icon(EntityCard.roleIcon(entity.role), size: HdsSize.iconSm, color: c.textMuted),
            const SizedBox(width: HdsSpace.sm),
            Expanded(child: Text(showSchema ? entity.qualifiedName : entity.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
            if (issues case (:final int count, :final bool error))
              Icon(
                error ? Icons.error_outline : Icons.warning_amber_outlined,
                size: HdsSize.iconSm,
                color: error ? c.danger : c.warning,
                semanticLabel: countOf(count, 'issue'),
              ),
          ],
        ),
      ),
    );
  }
}

/// Shows the chosen table and opens a list to search for another. A dropdown
/// of a thousand tables would be of no use.
class TablePickerField extends StatelessWidget {
  const TablePickerField({super.key, required this.model, required this.value, required this.title, required this.onChanged});

  final ModelDoc model;

  /// Id of the table.
  final String? value;
  final String title;
  final ValueChanged<String> onChanged;

  Future<void> _pick(BuildContext context) async {
    final id = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => _TablePicker(model: model, value: value, title: title),
    );
    if (id != null) {
      onChanged(id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final e = value == null ? null : model.entity(value!);
    return HdsPressable(
      onPressed: () => _pick(context),
      child: InputDecorator(
        isEmpty: e == null,
        decoration: const InputDecoration(
          suffixIcon: Icon(Icons.arrow_drop_down, size: HdsSize.iconMd),
          suffixIconConstraints: BoxConstraints(minWidth: HdsSize.iconButton),
        ),
        child: Text(e?.qualifiedName ?? 'Choose a table', maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }
}

class _TablePicker extends StatefulWidget {
  const _TablePicker({required this.model, required this.value, required this.title});

  final ModelDoc model;
  final String? value;
  final String title;

  @override
  State<_TablePicker> createState() => _TablePickerState();
}

class _TablePickerState extends State<_TablePicker> {
  final TextEditingController _query = TextEditingController();
  late List<EntityDoc> _tables = tablesMatching(widget.model, '');

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: widget.title,
    width: HdsSize.dialogSm,
    scrollable: false,
    content: SizedBox(
      height: 360,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _TableSearch(
            key: const ValueKey<String>('table-picker-filter'),
            controller: _query,
            autofocus: true,
            onChanged: () => setState(() => _tables = tablesMatching(widget.model, _query.text)),
            onSubmitted: () {
              if (_tables.isNotEmpty) {
                Navigator.of(context).pop(_tables.first.id);
              }
            },
          ),
          const SizedBox(height: HdsSpace.md),
          Expanded(
            child: _tables.isEmpty
                ? Center(
                    child: Text('No table has this name', style: context.text.bodySmall?.copyWith(color: context.hds.textMuted)),
                  )
                : ListView.builder(
                    itemCount: _tables.length,
                    itemBuilder: (BuildContext context, int i) => _TableRow(
                      entity: _tables[i],
                      selected: _tables[i].id == widget.value,
                      showSchema: true,
                      onPressed: () => Navigator.of(context).pop(_tables[i].id),
                    ),
                  ),
          ),
        ],
      ),
    ),
    actions: <Widget>[TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel'))],
  );
}
