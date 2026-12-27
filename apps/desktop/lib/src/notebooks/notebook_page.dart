import 'dart:async';
import 'dart:math' show max;

import 'package:design_system/design_system.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart' show Workspace;
import '../app/scope.dart';
import '../connections/connection_dialogs.dart' show confirmAction;
import '../engine/engine.dart';
import '../source_control/source_control_dialogs.dart' show askFields;
import 'notebook_cell.dart';
import 'notebook_conflict.dart';
import 'notebook_controller.dart';
import 'notebook_find.dart';
import 'notebook_keys.dart';

/// Notebooks workspace: Jupyter notebooks in the project, run by a local
/// Python kernel, with SQL cells run in a warehouse.
class NotebookPage extends StatefulWidget {
  const NotebookPage({super.key});

  @override
  State<NotebookPage> createState() => _NotebookPageState();
}

class _NotebookPageState extends State<NotebookPage> {
  NotebookController? _ctl;

  /// Whether the conflict that keeps the notebook open was asked about.
  bool _asked = false;

  @override
  void dispose() {
    _ctl?.removeListener(_onNotebook);
    super.dispose();
  }

  /// Leaving the notebook needs a decision about a file that something else
  /// changed: ask at once. Otherwise the banner offers it, so a save on its
  /// own never opens a dialog over what is being typed.
  void _onNotebook() {
    final ctl = _ctl;
    final ask = ctl != null && ctl.conflict && ctl.leaving;
    if (ask && !_asked) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ctl.conflict && ctl.leaving) {
          unawaited(showNotebookConflict(context, ctl));
        }
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
    _asked = ask;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ctl = AppScope.of(context).notebooks;
    if (!identical(ctl, _ctl)) {
      _ctl?.removeListener(_onNotebook);
      _ctl = ctl..addListener(_onNotebook);
      _onNotebook();
      // Another page may have changed the environments since.
      unawaited(ctl.loaded ? ctl.refreshEnvironments() : ctl.ensureLoaded());
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final ctl = scope.notebooks;
    return ListenableBuilder(
      // The app for the line numbers.
      listenable: Listenable.merge(<Listenable>[ctl, scope.app]),
      builder: (BuildContext context, _) {
        final c = context.hds;
        if (!ctl.hasProject) {
          return Material(
            color: c.canvas,
            child: const EmptyState(
              icon: Icons.menu_book_outlined,
              title: 'Open a project to use notebooks',
              message: 'Notebooks are kept as .ipynb files in the project\'s "notebooks" folder.',
            ),
          );
        }
        return Material(
          color: c.canvas,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints box) => ResizableSplit(
              axis: Axis.horizontal,
              initialExtent: box.maxWidth < 900 ? 230 : 280,
              minFirst: 200,
              minSecond: 420,
              first: Material(
                color: c.panel,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border(right: BorderSide(color: c.border)),
                  ),
                  child: _Sidebar(controller: ctl),
                ),
              ),
              second: ctl.path == null ? _NoNotebook(controller: ctl) : _Editor(controller: ctl),
            ),
          ),
        );
      },
    );
  }
}

Future<void> _newNotebook(BuildContext context, NotebookController ctl) async {
  final v = await askFields(
    context,
    title: 'New notebook',
    confirm: 'Create',
    fields: const <String>['Name'],
    message: 'Saved as notebooks/<name>.ipynb in the project.',
  );
  if (v != null && v[0].trim().isNotEmpty) {
    await ctl.create(v[0]);
  }
}

Future<void> _import(BuildContext context, NotebookController ctl) async {
  final dialogs = AppScope.of(context).dialogs;
  final p = await dialogs.openLocation(label: 'Jupyter notebooks', extensions: const <String>['ipynb']);
  if (p != null) {
    await ctl.importFile(p);
  }
}

// ---- sidebar ------------------------------------------------------------------------------

class _Sidebar extends StatelessWidget {
  const _Sidebar({required this.controller});

