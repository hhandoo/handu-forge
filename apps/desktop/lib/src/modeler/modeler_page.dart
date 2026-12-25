import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart' show describeError, describeTime;
import '../app/scope.dart';
import '../connections/connection_dialogs.dart';
import '../engine/engine.dart';
import '../shell/actions.dart';
import 'model_canvas.dart';
import 'model_doc.dart';
import 'model_inspector.dart';
import 'modeler_controller.dart';
import 'modeler_dialogs.dart';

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
        return _ModelEditorView(controller: ctl);
      },
    );
  }
}

Future<void> _newModel(BuildContext context, ModelerController ctl) async {
  final r = await askNewModel(context);
  if (r != null) {
    await ctl.create(r.$1, r.$2);
  }
}

Future<void> _importModel(BuildContext context, ModelerController ctl) async {
  final path = await AppScope.of(context).dialogs.openLocation(label: 'Data model', extensions: const <String>['json']);
  if (path != null) {
    await ctl.importFile(path);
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
        onPressed: ctl.busy ? null : () => reverseEngineerFlow(context, ctl),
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
                        onPressed: ctl.busy ? null : () => reverseEngineerFlow(context, ctl),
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
    final ok = await confirmAction(
      context,
      title: 'Delete "${model.name}"?',
      message: 'The model is removed from the project. A copy is kept in the project history folder.',
    );
    if (ok) {
      await controller.delete(model.id);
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
  bool _issuesOpen = false;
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

  Set<String> get _matches {
    final q = _search.text.trim().toLowerCase();
    final m = _ctl.model;
    if (q.isEmpty || m == null) {
      return const <String>{};
    }
    return <String>{
      for (final e in m.entities)
        if (e.name.toLowerCase().contains(q) || e.columns.any((ColumnDoc c) => c.name.toLowerCase().contains(q))) e.id,
    };
  }

  void _fit() {
    final m = _ctl.model;
    if (m != null) {
      _transform.value = fitTransform(m, _viewport);
    }
  }

  void _zoom(double factor) {
    final current = _transform.value.getMaxScaleOnAxis();
    final next = (current * factor).clamp(0.2, 2.5);
    final centre = _transform.toScene(Offset(_viewport.width / 2, _viewport.height / 2));
    _transform.value = centreOn(Rect.fromCenter(center: centre, width: 0, height: 0), _viewport, next);
  }

  void _jumpToMatch() {
    final m = _ctl.model;
    final ids = _matches;
    if (m == null || ids.isEmpty) {
      return;
    }
    final e = m.entity(ids.first)!;
    _ctl.selectEntity(e.id);
    _transform.value = centreOn(CardMetrics.rect(e), _viewport, _transform.value.getMaxScaleOnAxis());
  }

  void _focusIssue(ModelIssueDto i) {
    final m = _ctl.model;
    if (m == null) {
      return;
    }
    if (i.relationshipId != null && m.relationship(i.relationshipId!) != null) {
      _ctl.selectRelationship(i.relationshipId!);
      final r = m.relationship(i.relationshipId!)!;
      final e = m.entity(r.child) ?? m.entity(r.parent);
      if (e != null) {
        _transform.value = centreOn(CardMetrics.rect(e), _viewport, _transform.value.getMaxScaleOnAxis());
      }
    } else if (i.entityId != null && m.entity(i.entityId!) != null) {
      _ctl.selectEntity(i.entityId!);
      _transform.value = centreOn(CardMetrics.rect(m.entity(i.entityId!)!), _viewport, _transform.value.getMaxScaleOnAxis());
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
    if (r != null) {
      _ctl.addRelationship(r.$1, r.$2, r.$3);
    }
  }

  Future<void> _suggest() async {
    final app = AppScope.of(context).app;
    final List<RelationshipSuggestionDto> list;
    try {
      list = await _ctl.suggestions();
    } catch (e) {
      app.notify('Could not suggest relationships: ${describeError(e)}', isError: true);
      return;
    }
    final m = _ctl.model;
    if (!mounted || m == null) {
      return;
    }
    final chosen = await chooseSuggestions(context, m, list);
    if (chosen != null) {
      _ctl.acceptSuggestions(chosen);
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
    final path = await AppScope.of(context).dialogs
        .saveLocation(suggestedName: '${m.name}.hdm.json', label: 'Data model', extensions: const <String>['json']);
    if (path != null) {
      await _ctl.exportFile(path);
    }
  }

  Future<void> _delete() async {
    final m = _ctl.model;
    if (m == null) {
      return;
    }
    final ok = await confirmAction(
      context,
      title: 'Delete "${m.name}"?',
      message: 'The model is removed from the project. A copy is kept in the project history folder.',
    );
    if (ok) {
      await _ctl.delete(m.id);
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
  Widget build(BuildContext context) {
    final c = context.hds;
    final m = _ctl.model!;
    final matches = _matches;
    final app = AppScope.of(context).app;
    return Material(
      color: c.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _toolbar(context, m, matches),
          if (_ctl.busy) const HdsActivityBar(),
          if (_ctl.saveError != null) _saveProblem(context, m),
          Expanded(
            child: ResizableSplit(
              axis: Axis.horizontal,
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
                              child: ModelCanvas(controller: _ctl, transform: _transform, highlight: matches),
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
                            // In a small pane it would hide the tables themselves.
                            if (box.maxWidth >= ModelMinimap.size.width * 2 && box.maxHeight >= ModelMinimap.size.height * 2)
                              Positioned(
                                right: HdsSpace.lg,
                                bottom: HdsSpace.lg,
                                child: ModelMinimap(model: m, transform: _transform, viewport: _viewport),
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
          if (_issuesOpen) _issuesPanel(context),
        ],
      ),
    );
  }

  Future<void> _discard(ModelDoc m) async {
    final ok = await confirmAction(
      context,
      title: 'Discard the unsaved changes to "${m.name}"?',
      message: 'The model closes. Its file keeps what was saved last.',
      confirm: 'Discard',
      destructive: true,
    );
    if (ok) {
      await _ctl.discardAndClose();
    }
  }

  /// Why the model is not saved, and what can be done with the edits. The
  /// model stays open and can still be edited.
  Widget _saveProblem(BuildContext context, ModelDoc m) {
    final c = context.hds;
    return Container(
      key: const ValueKey<String>('model-save-problem'),
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm),
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: HdsSize.iconMd, color: c.danger),
          const SizedBox(width: HdsSpace.md),
          Expanded(
            child: Text(
              'This model is not saved: ${_ctl.saveError}. Your changes are still here.',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: HdsSpace.md),
          TextButton(
            key: const ValueKey<String>('model-save-discard'),
            onPressed: _ctl.busy ? null : () => _discard(m),
            child: const Text('Discard…'),
          ),
          TextButton(onPressed: _ctl.busy ? null : _export, child: const Text('Export…')),
          const SizedBox(width: HdsSpace.sm),
          FilledButton(
            key: const ValueKey<String>('model-save-retry'),
            onPressed: _ctl.saving ? null : () => unawaited(_ctl.flush()),
            child: const Text('Retry'),
          ),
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
                  : ListView(
                      children: <Widget>[for (final i in _ctl.issues) IssueTile(issue: i, onTap: () => _focusIssue(i))],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  /// Below this width the less used commands move into the "More" menu, and
  /// the database's name is left to the inspector.
  static const double _wideToolbar = 1180;

  /// Below this one only what changes the model stays in the toolbar.
  static const double _mediumToolbar = 960;

  Widget _toolbar(BuildContext context, ModelDoc m, Set<String> matches) =>
      LayoutBuilder(builder: (BuildContext context, BoxConstraints box) => _toolbarRow(context, m, matches, box.maxWidth));

  Widget _toolbarRow(BuildContext context, ModelDoc m, Set<String> matches, double width) {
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
      (icon: Icons.auto_fix_high_outlined, label: 'Suggest relationships', run: busy || m.entities.length < 2 ? null : _suggest),
    ];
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
      if (!wide) ...<_Command>[...zoom, versions],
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
                  for (final a in zoom) button(a),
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
            onSubmitted: (_) => _jumpToMatch(),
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
              PopupMenuItem<VoidCallback>(value: _export, child: const Text('Export model file…')),
              PopupMenuItem<VoidCallback>(value: _delete, child: const Text('Delete model…')),
            ],
          ),
        ),
      ],
    );
  }
}
