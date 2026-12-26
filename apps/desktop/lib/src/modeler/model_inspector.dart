import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart' show describeTime;
import 'export_dialog.dart';
import 'model_doc.dart';
import 'modeler_controller.dart';
import 'modeler_dialogs.dart';
import 'table_dialogs.dart';

/// Properties of the selection: the model itself, one table, several
/// tables, or a relationship.
class ModelInspector extends StatelessWidget {
  const ModelInspector({super.key, required this.controller});

  final ModelerController controller;

  @override
  Widget build(BuildContext context) {
    final m = controller.model;
    if (m == null) {
      return const SizedBox.shrink();
    }
    final rel = controller.selectedRelationship == null ? null : m.relationship(controller.selectedRelationship!);
    final Widget body;
    final String title;
    if (rel != null) {
      title = 'Relationship';
      body = _RelationshipEditor(controller: controller, model: m, rel: rel);
    } else if (controller.selectedEntities.length > 1) {
      title = '${controller.selectedEntities.length} tables';
      body = _MultiSelection(controller: controller);
    } else if (controller.selectedEntity != null) {
      title = 'Table';
      final e = controller.selectedEntity!;
      body = _EntityEditor(key: ValueKey<String>('editor-${e.id}'), controller: controller, model: m, entity: e);
    } else {
      title = 'Model';
      body = _ModelEditor(controller: controller, model: m);
    }
    final c = context.hds;
    return Material(
      color: c.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          PanelHeader(title: title),
          Expanded(
            // The columns of a table are built as they come into view.
            child: body is _EntityEditor ? body : ListView(padding: const EdgeInsets.all(HdsSpace.lg), children: <Widget>[body]),
          ),
        ],
      ),
    );
  }
}

/// A text field that applies its value when the user presses Enter or
/// leaves the field, so typing does not create one undo step per key.
class CommitField extends StatefulWidget {
  const CommitField({
    super.key,
    required this.value,
    required this.onCommit,
    required this.label,
    this.hint,
    this.mono = false,
    this.maxLines = 1,
    this.suffix,
  });

  final String value;
  final ValueChanged<String> onCommit;
  final String label;
  final String? hint;
  final bool mono;
  final int maxLines;
  final Widget? suffix;

  @override
  State<CommitField> createState() => _CommitFieldState();
}

class _CommitFieldState extends State<CommitField> {
  late final TextEditingController _text = TextEditingController(text: widget.value);
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
  }

  @override
  void didUpdateWidget(CommitField old) {
    super.didUpdateWidget(old);
    if (!_focus.hasFocus && widget.value != _text.text) {
      _text.text = widget.value;
    }
  }

  void _onFocus() {
    if (!_focus.hasFocus) {
      _commit();
    }
  }

  void _commit() {
    if (_text.text != widget.value) {
      widget.onCommit(_text.text);
    }
  }

  @override
  void dispose() {
    _focus
      ..removeListener(_onFocus)
      ..dispose();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HdsField(
    label: widget.label,
    child: TextField(
      controller: _text,
      focusNode: _focus,
      maxLines: widget.maxLines,
      style: widget.mono ? context.mono : null,
      decoration: InputDecoration(
        hintText: widget.hint,
        suffixIcon: widget.suffix,
        suffixIconConstraints: const BoxConstraints.tightFor(width: HdsSize.iconButton, height: HdsSize.iconButton),
      ),
      onSubmitted: (_) => _commit(),
    ),
  );
}

/// A labelled choice that shows what the model holds, so undo and redo show
/// through. (A form field would keep its own value.)
class _Choice extends StatefulWidget {
  const _Choice({
    super.key,
    required this.label,
    required this.value,
    required this.values,
    required this.describe,
    required this.onChanged,
    this.showLabel = true,
  });

  final String label;

  /// False where a heading above several choices says it; the label is then
  /// for screen readers only.
  final bool showLabel;
  final String value;
  final List<String> values;
  final String Function(String) describe;
  final ValueChanged<String> onChanged;

  @override
  State<_Choice> createState() => _ChoiceState();
}

