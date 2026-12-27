import 'dart:async';
import 'dart:convert';

import 'package:data_grid/data_grid.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/save_problem.dart';
import '../app/scope.dart';
import '../connections/connection_dialogs.dart' show confirmAction;
import '../engine/engine.dart';
import '../explorer/export_flow.dart';
import '../explorer/workspace_parts.dart';
import '../shell/actions.dart';
import 'prep_controller.dart';
import 'recipe_doc.dart';
import 'source_pickers.dart';
import 'step_editor.dart';

/// Data Preparation workspace: the project's recipes, or the open recipe's
/// steps, the selected step's parameters and a preview of its output.
class PrepPage extends StatefulWidget {
  const PrepPage({super.key});

  @override
  State<PrepPage> createState() => _PrepPageState();
}

class _PrepPageState extends State<PrepPage> {
  PrepController? _ctl;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ctl = AppScope.of(context).prep;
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
      listenable: Listenable.merge(<Listenable>[scope.app, scope.prep]),
      builder: (BuildContext context, _) {
        final ctl = scope.prep;
        if (scope.app.project == null) {
          final a = AppActions(context);
          return Material(
            color: context.hds.canvas,
            child: EmptyState(
              icon: Icons.auto_fix_high_outlined,
              title: 'Recipes are kept in a project',
              message: 'Create or open a project to clean, reshape and combine data files with step-by-step recipes.',
              actions: <Widget>[
                FilledButton(onPressed: a.newProject, child: const Text('New project')),
                OutlinedButton(onPressed: a.openProject, child: const Text('Open project')),
              ],
            ),
          );
        }
        if (ctl.recipe == null) {
          return _RecipeList(controller: ctl);
        }
        // Edits made while the engine changes the project have nowhere to go.
        return AbsorbPointer(
          absorbing: ctl.locked,
          child: ExcludeFocus(
            excluding: ctl.locked,
            child: _RecipeEditor(key: ValueKey<String>('recipe-${ctl.recipe!.id}'), controller: ctl),
          ),
        );
      },
    );
  }
}

Future<void> newRecipeFlow(BuildContext context, PrepController ctl) async {
  final project = ctl.app.project?.path;
  final r = await showDialog<(String, String)>(context: context, builder: (BuildContext ctx) => const _NewRecipeDialog());
  if (r != null) {
    await ctl.create(r.$1, r.$2, project: project);
  }
}

Future<void> _importRecipe(BuildContext context, PrepController ctl) async {
  final project = ctl.app.project?.path;
  final path = await AppScope.of(context).dialogs.openLocation(label: 'Recipe', extensions: const <String>['json']);
  if (path != null) {
    await ctl.importFile(path, project: project);
  }
}

class _NewRecipeDialog extends StatefulWidget {
  const _NewRecipeDialog();

  @override
  State<_NewRecipeDialog> createState() => _NewRecipeDialogState();
}

class _NewRecipeDialogState extends State<_NewRecipeDialog> {
  final TextEditingController _name = TextEditingController();
  Map<String, Object?>? _source;
  String? _sourceJson;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _choose(Future<String?> chosen) async {
    final json = await chosen;
    if (!mounted || json == null) {
      return;
    }
    final source = jsonDecode(json) as Map<String, Object?>;
    setState(() {
      _sourceJson = json;
      _source = source;
      if (_name.text.trim().isEmpty) {
        _name.text = 'Prepare ${source['name']}';
      }
    });
  }

  bool get _ready => _source != null && _name.text.trim().isNotEmpty;