  final NotebookController controller;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    final c = context.hds;
    final idle = ctl.canNavigate;
    final list = ListView(
      children: <Widget>[
        PanelHeader(
          title: 'Notebooks',
          actions: <Widget>[
            ToolbarIconButton(
              key: const ValueKey<String>('nb-new'),
              icon: Icons.add,
              tooltip: 'New notebook',
              onPressed: idle ? () => _newNotebook(context, ctl) : null,
            ),
            ToolbarIconButton(
              key: const ValueKey<String>('nb-import'),
              icon: Icons.file_open_outlined,
              tooltip: 'Import a notebook file',
              onPressed: idle ? () => _import(context, ctl) : null,
            ),
          ],
        ),
        if (ctl.notebooks.isEmpty)
          Padding(
            padding: const EdgeInsets.all(HdsSpace.lg),
            child: Text('No notebooks in this project yet.', style: TextStyle(color: c.textMuted)),
          ),
        for (final n in ctl.notebooks)
          _SideRow(
            rowKey: ValueKey<String>('nb-item-${n.name}'),
            icon: n.error == null ? Icons.description_outlined : Icons.error_outline,
            iconColor: n.error == null ? null : c.danger,
            title: n.name,
            subtitle: n.error ?? (n.cells == 1 ? '1 cell' : '${n.cells} cells'),
            selected: n.path == ctl.path,
            onPressed: idle && n.error == null ? () => unawaited(ctl.open(n.path)) : null,
            actions: <Widget>[
              ToolbarIconButton(
                key: ValueKey<String>('nb-delete-${n.name}'),
                icon: Icons.delete_outline,
                tooltip: 'Remove notebook',
                onPressed: idle ? () => _delete(context, ctl, n) : null,
              ),
            ],
          ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Expanded(child: list),
        _PythonLine(controller: ctl),
      ],
    );
  }

  Future<void> _delete(BuildContext context, NotebookController ctl, NotebookSummaryDto n) async {
    final ok = await confirmAction(
      context,
      title: 'Remove notebook "${n.name}"?',
      message: 'The file is moved to "notebooks/.history" in the project. Nothing is erased.',
      confirm: 'Remove',
      destructive: true,
    );
    if (ok) {
      await ctl.delete(n.path);
    }
  }
}

/// A row of the side panel: what it is, a quiet second line and its actions.
class _SideRow extends StatelessWidget {
  const _SideRow({
    required this.rowKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.actions,
    this.iconColor,
    this.selected = false,
    this.onPressed,
  });

  final Key rowKey;
  final IconData icon;
  final Color? iconColor;
  final String title;
  final String subtitle;
  final bool selected;

  /// Null for a row that only holds actions, or that cannot be used now.
  final VoidCallback? onPressed;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return ColoredBox(
      color: selected ? c.selection : Colors.transparent,
      child: Row(
        children: <Widget>[
          Expanded(
            child: HdsPressable(
              key: rowKey,
              selected: selected,
              marker: true,
              radius: 0,
              padding: const EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.sm, HdsSpace.xs, HdsSpace.sm),
              onPressed: onPressed,
              child: Row(
                children: <Widget>[
                  Icon(icon, size: HdsSize.iconMd, color: iconColor ?? c.textMuted),
                  const SizedBox(width: HdsSpace.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.text.bodySmall?.copyWith(color: c.textMuted),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          ...actions,
          const SizedBox(width: HdsSpace.xs),
        ],
      ),
    );
  }
}

/// Which Python runs the notebooks. It is set up in the Python workspace.
class _PythonLine extends StatelessWidget {
  const _PythonLine({required this.controller});

  final NotebookController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final py = controller.python;
    final ready = controller.pythonReady;
    final problem = py?.problem ?? (py != null && !ready ? 'No Python is set up' : null);
    return Container(
      key: const ValueKey<String>('nb-python-status'),
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: HdsSpace.md,
        children: <Widget>[
          Tooltip(
            message: problem ?? py?.executable ?? '',
            child: StatusBadge(
              label: py == null
                  ? 'Checking Python'
                  : ready
                  ? 'Python ${py.version}'
                  : 'Python is not ready',
              tone: py == null
                  ? HdsTone.neutral
                  : ready
                  ? HdsTone.success
                  : HdsTone.warning,
              dot: true,
            ),
          ),
          TextButton(
            key: const ValueKey<String>('nb-python-manage'),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: HdsSpace.xs),
              textStyle: context.text.bodySmall?.copyWith(fontWeight: FontWeight.w500),
            ),
            onPressed: () => controller.app.setWorkspace(Workspace.python),
            child: const Text('Manage environments'),
          ),
        ],
      ),
    );
  }
}