class _ChoiceState extends State<_Choice> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final control = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (bool v) => setState(() => _focused = v),
      child: InputDecorator(
        isFocused: _focused,
        // A dropdown is 4 px higher than a line of text; this gives it the
        // height of the text fields beside it.
        decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 7)),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<String>(
            value: widget.values.contains(widget.value) ? widget.value : null,
            isExpanded: true,
            isDense: true,
            focusColor: Colors.transparent,
            items: <DropdownMenuItem<String>>[
              for (final v in widget.values)
                DropdownMenuItem<String>(
                  value: v,
                  child: Text(widget.describe(v), overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (String? v) {
              if (v != null && v != widget.value) {
                widget.onChanged(v);
              }
            },
          ),
        ),
      ),
    );
    return widget.showLabel ? HdsField(label: widget.label, child: control) : Semantics(label: widget.label, child: control);
  }
}

const SizedBox _gap = SizedBox(height: HdsSpace.lg);

class _ModelEditor extends StatelessWidget {
  const _ModelEditor({required this.controller, required this.model});

  final ModelerController controller;
  final ModelDoc model;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      CommitField(
        key: const ValueKey<String>('model-name'),
        label: 'Name',
        value: model.name,
        onCommit: (String v) {
          if (v.trim().isNotEmpty) {
            controller.edit((ModelDoc m) => m.name = v.trim(), touches: const <String>[]);
          }
        },
      ),
      _gap,
      _Choice(
        label: 'Database',
        key: const ValueKey<String>('model-dialect'),
        value: model.dialect,
        values: controller.dialects.isEmpty ? ModelDoc.dialects : <String>[for (final d in controller.dialects) d.token],
        describe: (String v) => controller.dialect(v)?.label ?? ModelDoc.dialectLabel(v),
        onChanged: (String v) => unawaited(convertModelFlow(context, controller, v)),
      ),
      _gap,
      _Choice(
        label: 'Kind',
        key: const ValueKey<String>('model-kind'),
        value: model.kind,
        values: const <String>['logical', 'physical'],
        describe: (String v) => v == 'logical' ? 'Logical' : 'Physical',
        onChanged: (String v) => controller.edit((ModelDoc m) => m.kind = v, touches: const <String>[]),
      ),
      _gap,
      CommitField(
        label: 'Description',
        value: model.description,
        maxLines: 3,
        onCommit: (String v) => controller.edit((ModelDoc m) => m.description = v, touches: const <String>[]),
      ),
      _gap,
      Text(
        '${countOf(model.entities.length, 'table')}, ${countOf(model.relationships.length, 'relationship')}',
        style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
      ),
      if (model.source case final Map<String, Object?> source) ...<Widget>[
        const SizedBox(height: HdsSpace.sm),
        Text(
          'Read from ${source['database']}'
          '${model.sourceSchemas.isEmpty ? '' : ' (${model.sourceSchemas.join(', ')})'}'
          '${source['imported_at'] is String && source['imported_at'] != '' ? ', ${describeTime(source['imported_at']! as String)}' : ''}',
          key: const ValueKey<String>('model-source'),
          style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
        ),
      ],
      if (controller.dialect(model.dialect)?.ddlTested == false) ...<Widget>[
        const SizedBox(height: HdsSpace.sm),
        Text(
          'The SQL for this database has not been run on a server by our tests. Read it before you use it.',
          style: context.text.bodySmall?.copyWith(color: context.hds.warning),
        ),
      ],
      _gap,
      Text(
        'Double-click the canvas to add a table. Shift-click to select several. '
        'A logical model may keep many-to-many relationships; a physical model needs them resolved into bridge tables.',
        style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
      ),
    ],
  );
}

class _MultiSelection extends StatelessWidget {
  const _MultiSelection({required this.controller});

  final ModelerController controller;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Text('Drag any selected table to move them together.', style: context.text.bodySmall),
      _gap,
      OutlinedButton.icon(
        key: const ValueKey<String>('export-selection'),
        onPressed: () => showExportText(context, controller),
        icon: const Icon(Icons.file_download_outlined),
        label: const Text('Export as text…'),
      ),
      const SizedBox(height: HdsSpace.md),
      OutlinedButton.icon(
        onPressed: controller.deleteSelection,
        icon: const Icon(Icons.delete_outline),
        label: const Text('Remove from model'),
      ),
    ],
  );
}

