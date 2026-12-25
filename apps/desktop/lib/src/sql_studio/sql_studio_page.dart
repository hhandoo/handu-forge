import 'dart:async';
import 'dart:ui' show SemanticsRole;

import 'package:data_grid/data_grid.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/scope.dart';
import '../connections/connection_dialogs.dart' show askText, confirmAction;
import '../engine/engine.dart';
import '../explorer/export_flow.dart';
import 'sql_code_editor.dart';
import 'sql_studio_controller.dart';

/// SQL Studio: a multi-tab SQL editor against Local DuckDB or any open
/// connection, with per-statement results, plans, formatting, completion,
/// and the project's history and saved queries.
class SqlStudioPage extends StatefulWidget {
  const SqlStudioPage({super.key});

  @override
  State<SqlStudioPage> createState() => _SqlStudioPageState();
}

class _SqlStudioPageState extends State<SqlStudioPage> {
  bool _loaded = false;
  SqlStudioController? _ctl;

  Future<bool> _confirm(String title, String message) async {
    if (!mounted) {
      return false;
    }
    return confirmAction(context, title: title, message: message, confirm: 'Run');
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_loaded) {
      _loaded = true;
      _ctl = AppScope.of(context).sqlStudio..confirmChanges = _confirm;
      unawaited(_ctl!.loadLibrary());
    }
  }

  @override
  void dispose() {
    if (_ctl?.confirmChanges == _confirm) {
      _ctl!.confirmChanges = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final ctl = scope.sqlStudio;
    final app = scope.app;
    return ListenableBuilder(
      listenable: ctl,
      builder: (BuildContext context, _) => ResizableSplit(
        initialExtent: app.layout.sqlLibraryWidth,
        onExtentChanged: (double w) => app.updateLayout(app.layout.copyWith(sqlLibraryWidth: w)),
        minFirst: 180,
        minSecond: 360,
        first: _Library(ctl: ctl),
        second: _Editors(ctl: ctl),
      ),
    );
  }
}

// ---- editors -------------------------------------------------------------------

class _Editors extends StatelessWidget {
  const _Editors({required this.ctl});

  final SqlStudioController ctl;

  @override
  Widget build(BuildContext context) {
    final tab = ctl.active;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _TabStrip(ctl: ctl),
        Expanded(
          child: tab == null
              ? EmptyState(
                  icon: Icons.code,
                  title: 'No query open',
                  message:
                      'Write SQL against Local DuckDB (files on this computer) or an open connection. '
                      'Statements run one by one, each with its own result.',
                  actions: <Widget>[
                    FilledButton.icon(onPressed: () => ctl.newTab(), icon: const Icon(Icons.add), label: const Text('New query')),
                  ],
                )
              : _TabView(key: ValueKey<String>(tab.id), ctl: ctl, tab: tab),
        ),
      ],
    );
  }
}

/// Close a tab, asking first when it has unsaved text.
Future<void> closeSqlTab(BuildContext context, SqlStudioController ctl, SqlStudioTab t) async {
  if (t.dirty) {
    final ok = await confirmAction(
      context,
      title: 'Close "${t.title}"?',
      message: t.savedQueryId == null
          ? 'This query is not saved. Its text will be lost.'
          : 'Changes since the query was last saved will be lost.',
      confirm: 'Close',
    );
    if (!ok || !context.mounted) {
      return;
    }
  }
  await ctl.closeTab(t);
}

/// Close several tabs, asking once when any of them has unsaved text.
Future<void> closeSqlTabs(BuildContext context, SqlStudioController ctl, List<SqlStudioTab> close) async {
  if (close.isEmpty) {
    return;
  }
  final unsaved = close.where((SqlStudioTab t) => t.dirty).length;
  if (unsaved > 0) {
    final ok = await confirmAction(
      context,
      title: 'Close ${close.length} tab${close.length == 1 ? '' : 's'}?',
      message: unsaved == 1
          ? 'One of them has unsaved text, which will be lost.'
          : '$unsaved of them have unsaved text, which will be lost.',
      confirm: 'Close',
    );
    if (!ok || !context.mounted) {
      return;
    }
  }
  for (final t in close) {
    await ctl.closeTab(t);
  }
}

class _TabStrip extends StatelessWidget {
  const _TabStrip({required this.ctl});

  final SqlStudioController ctl;