  void _create() => Navigator.pop(context, (_name.text.trim(), _sourceJson!));

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final source = _source;
    return HdsDialog(
      title: 'New recipe',
      width: HdsSize.dialogLg,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            'A recipe reads a data file (CSV, TSV, Parquet, JSON, JSON Lines, or a sheet of an Excel or OpenDocument workbook) '
            'or a table of a connected database, and never changes it.',
            style: TextStyle(color: c.textMuted),
          ),
          const SizedBox(height: HdsSpace.xl),
          Text('Source', style: context.text.labelMedium),
          const SizedBox(height: HdsSpace.xs),
          Row(
            children: <Widget>[
              if (source != null) ...<Widget>[
                Icon(sourceIcon(source), size: HdsSize.iconSm, color: c.textMuted),
                const SizedBox(width: HdsSpace.sm),
              ],
              Expanded(
                child: Text(
                  source == null ? 'No source chosen' : describeSource(context, source),
                  key: const ValueKey<String>('new-recipe-path'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: source == null ? TextStyle(color: c.textMuted) : context.mono,
                ),
              ),
            ],
          ),
          const SizedBox(height: HdsSpace.md),
          Wrap(
            spacing: HdsSpace.md,
            runSpacing: HdsSpace.md,
            children: <Widget>[
              OutlinedButton.icon(
                key: const ValueKey<String>('new-recipe-choose'),
                onPressed: () => _choose(chooseFileSource(context)),
                icon: const Icon(Icons.attach_file),
                label: const Text('Choose file…'),
              ),
              OutlinedButton.icon(
                key: const ValueKey<String>('new-recipe-table'),
                onPressed: () => _choose(chooseTableSource(context)),
                icon: const Icon(Icons.table_chart_outlined),
                label: const Text('Database table…'),
              ),
            ],
          ),
          const SizedBox(height: HdsSpace.xl),
          HdsField(
            label: 'Name',
            child: TextField(
              key: const ValueKey<String>('new-recipe-name'),
              controller: _name,
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) {
                if (_ready) {
                  _create();
                }
              },
            ),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey<String>('new-recipe-create'),
          onPressed: _ready ? _create : null,
          child: const Text('Create recipe'),
        ),
      ],
    );
  }
}

class _RecipeList extends StatelessWidget {
  const _RecipeList({required this.controller});