// ---- editor -------------------------------------------------------------------------------

class _NoNotebook extends StatelessWidget {
  const _NoNotebook({required this.controller});

  final NotebookController controller;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    return EmptyState(
      icon: Icons.menu_book_outlined,
      title: ctl.notebooks.isEmpty ? 'No notebooks yet' : 'Open a notebook',
      message:
          'Notebooks mix Python, SQL and notes. Python runs in a local Jupyter kernel; SQL cells run in a warehouse. '
          'Files are standard .ipynb, so Jupyter can open them too.',
      actions: <Widget>[
        FilledButton(
          key: const ValueKey<String>('nb-new-empty'),
          onPressed: ctl.canNavigate ? () => _newNotebook(context, ctl) : null,
          child: const Text('New notebook'),
        ),
        OutlinedButton(onPressed: ctl.canNavigate ? () => _import(context, ctl) : null, child: const Text('Import…')),
      ],
    );
  }
}

class _Editor extends StatefulWidget {
  const _Editor({required this.controller});

  final NotebookController controller;

  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  late NotebookFind _find = NotebookFind(widget.controller);
  late NotebookKeys _cellKeys = NotebookKeys(widget.controller, onDelete: _delete, onRetype: _retype);

  /// Has the focus when nothing in the editor has it, so that its keys work.
  final FocusNode _area = FocusNode(debugLabel: 'notebook', skipTraversal: true);
  String? _path;

