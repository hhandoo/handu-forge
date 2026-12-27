import 'dart:async';
import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart' show describeTime;
import '../app/export_place.dart';
import '../app/save_problem.dart';
import '../app/scope.dart';
import '../connections/connection_dialogs.dart';
import '../engine/engine.dart';
import '../shell/actions.dart';
import 'export_dialog.dart';
import 'import_dialog.dart';
import 'model_canvas.dart';
import 'model_doc.dart';
import 'model_inspector.dart';
import 'modeler_controller.dart';
import 'modeler_dialogs.dart';
import 'suggestions_dialog.dart';
import 'table_list.dart';

/// Data Modeler workspace: the project's models, or the open model's
/// canvas, inspector and issues.
class ModelerPage extends StatefulWidget {
  const ModelerPage({super.key});

  @override
  State<ModelerPage> createState() => _ModelerPageState();
}

class _ModelerPageState extends State<ModelerPage> {
  ModelerController? _ctl;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ctl = AppScope.of(context).modeler;
    if (!identical(ctl, _ctl)) {
      _ctl = ctl;
      if (!ctl.listLoaded && !ctl.loadingList) {
        unawaited(ctl.refresh());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[scope.app, scope.modeler]),
      builder: (BuildContext context, _) {
        final ctl = scope.modeler;
        if (scope.app.project == null) {
          final a = AppActions(context);
          return Material(
            color: context.hds.canvas,
            child: EmptyState(
              icon: Icons.schema_outlined,
              title: 'Data models are kept in a project',
              message: 'Create or open a project to design tables and relationships, generate DDL, or import a database schema.',
              actions: <Widget>[
                FilledButton(onPressed: a.newProject, child: const Text('New project')),
                OutlinedButton(onPressed: a.openProject, child: const Text('Open project')),
              ],
            ),
          );
        }
        if (ctl.model == null) {
          return _ModelList(controller: ctl);
        }
        // Edits made while the engine changes the project have nowhere to go.
        return AbsorbPointer(
          absorbing: ctl.locked,
          child: ExcludeFocus(
            excluding: ctl.locked,
            child: _ModelEditorView(controller: ctl),
          ),
        );
      },
    );
  }
}

Future<void> _newModel(BuildContext context, ModelerController ctl) async {
  final project = ctl.app.project?.path;
  final r = await askNewModel(context);
  if (r != null) {
    await ctl.create(r.$1, r.$2, project: project);
  }
}

Future<void> _importModel(BuildContext context, ModelerController ctl) async {
  final project = ctl.app.project?.path;
  final path = await AppScope.of(context).dialogs.openLocation(label: 'Data model', extensions: const <String>['json']);
  if (path != null) {
    await ctl.importFile(path, project: project);
  }
}

class _ModelList extends StatelessWidget {
  const _ModelList({required this.controller});

  final ModelerController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ctl = controller;
    final actions = <Widget>[
      ToolbarIconButton(icon: Icons.add, tooltip: 'New model', onPressed: ctl.busy ? null : () => _newModel(context, ctl)),
      ToolbarIconButton(
        icon: Icons.file_download_outlined,
        tooltip: 'Import model file',
        onPressed: ctl.busy ? null : () => _importModel(context, ctl),
      ),
      ToolbarIconButton(
        icon: Icons.settings_backup_restore,
        tooltip: 'Import from database',
        onPressed: ctl.busy ? null : () => importFromDatabaseFlow(context, ctl),
      ),
      ToolbarIconButton(icon: Icons.refresh, tooltip: 'Refresh', onPressed: ctl.loadingList ? null : ctl.refresh),
    ];
    return Material(
      color: c.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          PanelHeader(title: 'Data models', actions: actions),
          if (ctl.loadingList || ctl.busy) const HdsActivityBar(),
          Expanded(
            child: ctl.models.isEmpty
                ? EmptyState(
                    icon: Icons.schema_outlined,
                    title: ctl.listLoaded ? 'No data models yet' : 'Loading data models',
                    message: 'Design tables and relationships, check them, and generate DDL for SQLite, PostgreSQL, MySQL or DuckDB.',
                    actions: <Widget>[
                      FilledButton(
                        key: const ValueKey<String>('new-model'),
                        onPressed: ctl.busy ? null : () => _newModel(context, ctl),
                        child: const Text('New model'),
                      ),
                      OutlinedButton(
                        onPressed: ctl.busy ? null : () => importFromDatabaseFlow(context, ctl),
                        child: const Text('Import from database'),
                      ),
                      OutlinedButton(onPressed: ctl.busy ? null : () => _importModel(context, ctl), child: const Text('Import file')),
                    ],
                  )
                : ListView(
                    padding: const EdgeInsets.all(HdsSpace.md),
                    children: <Widget>[for (final m in ctl.models) _ModelRow(controller: ctl, model: m)],
                  ),
          ),
        ],
      ),
    );
  }
}