class _EntityEditor extends StatefulWidget {
  const _EntityEditor({super.key, required this.controller, required this.model, required this.entity});

  final ModelerController controller;
  final ModelDoc model;
  final EntityDoc entity;

  @override
  State<_EntityEditor> createState() => _EntityEditorState();
}

class _EntityEditorState extends State<_EntityEditor> {
  /// Columns whose less used fields are shown. Kept here: a column out of
  /// view is not built.
  final Set<String> _open = <String>{};

  ModelerController get _ctl => widget.controller;

  void _entity(void Function(EntityDoc e) change) {
    final id = widget.entity.id;
    _ctl.edit((ModelDoc m) {
      final e = m.entity(id);
      if (e != null) {
        change(e);
      }
    }, touches: <String>[id]);
  }

  Future<void> _editKey(String list, int? index) async {
    final part = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (BuildContext context) =>
          KeyDialog(entity: widget.entity, index: list == 'indexes', part: index == null ? null : widget.entity.parts(list)[index]),
    );
    if (part != null && mounted) {
      _entity((EntityDoc e) => e.setPart(list, index, part));
    }
  }

  Future<void> _editCheck(int? index) async {
    final part = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (BuildContext context) => CheckDialog(part: index == null ? null : widget.entity.parts('checks')[index]),
    );
    if (part != null && mounted) {
      _entity((EntityDoc e) => e.setPart('checks', index, part));
    }
  }

  @override
  Widget build(BuildContext context) {
    final entity = widget.entity;
    final id = entity.id;
    return CustomScrollView(
      slivers: <Widget>[
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.lg, HdsSpace.lg, 0),
          sliver: SliverToBoxAdapter(child: _head(entity, id)),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg),
          sliver: SliverList.builder(
            itemCount: entity.columns.length,
            findChildIndexCallback: (Key key) {
              final i = entity.columns.indexWhere((ColumnDoc c) => key == ValueKey<String>('column-${c.id}'));
              return i < 0 ? null : i;
            },
            itemBuilder: (BuildContext context, int i) {
              final column = entity.columns[i];
              return _ColumnEditor(
                key: ValueKey<String>('column-${column.id}'),
                controller: _ctl,
                dialect: widget.model.dialect,
                entity: entity,
                column: column,
                index: i,
                open: _open.contains(column.id),
                onOpen: () => setState(() => _open.remove(column.id) || _open.add(column.id)),
              );
            },
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.all(HdsSpace.lg),
          sliver: SliverToBoxAdapter(child: _foot(context, entity)),
        ),
      ],
    );
  }

  Widget _head(EntityDoc entity, String id) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      CommitField(
        key: ValueKey<String>('entity-name-$id'),
        label: 'Table name',
        value: entity.name,
        onCommit: (String v) => _entity((EntityDoc e) => e.name = v.trim()),
      ),
      _gap,
      CommitField(
        key: ValueKey<String>('entity-schema-$id'),
        label: 'Schema',
        hint: 'default',
        value: entity.schema ?? '',
        onCommit: (String v) => _entity((EntityDoc e) => e.schema = v.trim().isEmpty ? null : v.trim()),
      ),
      _gap,
      _Choice(
        label: 'Role',
        key: ValueKey<String>('entity-role-$id'),
        value: entity.role,
        values: EntityDoc.roles,
        describe: (String r) => '${r[0].toUpperCase()}${r.substring(1)}',
        onChanged: (String v) => _entity((EntityDoc e) => e.role = v),
      ),
      _gap,
      CommitField(
        key: ValueKey<String>('entity-description-$id'),
        label: 'Description',
        value: entity.description,
        maxLines: 2,
        onCommit: (String v) => _entity((EntityDoc e) => e.description = v),
      ),
      const SizedBox(height: HdsSpace.xl),
      _heading(
        'Columns',
        TextButton.icon(
          key: const ValueKey<String>('add-column'),
          onPressed: () => _ctl.addColumn(id),
          icon: const Icon(Icons.add),
          label: const Text('Column'),
        ),
      ),
    ],
  );

  Widget _heading(String text, Widget? action) => Row(
    children: <Widget>[
      Expanded(child: Text(text, style: context.text.titleSmall)),
      ?action,
    ],
  );

  /// `code, region`: the columns of a key by name.
  String _names(Object? ids) => <String>[
    if (ids is List<Object?>)
      for (final id in ids) widget.entity.column('$id')?.name ?? '$id',
  ].join(', ');

  Widget _foot(BuildContext context, EntityDoc entity) {
    final quiet = context.text.bodySmall?.copyWith(color: context.hds.textMuted);
    final checks = entity.parts('checks');
    final keys = <(String, int, Map<String, Object?>)>[
      for (final list in const <String>['uniques', 'indexes'])
        for (final (i, k) in entity.parts(list).indexed) (list, i, k),
    ];
    String name(Map<String, Object?> part) => switch (part['name']) {
      final String n when n.isNotEmpty => n,
      _ => 'Name chosen by the database',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SizedBox(height: HdsSpace.sm),
        _heading(
          'Keys and indexes',
          PopupMenuButton<String>(
            key: const ValueKey<String>('add-key'),
            tooltip: 'Add a unique key or an index',
            enabled: entity.columns.isNotEmpty,
            icon: const Icon(Icons.add, size: HdsSize.iconMd),
            itemBuilder: (_) => const <PopupMenuEntry<String>>[
              PopupMenuItem<String>(value: 'uniques', child: Text('Unique key…')),
              PopupMenuItem<String>(value: 'indexes', child: Text('Index…')),
            ],
            onSelected: (String list) => unawaited(_editKey(list, null)),
          ),
        ),
        if (keys.isEmpty) Text('None besides the primary key and unique columns.', style: quiet),
        for (final (list, i, k) in keys)
          _PartRow(
            key: ValueKey<String>('$list-$i'),
            title: _names(k['columns']),
            detail:
                '${list == 'uniques'
                    ? 'Unique key'
                    : k['unique'] == true
                    ? 'Unique index'
                    : 'Index'}: ${name(k)}',
            onEdit: () => unawaited(_editKey(list, i)),
            onRemove: () => _entity((EntityDoc e) => e.removePart(list, i)),
          ),
        const SizedBox(height: HdsSpace.lg),
        _heading(
          'Checks',
          ToolbarIconButton(
            key: const ValueKey<String>('add-check'),
            icon: Icons.add,
            tooltip: 'Add a check',
            onPressed: () => unawaited(_editCheck(null)),
          ),
        ),
        if (checks.isEmpty) Text('No conditions that every row has to meet.', style: quiet),
        for (final (i, k) in checks.indexed)
          _PartRow(
            key: ValueKey<String>('checks-$i'),
            title: k['expression'] is String ? k['expression']! as String : '',
            detail: name(k),
            mono: true,
            onEdit: () => unawaited(_editCheck(i)),
            onRemove: () => _entity((EntityDoc e) => e.removePart('checks', i)),
          ),
        if (entity.notes.isNotEmpty) ...<Widget>[
          const SizedBox(height: HdsSpace.lg),
          Text('Notes', style: context.text.titleSmall),
          Text('What the database has and the model cannot hold. It is not part of the SQL.', style: quiet),
          for (final n in entity.notes)
            Padding(
              padding: const EdgeInsets.only(top: HdsSpace.sm),
              child: Text(n, style: context.text.bodySmall),
            ),
        ],
        const SizedBox(height: HdsSpace.xl),
        OutlinedButton.icon(
          onPressed: _ctl.deleteSelection,
          icon: const Icon(Icons.delete_outline),
          label: const Text('Remove table from model'),
        ),
      ],
    );
  }
}