  final PrepController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ctl = controller;
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    return Material(
      color: c.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          PanelHeader(
            title: 'Recipes',
            actions: <Widget>[
              ToolbarIconButton(icon: Icons.add, tooltip: 'New recipe', onPressed: ctl.busy ? null : () => newRecipeFlow(context, ctl)),
              ToolbarIconButton(
                icon: Icons.file_download_outlined,
                tooltip: 'Import recipe file',
                onPressed: ctl.busy ? null : () => _importRecipe(context, ctl),
              ),
              ToolbarIconButton(icon: Icons.refresh, tooltip: 'Refresh', onPressed: ctl.loadingList ? null : ctl.refresh),
            ],
          ),
          if (ctl.loadingList || ctl.busy) const HdsActivityBar(),
          Expanded(
            child: ctl.recipes.isEmpty
                ? EmptyState(
                    icon: Icons.auto_fix_high_outlined,
                    title: ctl.listLoaded ? 'No recipes yet' : 'Loading recipes',
                    message:
                        'A recipe is a list of steps (filter, clean, reshape, join) applied to a data file. '
                        'Preview any step, then write the result to a new file.',
                    actions: <Widget>[
                      FilledButton(
                        key: const ValueKey<String>('new-recipe'),
                        onPressed: ctl.busy ? null : () => newRecipeFlow(context, ctl),
                        child: const Text('New recipe'),
                      ),
                      OutlinedButton(onPressed: ctl.busy ? null : () => _importRecipe(context, ctl), child: const Text('Import file')),
                    ],
                  )
                : ListView(
                    children: <Widget>[
                      for (final r in ctl.recipes)
                        HdsPressable(
                          key: ValueKey<String>('recipe-${r.id}'),
                          onPressed: r.error == null && !ctl.busy ? () => ctl.open(r.id) : null,
                          radius: 0,
                          padding: const EdgeInsets.only(left: HdsSpace.lg, right: HdsSpace.xs, top: HdsSpace.sm, bottom: HdsSpace.sm),
                          child: Row(
                            children: <Widget>[
                              Icon(
                                r.error == null ? Icons.auto_fix_high_outlined : Icons.error_outline,
                                size: HdsSize.iconMd,
                                color: r.error == null ? c.textMuted : c.danger,
                              ),
                              const SizedBox(width: HdsSpace.lg),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Text(r.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                    Text(r.error ?? r.input, maxLines: 1, overflow: TextOverflow.ellipsis, style: quiet),
                                  ],
                                ),
                              ),
                              if (r.error == null) ...<Widget>[
                                const SizedBox(width: HdsSpace.lg),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: <Widget>[
                                    Text(countLabel(r.steps, 'step'), style: quiet),
                                    Text(describeTime(r.modified), style: quiet),
                                  ],
                                ),
                              ],
                              const SizedBox(width: HdsSpace.sm),
                              ToolbarIconButton(
                                icon: Icons.delete_outline,
                                tooltip: 'Delete recipe',
                                onPressed: ctl.busy
                                    ? null
                                    : () async {
                                        final project = ctl.app.project?.path;
                                        final ok = await confirmAction(
                                          context,
                                          title: 'Delete "${r.name}"?',
                                          message:
                                              'The recipe is removed from the project. A copy is kept in the project history folder. '
                                              'Data files are not touched.',
                                        );
                                        if (ok) {
                                          await ctl.delete(r.id, project: project);
                                        }
                                      },
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _RecipeEditor extends StatefulWidget {
  const _RecipeEditor({super.key, required this.controller});

  final PrepController controller;

  @override
  State<_RecipeEditor> createState() => _RecipeEditorState();
}

class _RecipeEditorState extends State<_RecipeEditor> {
  final FocusNode _listFocus = FocusNode(debugLabel: 'prep-steps');
  bool _showSchema = false;

  PrepController get _ctl => widget.controller;

  @override
  void dispose() {
    _listFocus.dispose();
    super.dispose();
  }

  Future<void> _rename() async {
    final r = _ctl.recipe;
    if (r == null) {
      return;
    }
    final name = await askName(context, title: 'Rename recipe', confirm: 'Rename recipe', initial: r.name);
    if (name != null && mounted) {
      _ctl.rename(name);
    }
  }

  Future<void> _showSql() async {
    final sql = await _ctl.sql();
    if (sql == null || !mounted) {
      return;
    }
    final scope = AppScope.of(context);
    final r = _ctl.recipe!;
    final upto = _ctl.selected < 0 ? 'the source' : 'step ${_ctl.selected + 1}';
    await showDialog<void>(
      context: context,
      builder: (BuildContext ctx) => HdsDialog(
        title: 'Query up to $upto',
        width: 680,
        scrollable: false,
        content: SizedBox(
          height: 420,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                'Previews add a row limit to this query; a full run writes all of its rows.',
                style: TextStyle(color: ctx.hds.textMuted),
              ),
              const SizedBox(height: HdsSpace.lg),
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: ctx.hds.canvas,
                    border: Border.all(color: ctx.hds.border),
                    borderRadius: BorderRadius.circular(HdsRadius.md),
                  ),
                  child: SingleChildScrollView(
                    primary: false,
                    padding: const EdgeInsets.all(HdsSpace.lg),
                    child: SelectableText(sql, key: const ValueKey<String>('prep-sql-text'), style: ctx.mono),
                  ),
                ),
              ),
            ],
          ),
        ),
        leadingActions: <Widget>[
          OutlinedButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: sql));
              scope.app.notify('Query copied');
            },
            icon: const Icon(Icons.copy),
            label: const Text('Copy query'),
          ),
        ],
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              scope.sqlStudio.newTab(sql: sql, title: r.name);
              scope.app.setWorkspace(Workspace.sqlStudio);
            },
            child: const Text('Open in SQL Studio'),
          ),
        ],
      ),
    );
  }

  Future<void> _run(ExportFormatDto format) async {
    final r = _ctl.recipe;
    if (r == null) {
      return;
    }
    await runExport(
      context,
      baseName: r.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_'),
      format: format,
      attempt: (String dest, ExportFormatDto f, {required bool overwrite, required bool neutraliseFormulas}) =>
          _ctl.runToFile(dest, f, overwrite: overwrite, neutraliseFormulas: neutraliseFormulas),
    );
  }

  Future<void> _export() async {
    final r = _ctl.recipe;
    if (r == null) {
      return;
    }
    final path = await AppScope.of(context).dialogs
        .saveLocation(suggestedName: '${r.name}.hdr.json', label: 'Recipe', extensions: const <String>['json']);
    if (path != null) {
      await _ctl.exportFile(path);
    }
  }

  Future<void> _delete() async {
    final r = _ctl.recipe;
    if (r == null) {
      return;
    }
    final project = _ctl.app.project?.path;
    final ok = await confirmAction(
      context,
      title: 'Delete "${r.name}"?',
      message: 'The recipe is removed from the project. A copy is kept in the project history folder. Data files are not touched.',
    );
    if (ok) {
      await _ctl.delete(r.id, project: project);
    }
  }

  void _removeSelected() {
    if (_ctl.selected >= 0) {
      _ctl.removeStep(_ctl.selected);
    }
  }

  /// Delete on step [index], which has the keyboard focus. The list takes the
  /// focus, or its keys would stop working with the step gone.
  void _removeFocused(int index) {
    _listFocus.requestFocus();
    _ctl.removeStep(index);
  }

  /// Selects [step] with an arrow key. The focus leaves the step it was on, so
  /// that Delete means the selected one.
  void _selectByKey(int step) {
    _listFocus.requestFocus();
    _ctl.select(step);
  }

  Map<ShortcutActivator, VoidCallback> get _shortcuts => <ShortcutActivator, VoidCallback>{
    const SingleActivator(LogicalKeyboardKey.keyZ, control: true): _ctl.undo,
    const SingleActivator(LogicalKeyboardKey.keyZ, meta: true): _ctl.undo,
    const SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true): _ctl.redo,
    const SingleActivator(LogicalKeyboardKey.keyZ, meta: true, shift: true): _ctl.redo,
    const SingleActivator(LogicalKeyboardKey.keyY, control: true): _ctl.redo,
    const SingleActivator(LogicalKeyboardKey.keyS, control: true): () => unawaited(_ctl.flush()),
    const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () => unawaited(_ctl.flush()),
    const SingleActivator(LogicalKeyboardKey.delete): _removeSelected,
    const SingleActivator(LogicalKeyboardKey.arrowUp): () => _selectByKey(_ctl.selected - 1),
    const SingleActivator(LogicalKeyboardKey.arrowDown): () => _selectByKey(_ctl.selected + 1),
  };

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final r = _ctl.recipe!;
    final sel = _ctl.selected;
    final app = AppScope.of(context).app;
    return Material(
      color: c.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _toolbar(context, r),
          if (_ctl.busy || _ctl.running || _ctl.readingSources) const HdsActivityBar(),
          if (_ctl.saveError case final String why)
            SaveProblem(
              kind: 'recipe',
              name: r.name,
              error: why,
              onRetry: _ctl.saving ? null : () => unawaited(_ctl.flush()),
              onExport: _ctl.busy ? null : _export,
              onDiscard: _ctl.busy || _ctl.running ? null : () => unawaited(_ctl.discardAndClose()),
            ),
          Expanded(
            child: ResizableSplit(
              axis: Axis.horizontal,
              initialExtent: app.layout.prepStepsWidth,
              onExtentChanged: (double w) => app.updateLayout(app.layout.copyWith(prepStepsWidth: w)),
              minFirst: 240,
              minSecond: 420,
              first: CallbackShortcuts(
                bindings: _shortcuts,
                child: Focus(
                  focusNode: _listFocus,
                  child: Listener(
                    onPointerDown: (_) => _listFocus.requestFocus(),
                    child: HdsPanel(
                      child: _StepList(controller: _ctl, onDelete: _removeFocused),
                    ),
                  ),
                ),
              ),
              second: ResizableSplit(
                axis: Axis.vertical,
                initialExtent: 300,
                minFirst: 120,
                minSecond: 160,
                first: sel < 0
                    ? SourcePanel(controller: _ctl)
                    : StepEditor(key: ValueKey<Object?>('editor-${r.steps[sel]['id']}'), controller: _ctl, index: sel),
                second: _previewPane(context, r),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolbar(BuildContext context, RecipeDoc r) {
    final c = context.hds;
    final scope = AppScope.of(context);
    final ctl = _ctl;
    final busy = ctl.busy || ctl.running;
    final status = ctl.saveError != null
        ? 'Not saved'
        : ctl.saving
        ? 'Saving…'
        : ctl.dirty
        ? 'Edited'
        : 'Saved';
    final runnable = !busy && ctl.firstError == null;
    return FittedToolbar(
      minWidth: 520,
      builder: (BuildContext context, double width) {
        final labels = width >= 760;
        return <Widget>[
          ToolbarIconButton(icon: Icons.arrow_back, tooltip: 'All recipes', onPressed: busy ? null : ctl.close),
          const SizedBox(width: HdsSpace.xs),
          Expanded(
            child: Row(
              children: <Widget>[
                Flexible(
                  child: HdsPressable(
                    onPressed: busy ? null : _rename,
                    tooltip: 'Rename',
                    padding: const EdgeInsets.symmetric(horizontal: HdsSpace.sm, vertical: HdsSpace.xs),
                    child: Text(r.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
                  ),
                ),
                const SizedBox(width: HdsSpace.sm),
                Text(
                  status,
                  key: const ValueKey<String>('recipe-status'),
                  style: context.text.bodySmall?.copyWith(color: ctl.saveError != null ? c.danger : c.textMuted),
                ),
                const ToolbarSeparator(),
                ToolbarIconButton(icon: Icons.undo, tooltip: 'Undo', onPressed: ctl.canUndo && !busy ? ctl.undo : null),
                ToolbarIconButton(icon: Icons.redo, tooltip: 'Redo', onPressed: ctl.canRedo && !busy ? ctl.redo : null),
                const ToolbarSeparator(),
                AddStepButton(controller: ctl, enabled: !busy, showLabel: labels),
              ],
            ),
          ),
          if (ctl.previewLoading || ctl.counting || ctl.running || ctl.readingSources || (ctl.analyzing && ctl.readsTables))
            ToolbarButton(
              key: const ValueKey<String>('prep-stop'),
              onPressed: ctl.stop,
              icon: Icons.stop_circle_outlined,
              label: ctl.running ? 'Stop run' : 'Stop',
              showLabel: labels,
            ),
          ToolbarIconButton(icon: Icons.refresh, tooltip: 'Read the data again', onPressed: busy ? null : ctl.reload),
          if (ctl.readsTables)
            ToolbarIconButton(
              key: const ValueKey<String>('prep-reload-sources'),
              icon: Icons.sync,
              tooltip: 'Read database tables again',
              onPressed: busy || ctl.readingSources ? null : ctl.reloadSources,
            ),
          ToolbarIconButton(icon: Icons.code, tooltip: 'Show the query', onPressed: busy ? null : _showSql),
          const SizedBox(width: HdsSpace.xs),
          MenuButtonRing(
            filled: runnable,
            child: PopupMenuButton<ExportFormatDto>(
              key: const ValueKey<String>('prep-run'),
              tooltip: 'Run the recipe and write every row to a file',
              enabled: runnable,
              borderRadius: BorderRadius.circular(HdsRadius.md),
              onSelected: _run,
              itemBuilder: (_) => <PopupMenuEntry<ExportFormatDto>>[
                for (final f in ExportFormatDto.values) PopupMenuItem<ExportFormatDto>(value: f, child: Text('Run to ${f.label} file…')),
                const PopupMenuDivider(),
                CheckedPopupMenuItem<ExportFormatDto>(
                  key: const Key('export.neutraliseFormulas'),
                  checked: scope.app.layout.neutraliseCsvFormulas,
                  onTap: () => setNeutraliseCsvFormulas(scope.app, !scope.app.layout.neutraliseCsvFormulas),
                  child: const Tooltip(message: neutraliseFormulasHint, child: Text(neutraliseFormulasLabel)),
                ),
              ],
              child: MenuButtonFace(icon: Icons.play_arrow, label: 'Run', enabled: runnable, primary: true),
            ),
          ),
          PopupMenuButton<String>(
            tooltip: 'More',
            icon: const Icon(Icons.more_horiz, size: HdsSize.iconMd),
            onSelected: (String v) => switch (v) {
              'rename' => _rename(),
              'export' => _export(),
              'delete' => _delete(),
              _ => null,
            },
            itemBuilder: (_) => const <PopupMenuEntry<String>>[
              PopupMenuItem<String>(value: 'rename', child: Text('Rename…')),
              PopupMenuItem<String>(value: 'export', child: Text('Export recipe file…')),
              PopupMenuItem<String>(value: 'delete', child: Text('Delete recipe…')),
            ],
          ),
        ];
      },
    );
  }

  Widget _previewPane(BuildContext context, RecipeDoc r) {
    final c = context.hds;
    final ctl = _ctl;
    final sel = ctl.selected;
    final title = sel < 0 ? 'Source' : 'After step ${sel + 1}: ${specFor(r.steps[sel]['op'] as String?)?.label ?? r.steps[sel]['op']}';
    final out = ctl.preview;
    final shown = ctl.previewSource?.rowCount;
    final columns = ctl.stateOf(sel)?.columns ?? const <PrepColumnDto>[];
    final String rows;
    if (shown == null) {
      rows = '';
    } else if (out != null && out.truncated) {
      rows = 'first ${countLabel(shown, 'row')}';
    } else {
      rows = countLabel(shown, 'row');
    }
    final Widget body;
    if (ctl.previewError != null) {
      body = Center(
        child: Padding(
          padding: const EdgeInsets.all(HdsSpace.lg),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.error_outline, size: HdsSize.iconMd, color: c.danger),
              const SizedBox(width: HdsSpace.sm),
              Flexible(child: SelectableText(ctl.previewError!, key: const ValueKey<String>('preview-error'))),
            ],
          ),
        ),
      );
    } else if (_showSchema) {
      body = SchemaList(columns: columns);
    } else if (ctl.previewSource != null) {
      body = DataGrid(key: ValueKey<PagedGridSource>(ctl.previewSource!), source: ctl.previewSource!);
    } else {
      body = const HdsLoadingView();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        FittedToolbar(
          minWidth: 440,
          builder: (_, _) => <Widget>[
            const SizedBox(width: HdsSpace.xs),
            Expanded(
              child: Row(
                children: <Widget>[
                  Flexible(
                    child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.labelLarge),
                  ),
                  const SizedBox(width: HdsSpace.md),
                  Flexible(
                    child: Text(
                      ctl.previewError != null ? '' : <String>[if (rows.isNotEmpty) rows, countLabel(columns.length, 'column')].join(', '),
                      key: const ValueKey<String>('preview-summary'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.bodySmall?.copyWith(color: c.textMuted),
                    ),
                  ),
                  if (ctl.previewLoading || ctl.analyzing) ...<Widget>[
                    const SizedBox(width: HdsSpace.md),
                    const HdsSpinner(size: HdsSize.iconSm, strokeWidth: 2, semanticsLabel: null),
                  ],
                ],
              ),
            ),
            if (ctl.rowCount != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: HdsSpace.sm),
                child: Text(
                  '${countLabel(ctl.rowCount!, 'row')} in all',
                  key: const ValueKey<String>('row-count'),
                  style: context.text.bodySmall,
                ),
              )
            else
              TextButton(
                key: const ValueKey<String>('count-rows'),
                onPressed: ctl.counting || ctl.previewError != null ? null : ctl.countRows,
                child: Text(ctl.counting ? 'Counting…' : 'Count rows'),
              ),
            MenuButtonRing(
              child: PopupMenuButton<int>(
                key: const ValueKey<String>('preview-limit'),
                tooltip: 'Rows to preview',
                initialValue: ctl.previewLimit,
                borderRadius: BorderRadius.circular(HdsRadius.md),
                onSelected: (int n) => unawaited(ctl.setPreviewLimit(n)),
                itemBuilder: (_) => <PopupMenuEntry<int>>[
                  for (final n in prepPreviewLimits) PopupMenuItem<int>(value: n, child: Text('Preview ${groupDigits(n)} rows')),
                ],
                child: MenuButtonFace(label: 'Limit ${groupDigits(ctl.previewLimit)}'),
              ),
            ),
            ToolbarIconButton(
              icon: Icons.table_rows_outlined,
              tooltip: 'Rows',
              active: !_showSchema,
              onPressed: () => setState(() => _showSchema = false),
            ),
            ToolbarIconButton(
              icon: Icons.view_column_outlined,
              tooltip: 'Columns and types',
              active: _showSchema,
              onPressed: () => setState(() => _showSchema = true),
            ),
          ],
        ),
        Expanded(child: body),
      ],
    );
  }
}