/// One model of the project: its name over its size, and when it changed.
class _ModelRow extends StatelessWidget {
  const _ModelRow({required this.controller, required this.model});

  final ModelerController controller;
  final ModelSummaryDto model;

  Future<void> _delete(BuildContext context) async {
    final project = controller.app.project?.path;
    final ok = await confirmAction(
      context,
      title: 'Delete "${model.name}"?',
      message: 'The model is removed from the project. A copy is kept in the project history folder.',
    );
    if (ok) {
      await controller.delete(model.id, project: project);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final m = model;
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    return Row(
      children: <Widget>[
        Expanded(
          child: HdsPressable(
            key: ValueKey<String>('model-${m.id}'),
            onPressed: m.error == null && !controller.busy ? () => controller.open(m.id) : null,
            padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.md),
            child: Row(
              children: <Widget>[
                Icon(
                  m.error == null ? Icons.schema_outlined : Icons.error_outline,
                  size: HdsSize.iconMd,
                  color: m.error == null ? c.textMuted : c.danger,
                ),
                const SizedBox(width: HdsSpace.lg),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(m.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                      Text(
                        m.error ?? '${countOf(m.entities, 'table')}, ${countOf(m.relationships, 'relationship')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: m.error == null ? quiet : quiet?.copyWith(color: c.danger),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: HdsSpace.lg),
                Text(describeTime(m.modified), style: quiet),
              ],
            ),
          ),
        ),
        const SizedBox(width: HdsSpace.xs),
        ToolbarIconButton(icon: Icons.delete_outline, tooltip: 'Delete model', onPressed: controller.busy ? null : () => _delete(context)),
      ],
    );
  }
}

/// One command of the editor: a button in the toolbar, or an entry of its
/// "More" menu where the window is too narrow for the button.
typedef _Command = ({IconData icon, String label, VoidCallback? run});

class _ModelEditorView extends StatefulWidget {
  const _ModelEditorView({required this.controller});

  final ModelerController controller;

  @override
  State<_ModelEditorView> createState() => _ModelEditorViewState();
}

class _ModelEditorViewState extends State<_ModelEditorView> {
  final TransformationController _transform = TransformationController();
  final TextEditingController _search = TextEditingController();
  final FocusNode _canvasFocus = FocusNode(debugLabel: 'model-canvas');
  final GlobalKey _main = GlobalKey(debugLabel: 'model-canvas-and-inspector');
  bool _issuesOpen = false;

  /// Null: shown when the model has many tables and there is room.
  bool? _tablesOpen;

  /// How many relationships away from the selection tables are still shown
  /// clearly; 0 shows all.
  int _relatedSteps = 0;
  Size _viewport = Size.zero;
  String? _fittedModel;

  ModelerController get _ctl => widget.controller;

  @override
  void dispose() {
    _transform.dispose();
    _search.dispose();
    _canvasFocus.dispose();
    super.dispose();
  }

  Set<String> _found = const <String>{};
  (Object?, String)? _foundFor;

  /// The tables that match the search, in the order of the model.
  Set<String> get _matches {
    final q = _search.text.trim().toLowerCase();
    final wanted = (_ctl.state, q);
    if (wanted != _foundFor) {
      _foundFor = wanted;
      _found = <String>{
        if (q.isNotEmpty)
          for (final e in _ctl.model?.entities ?? const <EntityDoc>[])
            if (e.name.toLowerCase().contains(q) || e.columns.any((ColumnDoc c) => c.name.toLowerCase().contains(q))) e.id,
      };
    }
    return _found;
  }

  void _fit() {
    final m = _ctl.model;
    if (m != null) {
      _transform.value = fitTransform(m, _viewport);
    }
  }

  void _zoom(double factor) {
    final current = _transform.value.getMaxScaleOnAxis();
    final next = (current * factor).clamp(ModelCanvas.minScale, ModelCanvas.maxScale);
    final centre = _transform.toScene(Offset(_viewport.width / 2, _viewport.height / 2));
    _transform.value = centreOn(Rect.fromCenter(center: centre, width: 0, height: 0), _viewport, next);
  }

  /// Bring a table into the middle, near enough to read it.
  void _show(EntityDoc e) =>
      _transform.value = centreOn(CardMetrics.rect(e), _viewport, math.max(0.5, _transform.value.getMaxScaleOnAxis()));

  /// Go to the match after the selected table, and from the last to the first.
  void _jumpToMatch() {
    final ids = _matches.toList();
    if (ids.isEmpty) {
      return;
    }
    final at = ids.indexOf(_ctl.selectedEntities.firstOrNull ?? '');
    final id = ids[(at + 1) % ids.length];
    _ctl.selectEntity(id);
    _show(_ctl.index.entity(id)!);
  }

  void _focusIssue(ModelIssueDto i) {
    if (_ctl.model == null) {
      return;
    }
    final r = i.relationshipId == null ? null : _ctl.index.relationship(i.relationshipId!);
    final e = r == null
        ? (i.entityId == null ? null : _ctl.index.entity(i.entityId!))
        : _ctl.index.entity(r.child) ?? _ctl.index.entity(r.parent);
    if (r != null) {
      _ctl.selectRelationship(r.id);
    } else if (e != null) {
      _ctl.selectEntity(e.id);
    }
    if (e != null) {
      _show(e);
    }
  }

  void _addTable() {
    final m = _ctl.model;
    if (m != null) {
      final centre = _transform.toScene(Offset(_viewport.width / 2, _viewport.height / 2));
      _ctl.addEntity(freeSpot(m, centre - const Offset(CardMetrics.width / 2, 40)));
    }
  }

  Future<void> _autoLayout() async {
    await _ctl.autoLayout();
    if (mounted) {
      _fit();
    }
  }

  Future<void> _addRelationship() async {
    final m = _ctl.model;
    if (m == null || m.entities.isEmpty) {
      return;
    }
    final sel = _ctl.selectedEntities.toList();
    final r = await askRelationship(context, m, parent: sel.isNotEmpty ? sel.first : null, child: sel.length > 1 ? sel[1] : null);
    // The choice was made for the tables of that model.
    if (r != null && identical(_ctl.model, m)) {
      _ctl.addRelationship(r.$1, r.$2, r.$3);
    }
  }

  Future<void> _ddl() async {
    final r = await _ctl.generateDdl();
    if (r != null && mounted) {
      await showDdl(context, _ctl, r);
    }
  }

  Future<void> _export() async {
    final m = _ctl.model;
    if (m == null) {
      return;
    }
    final to = await askExportPlace(context, suggestedName: '${m.name}.hdm.json', label: 'Data model', extensions: const <String>['json']);
    if (to != null) {
      await _ctl.exportFile(to.path, overwrite: to.overwrite);
    }
  }

  Future<void> _delete() async {
    final m = _ctl.model;
    if (m == null) {
      return;
    }
    final project = _ctl.app.project?.path;
    final ok = await confirmAction(
      context,
      title: 'Delete "${m.name}"?',
      message: 'The model is removed from the project. A copy is kept in the project history folder.',
    );
    if (ok) {
      await _ctl.delete(m.id, project: project);
    }
  }

  Map<ShortcutActivator, VoidCallback> get _shortcuts => <ShortcutActivator, VoidCallback>{
    const SingleActivator(LogicalKeyboardKey.delete): _ctl.deleteSelection,
    const SingleActivator(LogicalKeyboardKey.backspace): _ctl.deleteSelection,
    const SingleActivator(LogicalKeyboardKey.keyZ, control: true): _ctl.undo,
    const SingleActivator(LogicalKeyboardKey.keyZ, meta: true): _ctl.undo,
    const SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true): _ctl.redo,
    const SingleActivator(LogicalKeyboardKey.keyZ, meta: true, shift: true): _ctl.redo,
    const SingleActivator(LogicalKeyboardKey.keyY, control: true): _ctl.redo,
    const SingleActivator(LogicalKeyboardKey.keyA, control: true): _ctl.selectAll,
    const SingleActivator(LogicalKeyboardKey.keyA, meta: true): _ctl.selectAll,
    const SingleActivator(LogicalKeyboardKey.keyS, control: true): () => unawaited(_ctl.flush()),
    const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () => unawaited(_ctl.flush()),
    const SingleActivator(LogicalKeyboardKey.escape): _ctl.clearSelection,
  };

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (BuildContext context, BoxConstraints box) =>
        _editor(context, showTables: _tablesOpen ?? (_ctl.model!.entities.length > _manyTables && box.maxWidth >= _mediumToolbar)),
  );