/// A key, an index or a check: what it says, and buttons to change it.
class _PartRow extends StatelessWidget {
  const _PartRow({super.key, required this.title, required this.detail, required this.onEdit, required this.onRemove, this.mono = false});

  final String title;
  final String detail;
  final bool mono;
  final VoidCallback onEdit;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: HdsSpace.sm),
    child: Row(
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(title, maxLines: 3, overflow: TextOverflow.ellipsis, style: mono ? context.mono : context.text.bodySmall),
              Text(
                detail,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
              ),
            ],
          ),
        ),
        ToolbarIconButton(icon: Icons.edit_outlined, tooltip: 'Edit', onPressed: onEdit),
        ToolbarIconButton(icon: Icons.close, tooltip: 'Remove', onPressed: onRemove),
      ],
    ),
  );
}

class _ColumnEditor extends StatelessWidget {
  const _ColumnEditor({
    super.key,
    required this.controller,
    required this.dialect,
    required this.entity,
    required this.column,
    required this.index,
    required this.open,
    required this.onOpen,
  });

  final ModelerController controller;
  final String dialect;
  final EntityDoc entity;
  final ColumnDoc column;
  final int index;

  /// Whether the less used fields are shown.
  final bool open;
  final VoidCallback onOpen;

  void _col(void Function(ColumnDoc c) change) => controller.edit((ModelDoc m) {
    final c = m.entity(entity.id)?.column(column.id);
    if (c != null) {
      change(c);
    }
  }, touches: <String>[entity.id]);