/// "Add step": every step kind, grouped; planned kinds are shown disabled.
class AddStepButton extends StatelessWidget {
  const AddStepButton({super.key, required this.controller, this.enabled = true, this.showLabel = true});

  final PrepController controller;
  final bool enabled;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    final groups = <String>[];
    for (final s in stepSpecs) {
      if (!groups.contains(s.group)) {
        groups.add(s.group);
      }
    }
    final menu = PopupMenuButton<String>(
      key: const ValueKey<String>('add-step'),
      tooltip: 'Add a step after the selected one',
      enabled: enabled,
      borderRadius: BorderRadius.circular(HdsRadius.md),
      constraints: const BoxConstraints(minWidth: 260, maxWidth: 340),
      onSelected: controller.addStep,
      itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
        for (final g in groups) ...<PopupMenuEntry<String>>[
          PopupMenuItem<String>(enabled: false, height: 26, child: HdsSectionLabel(g)),
          for (final s in stepSpecs.where((StepSpec s) => s.group == g))
            PopupMenuItem<String>(
              key: ValueKey<String>('add-step-${s.op}'),
              value: s.op,
              height: 34,
              child: Row(
                children: <Widget>[
                  Icon(s.icon, size: HdsSize.iconSm),
                  const SizedBox(width: HdsSpace.sm),
                  Flexible(child: Text(s.label, overflow: TextOverflow.ellipsis)),
                ],
              ),
            ),
        ],
        const PopupMenuDivider(),
        for (final p in plannedSteps)
          PopupMenuItem<String>(
            enabled: false,
            height: 30,
            child: Row(
              children: <Widget>[
                const Icon(Icons.schedule, size: HdsSize.iconSm),
                const SizedBox(width: HdsSpace.sm),
                Flexible(child: Text('${p.$1} (planned)', overflow: TextOverflow.ellipsis)),
              ],
            ),
          ),
      ],
      child: MenuButtonFace(icon: Icons.add, label: 'Add step', enabled: enabled, showLabel: showLabel),
    );
    return MenuButtonRing(child: menu);
  }
}