  /// Above this many tables the list of them is shown at first.
  static const int _manyTables = 50;

  /// The selection and what is related to it, when only that is to be seen.
  Set<String>? get _focused =>
      _relatedSteps == 0 || _ctl.selectedEntities.isEmpty ? null : _ctl.index.related(_ctl.selectedEntities, _relatedSteps);

  Widget _editor(BuildContext context, {required bool showTables}) {
    final c = context.hds;
    final m = _ctl.model!;
    final matches = _matches;
    final focused = _focused;
    final app = AppScope.of(context).app;
    return Material(
      color: c.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _toolbar(context, m, matches, showTables),
          if (_ctl.busy) const HdsActivityBar(),
          if (_ctl.saveError case final String error)
            SaveProblem(
              kind: 'model',
              name: m.name,
              error: error,
              onRetry: _ctl.saving ? null : () => unawaited(_ctl.flush()),
              onExport: _ctl.busy ? null : _export,
              onDiscard: _ctl.busy ? null : () => unawaited(_ctl.discardAndClose()),
            ),
          Expanded(
            child: ResizableSplit(
              initialExtent: app.layout.modelerTablesWidth,
              onExtentChanged: (double w) => app.updateLayout(app.layout.copyWith(modelerTablesWidth: w)),
              collapsedFirst: !showTables,
              minFirst: 160,
              minSecond: 505,
              first: ModelTableList(controller: _ctl, onOpen: _show, onClose: () => setState(() => _tablesOpen = false)),
              // The key keeps the canvas and the inspector as they are when
              // the list comes and goes.
              second: ResizableSplit(
                key: _main,
                sizedPane: SplitPane.second,
                initialExtent: app.layout.modelerInspectorWidth,
                onExtentChanged: (double w) => app.updateLayout(app.layout.copyWith(modelerInspectorWidth: w)),
                minFirst: 240,
                minSecond: 260,
                first: CallbackShortcuts(
                  bindings: _shortcuts,
                  child: Focus(
                    focusNode: _canvasFocus,
                    child: Listener(
                      onPointerDown: (_) => _canvasFocus.requestFocus(),
                      child: LayoutBuilder(
                        builder: (BuildContext context, BoxConstraints box) {
                          _viewport = box.biggest;
                          if (_fittedModel != m.id && m.entities.isNotEmpty) {
                            _fittedModel = m.id;
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted) {
                                _fit();
                              }
                            });
                          }
                          return Stack(
                            children: <Widget>[
                              Positioned.fill(
                                child: ModelCanvas(controller: _ctl, transform: _transform, highlight: matches, focus: focused),
                              ),
                              if (m.entities.isEmpty)
                                Center(
                                  child: IgnorePointer(
                                    child: Text(
                                      'Double-click to add a table, or use "Add table" in the toolbar.',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(color: c.textMuted),
                                    ),
                                  ),
                                ),
                              if (_relatedSteps > 0)
                                Positioned(left: HdsSpace.lg, top: HdsSpace.lg, right: HdsSpace.lg, child: _relatedBar(context, focused)),
                              // In a small pane it would hide the tables themselves.
                              if (box.maxWidth >= ModelMinimap.size.width * 2 && box.maxHeight >= ModelMinimap.size.height * 2)
                                Positioned(
                                  right: HdsSpace.lg,
                                  bottom: HdsSpace.lg,
                                  child: ModelMinimap(controller: _ctl, transform: _transform, viewport: _viewport),
                                ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                ),
                second: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border(left: BorderSide(color: c.border)),
                  ),
                  child: ModelInspector(controller: _ctl),
                ),
              ),
            ),
          ),
          if (_issuesOpen) _issuesPanel(context),
        ],
      ),
    );
  }