  /// How the script spells the type, when that is not what the field says.
  Widget? _typeInDdl(BuildContext context) {
    final typed = column.dataType;
    final ddl = controller.engine.columnTypeDdl(typed, native: column.native, dialect: dialect);
    if (ddl == null || (!ddl.unavailable && ddl.loss == null && ddl.sql.toLowerCase() == typed.trim().toLowerCase())) {
      return null;
    }
    final database = controller.dialect(dialect)?.label ?? ModelDoc.dialectLabel(dialect);
    final small = context.text.bodySmall;
    final c = context.hds;
    return Text.rich(
      key: ValueKey<String>('col-type-ddl-${column.id}'),
      ddl.unavailable
          ? TextSpan(text: '$database has no type like this.')
          : TextSpan(
              children: <InlineSpan>[
                const TextSpan(text: 'In the DDL: '),
                TextSpan(
                  text: ddl.sql,
                  style: context.mono.copyWith(fontSize: small?.fontSize),
                ),
                if (ddl.loss case final loss?) TextSpan(text: ' ($loss)'),
              ],
            ),
      style: small?.copyWith(color: ddl.unavailable || ddl.loss != null ? c.warning : c.textMuted),
    );
  }

  String? _opt(String v) => v.trim().isEmpty ? null : v.trim();

  /// A whole number, or null when the field is empty. Anything else leaves
  /// the value as it was.
  void _number(BuildContext context, String text, void Function(ColumnDoc c, int? n) set) {
    final n = int.tryParse(text.trim());
    if (n == null && text.trim().isNotEmpty) {
      controller.app.notify('"${text.trim()}" is not a whole number, so nothing was changed.', isError: true);
      return;
    }
    _col((ColumnDoc c) => set(c, n));
  }