  NotebookController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _path = controller.path;
    _enter();
  }

  @override
  void didUpdateWidget(_Editor old) {
    super.didUpdateWidget(old);
    if (!identical(old.controller, controller)) {
      _find.dispose();
      _find = NotebookFind(controller);
      _cellKeys.dispose();
      _cellKeys = NotebookKeys(controller, onDelete: _delete, onRetype: _retype);
    }
    if (_path != controller.path) {
      _path = controller.path;
      _enter();
    }
  }

  /// A notebook was opened: the keys are for it, unless something is typed
  /// elsewhere or a dialog is open.
  void _enter() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && !_area.hasFocus && (ModalRoute.of(context)?.isCurrent ?? true)) {
      final now = FocusManager.instance.primaryFocus?.context;
      if (now?.findAncestorStateOfType<EditableTextState>() == null) {
        _area.requestFocus();
      }
    }
  });

  @override
  void dispose() {
    _find.dispose();
    _cellKeys.dispose();
    _area.dispose();
    super.dispose();
  }

  /// Deletes a cell and goes on at the one in its place. It can be brought
  /// back, but not the images attached to a note, which only the file has.
  Future<void> _delete(String id) async {
    final ctl = controller;
    final cell = ctl.cell(id);
    if (cell == null) {
      return;
    }
    if (cell.running) {
      ctl.app.notify('A running cell cannot be deleted. Stop it first.', isError: true);
      return;
    }
    if (!cell.runs && cell.source.contains('attachment:')) {
      final ok = await confirmAction(
        context,
        title: 'Delete this cell with its images?',
        message: 'The text of the cell can be brought back, but not the images attached to it.',
        confirm: 'Delete',
        destructive: true,
      );
      if (!ok || !mounted || !identical(ctl.cell(id), cell)) {
        return;
      }
    }
    final selected = ctl.selectedId == id;
    ctl.deleteCell(id);
    if (selected) {
      if (ctl.selectedId case final String next) {
        ctl.focusOutside(next);
      } else {
        _area.requestFocus();
      }
    }
  }

  /// Changes the type of a cell. Only notes have attached images: the file
  /// loses them when it is saved with the cell as code.
  Future<bool> _retype(String id, String type) async {
    final ctl = controller;
    final cell = ctl.cell(id);
    if (cell == null || cell.running) {
      return false;
    }
    if (!cell.runs && (type == 'code' || type == 'sql') && cell.source.contains('attachment:')) {
      final ok = await confirmAction(
        context,
        title: 'Make this cell code, without its images?',
        message: 'Only notes can have attached images. The text stays, but the images are removed from the notebook.',
        confirm: 'Change type',
        destructive: true,
      );
      if (!ok || !mounted || ctl.locked || !identical(ctl.cell(id), cell)) {
        return false;
      }
    }
    ctl.setCellType(id, type);
    return true;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    for (final MapEntry<ShortcutActivator, VoidCallback>(key: activator, value: action) in _keys().entries) {
      if (activator.accepts(event, HardwareKeyboard.instance)) {
        if (composingNow) {
          return KeyEventResult.skipRemainingHandlers;
        }
        action();
        return KeyEventResult.handled;
      }
    }
    if (!node.hasPrimaryFocus) {
      return KeyEventResult.ignored;
    }
    final cell = controller.cell(controller.selectedId ?? '');
    final ran = cell == null ? KeyEventResult.ignored : _cellKeys.run(cell, event);
    return ran == KeyEventResult.ignored ? _cellKeys.command(event) : ran;
  }

  Map<ShortcutActivator, VoidCallback> _keys() {
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    return <ShortcutActivator, VoidCallback>{
      SingleActivator(LogicalKeyboardKey.keyF, control: !mac, meta: mac): _find.show,
      if (mac)
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true, alt: true): () => _find.show(replace: true)
      else
        const SingleActivator(LogicalKeyboardKey.keyH, control: true): () => _find.show(replace: true),
      const SingleActivator(LogicalKeyboardKey.f3): () => _find.open ? _find.next() : _find.show(),
      const SingleActivator(LogicalKeyboardKey.f3, shift: true): () => _find.open ? _find.previous() : _find.show(),
    };
  }

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    final app = ctl.app;
    final numbers = app.layout.notebookLineNumbers;
    final c = context.hds;
    final canRun = ctl.trusted && ctl.busy == null;
    final kernelLive = ctl.kernel != null;
    final (String kLabel, HdsTone kTone) = switch (ctl.kernelState) {
      KernelState.none => ('No kernel', HdsTone.neutral),
      KernelState.starting => ('Starting', HdsTone.info),
      KernelState.idle => ('Idle', HdsTone.success),
      KernelState.busy => ('Busy', HdsTone.accent),
      KernelState.dead => ('Stopped', HdsTone.danger),
    };
    final (String saveLabel, Color saveColor) = switch (ctl.saveState) {
      SaveState.saved => ('Saved', c.textMuted),
      SaveState.dirty => ('Unsaved changes', c.textMuted),
      SaveState.saving => ('Saving…', c.textMuted),
      SaveState.failed => ('Not saved', c.danger),
      SaveState.conflict => ('Changed on disk', c.danger),
    };
    final name = ctl.path!.split('/').last.replaceAll(RegExp(r'\.ipynb$'), '');
    final title = <Widget>[
      const SizedBox(width: HdsSpace.sm),
      Icon(Icons.menu_book_outlined, size: HdsSize.iconMd, color: c.textMuted),
      const SizedBox(width: HdsSpace.md),
      Expanded(
        child: Text(
          name,
          key: const ValueKey<String>('nb-title'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: context.text.titleSmall,
        ),
      ),
      const SizedBox(width: HdsSpace.md),
    ];
    // Gives way before the toolbar runs out of room, for example with large text.
    Widget state(double width) => ConstrainedBox(
      constraints: BoxConstraints(maxWidth: width * 0.65),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Flexible(
            child: StatusBadge(key: const ValueKey<String>('nb-kernel-state'), label: kLabel, tone: kTone, dot: true),
          ),
          const SizedBox(width: HdsSpace.md),
          Flexible(
            child: Text(
              saveLabel,
              key: const ValueKey<String>('nb-save-state'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.bodySmall?.copyWith(color: saveColor),
            ),
          ),
          const SizedBox(width: HdsSpace.sm),
        ],
      ),
    );
    final actions = <Widget>[
      ToolbarIconButton(
        key: const ValueKey<String>('nb-run'),
        icon: Icons.play_arrow,
        tooltip: 'Run cell and go to the next (Shift+Enter)',
        onPressed: canRun && ctl.selectedId != null ? () => unawaited(ctl.runSelectedAndAdvance()) : null,
      ),
      ToolbarIconButton(
        key: const ValueKey<String>('nb-run-all'),
        icon: Icons.fast_forward,
        tooltip: 'Run all cells',
        onPressed: canRun ? () => unawaited(ctl.runAll()) : null,
      ),
      ToolbarIconButton(
        key: const ValueKey<String>('nb-interrupt'),
        icon: Icons.stop,
        tooltip: ctl.interruptUnsupported
            ? 'A Python cell cannot be stopped on Windows. Restart the kernel instead.'
            : ctl.runningSql
            ? 'Stop the SQL cell'
            : 'Stop the running cell',
        onPressed: ctl.canInterrupt ? () => unawaited(ctl.interrupt()) : null,
      ),
      ToolbarIconButton(
        key: const ValueKey<String>('nb-restart'),
        icon: Icons.restart_alt,
        tooltip: 'Restart kernel',
        onPressed: kernelLive && ctl.kernelState != KernelState.starting ? () => _restart(context) : null,
      ),
      ToolbarIconButton(
        key: const ValueKey<String>('nb-restart-run-all'),
        icon: Icons.replay_circle_filled,
        tooltip: 'Restart kernel and run all cells',
        onPressed: canRun && ctl.kernelState != KernelState.starting ? () => _restartAndRunAll(context) : null,
      ),
      ToolbarIconButton(
        key: const ValueKey<String>('nb-stop'),
        icon: Icons.power_settings_new,
        tooltip: 'Shut down kernel',
        onPressed: kernelLive && !ctl.running ? () => unawaited(ctl.stopKernel()) : null,
      ),
    ];
    List<Widget> choices(bool narrow) => <Widget>[
      _BarChoice(
        key: const ValueKey<String>('nb-environment'),
        narrow: narrow,
        tooltip: 'Python environment',
        none: 'Base Python',
        value: ctl.environment,
        values: <String>[for (final e in ctl.envs) e.name],
        missing: ctl.environmentMissing,
        onChanged: ctl.running ? null : (String? v) => unawaited(ctl.setEnvironment(v)),
      ),
      const SizedBox(width: HdsSpace.md),
      _BarChoice(
        key: const ValueKey<String>('nb-warehouse'),
        narrow: narrow,
        tooltip: 'Warehouse for SQL cells and hds calls',
        none: 'No warehouse',
        value: ctl.warehouse,
        values: ctl.warehouses,
        missing: ctl.warehouse != null && !ctl.warehouses.contains(ctl.warehouse),
        onChanged: ctl.setWarehouse,
      ),
    ];
    const kinds = <(String, String, String)>[
      ('nb-add-code', 'code', 'Python'),
      ('nb-add-sql', 'sql', 'SQL'),
      ('nb-add-markdown', 'markdown', 'Text'),
    ];
    final tools = <Widget>[
      ToolbarIconButton(
        key: const ValueKey<String>('nb-clear'),
        icon: Icons.clear_all,
        tooltip: 'Clear all outputs',
        onPressed: ctl.running ? null : ctl.clearOutputs,
      ),
      ToolbarIconButton(
        key: const ValueKey<String>('nb-params'),
        icon: Icons.data_object,
        tooltip: 'Parameters (hds.params())',
        onPressed: () => _params(context),
      ),
      ToolbarIconButton(
        key: const ValueKey<String>('nb-line-numbers'),
        icon: Icons.format_list_numbered,
        tooltip: numbers ? 'Hide line numbers' : 'Show line numbers',
        active: numbers,
        onPressed: () => app.updateLayout(app.layout.copyWith(notebookLineNumbers: !numbers)),
      ),
      ToolbarIconButton(
        key: const ValueKey<String>('nb-find'),
        icon: Icons.search,
        tooltip: defaultTargetPlatform == TargetPlatform.macOS ? 'Find and replace (Cmd+F)' : 'Find and replace (Ctrl+F)',
        onPressed: _find.show,
      ),
    ];
    Widget editor(double width) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // Large text needs more room for one line.
        if (width >= max(900, MediaQuery.textScalerOf(context).scale(560))) ...<Widget>[
          HdsToolbar(
            children: <Widget>[...title, ...choices(false), const ToolbarSeparator(), state(width), const ToolbarSeparator(), ...actions],
          ),
          HdsToolbar(
            children: <Widget>[
              for (final (String key, String type, String label) in kinds)
                Tooltip(
                  message: 'Add a $label cell',
                  child: TextButton.icon(
                    key: ValueKey<String>(key),
                    onPressed: () => ctl.addCell(type),
                    icon: const Icon(Icons.add, size: HdsSize.iconMd),
                    label: Text(label),
                  ),
                ),
              const ToolbarSeparator(),
              ...tools,
            ],
          ),
        ] else ...<Widget>[
          HdsToolbar(children: <Widget>[...title, state(width)]),
          // Wraps, so that everything stays visible.
          Container(
            constraints: const BoxConstraints(minHeight: HdsSize.toolbarHeight),
            padding: const EdgeInsets.symmetric(horizontal: HdsSpace.sm, vertical: HdsSpace.xs),
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(
              color: c.panel,
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Wrap(
              spacing: HdsSpace.lg,
              runSpacing: HdsSpace.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Row(mainAxisSize: MainAxisSize.min, children: actions),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    MenuAnchor(
                      menuChildren: <Widget>[
                        for (final (String key, String type, String label) in kinds)
                          MenuItemButton(key: ValueKey<String>(key), onPressed: () => ctl.addCell(type), child: Text('$label cell')),
                      ],
                      builder: (BuildContext context, MenuController menu, _) => TextButton.icon(
                        key: const ValueKey<String>('nb-add'),
                        onPressed: () => menu.isOpen ? menu.close() : menu.open(),
                        icon: const Icon(Icons.add, size: HdsSize.iconMd),
                        label: const Text('Add'),
                      ),
                    ),
                    ...tools,
                  ],
                ),
                Row(mainAxisSize: MainAxisSize.min, children: choices(true)),
              ],
            ),
          ),
        ],
        if (ctl.busy != null || ctl.kernelState == KernelState.starting) const HdsActivityBar() else const SizedBox(height: 2),
        if (ctl.conflict)
          _ConflictBanner(controller: ctl)
        else ...<Widget>[if (ctl.saveProblem != null) _SaveProblemBanner(controller: ctl), if (!ctl.trusted) _TrustBanner(controller: ctl)],
        if (ctl.runOutputs.isNotEmpty)
          Container(
            key: const ValueKey<String>('nb-run-outputs'),
            padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.xs),
            color: c.panelAlt,
            child: Text(
              'hds.output: ${ctl.runOutputs.entries.map((MapEntry<String, Object?> e) => '${e.key}=${e.value}').join(', ')}',
              style: context.mono,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        NotebookFindBar(find: _find),
        Expanded(
          child: NotebookCells(controller: ctl, find: _find, keys: _cellKeys, lineNumbers: numbers),
        ),
        if (ctl.deletedShown) _DeletedBar(controller: ctl),
      ],
    );
    return AbsorbPointer(
      absorbing: ctl.locked,
      child: ExcludeFocus(
        excluding: ctl.locked,
        child: Focus(
          focusNode: _area,
          includeSemantics: false,
          onKeyEvent: _onKey,
          child: LayoutBuilder(builder: (BuildContext context, BoxConstraints box) => editor(box.maxWidth)),
        ),
      ),
    );
  }

  Future<void> _restart(BuildContext context) async {
    final ok = await confirmAction(
      context,
      title: 'Restart the kernel?',
      message: 'Every variable and import is lost. Outputs stay in the notebook.',
      confirm: 'Restart',
    );
    if (ok) {
      await controller.restart();
    }
  }

  Future<void> _restartAndRunAll(BuildContext context) async {
    final live = controller.kernel != null && controller.kernelState != KernelState.dead;
    final ok =
        !live ||
        await confirmAction(
          context,
          title: 'Restart the kernel and run all cells?',
          message: 'Every variable and import is lost. A cell that is running is stopped, and then every cell runs again in order.',
          confirm: 'Restart and run all',
        );
    if (ok) {
      await controller.restartAndRunAll();
    }
  }

  Future<void> _params(BuildContext context) => showDialog<void>(
    context: context,
    builder: (_) => _ParamsDialog(controller: controller),
  );
}

