import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/scope.dart';
import '../connections/connection_dialogs.dart';
import '../connections/database_location_dialog.dart';
import '../engine/engine.dart';
import 'model_doc.dart';
import 'modeler_controller.dart';

/// Wide enough for a line of SQL; the other dialogs use [HdsSize]'s widths.
const double _sqlDialogWidth = 760;

/// Ask for a new model's name and target database. Returns (name, dialect).
Future<(String, String)?> askNewModel(BuildContext context) =>
    showDialog<(String, String)>(context: context, builder: (BuildContext context) => const _NewModelDialog());

class _NewModelDialog extends StatefulWidget {
  const _NewModelDialog();

  @override
  State<_NewModelDialog> createState() => _NewModelDialogState();
}

class _NewModelDialogState extends State<_NewModelDialog> {
  final TextEditingController _name = TextEditingController(text: 'New model');
  String _dialect = 'sqlite';

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _ok() {
    if (_name.text.trim().isNotEmpty) {
      Navigator.of(context).pop((_name.text.trim(), _dialect));
    }
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'New data model',
    width: HdsSize.dialogSm,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        HdsField(
          label: 'Name',
          child: TextField(
            key: const ValueKey<String>('new-model-name'),
            controller: _name,
            autofocus: true,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _ok(),
          ),
        ),
        const SizedBox(height: HdsSpace.lg),
        HdsField(
          label: 'Target database',
          child: DropdownButtonFormField<String>(
            key: const ValueKey<String>('new-model-dialect'),
            initialValue: _dialect,
            items: <DropdownMenuItem<String>>[
              for (final d in ModelDoc.dialects) DropdownMenuItem<String>(value: d, child: Text(ModelDoc.dialectLabel(d))),
            ],
            onChanged: (String? v) => setState(() => _dialect = v ?? _dialect),
          ),
        ),
      ],
    ),
    actions: <Widget>[
      TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
      FilledButton(onPressed: _name.text.trim().isEmpty ? null : _ok, child: const Text('Create model')),
    ],
  );
}

/// Ask for a relationship's ends. Returns (parent id, child id, cardinality).
Future<(String, String, String)?> askRelationship(BuildContext context, ModelDoc model, {String? parent, String? child}) =>
    showDialog<(String, String, String)>(
      context: context,
      builder: (BuildContext context) => _RelationshipDialog(model: model, parent: parent, child: child),
    );

class _RelationshipDialog extends StatefulWidget {
  const _RelationshipDialog({required this.model, this.parent, this.child});

  final ModelDoc model;
  final String? parent;
  final String? child;

  @override
  State<_RelationshipDialog> createState() => _RelationshipDialogState();
}

class _RelationshipDialogState extends State<_RelationshipDialog> {
  late String? _parent = widget.parent ?? widget.model.entities.firstOrNull?.id;
  late String? _child = widget.child ?? (widget.model.entities.length > 1 ? widget.model.entities[1].id : _parent);
  String _cardinality = 'one_to_many';