  List<PopupMenuEntry<(String, bool)>> _types() {
    final d = controller.dialect(dialect);
    final own = d?.nativeTypes ?? const <String>[];
    PopupMenuItem<(String, bool)> item(String type, bool native) =>
        PopupMenuItem<(String, bool)>(value: (type, native), height: HdsSize.rowHeight, child: Text(type));
    PopupMenuItem<(String, bool)> title(String text) =>
        PopupMenuItem<(String, bool)>(enabled: false, height: HdsSize.rowHeight, child: HdsSectionLabel(text));
    return <PopupMenuEntry<(String, bool)>>[
      if (own.isNotEmpty) ...<PopupMenuEntry<(String, bool)>>[
        title('${d!.label} types'),
        for (final t in own) item(t, true),
        const PopupMenuDivider(),
        title('Portable types'),
      ],
      for (final t in ModelDoc.portableTypes) item(t, false),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final id = column.id;
    Widget flag(String label, String tooltip, bool value, ValueChanged<bool> set) => Tooltip(
      message: tooltip,
      child: FilterChip(
        key: ValueKey<String>('col-$label-$id'),
        label: Text(label),
        selected: value,
        visualDensity: VisualDensity.compact,
        onSelected: set,
      ),
    );
    return Container(
      margin: const EdgeInsets.only(top: HdsSpace.md),
      padding: const EdgeInsets.all(HdsSpace.md),
      decoration: BoxDecoration(
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(HdsRadius.md),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: HdsSpace.md,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: CommitField(
                  key: ValueKey<String>('col-name-$id'),
                  label: 'Name',
                  value: column.name,
                  onCommit: (String v) => _col((ColumnDoc c) => c.name = v.trim()),
                ),
              ),
              const SizedBox(width: HdsSpace.md),
              Expanded(
                child: CommitField(
                  key: ValueKey<String>('col-type-$id'),
                  label: 'Type',
                  mono: true,
                  value: column.dataType,
                  onCommit: (String v) => _col((ColumnDoc c) => c.dataType = v.trim()),
                  suffix: PopupMenuButton<(String, bool)>(
                    tooltip: 'Common types',
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.arrow_drop_down, size: HdsSize.iconMd),
                    itemBuilder: (_) => _types(),
                    onSelected: ((String, bool) t) => _col((ColumnDoc c) => c.setType(t.$1, dialect: t.$2 ? dialect : null)),
                  ),
                ),
              ),
            ],
          ),
          ?_typeInDdl(context),
          Row(
            children: <Widget>[
              // Ticked chips are wider; the buttons stay on this row.
              Expanded(
                child: Wrap(
                  spacing: HdsSpace.xs,
                  runSpacing: HdsSpace.xs,
                  children: <Widget>[
                    flag(
                      'PK',
                      'Primary key',
                      column.primaryKey,
                      (bool v) => _col((ColumnDoc c) {
                        c.primaryKey = v;
                        if (v) {
                          c.nullable = false;
                        }
                      }),
                    ),
                    flag('NN', 'Not null', !column.nullable, (bool v) => _col((ColumnDoc c) => c.nullable = !v)),
                    flag('UQ', 'Unique', column.unique, (bool v) => _col((ColumnDoc c) => c.unique = v)),
                  ],
                ),
              ),
              ToolbarIconButton(
                icon: Icons.arrow_upward,
                tooltip: 'Move up',
                onPressed: index == 0 ? null : () => controller.moveColumn(entity.id, id, -1),
              ),
              ToolbarIconButton(
                icon: Icons.arrow_downward,
                tooltip: 'Move down',
                onPressed: index == entity.columns.length - 1 ? null : () => controller.moveColumn(entity.id, id, 1),
              ),
              ToolbarIconButton(
                key: ValueKey<String>('col-remove-$id'),
                icon: Icons.close,
                tooltip: 'Remove column',
                onPressed: () => controller.removeColumn(entity.id, id),
              ),
            ],
          ),
          CommitField(
            key: ValueKey<String>('col-default-$id'),
            label: 'Default (SQL)',
            mono: true,
            value: column.defaultValue ?? '',
            onCommit: (String v) => _col((ColumnDoc c) => c.defaultValue = _opt(v)),
          ),
          CommitField(
            key: ValueKey<String>('col-expression-$id'),
            label: 'Calculated as (SQL)',
            mono: true,
            value: column.expression ?? '',
            onCommit: (String v) => _col((ColumnDoc c) => c.expression = _opt(v)),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: ValueKey<String>('col-more-$id'),
              onPressed: onOpen,
              icon: Icon(open ? Icons.expand_less : Icons.expand_more),
              label: Text(open ? 'Fewer fields' : _moreLabel),
            ),
          ),
          if (open) ..._more(context, id),
        ],
      ),
    );
  }

  /// Says which of the hidden fields are filled in.
  String get _moreLabel {
    final set = <String>[
      if (column.description.isNotEmpty) 'description',
      if (column.isIdentity) 'numbered',
      if (column.collation != null) 'collation',
      if (column.onUpdate != null) 'on update',
      if (column.stored != null) column.stored! ? 'stored' : 'virtual',
    ];
    return set.isEmpty ? 'More fields' : 'More: ${set.join(', ')}';
  }

  List<Widget> _more(BuildContext context, String id) => <Widget>[
    CommitField(
      key: ValueKey<String>('col-description-$id'),
      label: 'Description',
      value: column.description,
      maxLines: 2,
      onCommit: (String v) => _col((ColumnDoc c) => c.description = v),
    ),
    _Choice(
      key: ValueKey<String>('col-identity-$id'),
      label: 'New rows are numbered',
      value: !column.isIdentity
          ? 'no'
          : column.identityAlways
          ? 'always'
          : 'default',
      values: const <String>['no', 'default', 'always'],
      describe: (String v) => switch (v) {
        'default' => 'By the database, unless a value is given',
        'always' => 'Always by the database',
        _ => 'No',
      },
      onChanged: (String v) => _col((ColumnDoc c) {
        c
          ..isIdentity = v != 'no'
          ..identityAlways = v == 'always';
      }),
    ),
    if (column.isIdentity)
      Row(
        spacing: HdsSpace.md,
        children: <Widget>[
          Expanded(
            child: CommitField(
              key: ValueKey<String>('col-identity-start-$id'),
              label: 'First number',
              hint: '1',
              value: column.identityStart?.toString() ?? '',
              onCommit: (String v) => _number(context, v, (ColumnDoc c, int? n) => c.identityStart = n),
            ),
          ),
          Expanded(
            child: CommitField(
              key: ValueKey<String>('col-identity-step-$id'),
              label: 'Step',
              hint: '1',
              value: column.identityIncrement?.toString() ?? '',
              onCommit: (String v) => _number(context, v, (ColumnDoc c, int? n) => c.identityIncrement = n),
            ),
          ),
        ],
      ),
    if (column.expression != null || column.stored != null)
      _Choice(
        key: ValueKey<String>('col-stored-$id'),
        label: 'The calculated value is',
        value: switch (column.stored) {
          null => 'default',
          true => 'stored',
          false => 'virtual',
        },
        values: const <String>['default', 'stored', 'virtual'],
        describe: (String v) => switch (v) {
          'stored' => 'Kept in the table',
          'virtual' => 'Computed when it is read',
          _ => 'As the database prefers',
        },
        onChanged: (String v) => _col((ColumnDoc c) => c.stored = v == 'default' ? null : v == 'stored'),
      ),
    CommitField(
      key: ValueKey<String>('col-collation-$id'),
      label: 'Collation (as in SQL)',
      hint: 'default',
      mono: true,
      value: column.collation ?? '',
      onCommit: (String v) => _col((ColumnDoc c) => c.collation = _opt(v)),
    ),
    // Only MySQL and MariaDB have it; elsewhere it can be looked at and
    // cleared.
    if (dialect == 'mysql' || column.onUpdate != null)
      CommitField(
        key: ValueKey<String>('col-on-update-$id'),
        label: 'On update (SQL)',
        hint: 'CURRENT_TIMESTAMP',
        mono: true,
        value: column.onUpdate ?? '',
        onCommit: (String v) => _col((ColumnDoc c) => c.onUpdate = _opt(v)),
      ),
  ];
}