  @override
  Widget build(BuildContext context) {
    final tabs = ctl.tabs;
    return DocumentTabStrip(
      tabs: <DocumentTab>[
        for (final t in tabs)
          DocumentTab(
            id: t.id,
            title: t.title,
            icon: t.target is LocalTarget ? Icons.memory : Icons.storage_outlined,
            tooltip: '${t.title}\nRuns on ${t.targetLabel}',
            dirty: t.dirty,
            busy: t.running,
          ),
      ],
      activeIndex: ctl.active == null ? -1 : tabs.indexOf(ctl.active!),
      onActivate: (int i) => ctl.activate(tabs[i]),
      onClose: (int i) => unawaited(closeSqlTab(context, ctl, tabs[i])),
      onCloseOthers: (int i) => unawaited(
        closeSqlTabs(context, ctl, <SqlStudioTab>[
          for (final t in tabs)
            if (!identical(t, tabs[i])) t,
        ]),
      ),
      onCloseToRight: (int i) => unawaited(closeSqlTabs(context, ctl, tabs.sublist(i + 1))),
      onCloseAll: () => unawaited(closeSqlTabs(context, ctl, tabs.toList())),
      onReorder: ctl.moveTab,
      trailing: <Widget>[
        ToolbarIconButton(icon: Icons.add, tooltip: 'New query', onPressed: () => ctl.newTab()),
        const SizedBox(width: HdsSpace.xs),
      ],
    );
  }
}

class _TabView extends StatefulWidget {
  const _TabView({super.key, required this.ctl, required this.tab});

  final SqlStudioController ctl;
  final SqlStudioTab tab;

  @override
  State<_TabView> createState() => _TabViewState();
}

class _TabViewState extends State<_TabView> {
  final GlobalKey<SqlCodeEditorState> _editorKey = GlobalKey<SqlCodeEditorState>();

  SqlStudioTab get tab => widget.tab;

  Future<void> _save() async {
    final ctl = widget.ctl;
    if (!ctl.hasProject) {
      ctl.app.notify('Open or create a project to save queries.', isError: true);
      return;
    }
    if (tab.editor.text.trim().isEmpty) {
      return;
    }
    if (tab.savedQueryId != null) {
      await ctl.saveChanges(tab);
      return;
    }
    await _saveAs();
  }

  Future<void> _saveAs() async {
    final ctl = widget.ctl;
    if (!ctl.hasProject || tab.editor.text.trim().isEmpty) {
      return;
    }
    final name = await askText(context, title: 'Save query', initial: tab.savedQueryId == null ? '' : tab.title, confirm: 'Save');
    if (name == null || name.trim().isEmpty || !mounted) {
      return;
    }
    await ctl.saveAs(tab, name);
  }