/// A choice in the notebook's toolbar, with names of any length.
class _BarChoice extends StatelessWidget {
  const _BarChoice({
    super.key,
    required this.narrow,
    required this.tooltip,
    required this.none,
    required this.value,
    required this.values,
    required this.missing,
    required this.onChanged,
  });

  final bool narrow;
  final String tooltip;

  /// What no choice is called.
  final String none;
  final String? value;
  final List<String> values;

  /// Whether [value] names something that is not there.
  final bool missing;
  final ValueChanged<String?>? onChanged;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: narrow ? 140 : 180,
    child: Tooltip(
      message: tooltip,
      child: DropdownButton<String?>(
        value: value,
        isDense: true,
        isExpanded: true,
        underline: const SizedBox.shrink(),
        items: <DropdownMenuItem<String?>>[
          DropdownMenuItem<String?>(child: Text(none, overflow: TextOverflow.ellipsis)),
          if (value != null && !values.contains(value))
            DropdownMenuItem<String?>(
              value: value,
              child: Text(missing ? '$value (not found)' : value!, overflow: TextOverflow.ellipsis),
            ),
          for (final v in values)
            DropdownMenuItem<String?>(
              value: v,
              child: Text(v, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: onChanged,
      ),
    ),
  );
}

class _ParamsDialog extends StatefulWidget {
  const _ParamsDialog({required this.controller});

  final NotebookController controller;

  @override
  State<_ParamsDialog> createState() => _ParamsDialogState();
}

class _ParamsDialogState extends State<_ParamsDialog> {
  late final TextEditingController _text = TextEditingController(text: widget.controller.parametersJson);
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Notebook parameters',
    width: HdsSize.dialogLg,
    content: HdsField(
      label: 'Values',
      helper: 'A JSON object that hds.params() returns.',
      error: _error,
      child: TextField(key: const ValueKey<String>('nb-params-json'), controller: _text, maxLines: 8, style: context.mono),
    ),
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        key: const ValueKey<String>('nb-params-save'),
        onPressed: () {
          final e = widget.controller.setParameters(_text.text);
          if (e == null) {
            Navigator.pop(context);
          } else {
            setState(() => _error = e);
          }
        },
        child: const Text('Save'),
      ),
    ],
  );
}