  @override
  Widget build(BuildContext context) {
    final items = <DropdownMenuItem<String>>[
      for (final e in widget.model.entities)
        DropdownMenuItem<String>(
          value: e.id,
          child: Text(e.qualifiedName, overflow: TextOverflow.ellipsis),
        ),
    ];
    final parent = _parent == null ? null : widget.model.entity(_parent!);
    final noKey = parent != null && parent.primaryKey.isEmpty && _cardinality != 'many_to_many';
    return HdsDialog(
      title: 'Add relationship',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          HdsField(
            label: 'Parent',
            helper: 'The table referred to, on the "one" side',
            child: DropdownButtonFormField<String>(
              key: const ValueKey<String>('rel-parent'),
              initialValue: _parent,
              isExpanded: true,
              items: items,
              onChanged: (String? v) => setState(() => _parent = v),
            ),
          ),
          const SizedBox(height: HdsSpace.lg),
          HdsField(
            label: 'Child',
            helper: 'The table that holds the foreign key',
            child: DropdownButtonFormField<String>(
              key: const ValueKey<String>('rel-child'),
              initialValue: _child,
              isExpanded: true,
              items: items,
              onChanged: (String? v) => setState(() => _child = v),
            ),
          ),
          const SizedBox(height: HdsSpace.lg),
          HdsField(
            label: 'Cardinality',
            helper: noKey
                ? 'The parent has no primary key, so no foreign key column can be added. Add a key first or pair columns by hand.'
                : _cardinality == 'many_to_many'
                ? 'A many-to-many relationship has no columns until it is resolved into a bridge table.'
                : 'A foreign key column for each parent key column is added to the child unless one with that name exists.',
            child: DropdownButtonFormField<String>(
              key: const ValueKey<String>('rel-kind'),
              initialValue: _cardinality,
              items: <DropdownMenuItem<String>>[
                for (final c in RelationshipDoc.cardinalities)
                  DropdownMenuItem<String>(value: c, child: Text(RelationshipDoc.cardinalityLabel(c))),
              ],
              onChanged: (String? v) => setState(() => _cardinality = v ?? _cardinality),
            ),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          onPressed: _parent == null || _child == null ? null : () => Navigator.of(context).pop((_parent!, _child!, _cardinality)),
          child: const Text('Add relationship'),
        ),
      ],
    );
  }
}

/// Show suggested relationships; returns the ones the user ticked.
Future<List<RelationshipSuggestionDto>?> chooseSuggestions(
  BuildContext context,
  ModelDoc model,
  List<RelationshipSuggestionDto> suggestions,
) => showDialog<List<RelationshipSuggestionDto>>(
  context: context,
  builder: (BuildContext context) => _SuggestionsDialog(model: model, suggestions: suggestions),
);

class _SuggestionsDialog extends StatefulWidget {
  const _SuggestionsDialog({required this.model, required this.suggestions});

  final ModelDoc model;
  final List<RelationshipSuggestionDto> suggestions;

  @override
  State<_SuggestionsDialog> createState() => _SuggestionsDialogState();
}

class _SuggestionsDialogState extends State<_SuggestionsDialog> {
  final Set<int> _chosen = <int>{};

  String _describe(RelationshipSuggestionDto s) {
    final p = widget.model.entity(s.parentId);
    final c = widget.model.entity(s.childId);
    String names(EntityDoc? e, Iterable<String> ids) {
      final all = <String>[for (final id in ids) e?.column(id)?.name ?? '?'];
      return '${e?.name ?? '?'}.${all.length == 1 ? all.single : '(${all.join(', ')})'}';
    }

    return '${names(p, s.columns.map((ColumnPairDto x) => x.parent))} → ${names(c, s.columns.map((ColumnPairDto x) => x.child))}';
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Suggested relationships',
    width: HdsSize.dialogLg,
    scrollable: false,
    content: widget.suggestions.isEmpty
        ? const Text('No likely relationships were found from column names and types.')
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                'Suggestions are guesses from column names and types. Nothing is added until you choose.',
                style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
              ),
              const SizedBox(height: HdsSpace.md),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: widget.suggestions.length,
                  itemBuilder: (BuildContext context, int i) => CheckboxListTile(
                    key: ValueKey<String>('suggestion-$i'),
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _chosen.contains(i),
                    title: Text(_describe(widget.suggestions[i])),
                    subtitle: Text(widget.suggestions[i].evidence.join('; ')),
                    secondary: Text(
                      RelationshipDoc.cardinalityLabel(widget.suggestions[i].cardinality),
                      style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
                    ),
                    onChanged: (bool? v) => setState(() => v == true ? _chosen.add(i) : _chosen.remove(i)),
                  ),
                ),
              ),
            ],
          ),
    actions: <Widget>[
      TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(widget.suggestions.isEmpty ? 'Close' : 'Cancel')),
      if (widget.suggestions.isNotEmpty)
        FilledButton(
          onPressed: _chosen.isEmpty
              ? null
              : () =>
                    Navigator.of(context).pop(<RelationshipSuggestionDto>[for (final i in _chosen.toList()..sort()) widget.suggestions[i]]),
          child: Text(_chosen.isEmpty ? 'Add' : 'Add ${_chosen.length}'),
        ),
    ],
  );
}