  Future<void> _export(ExportFormatDto f) => runExport(context, baseName: 'query-result', format: f, attempt: tab.export);

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return ListenableBuilder(
      listenable: tab,
      builder: (BuildContext context, _) {
        final unavailable = tab.unavailableReason;
        final shortcuts = <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.enter, control: true): () => unawaited(tab.run()),
          const SingleActivator(LogicalKeyboardKey.enter, meta: true): () => unawaited(tab.run()),
          const SingleActivator(LogicalKeyboardKey.enter, control: true, shift: true): () => unawaited(tab.run(RunScope.script)),
          const SingleActivator(LogicalKeyboardKey.enter, meta: true, shift: true): () => unawaited(tab.run(RunScope.script)),
          const SingleActivator(LogicalKeyboardKey.keyE, control: true): () => unawaited(tab.explain()),
          const SingleActivator(LogicalKeyboardKey.keyE, meta: true): () => unawaited(tab.explain()),
          const SingleActivator(LogicalKeyboardKey.keyF, control: true, shift: true): tab.format,
          const SingleActivator(LogicalKeyboardKey.keyF, meta: true, shift: true): tab.format,
          const SingleActivator(LogicalKeyboardKey.keyS, control: true): () => unawaited(_save()),
          const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () => unawaited(_save()),
          const SingleActivator(LogicalKeyboardKey.escape): () => unawaited(tab.cancel()),
        };
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _Toolbar(ctl: widget.ctl, tab: tab, onSave: _save, onSaveAs: _saveAs, onExport: _export),
            if (unavailable != null)
              Container(
                color: HdsTone.warning.tint(c),
                padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md, vertical: HdsSpace.xs),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.link_off, size: HdsSize.iconMd, color: c.warning),
                    const SizedBox(width: HdsSpace.sm),
                    Expanded(child: Text(unavailable, style: context.text.bodySmall)),
                    TextButton(onPressed: () => widget.ctl.app.setWorkspace(Workspace.connections), child: const Text('Open connections')),
                  ],
                ),
              ),
            Expanded(
              child: ResizableSplit(
                axis: Axis.vertical,
                initialExtent: 240,
                minFirst: 80,
                minSecond: 120,
                first: CallbackShortcuts(
                  bindings: shortcuts,
                  child: ColoredBox(
                    color: c.canvas,
                    child: SqlCodeEditor(
                      key: _editorKey,
                      tab: tab,
                      hintText: tab.target is LocalTarget
                          ? "-- DuckDB SQL over local files, e.g. SELECT * FROM 'data.csv'"
                          : '-- SQL for ${tab.targetLabel}',
                    ),
                  ),
                ),
                second: _Results(tab: tab),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The commands of a tab. A narrow toolbar shows icons only, and a very
/// narrow one keeps what a run needs and has the rest in a menu.
class _Toolbar extends StatelessWidget {
  const _Toolbar({required this.ctl, required this.tab, required this.onSave, required this.onSaveAs, required this.onExport});

  /// From here buttons have their labels.
  static const double _labelled = 900;

  /// From here every command has its own button.
  static const double _full = 720;

  final SqlStudioController ctl;
  final SqlStudioTab tab;
  final Future<void> Function() onSave;
  final Future<void> Function() onSaveAs;
  final Future<void> Function(ExportFormatDto) onExport;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (BuildContext context, BoxConstraints box) =>
        HdsToolbar(children: box.maxWidth >= _full ? _wide(context, labels: box.maxWidth >= _labelled) : _narrow(context)),
  );

  bool get _canRun => !tab.running && tab.unavailableReason == null;
  VoidCallback? get _run => _canRun ? () => unawaited(tab.run()) : null;
  VoidCallback? get _runAll => _canRun ? () => unawaited(tab.run(RunScope.script)) : null;
  VoidCallback? get _explain => _canRun && tab.canExplain ? () => unawaited(tab.explain()) : null;
  VoidCallback? get _save => ctl.hasProject ? () => unawaited(onSave()) : null;
  VoidCallback? get _saveAs => ctl.hasProject ? () => unawaited(onSaveAs()) : null;

  static bool _isMac(BuildContext context) => Theme.of(context).platform == TargetPlatform.macOS;
  static String _mod(BuildContext context) => _isMac(context) ? '⌘' : 'Ctrl';

  Widget _runButton(BuildContext context, {required bool labels}) => ToolbarButton(
    icon: Icons.play_arrow,
    label: 'Run',
    showLabel: labels,
    primary: true,
    tooltip: 'Run statement at cursor or selection (${_mod(context)}+Enter)',
    onPressed: _run,
  );

  Widget _stopButton(BuildContext context) => ToolbarIconButton(
    icon: Icons.stop,
    tooltip: 'Cancel (Esc)',
    color: context.hds.danger,
    onPressed: tab.running ? () => unawaited(tab.cancel()) : null,
  );

  Widget _exportButton() => ExportMenuButton(
    formats: tab.exportFormats,
    enabled: tab.exportableSql != null,
    busy: tab.exporting,
    onCancel: tab.cancelExport,
    tooltip: tab.exportableSql == null
        ? (tab.resultsFromElsewhere
              ? 'These results came from another connection or an earlier session. Run the query again to export it.'
              : 'Run a query that returns rows to export it')
        : tab.target is LocalTarget
        ? 'Export the full result of this statement (ignores the row limit)'
        : 'Export the full result: runs this query again on the connection, without the row limit',
    onSelected: (ExportFormatDto f) => unawaited(onExport(f)),
  );

  List<Widget> _readOnlyBadge() => <Widget>[
    if (tab.session?.readOnly ?? false) ...const <Widget>[
      SizedBox(width: HdsSpace.sm),
      StatusBadge(label: 'Read-only', tone: HdsTone.warning),
    ],
  ];

  List<Widget> _wide(BuildContext context, {required bool labels}) {
    final c = context.hds;
    final mod = _mod(context);
    return <Widget>[
      SizedBox(
        width: 170,
        child: _TargetPicker(ctl: ctl, tab: tab),
      ),
      const ToolbarSeparator(),
      _runButton(context, labels: labels),
      const SizedBox(width: HdsSpace.xs),
      ToolbarButton(
        icon: Icons.fast_forward,
        label: 'Run all',
        showLabel: labels,
        tooltip: 'Run all statements ($mod+Shift+Enter)',
        onPressed: _runAll,
      ),
      ToolbarButton(
        icon: Icons.account_tree_outlined,
        label: 'Explain',
        showLabel: labels,
        tooltip: tab.canExplain
            ? 'Show plan (EXPLAIN, $mod+E). Nothing is executed.'
            : 'SQL Studio cannot show plans of ${tab.driverLabel}',
        onPressed: _explain,
      ),
      _stopButton(context),
      const ToolbarSeparator(),
      ToolbarIconButton(icon: Icons.format_align_left, tooltip: 'Format ($mod+Shift+F)', onPressed: tab.format),
      ToolbarIconButton(
        icon: Icons.save_outlined,
        tooltip: ctl.hasProject
            ? (tab.savedQueryId == null ? 'Save to project ($mod+S)' : 'Save changes ($mod+S)')
            : 'Open or create a project to save queries',
        onPressed: _save,
      ),
      if (tab.savedQueryId != null)
        ToolbarIconButton(icon: Icons.bookmark_add_outlined, tooltip: 'Save as a new query', onPressed: _saveAs),
      _exportButton(),
      const ToolbarSeparator(),
      Tooltip(
        message: 'Most rows each result keeps',
        child: DropdownButton<int>(
          value: tab.maxRows,
          isDense: true,
          underline: const SizedBox.shrink(),
          style: context.text.bodySmall,
          items: <DropdownMenuItem<int>>[
            for (final v in sqlRowLimits) DropdownMenuItem<int>(value: v, child: Text('${formatCount(v)} rows')),
          ],
          onChanged: (int? v) => tab.setMaxRows(v ?? 10000),
        ),
      ),
      const SizedBox(width: HdsSpace.sm),
      Expanded(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: <Widget>[
            if (tab.placeLabel case final String place)
              Flexible(
                child: Text(
                  place,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.bodySmall?.copyWith(color: c.textMuted),
                ),
              ),
            ..._readOnlyBadge(),
          ],
        ),
      ),
    ];
  }

  List<Widget> _narrow(BuildContext context) {
    final mac = _isMac(context);
    SingleActivator keys(LogicalKeyboardKey key, {bool shift = false}) => SingleActivator(key, control: !mac, meta: mac, shift: shift);
    return <Widget>[
      Expanded(
        child: _TargetPicker(ctl: ctl, tab: tab),
      ),
      ..._readOnlyBadge(),
      const ToolbarSeparator(),
      _runButton(context, labels: false),
      const SizedBox(width: HdsSpace.xs),
      _stopButton(context),
      _exportButton(),
      MenuAnchor(
        menuChildren: <Widget>[
          MenuItemButton(shortcut: keys(LogicalKeyboardKey.enter, shift: true), onPressed: _runAll, child: const Text('Run all')),
          MenuItemButton(shortcut: keys(LogicalKeyboardKey.keyE), onPressed: _explain, child: const Text('Explain')),
          MenuItemButton(shortcut: keys(LogicalKeyboardKey.keyF, shift: true), onPressed: tab.format, child: const Text('Format')),
          const Divider(height: 1),
          MenuItemButton(
            shortcut: keys(LogicalKeyboardKey.keyS),
            onPressed: _save,
            child: Text(tab.savedQueryId == null ? 'Save to project' : 'Save changes'),
          ),
          if (tab.savedQueryId != null) MenuItemButton(onPressed: _saveAs, child: const Text('Save as a new query…')),
          const Divider(height: 1),
          SubmenuButton(
            menuChildren: <Widget>[
              for (final v in sqlRowLimits)
                RadioMenuButton<int>(
                  value: v,
                  groupValue: tab.maxRows,
                  onChanged: (int? v) => tab.setMaxRows(v ?? 10000),
                  child: Text('${formatCount(v)} rows'),
                ),
            ],
            child: const Text('Row limit'),
          ),
        ],
        builder: (BuildContext context, MenuController m, _) =>
            ToolbarIconButton(icon: Icons.more_horiz, tooltip: 'More commands', onPressed: () => m.isOpen ? m.close() : m.open()),
      ),
    ];
  }
}