/// The notebook could not be saved: why, and what can be done with the edits.
/// The notebook stays open and editable meanwhile.
class _SaveProblemBanner extends StatelessWidget {
  const _SaveProblemBanner({required this.controller});

  final NotebookController controller;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    final c = context.hds;
    final can = ctl.canResolve;
    final next = !ctl.leaving
        ? 'Your changes are still here, and saving is tried again.'
        : 'It stays open until you choose what happens to your changes.';
    return Container(
      key: const ValueKey<String>('nb-save-problem'),
      color: c.danger.withValues(alpha: 0.12),
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.error_outline, color: c.danger, size: HdsSize.iconLg),
              const SizedBox(width: HdsSpace.md),
              Expanded(child: Text('This notebook is not saved: ${ctl.saveProblem}\n$next', maxLines: 5, overflow: TextOverflow.ellipsis)),
            ],
          ),
          const SizedBox(height: HdsSpace.sm),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: HdsSpace.sm,
            runSpacing: HdsSpace.xs,
            children: <Widget>[
              if (ctl.leaving)
                TextButton(key: const ValueKey<String>('nb-save-stay'), onPressed: ctl.stay, child: const Text('Keep editing')),
              TextButton(
                key: const ValueKey<String>('nb-save-discard'),
                onPressed: can ? () => unawaited(ctl.discardChanges()) : null,
                child: const Text('Discard changes'),
              ),
              OutlinedButton(
                key: const ValueKey<String>('nb-save-copy'),
                onPressed: can ? () => unawaited(ctl.saveCopy()) : null,
                child: const Text('Save a copy'),
              ),
              FilledButton(
                key: const ValueKey<String>('nb-save-retry'),
                onPressed: can ? () => unawaited(ctl.retrySave()) : null,
                child: const Text('Retry'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Something else changed the notebook's file. The choices, and what each of
/// them keeps, are in the dialog.
class _ConflictBanner extends StatelessWidget {
  const _ConflictBanner({required this.controller});

  final NotebookController controller;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    final c = context.hds;
    return Container(
      key: const ValueKey<String>('nb-conflict-banner'),
      color: c.danger.withValues(alpha: 0.12),
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm),
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, color: c.danger, size: HdsSize.iconLg),
          const SizedBox(width: HdsSpace.md),
          Expanded(
            child: Text(
              'Something else changed this notebook on disk. '
              '${ctl.dirty ? 'Your changes are still here, but are not saved until you choose which version to keep.' : 'What you see here is the earlier version.'}',
            ),
          ),
          const SizedBox(width: HdsSpace.md),
          FilledButton(
            key: const ValueKey<String>('nb-conflict-choose'),
            onPressed: () => unawaited(showNotebookConflict(context, ctl)),
            child: const Text('Choose…'),
          ),
        ],
      ),
    );
  }
}