class _StepList extends StatelessWidget {
  const _StepList({required this.controller, required this.onDelete});

  final PrepController controller;

  /// The Delete key on a step with the keyboard focus.
  final ValueChanged<int> onDelete;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    final r = ctl.recipe!;
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: HdsSpace.sm),
      children: <Widget>[
        _StepTile(
          key: const ValueKey<String>('step-source'),
          icon: sourceIcon(r.input),
          title: r.input['name'] as String? ?? 'Source',
          subtitle: describeSource(context, r.input),
          selected: ctl.selected == -1,
          state: ctl.stateOf(-1),
          onTap: () => ctl.select(-1),
          onDelete: () {},
        ),
        for (final (i, s) in r.steps.indexed)
          _StepTile(
            key: ValueKey<String>('step-${s['id']}'),
            number: i + 1,
            icon: specFor(s['op'] as String?)?.icon ?? Icons.help_outline,
            title: specFor(s['op'] as String?)?.label ?? '${s['op']}',
            subtitle: describeStep(s, r),
            selected: ctl.selected == i,
            enabled: s['enabled'] != false,
            state: ctl.stateOf(i),
            onTap: () => ctl.select(i),
            onDelete: () => onDelete(i),
            onToggle: () => ctl.toggleStep(i),
            menu: (String v) => switch (v) {
              'up' => ctl.moveStep(i, -1),
              'down' => ctl.moveStep(i, 1),
              'duplicate' => ctl.duplicateStep(i),
              'delete' => ctl.removeStep(i),
              _ => null,
            },
            canUp: i > 0,
            canDown: i < r.steps.length - 1,
          ),
        Padding(
          padding: const EdgeInsets.all(HdsSpace.md),
          child: Align(
            alignment: Alignment.centerLeft,
            child: AddStepButton(controller: ctl, enabled: !ctl.busy && !ctl.running),
          ),
        ),
      ],
    );
  }
}