class _TargetPicker extends StatelessWidget {
  const _TargetPicker({required this.ctl, required this.tab});

  final SqlStudioController ctl;
  final SqlStudioTab tab;

  String _label(SqlTarget t) => switch (t) {
    LocalTarget() => 'Local DuckDB',
    ConnectionTarget(:final profileId) => ctl.connections.profile(profileId)?.name ?? 'Deleted connection',
  };

  @override
  Widget build(BuildContext context) {
    final targets = ctl.targets;
    final current = tab.target;
    final all = <SqlTarget>[...targets, if (!targets.contains(current)) current];
    final place = tab.placeLabel;
    return Tooltip(
      message: 'Where this tab runs${place == null ? '' : ': $place'}. Open more connections in Connections.',
      child: DropdownButton<SqlTarget>(
        key: const ValueKey<String>('sql-target'),
        value: current,
        isDense: true,
        isExpanded: true,
        underline: const SizedBox.shrink(),
        style: context.text.bodySmall,
        items: <DropdownMenuItem<SqlTarget>>[
          for (final t in all)
            DropdownMenuItem<SqlTarget>(
              value: t,
              enabled: targets.contains(t),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(t is LocalTarget ? Icons.memory : Icons.storage_outlined, size: HdsSize.iconSm),
                  const SizedBox(width: HdsSpace.sm),
                  Flexible(
                    child: Text(targets.contains(t) ? _label(t) : '${_label(t)} (not open)', maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ],
              ),
            ),
        ],
        onChanged: tab.running ? null : (SqlTarget? t) => t == null ? null : tab.setTarget(t),
      ),
    );
  }
}