/// Says that a cell was deleted, and brings it back.
class _DeletedBar extends StatelessWidget {
  const _DeletedBar({required this.controller});

  final NotebookController controller;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    final c = context.hds;
    final n = ctl.deletedCount;
    final first = ctl.lastDeleted!.source.trim().split('\n').first;
    return Container(
      key: const ValueKey<String>('nb-deleted'),
      decoration: BoxDecoration(
        color: c.panelAlt,
        border: Border(top: BorderSide(color: c.border)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.xs),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Text.rich(
                TextSpan(
                  text: n == 1 ? 'Cell deleted' : '$n cells deleted',
                  children: <InlineSpan>[
                    TextSpan(
                      text: '  $first',
                      style: context.mono.copyWith(color: c.textMuted),
                    ),
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          const SizedBox(width: HdsSpace.md),
          Tooltip(
            message: n == 1 ? 'Bring the cell back' : 'Bring back the cell deleted last',
            child: TextButton(key: const ValueKey<String>('nb-undo-delete'), onPressed: ctl.undoDelete, child: const Text('Undo')),
          ),
          ToolbarIconButton(
            key: const ValueKey<String>('nb-deleted-close'),
            icon: Icons.close,
            tooltip: 'Dismiss',
            onPressed: ctl.dismissDeleted,
          ),
        ],
      ),
    );
  }
}

class _TrustBanner extends StatelessWidget {
  const _TrustBanner({required this.controller});