class _StepTile extends StatelessWidget {
  const _StepTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
    required this.onDelete,
    this.state,
    this.number,
    this.enabled = true,
    this.onToggle,
    this.menu,
    this.canUp = false,
    this.canDown = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  /// The Delete key while this, not only the selected step, has the focus.
  final VoidCallback onDelete;
  final PrepStepStateDto? state;
  final int? number;
  final bool enabled;
  final VoidCallback? onToggle;
  final void Function(String)? menu;
  final bool canUp;
  final bool canDown;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final failed = state?.error != null && !(state?.blocked ?? false);
    final blocked = state?.blocked ?? false;
    final muted = !enabled || blocked;
    final style = context.text.bodyMedium?.copyWith(
      color: muted ? c.textMuted : null,
      decoration: enabled ? null : TextDecoration.lineThrough,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.sm, vertical: 1),
      child: CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{const SingleActivator(LogicalKeyboardKey.delete): onDelete},
        child: HdsPressable(
          onPressed: onTap,
          selected: selected,
          marker: true,
          padding: const EdgeInsets.fromLTRB(HdsSpace.md, HdsSpace.xs, HdsSpace.xs, HdsSpace.xs),
          child: Row(
            children: <Widget>[
              SizedBox(
                width: 22,
                child: Text(number == null ? '' : '$number', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
              ),
              Icon(icon, size: HdsSize.iconSm, color: c.textMuted),
              const SizedBox(width: HdsSpace.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
                    if (subtitle.isNotEmpty)
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.bodySmall?.copyWith(color: c.textMuted),
                      ),
                  ],
                ),
              ),
              if (failed)
                Tooltip(
                  message: state!.error!,
                  child: Icon(Icons.error_outline, size: HdsSize.iconSm, color: c.danger),
                ),
              if (blocked)
                Tooltip(
                  message: 'Not checked: an earlier step has a problem',
                  child: Icon(Icons.block, size: HdsSize.iconSm, color: c.textMuted),
                ),
              if (onToggle != null)
                ToolbarIconButton(
                  icon: enabled ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                  tooltip: enabled ? 'Disable step' : 'Enable step',
                  onPressed: onToggle,
                ),
              if (menu != null)
                PopupMenuButton<String>(
                  tooltip: 'Step actions',
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.more_vert, size: HdsSize.iconMd),
                  onSelected: menu,
                  itemBuilder: (_) => <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(value: 'up', enabled: canUp, child: const Text('Move up')),
                    PopupMenuItem<String>(value: 'down', enabled: canDown, child: const Text('Move down')),
                    const PopupMenuItem<String>(value: 'duplicate', child: Text('Duplicate')),
                    const PopupMenuItem<String>(value: 'delete', child: Text('Delete step')),
                  ],
                )
              else
                const SizedBox(width: HdsSpace.sm),
            ],
          ),
        ),
      ),
    );
  }
}