/// Show generated DDL with its warnings, or the errors that block it.
Future<void> showDdl(BuildContext context, ModelerController ctl, DdlResultDto result) => showDialog<void>(
  context: context,
  builder: (BuildContext context) => _DdlDialog(controller: ctl, result: result),
);

class _DdlDialog extends StatelessWidget {
  const _DdlDialog({required this.controller, required this.result});

  final ModelerController controller;
  final DdlResultDto result;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ddl = result.ddl;
    return HdsDialog(
      title: ddl == null ? 'DDL cannot be generated yet' : 'DDL for ${ModelDoc.dialectLabel(controller.model?.dialect ?? '')}',
      width: _sqlDialogWidth,
      scrollable: false,
      content: SizedBox(
        height: ddl == null ? null : 480,
        child: Column(
          mainAxisSize: ddl == null ? MainAxisSize.min : MainAxisSize.max,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (result.issues.isNotEmpty)
              Flexible(
                // Warnings leave most of the height to the script.
                flex: ddl == null ? 1 : 0,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: ddl == null ? 480 : 120),
                  child: ListView(shrinkWrap: true, children: <Widget>[for (final i in result.issues) IssueTile(issue: i)]),
                ),
              ),
            if (result.issues.isNotEmpty && ddl != null) const SizedBox(height: HdsSpace.md),
            if (ddl != null)
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: c.canvas,
                    border: Border.all(color: c.border),
                    borderRadius: BorderRadius.circular(HdsRadius.md),
                  ),
                  padding: const EdgeInsets.all(HdsSpace.lg),
                  child: SingleChildScrollView(
                    child: SelectableText(ddl, key: const ValueKey<String>('ddl-text'), style: context.mono),
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        if (ddl != null) ...<Widget>[
          OutlinedButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: ddl));
              if (context.mounted) {
                AppScope.of(context).app.notify('DDL copied');
              }
            },
            icon: const Icon(Icons.copy),
            label: const Text('Copy'),
          ),
          FilledButton.icon(
            key: const ValueKey<String>('apply-ddl'),
            onPressed: () async {
              final applied = await applyDdlFlow(context, ddl);
              if (applied && context.mounted) {
                Navigator.of(context).pop();
              }
            },
            icon: const Icon(Icons.play_arrow),
            label: const Text('Apply to connection…'),
          ),
        ],
      ],
    );
  }
}

class IssueTile extends StatelessWidget {
  const IssueTile({super.key, required this.issue, this.onTap});

  final ModelIssueDto issue;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final error = issue.severity == 'error';
    const padding = EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm);
    final row = Row(
      children: <Widget>[
        Icon(
          error ? Icons.error_outline : Icons.warning_amber_outlined,
          size: HdsSize.iconSm,
          color: error ? c.danger : c.warning,
          semanticLabel: error ? 'Error' : 'Warning',
        ),
        const SizedBox(width: HdsSpace.md),
        Expanded(child: Text(issue.message)),
        const SizedBox(width: HdsSpace.lg),
        Text(issue.code, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
      ],
    );
    return onTap == null ? Padding(padding: padding, child: row) : HdsPressable(onPressed: onTap, padding: padding, radius: 0, child: row);
  }
}