  final NotebookController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      key: const ValueKey<String>('nb-trust-banner'),
      color: c.warning.withValues(alpha: 0.12),
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm),
      child: Row(
        children: <Widget>[
          Icon(Icons.shield_outlined, color: c.warning, size: HdsSize.iconLg),
          const SizedBox(width: HdsSpace.md),
          const Expanded(
            child: Text(
              'This notebook was not made in this app, or was changed outside it. Its code cannot run until you have read it '
              'and trust it. Outputs are shown, but HTML and scripts in them never run.',
            ),
          ),
          const SizedBox(width: HdsSpace.md),
          FilledButton(
            key: const ValueKey<String>('nb-trust'),
            onPressed: controller.busy == null ? () => _trust(context) : null,
            child: const Text('Trust…'),
          ),
        ],
      ),
    );
  }

  Future<void> _trust(BuildContext context) async {
    final code = controller.cells.where((NbCell c) => c.runs).length;
    final wh = controller.warehouse;
    final env = controller.environment;
    // Where the code reads and writes by default, and what runs it, are part
    // of what is trusted.
    final uses = <String>[if (wh != null) 'the warehouse "$wh" by default', if (env != null) 'the Python environment "$env"'];
    final ok = await confirmAction(
      context,
      title: 'Trust this notebook?',
      message:
          'Its $code code and SQL cells will be able to run with your permissions: read and change files, use the warehouse, '
          'and open network connections.${uses.isEmpty ? '' : ' It uses ${uses.join(' and ')}.'} '
          'Trust it only if you have read the code and know where it came from.',
      confirm: 'Trust',
    );
    if (ok) {
      await controller.trust();
      if (context.mounted && controller.conflict) {
        await showNotebookConflict(context, controller);
      }
    }
  }
}