// ---- results -------------------------------------------------------------------

class _Results extends StatelessWidget {
  const _Results({required this.tab});

  final SqlStudioTab tab;

  @override
  Widget build(BuildContext context) {
    final isMac = Theme.of(context).platform == TargetPlatform.macOS;
    if (tab.runs.isEmpty) {
      return EmptyState(
        icon: Icons.play_arrow_outlined,
        title: 'No results yet',
        message:
            '${isMac ? '⌘' : 'Ctrl'}+Enter runs the statement at the cursor (or the selection); '
            '${isMac ? '⌘' : 'Ctrl'}+Shift+Enter runs them all. Each statement gets its own result.',
      );
    }
    final run = tab.currentRun!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (tab.runs.length > 1) _RunTabs(tab: tab),
        Expanded(
          child: _RunBody(tab: tab, run: run),
        ),
        _RunInfo(tab: tab, run: run),
      ],
    );
  }
}

/// One tab for each statement of a run. Tab reaches the one shown; the arrow
/// keys, Home and End switch. All tabs are equally wide, so that the one
/// shown can be scrolled to without building the others.
class _RunTabs extends StatefulWidget {
  const _RunTabs({required this.tab});

  final SqlStudioTab tab;

  @override
  State<_RunTabs> createState() => _RunTabsState();
}

class _RunTabsState extends State<_RunTabs> {
  static const double _width = 176;

  final ScrollController _scroll = ScrollController();
  final List<FocusNode> _nodes = <FocusNode>[];
  int? _shown;

  @override
  void dispose() {
    _scroll.dispose();
    for (final n in _nodes) {
      n.dispose();
    }
    super.dispose();
  }

  void _syncNodes() {
    while (_nodes.length < widget.tab.runs.length) {
      _nodes.add(FocusNode(debugLabel: 'result ${_nodes.length + 1}'));
    }
    while (_nodes.length > widget.tab.runs.length) {
      final node = _nodes.removeLast();
      // The tab that uses it is only taken out of the tree after this build.
      WidgetsBinding.instance.addPostFrameCallback((_) => node.dispose());
    }
    for (var i = 0; i < _nodes.length; i++) {
      _nodes[i].skipTraversal = i != widget.tab.activeRun;
    }
  }

  /// Brings the tab of the result shown into view, when it changed.
  void _reveal() {
    if (_shown == widget.tab.activeRun) {
      return;
    }
    _shown = widget.tab.activeRun;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) {
        return;
      }
      final p = _scroll.position;
      final start = widget.tab.activeRun * _width;
      final least = start + _width - p.viewportDimension;
      if (start < p.pixels) {
        _scroll.jumpTo(start);
      } else if (least > p.pixels) {
        _scroll.jumpTo(least.clamp(0, start));
      }
    });
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final last = widget.tab.runs.length - 1;
    final from = widget.tab.activeRun;
    final to = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => from - 1,
      LogicalKeyboardKey.arrowRight => from + 1,
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => last,
      _ => null,
    };
    if (to == null) {
      return KeyEventResult.ignored;
    }
    if (to >= 0 && to <= last && to != from) {
      widget.tab.selectRun(to);
      // One frame scrolls to the tab, the next one has built it.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        WidgetsBinding.instance
          ..addPostFrameCallback((_) {
            if (mounted && widget.tab.activeRun < _nodes.length) {
              _nodes[widget.tab.activeRun].requestFocus();
            }
          })
          ..scheduleFrame();
      });
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final tab = widget.tab;
    _syncNodes();
    _reveal();
    return Container(
      height: HdsSize.headerHeight,
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _onKey,
        child: ListView.builder(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          itemExtent: _width,
          itemCount: tab.runs.length,
          itemBuilder: (BuildContext context, int i) =>
              _RunTab(index: i, run: tab.runs[i], active: i == tab.activeRun, focusNode: _nodes[i], onTap: () => tab.selectRun(i)),
        ),
      ),
    );
  }
}

String _statusWord(StatementStatus s) => switch (s) {
  StatementStatus.pending => 'waiting',
  StatementStatus.running => 'running',
  StatementStatus.ok => 'succeeded',
  StatementStatus.error => 'failed',
  StatementStatus.cancelled => 'canceled',
  StatementStatus.skipped => 'not run',
};