/// Run [ddl] on an open connection the user picks, after confirmation.
/// Read-only connections cannot be chosen (the engine also refuses).
Future<bool> applyDdlFlow(BuildContext context, String ddl) async {
  final scope = AppScope.of(context);
  final target = await showDialog<DatabaseLocation>(
    context: context,
    builder: (BuildContext context) => DatabaseLocationDialog(
      connections: scope.connections,
      engine: scope.engine,
      title: 'Apply DDL to a connection',
      confirm: 'Continue',
      writable: true,
    ),
  );
  if (target == null || !context.mounted) {
    return false;
  }
  final name = scope.connections.profile(target.connectionId)?.name ?? 'the connection';
  final ok = await confirmAction(
    context,
    title: 'Run DDL on $name?',
    message:
        'This runs the CREATE statements on ${target.database} of $name. '
        'Tables that already exist make the script stop with an error; nothing is dropped. '
        'Statements already run are not undone automatically.',
    confirm: 'Run DDL',
  );
  if (!ok || !context.mounted) {
    return false;
  }
  try {
    final r = await scope.engine.executeOnConnection(target.connectionId, target.database, ddl, 1);
    scope.app.notify('DDL applied to $name: ${countOf(r.statementsExecuted, 'statement')} in ${r.elapsedMs} ms');
    return true;
  } catch (e) {
    scope.app.notify('DDL failed on $name: ${describeError(e)}', isError: true);
    return false;
  }
}

/// Compare the model with a connection's tables and, after confirmation,
/// run the statements that make the database match it.
Future<void> compareWithDatabaseFlow(BuildContext context, ModelerController ctl) async {
  final scope = AppScope.of(context);
  final target = await showDialog<DatabaseLocation>(
    context: context,
    builder: (BuildContext context) => DatabaseLocationDialog(
      connections: scope.connections,
      engine: scope.engine,
      title: 'Compare the model with a database',
      confirm: 'Compare',
      writable: true,
      askSchema: true,
    ),
  );
  if (target == null || !context.mounted) {
    return;
  }
  final DatabaseLocation(connectionId: id, database: db, :schema) = target;
  final plan = await ctl.compareWithDatabase(id, db, schema);
  if (plan == null || !context.mounted) {
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (BuildContext context) => MigrationDialog(controller: ctl, connectionId: id, database: db, schema: schema, initial: plan),
  );
}

/// Shows a migration plan; runs it after confirmation.
class MigrationDialog extends StatefulWidget {
  const MigrationDialog({
    super.key,
    required this.controller,
    required this.connectionId,
    required this.database,
    required this.schema,
    required this.initial,
  });

  final ModelerController controller;
  final String connectionId;
  final String database;
  final String? schema;
  final MigrationPlanDto initial;

  @override
  State<MigrationDialog> createState() => _MigrationDialogState();
}

class _MigrationDialogState extends State<MigrationDialog> {
  late MigrationPlanDto _plan = widget.initial;
  bool _dropTables = false;
  bool _working = false;

  Future<void> _toggleDrops(bool value) async {
    setState(() => _working = true);
    final plan = await widget.controller.compareWithDatabase(widget.connectionId, widget.database, widget.schema, dropMissingTables: value);
    if (!mounted) {
      return;
    }
    setState(() {
      _working = false;
      // A failed comparison leaves the old plan, and the choice it was made for.
      if (plan != null) {
        _dropTables = value;
        _plan = plan;
      }
    });
  }