  Widget _issuesPanel(BuildContext context) {
    final c = context.hds;
    // A Material (not a coloured box) so the issue tiles can paint ink.
    return SizedBox(
      height: 180,
      child: Material(
        color: c.panel,
        shape: Border(top: BorderSide(color: c.border)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            PanelHeader(
              title: 'Issues',
              actions: <Widget>[
                ToolbarIconButton(icon: Icons.close, tooltip: 'Close', onPressed: () => setState(() => _issuesOpen = false)),
              ],
            ),
            Expanded(
              child: _ctl.issues.isEmpty
                  ? Center(
                      child: Text('No issues', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                    )
                  : ListView.builder(
                      itemCount: _ctl.issues.length,
                      itemBuilder: (BuildContext context, int i) =>
                          IssueTile(issue: _ctl.issues[i], onTap: () => _focusIssue(_ctl.issues[i])),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  /// How far the view of related tables reaches, above the canvas.
  Widget _relatedBar(BuildContext context, Set<String>? shown) {
    final c = context.hds;
    return Align(
      alignment: Alignment.topLeft,
      child: Material(
        color: c.panel,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: c.border),
          borderRadius: BorderRadius.circular(HdsRadius.md),
        ),
        child: Padding(
          padding: const EdgeInsets.only(left: HdsSpace.lg),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Text(
                shown == null ? 'Select a table to see what is related to it' : '${countOf(shown.length, 'table')} within',
                style: context.text.bodySmall,
              ),
              const SizedBox(width: HdsSpace.md),
              for (final n in const <int>[1, 2, 3])
                HdsPressable(
                  key: ValueKey<String>('related-$n'),
                  selected: _relatedSteps == n,
                  toggled: _relatedSteps == n,
                  tooltip: 'Up to ${countOf(n, 'relationship')} away',
                  onPressed: () => setState(() => _relatedSteps = n),
                  child: SizedBox.square(
                    dimension: HdsSize.iconButton,
                    child: Center(child: Text('$n', style: context.text.bodySmall)),
                  ),
                ),
              Text(' ${_relatedSteps == 1 ? 'step' : 'steps'}', style: context.text.bodySmall),
              ToolbarIconButton(icon: Icons.close, tooltip: 'Show all tables', onPressed: () => setState(() => _relatedSteps = 0)),
            ],
          ),
        ),
      ),
    );
  }

  /// Below this width the less used commands move into the "More" menu, and
  /// the database's name is left to the inspector.
  static const double _wideToolbar = 1180;

  /// Below this one only what changes the model stays in the toolbar.
  static const double _mediumToolbar = 960;

  Widget _toolbar(BuildContext context, ModelDoc m, Set<String> matches, bool showTables) =>
      LayoutBuilder(builder: (BuildContext context, BoxConstraints box) => _toolbarRow(context, m, matches, showTables, box.maxWidth));

  Widget _toolbarRow(BuildContext context, ModelDoc m, Set<String> matches, bool showTables, double width) {
    final c = context.hds;
    final ctl = _ctl;
    final busy = ctl.busy;
    final empty = m.entities.isEmpty;
    final wide = width >= _wideToolbar;
    final narrow = width < _mediumToolbar;
    final status = ctl.saveError != null
        ? 'Not saved'
        : ctl.saving
        ? 'Saving…'
        : ctl.dirty
        ? 'Edited'
        : 'Saved';
    final hasSelection = ctl.selectedEntities.isNotEmpty || ctl.selectedRelationship != null;
    final errors = ctl.errorCount;
    final warnings = ctl.warningCount;
    final issues = errors == 0 && warnings == 0 ? 'No issues' : '${countOf(errors, 'error')}, ${countOf(warnings, 'warning')}';
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);

    final arrange = <_Command>[
      (icon: Icons.account_tree_outlined, label: 'Auto layout', run: busy || empty ? null : _autoLayout),
      (
        icon: Icons.auto_fix_high_outlined,
        label: 'Suggest relationships',
        run: busy || m.entities.length < 2 ? null : () => suggestRelationshipsFlow(context, ctl),
      ),
    ];
    final tables = (
      icon: Icons.view_list_outlined,
      label: showTables ? 'Hide the list of tables' : 'List of tables',
      run: () => setState(() => _tablesOpen = !showTables),
    );
    final related = (
      icon: Icons.hub_outlined,
      label: _relatedSteps > 0 ? 'Show all tables' : 'Show related tables',
      run: _relatedSteps == 0 && ctl.selectedEntities.isEmpty ? null : () => setState(() => _relatedSteps = _relatedSteps > 0 ? 0 : 1),
    );
    final fit = (icon: Icons.fit_screen_outlined, label: 'Fit to screen', run: _fit);
    final zoom = <_Command>[
      (icon: Icons.zoom_in, label: 'Zoom in', run: () => _zoom(1.25)),
      (icon: Icons.zoom_out, label: 'Zoom out', run: () => _zoom(0.8)),
    ];
    final database = <_Command>[
      (icon: Icons.code, label: 'Generate DDL', run: busy || empty ? null : _ddl),
      (icon: Icons.compare_arrows, label: 'Compare with database', run: busy || empty ? null : () => compareWithDatabaseFlow(context, ctl)),
    ];
    final versions = (icon: Icons.history, label: 'Versions', run: busy ? null : () => showVersions(context, ctl));
    final menu = <_Command>[
      if (narrow) ...<_Command>[...database, ...arrange, fit],
      if (!wide) ...<_Command>[...zoom, related, tables, versions],
    ];
    Widget button(_Command a) => ToolbarIconButton(icon: a.icon, tooltip: a.label, onPressed: a.run);

    return HdsToolbar(
      children: <Widget>[
        // The name takes the room that is left, so the buttons at the right
        // end stay at the right end.
        Expanded(
          child: Row(
            children: <Widget>[
              ToolbarIconButton(icon: Icons.arrow_back, tooltip: 'All models', onPressed: busy ? null : ctl.close),
              const SizedBox(width: HdsSpace.sm),
              Flexible(
                child: Text(m.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
              ),
              if (wide) ...<Widget>[const SizedBox(width: HdsSpace.lg), Text(ModelDoc.dialectLabel(m.dialect), style: quiet)],
              const SizedBox(width: HdsSpace.lg),
              // Where there is no room, the notice below the toolbar says it.
              if (!narrow || ctl.saveError == null)
                Text(
                  status,
                  key: const ValueKey<String>('model-status'),
                  style: ctl.saveError != null ? quiet?.copyWith(color: c.danger) : quiet,
                ),
              const ToolbarSeparator(),
              ToolbarIconButton(icon: Icons.undo, tooltip: 'Undo', onPressed: ctl.canUndo && !busy ? ctl.undo : null),
              ToolbarIconButton(icon: Icons.redo, tooltip: 'Redo', onPressed: ctl.canRedo && !busy ? ctl.redo : null),
              const ToolbarSeparator(),
              ToolbarIconButton(icon: Icons.add_box_outlined, tooltip: 'Add table', onPressed: busy ? null : _addTable),
              ToolbarIconButton(
                icon: Icons.share_outlined,
                tooltip: 'Add relationship',
                onPressed: busy || empty ? null : _addRelationship,
              ),
              ToolbarIconButton(
                icon: Icons.delete_outline,
                tooltip: 'Remove selection',
                onPressed: hasSelection && !busy ? ctl.deleteSelection : null,
              ),
              if (!narrow) ...<Widget>[
                const ToolbarSeparator(),
                for (final a in arrange) button(a),
                const ToolbarSeparator(),
                button(fit),
                if (wide)
                  for (final a in <_Command>[...zoom, related, tables]) button(a),
              ],
            ],
          ),
        ),
        const SizedBox(width: HdsSpace.md),
        SizedBox(
          width: narrow ? 140 : 180,
          child: TextField(
            key: const ValueKey<String>('model-search'),
            controller: _search,
            style: context.text.bodySmall,
            decoration: InputDecoration(
              hintText: 'Find table or column',
              hintStyle: quiet,
              prefixIcon: const Icon(Icons.search, size: HdsSize.iconSm),
              prefixIconConstraints: const BoxConstraints(minWidth: HdsSize.iconButton),
              suffixText: _search.text.trim().isEmpty ? null : '${matches.length} found',
              suffixStyle: quiet,
              contentPadding: const EdgeInsets.fromLTRB(0, HdsSpace.sm, HdsSpace.md, HdsSpace.sm),
            ),
            onChanged: (_) => setState(() {}),
            // Not onSubmitted: the field keeps the focus for the next Enter.
            onEditingComplete: _jumpToMatch,
          ),
        ),
        const SizedBox(width: HdsSpace.md),
        Tooltip(
          message: narrow ? issues : '',
          child: TextButton.icon(
            key: const ValueKey<String>('issues-toggle'),
            onPressed: () => setState(() => _issuesOpen = !_issuesOpen),
            icon: Icon(
              errors > 0
                  ? Icons.error_outline
                  : warnings > 0
                  ? Icons.warning_amber_outlined
                  : Icons.check_circle_outline,
              color: errors > 0
                  ? c.danger
                  : warnings > 0
                  ? c.warning
                  : c.success,
            ),
            label: narrow ? Text('${errors + warnings}', semanticsLabel: issues) : Text(issues),
          ),
        ),
        if (!narrow)
          for (final a in database) button(a),
        if (wide) button(versions),
        SizedBox.square(
          dimension: HdsSize.iconButton,
          child: PopupMenuButton<VoidCallback>(
            tooltip: 'More',
            padding: EdgeInsets.zero,
            icon: const Icon(Icons.more_horiz, size: HdsSize.iconMd),
            onSelected: (VoidCallback run) => run(),
            itemBuilder: (_) => <PopupMenuEntry<VoidCallback>>[
              for (final a in menu) PopupMenuItem<VoidCallback>(value: a.run, enabled: a.run != null, child: Text(a.label)),
              if (menu.isNotEmpty) const PopupMenuDivider(),
              PopupMenuItem<VoidCallback>(
                value: () => refreshModelFlow(context, ctl),
                enabled: !busy,
                child: const Text('Refresh from database…'),
              ),
              PopupMenuItem<VoidCallback>(value: () => showExportText(context, ctl), enabled: !empty, child: const Text('Export as text…')),
              PopupMenuItem<VoidCallback>(value: _export, child: const Text('Export model file…')),
              PopupMenuItem<VoidCallback>(value: _delete, child: const Text('Delete model…')),
            ],
          ),
        ),
      ],
    );
  }
}