IconData _statusIcon(StatementStatus s) => switch (s) {
  StatementStatus.pending => Icons.schedule,
  StatementStatus.running => Icons.sync,
  StatementStatus.ok => Icons.check_circle_outline,
  StatementStatus.error => Icons.error_outline,
  StatementStatus.cancelled => Icons.stop_circle_outlined,
  StatementStatus.skipped => Icons.remove_circle_outline,
};

class _RunTab extends StatelessWidget {
  const _RunTab({required this.index, required this.run, required this.active, required this.focusNode, required this.onTap});

  final int index;
  final StatementRun run;
  final bool active;
  final FocusNode focusNode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final color = switch (run.status) {
      StatementStatus.ok => c.success,
      StatementStatus.error => c.danger,
      StatementStatus.cancelled => c.warning,
      _ => c.textMuted,
    };
    return HdsPressable(
      focusNode: focusNode,
      onPressed: onTap,
      semanticsRole: SemanticsRole.tab,
      semanticsLabel: 'Result ${index + 1}, ${_statusWord(run.status)}, ${run.title}',
      tooltip: run.sql,
      selected: active,
      fill: Colors.transparent,
      hoverColor: c.hover,
      radius: HdsRadius.sm,
      child: ExcludeSemantics(
        child: Container(
          height: HdsSize.headerHeight - 1,
          padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: active ? c.accent : Colors.transparent, width: 2)),
          ),
          child: Row(
            children: <Widget>[
              Icon(_statusIcon(run.status), size: HdsSize.iconSm, color: color),
              const SizedBox(width: HdsSpace.sm),
              Text('${index + 1}', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
              const SizedBox(width: HdsSpace.sm),
              Expanded(
                child: Text(
                  run.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.mono.copyWith(fontSize: HdsType.small, color: active ? c.text : c.textMuted),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RunBody extends StatelessWidget {
  const _RunBody({required this.tab, required this.run});

  final SqlStudioTab tab;
  final StatementRun run;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    switch (run.status) {
      case StatementStatus.running:
        return LongOperationPanel(
          title: run.isPlan ? 'Getting plan' : 'Running statement ${tab.runs.indexOf(run) + 1} of ${tab.runs.length}',
          stage: run.title,
          startedAt: tab.runStartedAt ?? DateTime.now(),
          onCancel: () => unawaited(tab.cancel()),
        );
      case StatementStatus.pending:
        return const EmptyState(icon: Icons.schedule, title: 'Waiting to run');
      case StatementStatus.skipped:
        return const EmptyState(
          icon: Icons.remove_circle_outline,
          title: 'Not run',
          message: 'An earlier statement failed or the run was canceled.',
        );
      case StatementStatus.cancelled:
        return EmptyState(icon: Icons.stop_circle_outlined, title: 'Canceled', message: run.error);
      case StatementStatus.error:
        return SingleChildScrollView(
          padding: const EdgeInsets.all(HdsSpace.lg),
          child: SelectableText(run.error ?? 'The statement failed.', style: context.mono.copyWith(color: c.danger)),
        );
      case StatementStatus.ok:
        final source = run.source;
        if (source == null) {
          final n = run.rowsAffected;
          return EmptyState(
            icon: Icons.check_circle_outline,
            title: n == null ? 'Statement executed' : '${formatCount(n)} ${n == 1 ? 'row' : 'rows'} affected',
            message: 'It returned no rows.',
          );
        }
        if (run.isPlan) {
          return _PlanView(run: run);
        }
        return DataGrid(key: ValueKey<PagedGridSource>(source), source: source);
    }
  }
}

/// A plan as text: engines return it as rows of one or more text columns.
class _PlanView extends StatelessWidget {
  const _PlanView({required this.run});

  final StatementRun run;

  @override
  Widget build(BuildContext context) {
    final rows = run.rows!;
    final text = rows.rows.map((List<String?> r) => r.map((String? v) => v ?? '').join('  ')).join('\n');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        PanelHeader(
          title: 'Plan',
          actions: <Widget>[
            ToolbarIconButton(
              icon: Icons.copy,
              tooltip: 'Copy plan',
              onPressed: () => unawaited(Clipboard.setData(ClipboardData(text: text))),
            ),
          ],
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(HdsSpace.md),
            child: SelectableText(text, style: context.mono),
          ),
        ),
      ],
    );
  }
}

class _RunInfo extends StatelessWidget {
  const _RunInfo({required this.tab, required this.run});

  final SqlStudioTab tab;
  final StatementRun run;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final parts = <(String, Color?)>[];
    if (run.status == StatementStatus.ok) {
      if (run.returnsRows) {
        final n = run.rows!.rows.length;
        parts.add(
          run.truncated
              ? ('First ${formatCount(n)} rows (row limit reached)', c.warning)
              : ('${formatCount(n)} ${n == 1 ? 'row' : 'rows'}', null),
        );
      }
      parts.add(('${formatCount(run.elapsedMs)} ms', null));
    }
    final done = tab.runs.where((StatementRun r) => r.status == StatementStatus.ok).length;
    if (tab.runs.length > 1) {
      parts.add(('$done of ${tab.runs.length} statements succeeded', null));
    }
    if (parts.isEmpty) {
      return const SizedBox.shrink();
    }
    return Container(
      height: HdsSize.statusBarHeight,
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: SingleChildScrollView(
        primary: false,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
        child: DefaultTextStyle.merge(
          style: context.text.bodySmall?.copyWith(color: c.textMuted),
          child: Row(
            children: <Widget>[
              for (final (i, (text, color)) in parts.indexed) ...<Widget>[
                if (i > 0) const SizedBox(width: HdsSpace.xl),
                StatusItem(text: text, color: color),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// `12345` → `12,345`.
String formatCount(int v) {
  final s = v.abs().toString();
  final b = StringBuffer(v < 0 ? '-' : '');
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) {
      b.write(',');
    }
    b.write(s[i]);
  }
  return b.toString();
}

// ---- library (saved queries and history) ---------------------------------------

class _Library extends StatefulWidget {
  const _Library({required this.ctl});

  final SqlStudioController ctl;

  @override
  State<_Library> createState() => _LibraryState();
}

class _LibraryState extends State<_Library> {
  bool _history = false;
  final TextEditingController _filter = TextEditingController();

  @override
  void initState() {
    super.initState();
    _filter.addListener(_refresh);
  }

  void _refresh() => setState(() {});

  @override
  void dispose() {
    _filter
      ..removeListener(_refresh)
      ..dispose();
    super.dispose();
  }

  Future<void> _rename(SavedQueryDto q) async {
    final name = await askText(context, title: 'Rename query', initial: q.name, confirm: 'Rename');
    if (name == null || name.trim().isEmpty || !mounted) {
      return;
    }
    await widget.ctl.renameSaved(q, name);
  }

  Future<void> _delete(SavedQueryDto q) async {
    final ok = await confirmAction(
      context,
      title: 'Delete "${q.name}"?',
      message: 'The saved query is removed from the project. Open tabs keep their text.',
    );
    if (!ok || !mounted) {
      return;
    }
    await widget.ctl.deleteSaved(q);
  }

  Future<void> _clearHistory() async {
    final ok = await confirmAction(
      context,
      title: 'Clear query history?',
      message: 'All ${widget.ctl.history.length} history entries of this project are deleted. Saved queries are kept.',
      confirm: 'Clear history',
    );
    if (!ok || !mounted) {
      return;
    }
    await widget.ctl.clearHistory();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final ctl = widget.ctl;
    final q = _filter.text.trim().toLowerCase();
    final Widget body;
    if (!ctl.hasProject) {
      body = const EmptyState(
        icon: Icons.folder_open_outlined,
        title: 'No project open',
        message: 'Query history and saved queries are kept in a project. Queries still run without one.',
      );
    } else if (ctl.libraryError != null) {
      body = Padding(
        padding: const EdgeInsets.all(HdsSpace.md),
        child: Text(ctl.libraryError!, style: TextStyle(color: c.danger)),
      );
    } else if (_history) {
      final items = ctl.history.where((HistoryEntryDto h) => q.isEmpty || h.sql.toLowerCase().contains(q)).toList();
      body = items.isEmpty
          ? EmptyState(icon: Icons.history, title: q.isEmpty ? 'No history yet' : 'No matches')
          : ListView.builder(
              itemCount: items.length,
              itemBuilder: (BuildContext context, int i) => _HistoryTile(ctl: ctl, entry: items[i]),
            );
    } else {
      final items = ctl.saved
          .where((SavedQueryDto s) => q.isEmpty || s.name.toLowerCase().contains(q) || s.sql.toLowerCase().contains(q))
          .toList();
      body = items.isEmpty
          ? EmptyState(
              icon: Icons.bookmark_border,
              title: q.isEmpty ? 'No saved queries' : 'No matches',
              message: q.isEmpty ? 'Save a query from its tab to keep it in the project.' : null,
            )
          : ListView.builder(
              itemCount: items.length,
              itemBuilder: (BuildContext context, int i) {
                final s = items[i];
                return _LibraryRow(
                  icon: Icons.bookmark_outline,
                  onPressed: () => ctl.openSaved(s),
                  lines: <Widget>[
                    Text(s.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.bodyMedium),
                    Text(
                      ctl.targetName(s.target),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.bodySmall?.copyWith(color: c.textMuted),
                    ),
                  ],
                  trailing: PopupMenuButton<String>(
                    tooltip: 'More',
                    iconSize: HdsSize.iconMd,
                    onSelected: (String a) => switch (a) {
                      'rename' => unawaited(_rename(s)),
                      'delete' => unawaited(_delete(s)),
                      _ => ctl.openSaved(s),
                    },
                    itemBuilder: (_) => const <PopupMenuEntry<String>>[
                      PopupMenuItem<String>(value: 'open', child: Text('Open')),
                      PopupMenuItem<String>(value: 'rename', child: Text('Rename…')),
                      PopupMenuItem<String>(value: 'delete', child: Text('Delete…')),
                    ],
                  ),
                );
              },
            );
    }
    return Material(
      color: c.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          PanelHeader(
            title: 'Query library',
            actions: <Widget>[
              if (_history)
                ToolbarIconButton(
                  icon: Icons.delete_sweep_outlined,
                  tooltip: 'Clear history…',
                  onPressed: ctl.hasProject && ctl.history.isNotEmpty ? () => unawaited(_clearHistory()) : null,
                ),
              ToolbarIconButton(
                icon: Icons.refresh,
                tooltip: 'Refresh',
                onPressed: ctl.hasProject ? () => unawaited(ctl.loadLibrary()) : null,
              ),
            ],
          ),
          HdsViewTabs(
            labels: const <String>['Saved', 'History'],
            counts: <int?>[if (ctl.hasProject) ctl.saved.length else null, null],
            selected: _history ? 1 : 0,
            onChanged: (int i) => setState(() => _history = i == 1),
          ),
          Padding(
            padding: const EdgeInsets.all(HdsSpace.md),
            child: TextField(
              controller: _filter,
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search, size: HdsSize.iconMd),
                prefixIconConstraints: BoxConstraints(minWidth: HdsSize.controlHeight, minHeight: HdsSize.iconButton),
                hintText: 'Filter saved queries and history',
              ),
            ),
          ),
          Expanded(child: body),
        ],
      ),
    );
  }
}

/// A row of the library: an icon, lines of text and, at the end, a button.
class _LibraryRow extends StatelessWidget {
  const _LibraryRow({required this.icon, required this.onPressed, required this.lines, this.iconColor, this.trailing});

  final IconData icon;
  final Color? iconColor;
  final VoidCallback onPressed;
  final List<Widget> lines;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => HdsPressable(
    onPressed: onPressed,
    radius: 0,
    padding: EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.sm, trailing == null ? HdsSpace.lg : HdsSpace.xs, HdsSpace.sm),
    child: Row(
      children: <Widget>[
        Icon(icon, size: HdsSize.iconSm, color: iconColor ?? context.hds.textMuted),
        const SizedBox(width: HdsSpace.md),
        Expanded(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: lines),
        ),
        ?trailing,
      ],
    ),
  );
}

class _HistoryTile extends StatelessWidget {
  const _HistoryTile({required this.ctl, required this.entry});