class _RelationshipEditor extends StatelessWidget {
  const _RelationshipEditor({required this.controller, required this.model, required this.rel});

  final ModelerController controller;
  final ModelDoc model;
  final RelationshipDoc rel;

  void _rel(void Function(RelationshipDoc r) change) => controller.edit((ModelDoc m) {
    final r = m.relationship(rel.id);
    if (r != null) {
      change(r);
    }
  }, touches: <String>[rel.id]);

  /// What the database of the model can do, and what the relationship says
  /// even when it cannot.
  List<String> _actions(List<String>? can, String now) => <String>[
    for (final a in RelationshipDoc.actions)
      if (can == null || can.isEmpty || can.contains(a) || a == now) a,
  ];

  @override
  Widget build(BuildContext context) {
    final parent = model.entity(rel.parent);
    final child = model.entity(rel.child);
    final id = rel.id;
    final dialect = controller.dialect(model.dialect);
    final quiet = context.text.bodySmall?.copyWith(color: context.hds.textMuted);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text('${parent?.qualifiedName ?? '?'} → ${child?.qualifiedName ?? '?'}'),
        Text('From the parent to the child, which holds the foreign key', style: quiet),
        if (rel.origin != 'manual')
          Text(
            rel.origin == 'declared' ? 'A foreign key of the database it was read from' : 'Added from a suggestion',
            key: const ValueKey<String>('rel-origin'),
            style: quiet,
          ),
        _gap,
        CommitField(
          key: ValueKey<String>('rel-name-$id'),
          label: 'Constraint name',
          hint: 'generated',
          value: rel.name,
          onCommit: (String v) => _rel((RelationshipDoc r) => r.name = v.trim()),
        ),
        _gap,
        _Choice(
          label: 'Cardinality',
          key: ValueKey<String>('rel-cardinality-$id'),
          value: rel.cardinality,
          values: RelationshipDoc.cardinalities,
          describe: RelationshipDoc.cardinalityLabel,
          onChanged: (String v) => _rel((RelationshipDoc r) => r.cardinality = v),
        ),
        _gap,
        _Choice(
          label: 'On delete',
          key: ValueKey<String>('rel-on-delete-$id'),
          value: rel.onDelete,
          values: _actions(dialect?.onDelete, rel.onDelete),
          describe: RelationshipDoc.actionLabel,
          onChanged: (String v) => _rel((RelationshipDoc r) => r.onDelete = v),
        ),
        _gap,
        _Choice(
          label: 'On update',
          key: ValueKey<String>('rel-on-update-$id'),
          value: rel.onUpdate,
          values: _actions(dialect?.onUpdate, rel.onUpdate),
          describe: RelationshipDoc.actionLabel,
          onChanged: (String v) => _rel((RelationshipDoc r) => r.onUpdate = v),
        ),
        _gap,
        if (rel.cardinality == 'many_to_many') ...<Widget>[
          Text(
            'Many-to-many relationships have no columns. Resolve this one into a bridge table before generating DDL.',
            style: context.text.bodySmall,
          ),
          _gap,
          FilledButton.icon(
            key: const ValueKey<String>('resolve-m2m'),
            onPressed: controller.busy ? null : () => controller.resolveManyToMany(id),
            icon: const Icon(Icons.call_split),
            label: const Text('Resolve into bridge table'),
          ),
        ] else if (parent != null && child != null) ...<Widget>[
          Text('Columns', style: context.text.titleSmall),
          for (var i = 0; i < rel.columns.length; i++)
            Padding(
              padding: const EdgeInsets.only(top: HdsSpace.sm),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: _Choice(
                      label: 'Parent column',
                      showLabel: false,
                      key: ValueKey<String>('rel-$id-parent-$i'),
                      value: rel.columns[i].parent,
                      values: <String>[for (final c in parent.columns) c.id],
                      describe: (String c) => parent.column(c)?.name ?? c,
                      onChanged: (String v) => _rel((RelationshipDoc r) => r.columns[i].parent = v),
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: HdsSpace.sm),
                    child: ExcludeSemantics(child: Text('→')),
                  ),
                  Expanded(
                    child: _Choice(
                      label: 'Child column',
                      showLabel: false,
                      key: ValueKey<String>('rel-$id-child-$i'),
                      value: rel.columns[i].child,
                      values: <String>[for (final c in child.columns) c.id],
                      describe: (String c) => child.column(c)?.name ?? c,
                      onChanged: (String v) => _rel((RelationshipDoc r) => r.columns[i].child = v),
                    ),
                  ),
                  ToolbarIconButton(
                    icon: Icons.close,
                    tooltip: 'Remove column pair',
                    onPressed: () => _rel((RelationshipDoc r) => r.columns.removeAt(i)),
                  ),
                ],
              ),
            ),
          if (parent.columns.isNotEmpty && child.columns.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => _rel(
                  (RelationshipDoc r) => r.columns.add(ColumnPairDoc(parent: parent.columns.first.id, child: child.columns.first.id)),
                ),
                icon: const Icon(Icons.add),
                label: const Text('Column pair'),
              ),
            ),
        ],
        const SizedBox(height: HdsSpace.xl),
        OutlinedButton.icon(
          onPressed: controller.deleteSelection,
          icon: const Icon(Icons.delete_outline),
          label: const Text('Remove relationship'),
        ),
      ],
    );
  }
}