  Future<void> _apply() async {
    final scope = AppScope.of(context);
    final name = scope.connections.profile(widget.connectionId)?.name ?? 'the connection';
    final steps = _plan.steps;
    final risky = steps.where((MigrationStepDto s) => s.destructive).length;
    final ok = await confirmAction(
      context,
      title: 'Change ${widget.database.isEmpty ? name : '${widget.database} on $name'}?',
      message:
          'This runs ${countOf(steps.length, 'statement')} in order. '
          '${risky == 0 ? '' : '$risky of them may lose data (dropped columns or tables, narrower types); back up the database first. '}'
          'If a statement fails, the ones before it stay applied.',
      confirm: risky == 0 ? 'Run ${countOf(steps.length, 'statement')}' : 'Run, including $risky that may lose data',
    );
    if (!ok || !mounted) {
      return;
    }
    setState(() => _working = true);
    try {
      final script = steps.map((MigrationStepDto s) => s.sql).join('\n');
      final r = await scope.engine.executeOnConnection(widget.connectionId, widget.database.isEmpty ? null : widget.database, script, 1);
      scope.app.notify('Database updated on $name: ${countOf(r.statementsExecuted, 'statement')}');
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (e) {
      scope.app.notify('Changing the database failed on $name: ${describeError(e)}', isError: true);
      if (mounted) {
        setState(() => _working = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final plan = _plan;
    final blocked = plan.issues.isNotEmpty;
    final same = !blocked && plan.steps.isEmpty && plan.manual.isEmpty;
    return HdsDialog(
      title: blocked ? 'Fix the model first' : (same ? 'The database matches the model' : 'Changes to the database'),
      width: _sqlDialogWidth,
      scrollable: false,
      content: SizedBox(
        height: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (_working) const HdsActivityBar(),
            if (!blocked)
              CheckboxListTile(
                key: const ValueKey<String>('migration-drop-tables'),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _dropTables,
                onChanged: _working ? null : (bool? v) => unawaited(_toggleDrops(v ?? false)),
                title: const Text('Also drop tables that are not in the model'),
              ),
            Expanded(
              child: ListView(
                key: const ValueKey<String>('migration-plan'),
                children: <Widget>[
                  for (final i in plan.issues) IssueTile(issue: i),
                  if (plan.untested && plan.steps.isNotEmpty)
                    _PlanRow(
                      icon: Icons.info_outline,
                      color: c.info,
                      title: 'Changes to this kind of database have not been tested against a server. Read the script before you run it.',
                    ),
                  if (same)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: HdsSpace.lg),
                      child: Text('Nothing to change.'),
                    ),
                  for (final s in plan.steps)
                    _PlanRow(
                      icon: s.destructive ? Icons.warning_amber_outlined : Icons.add_circle_outline,
                      color: s.destructive ? c.danger : c.textMuted,
                      title: s.summary,
                      badge: s.destructive ? const StatusBadge(label: 'May lose data', tone: HdsTone.danger) : null,
                      sql: s.sql,
                    ),
                  if (plan.manual.isNotEmpty) ...<Widget>[
                    const Padding(
                      padding: EdgeInsets.only(top: HdsSpace.lg, bottom: HdsSpace.xs),
                      child: HdsSectionLabel('Not changed automatically'),
                    ),
                    for (final m in plan.manual) _PlanRow(icon: Icons.info_outline, color: c.info, title: m),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        if (plan.steps.isNotEmpty) ...<Widget>[
          OutlinedButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: plan.script));
              if (context.mounted) {
                AppScope.of(context).app.notify('Migration script copied');
              }
            },
            icon: const Icon(Icons.copy),
            label: const Text('Copy script'),
          ),
          FilledButton.icon(
            key: const ValueKey<String>('apply-migration'),
            onPressed: _working ? null : _apply,
            icon: const Icon(Icons.play_arrow),
            label: Text('Apply ${countOf(plan.steps.length, 'change')}…'),
          ),
        ],
      ],
    );
  }
}

/// A line of a migration plan: what changes, and the statement for it.
class _PlanRow extends StatelessWidget {
  const _PlanRow({required this.icon, required this.color, required this.title, this.badge, this.sql});

  final IconData icon;
  final Color color;
  final String title;
  final Widget? badge;
  final String? sql;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: HdsSpace.sm),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Icon(icon, size: HdsSize.iconSm, color: color),
        ),
        const SizedBox(width: HdsSpace.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Flexible(child: Text(title)),
                  if (badge != null) ...<Widget>[const SizedBox(width: HdsSpace.md), badge!],
                ],
              ),
              if (sql != null) SelectableText(sql!, style: context.mono.copyWith(color: context.hds.textMuted)),
            ],
          ),
        ),
      ],
    ),
  );
}