  final SqlStudioController ctl;
  final HistoryEntryDto entry;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final (StatementStatus status, Color color) = switch (entry.status) {
      'ok' => (StatementStatus.ok, c.success),
      'cancelled' => (StatementStatus.cancelled, c.warning),
      _ => (StatementStatus.error, c.danger),
    };
    final firstLine = entry.sql.trim().split('\n').first;
    final when = entry.startedAt.length >= 19 ? entry.startedAt.substring(0, 19).replaceFirst('T', ' ') : entry.startedAt;
    final n = entry.rowCount?.toInt();
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    // What the statement was, where it ran and when; its figures at the end.
    Widget line(String text, String figure, {TextStyle? style}) => Row(
      children: <Widget>[
        Expanded(
          child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style ?? quiet),
        ),
        if (figure.isNotEmpty) ...<Widget>[const SizedBox(width: HdsSpace.md), Text(figure, style: quiet)],
      ],
    );
    return Tooltip(
      message: entry.error == null ? entry.sql : '${entry.sql}\n\n${entry.error}',
      child: _LibraryRow(
        icon: _statusIcon(status),
        iconColor: color,
        onPressed: () => ctl.openHistory(entry),
        lines: <Widget>[
          line(firstLine, '', style: context.mono.copyWith(fontSize: HdsType.small)),
          line(ctl.targetName(entry.target), n == null ? '' : '${formatCount(n)} ${n == 1 ? 'row' : 'rows'}'),
          line('$when UTC', '${formatCount(entry.durationMs.toInt())} ms'),
        ],
      ),
    );
  }
}