/// Pick an open connection and database, then import its schema.
Future<void> reverseEngineerFlow(BuildContext context, ModelerController ctl) async {
  final scope = AppScope.of(context);
  final project = scope.app.project?.path;
  final target = await showDialog<DatabaseLocation>(
    context: context,
    builder: (BuildContext context) => DatabaseLocationDialog(
      connections: scope.connections,
      engine: scope.engine,
      title: 'Import a model from a database',
      confirm: 'Import',
      writable: false,
      askSchema: true,
    ),
  );
  if (target == null || !context.mounted) {
    return;
  }
  final DatabaseLocation(connectionId: id, database: db, :schema) = target;
  final database = db;
  final name = scope.connections.profile(id)?.name ?? database;
  final r = await ctl.reverseEngineer(
    id,
    database,
    schema,
    schema == null ? '$name $database' : '$name $database.$schema',
    project: project,
  );
  if (r == null) {
    return;
  }
  final notes = <String>[
    if (r.unresolvedForeignKeys.isNotEmpty)
      r.unresolvedForeignKeys.length == 1
          ? '1 foreign key points outside the import'
          : '${r.unresolvedForeignKeys.length} foreign keys point outside the import',
  ];
  scope.app.notify('Imported "${ctl.model?.name}"${notes.isEmpty ? '' : '. ${notes.join('; ')}.'}');
  // What the model lacks is not only counted.
  final missing = <String>[for (final t in r.skipped) '${t.table}: ${t.reason}', ...r.warnings];
  if (missing.isNotEmpty && context.mounted) {
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) => HdsDialog(
        title: r.skipped.isEmpty ? 'Notes on the import' : '${countOf(r.skipped.length, 'table')} left out',
        width: HdsSize.dialogLg,
        content: Column(
          key: const ValueKey<String>('import-notes'),
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          spacing: HdsSpace.md,
          children: <Widget>[for (final m in missing) Text(m)],
        ),
        actions: <Widget>[TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close'))],
      ),
    );
  }
}

/// Save a named version or restore an earlier one.
Future<void> showVersions(BuildContext context, ModelerController ctl) async {
  final app = AppScope.of(context).app;
  final project = app.project?.path;
  final List<ModelVersionDto> versions;
  try {
    versions = await ctl.versions();
  } catch (e) {
    app.notify('Could not list versions: ${describeError(e)}', isError: true);
    return;
  }
  if (!context.mounted) {
    return;
  }
  String name(ModelVersionDto v) => v.label.isEmpty ? '(no label)' : v.label;
  await showDialog<void>(
    context: context,
    builder: (BuildContext context) => HdsDialog(
      title: 'Model versions',
      width: HdsSize.dialogLg,
      scrollable: false,
      content: versions.isEmpty
          ? const Text('No versions saved yet. Save one to keep a snapshot you can return to.')
          : ListView(
              shrinkWrap: true,
              children: <Widget>[
                for (final v in versions)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: HdsSpace.xs),
                    child: Row(
                      children: <Widget>[
                        Expanded(child: Text(name(v), maxLines: 2, overflow: TextOverflow.ellipsis)),
                        const SizedBox(width: HdsSpace.lg),
                        Text(describeTime(v.savedAt), style: context.text.bodySmall?.copyWith(color: context.hds.textMuted)),
                        const SizedBox(width: HdsSpace.md),
                        TextButton(
                          onPressed: () async {
                            if (await ctl.restoreVersion(v.path, project: project)) {
                              app.notify('Restored "${name(v)}". Undo returns to the previous state.');
                              if (context.mounted) {
                                Navigator.of(context).pop();
                              }
                            }
                          },
                          child: const Text('Restore'),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        FilledButton(
          onPressed: () async {
            final label = await askText(context, title: 'Save version', label: 'Label', confirm: 'Save version');
            if (label != null && label.trim().isNotEmpty && await ctl.saveVersion(label.trim(), project: project) && context.mounted) {
              Navigator.of(context).pop();
            }
          },
          child: const Text('Save version…'),
        ),
      ],
    ),
  );
}
