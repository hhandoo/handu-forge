import 'dart:async';
import 'dart:io';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/notifications.dart';
import '../app/scope.dart';
import '../catalog/catalog_page.dart';
import '../connections/connections_page.dart';
import '../engine/engine.dart';
import '../explorer/explorer_page.dart';
import '../explorer/workspace_parts.dart' show countLabel;
import '../home/home_page.dart';
import '../modeler/modeler_page.dart';
import '../pipelines/pipelines_page.dart';
import '../source_control/source_control_page.dart';
import '../notebooks/notebook_page.dart';
import '../python/python_page.dart';
import '../scheduler/scheduler_page.dart';
import '../warehouse/warehouse_page.dart';
import '../prep/prep_page.dart';
import '../sql_studio/sql_studio_page.dart';
import '../settings/settings_page.dart';
import '../updates/update_controller.dart';
import '../updates/update_dialog.dart';
import 'actions.dart';
import 'brand.dart';
import 'commands.dart';
import 'window_frame.dart';

/// Main window: title bar, navigation sidebar, active workspace, Messages
/// panel and status bar. Toasts are shown over the workspace. On narrow
/// (mobile) layouts the sidebar becomes a bottom navigation bar.
class Shell extends StatefulWidget {
  const Shell({super.key});

  @override
  State<Shell> createState() => _ShellState();
}

class _WorkspaceInfo {
  const _WorkspaceInfo(this.workspace, this.label, this.icon);

  final Workspace workspace;
  final String label;
  final IconData icon;
}

/// Navigation groups. Only implemented workspaces are listed; planned ones
/// are left out until they work.
const List<(String, List<_WorkspaceInfo>)> _navGroups = <(String, List<_WorkspaceInfo>)>[
  (
    'Work',
    <_WorkspaceInfo>[
      _WorkspaceInfo(Workspace.home, 'Home', Icons.home_outlined),
      _WorkspaceInfo(Workspace.explorer, 'Data explorer', Icons.travel_explore),
      _WorkspaceInfo(Workspace.sqlStudio, 'SQL Studio', Icons.code),
      _WorkspaceInfo(Workspace.notebooks, 'Notebooks', Icons.menu_book_outlined),
      _WorkspaceInfo(Workspace.prep, 'Data preparation', Icons.auto_fix_high_outlined),
      _WorkspaceInfo(Workspace.pipelines, 'Pipelines', Icons.account_tree_outlined),
      _WorkspaceInfo(Workspace.scheduler, 'Schedules', Icons.schedule),
      _WorkspaceInfo(Workspace.modeler, 'Data modeler', Icons.schema_outlined),
    ],
  ),
  ('Project', <_WorkspaceInfo>[_WorkspaceInfo(Workspace.sourceControl, 'Source control', Icons.commit)]),
  (
    'Sources',
    <_WorkspaceInfo>[
      _WorkspaceInfo(Workspace.connections, 'Connections', Icons.storage_outlined),
      _WorkspaceInfo(Workspace.warehouse, 'Warehouse', Icons.warehouse_outlined),
      _WorkspaceInfo(Workspace.python, 'Python', Icons.memory_outlined),
    ],
  ),
  ('Governance', <_WorkspaceInfo>[_WorkspaceInfo(Workspace.catalog, 'Catalog', Icons.manage_search)]),
];

class _ShellState extends State<Shell> {
  /// The app's notices as toasts. One stream object for the life of the app
  /// controller: the toast host listens to it again whenever it changes.
  Stream<HdsToast>? _toasts;
  AppController? _toastSource;
  UpdateController? _updates;
  bool _updatePrompted = false;

  /// Keeps the toasts and the workspace's state when the Messages panel
  /// opens or closes and the surrounding layout changes.
  final GlobalKey _workspaceKey = GlobalKey(debugLabel: 'workspace');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = AppScope.of(context);
    if (!identical(_toastSource, scope.app)) {
      _toastSource = scope.app;
      _toasts = scope.app.notices.map((Notice n) => HdsToast(message: n.message, isError: n.isError));
    }
    if (!identical(_updates, scope.updates)) {
      _updates?.removeListener(_maybePromptUpdate);
      _updates = scope.updates..addListener(_maybePromptUpdate);
    }
    // The launch check may have finished before the shell was mounted.
    _maybePromptUpdate();
  }

  @override
  void dispose() {
    _updates?.removeListener(_maybePromptUpdate);
    super.dispose();
  }

  /// Show the update notification once per launch when the automatic check
  /// finds an update (and the user has not asked to be reminded later).
  void _maybePromptUpdate() {
    final updates = _updates;
    if (!mounted || updates == null) {
      return;
    }
    final s = updates.status;
    if (!_updatePrompted && s != null && updates.updateAvailable && s.shouldNotify) {
      _updatePrompted = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          showUpdateDialog(context);
        }
      });
    }
  }

  bool _hasTabs(Workspace w) => w == Workspace.explorer || w == Workspace.sqlStudio;

  void _cycleTab(AppScope scope, Workspace w, int delta) {
    if (w == Workspace.explorer) {
      scope.explorer.activateRelative(delta);
    } else if (w == Workspace.sqlStudio) {
      scope.sqlStudio.activateRelative(delta);
    }
  }

  List<AppCommand> _commands(BuildContext context) {
    final scope = AppScope.of(context);
    final app = scope.app;
    final a = AppActions(context);
    final hasProject = app.project != null;
    final commands = <AppCommand>[
      AppCommand(
        id: 'file.open',
        category: 'File',
        label: 'Open data file…',
        shortcut: primary(LogicalKeyboardKey.keyO),
        run: a.openDataFile,
      ),
      AppCommand(
        id: 'sql.new',
        category: 'File',
        label: 'New SQL console',
        shortcut: primary(LogicalKeyboardKey.keyT),
        run: a.newSqlConsole,
      ),
      AppCommand(
        id: 'sqlStudio.new',
        category: 'File',
        label: 'New SQL Studio query',
        shortcut: primary(LogicalKeyboardKey.keyT, shift: true),
        run: () {
          app.setWorkspace(Workspace.sqlStudio);
          scope.sqlStudio.newTab();
        },
      ),
      AppCommand(
        id: 'prep.new',
        category: 'File',
        label: 'New data preparation recipe…',
        enabled: hasProject,
        run: () {
          app.setWorkspace(Workspace.prep);
          return newRecipeFlow(context, scope.prep);
        },
      ),
      AppCommand(
        id: 'pipelines.new',
        category: 'File',
        label: 'New pipeline…',
        enabled: hasProject,
        run: () {
          app.setWorkspace(Workspace.pipelines);
          return newPipelineFlow(context, scope.pipelines);
        },
      ),
      AppCommand(
        id: 'conn.new',
        category: 'File',
        label: 'New connection…',
        run: () {
          app.setWorkspace(Workspace.connections);
          newConnection(context, scope.connections);
        },
      ),
      AppCommand(
        id: 'project.new',
        category: 'Project',
        label: 'New project…',
        shortcut: primary(LogicalKeyboardKey.keyN, shift: true),
        run: a.newProject,
      ),
      AppCommand(
        id: 'project.open',
        category: 'Project',
        label: 'Open project…',
        shortcut: primary(LogicalKeyboardKey.keyO, shift: true),
        run: a.openProject,
      ),
      AppCommand(id: 'project.saveAs', category: 'Project', label: 'Save project as…', enabled: hasProject, run: a.saveProjectAs),
      AppCommand(id: 'project.backup', category: 'Project', label: 'Back up project', enabled: hasProject, run: app.backupProject),
      AppCommand(id: 'project.check', category: 'Project', label: 'Check project integrity', enabled: hasProject, run: a.checkIntegrity),
      AppCommand(id: 'project.close', category: 'Project', label: 'Close project', enabled: hasProject, run: app.closeProject),
      AppCommand(
        id: 'tab.close',
        category: 'View',
        label: 'Close tab',
        shortcut: primary(LogicalKeyboardKey.keyW),
        // Not tied to the open tabs: the shell does not rebuild on every SQL Studio change.
        enabled: _hasTabs(app.workspace),
        run: () async {
          if (app.workspace == Workspace.explorer) {
            await scope.explorer.closeActive();
            return;
          }
          final sqlTab = scope.sqlStudio.active;
          if (app.workspace == Workspace.sqlStudio && sqlTab != null) {
            await closeSqlTab(context, scope.sqlStudio, sqlTab);
          }
        },
      ),
      AppCommand(
        id: 'tab.next',
        category: 'View',
        label: 'Next tab',
        // Ctrl+Tab on every platform (Cmd+Tab belongs to macOS).
        shortcut: const SingleActivator(LogicalKeyboardKey.tab, control: true),
        // Not tied to the tab count: the shell does not rebuild on every SQL Studio change.
        enabled: _hasTabs(app.workspace),
        run: () => _cycleTab(scope, app.workspace, 1),
      ),
      AppCommand(
        id: 'tab.previous',
        category: 'View',
        label: 'Previous tab',
        shortcut: const SingleActivator(LogicalKeyboardKey.tab, control: true, shift: true),
        // Not tied to the tab count: the shell does not rebuild on every SQL Studio change.
        enabled: _hasTabs(app.workspace),
        run: () => _cycleTab(scope, app.workspace, -1),
      ),
      AppCommand(
        id: 'view.home',
        category: 'View',
        label: 'Go to home',
        shortcut: primary(LogicalKeyboardKey.digit1),
        run: () => app.setWorkspace(Workspace.home),
      ),
      AppCommand(
        id: 'view.explorer',
        category: 'View',
        label: 'Go to data explorer',
        shortcut: primary(LogicalKeyboardKey.digit2),
        run: () => app.setWorkspace(Workspace.explorer),
      ),
      AppCommand(
        id: 'view.connections',
        category: 'View',
        label: 'Go to connections',
        shortcut: primary(LogicalKeyboardKey.digit3),
        run: () => app.setWorkspace(Workspace.connections),
      ),
      AppCommand(
        id: 'view.sqlStudio',
        category: 'View',
        label: 'Go to SQL Studio',
        shortcut: primary(LogicalKeyboardKey.digit4),
        run: () => app.setWorkspace(Workspace.sqlStudio),
      ),
      AppCommand(
        id: 'view.prep',
        category: 'View',
        label: 'Go to data preparation',
        shortcut: primary(LogicalKeyboardKey.digit5),
        run: () => app.setWorkspace(Workspace.prep),
      ),
      AppCommand(
        id: 'view.pipelines',
        category: 'View',
        label: 'Go to pipelines',
        shortcut: primary(LogicalKeyboardKey.digit6),
        run: () => app.setWorkspace(Workspace.pipelines),
      ),
      AppCommand(
        id: 'view.sourceControl',
        category: 'View',
        label: 'Go to source control',
        shortcut: primary(LogicalKeyboardKey.digit7),
        run: () => app.setWorkspace(Workspace.sourceControl),
      ),
      AppCommand(
        id: 'view.warehouse',
        category: 'View',
        label: 'Go to warehouse',
        shortcut: primary(LogicalKeyboardKey.digit8),
        run: () => app.setWorkspace(Workspace.warehouse),
      ),
      AppCommand(
        id: 'view.notebooks',
        category: 'View',
        label: 'Go to notebooks',
        shortcut: primary(LogicalKeyboardKey.digit9),
        run: () => app.setWorkspace(Workspace.notebooks),
      ),
      AppCommand(
        id: 'view.scheduler',
        category: 'View',
        label: 'Go to schedules',
        shortcut: primary(LogicalKeyboardKey.digit0),
        run: () => app.setWorkspace(Workspace.scheduler),
      ),
      AppCommand(id: 'view.modeler', category: 'View', label: 'Go to data modeler', run: () => app.setWorkspace(Workspace.modeler)),
      AppCommand(id: 'view.python', category: 'View', label: 'Go to Python', run: () => app.setWorkspace(Workspace.python)),
      AppCommand(id: 'view.catalog', category: 'View', label: 'Go to catalog', run: () => app.setWorkspace(Workspace.catalog)),
      AppCommand(
        id: 'view.messages',
        category: 'View',
        label: app.layout.messagesOpen ? 'Hide messages' : 'Show messages',
        shortcut: primary(LogicalKeyboardKey.keyJ),
        run: app.toggleMessages,
      ),
      AppCommand(
        id: 'view.sidebar',
        category: 'View',
        label: app.layout.navCollapsed ? 'Expand sidebar' : 'Collapse sidebar',
        shortcut: primary(LogicalKeyboardKey.keyB),
        run: app.toggleNavCollapsed,
      ),
      AppCommand(
        id: 'view.settings',
        category: 'View',
        label: 'Settings',
        shortcut: primary(LogicalKeyboardKey.comma),
        run: () => app.setWorkspace(Workspace.settings),
      ),
      AppCommand(id: 'view.theme.dark', category: 'View', label: 'Theme: dark', run: () => app.setThemeMode(ThemeMode.dark)),
      AppCommand(id: 'view.theme.light', category: 'View', label: 'Theme: light', run: () => app.setThemeMode(ThemeMode.light)),
      AppCommand(
        id: 'view.theme.system',
        category: 'View',
        label: 'Theme: follow the system',
        run: () => app.setThemeMode(ThemeMode.system),
      ),
      AppCommand(
        id: 'net.offline',
        category: 'Network',
        label: app.network.offlineMode ? 'Disable offline mode' : 'Enable offline mode',
        run: () => app.setOfflineMode(!app.network.offlineMode),
      ),
      AppCommand(
        id: 'help.updates',
        category: 'Help',
        label: 'Check for updates…',
        enabled: !app.network.offlineMode,
        run: a.checkForUpdates,
      ),
      AppCommand(id: 'help.about', category: 'Help', label: 'About handuFORGE', run: a.showAbout),
    ];
    return <AppCommand>[for (final c in commands) c.guarded((Object e) => app.notify(describeError(e), isError: true))];
  }

  Map<ShortcutActivator, VoidCallback> _bindings(List<AppCommand> commands) => <ShortcutActivator, VoidCallback>{
    for (final c in commands)
      if (c.shortcut != null && c.enabled) c.shortcut!: c.run,
    primary(LogicalKeyboardKey.keyP, shift: true): () => showCommandPalette(context, commands),
    primary(LogicalKeyboardKey.keyK): () => showCommandPalette(context, commands),
  };

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[scope.app, scope.app.notifications, scope.updates, scope.explorer, scope.connections]),
      builder: (BuildContext context, _) {
        final commands = _commands(context);
        return LayoutBuilder(
          builder: (BuildContext context, BoxConstraints box) {
            final narrow = box.maxWidth < 720;
            final body = Scaffold(
              body: CallbackShortcuts(
                bindings: _bindings(commands),
                child: FocusScope(
                  autofocus: true,
                  child: Column(
                    children: <Widget>[
                      if (!narrow)
                        _TitleBar(commands: commands, showMenu: !Platform.isMacOS)
                      else
                        PlainTitleBar(window: scope.window, title: productName),
                      Expanded(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            if (!narrow) const _NavSidebar(),
                            Expanded(child: _workArea(scope.app)),
                          ],
                        ),
                      ),
                      if (!narrow) const _StatusBar(),
                    ],
                  ),
                ),
              ),
              bottomNavigationBar: narrow ? const _BottomNav() : null,
            );
            if (Platform.isMacOS) {
              return PlatformMenuBar(menus: platformMenus(commands), child: body);
            }
            return body;
          },
        );
      },
    );
  }

  Widget _workArea(AppController app) {
    // The toasts are over the workspace, so they never cover the Messages
    // panel, which lists the same notices, or its buttons.
    final body = HdsToastHost(key: _workspaceKey, toasts: _toasts!, child: _workspaceBody(app.workspace));
    if (!app.layout.messagesOpen) {
      return body;
    }
    return ResizableSplit(
      axis: Axis.vertical,
      sizedPane: SplitPane.second,
      initialExtent: app.layout.messagesHeight,
      minFirst: 160,
      minSecond: 80,
      onExtentChanged: (double h) => app.updateLayout(app.layout.copyWith(messagesHeight: h)),
      first: body,
      second: const _MessagesPanel(),
    );
  }

  Widget _workspaceBody(Workspace w) => switch (w) {
    Workspace.home => const HomePage(),
    Workspace.explorer => const ExplorerPage(),
    Workspace.connections => const ConnectionsPage(),
    Workspace.settings => const SettingsPage(),
    Workspace.modeler => const ModelerPage(),
    Workspace.sqlStudio => const SqlStudioPage(),
    Workspace.prep => const PrepPage(),
    Workspace.pipelines => const PipelinesPage(),
    Workspace.sourceControl => const SourceControlPage(),
    Workspace.warehouse => const WarehousePage(),
    Workspace.python => const PythonPage(),
    Workspace.notebooks => const NotebookPage(),
    Workspace.scheduler => const SchedulerPage(),
    Workspace.catalog => const CatalogPage(),
  };
}

/// The macOS menu bar: the app menu, then one menu per command category,
/// Network (offline mode) included.
List<PlatformMenuItem> platformMenus(List<AppCommand> commands) {
  PlatformMenu menu(String label, String category) => PlatformMenu(
    label: label,
    menus: <PlatformMenuItem>[
      for (final c in commands.where((AppCommand c) => c.category == category))
        PlatformMenuItem(label: c.label, shortcut: c.shortcut, onSelected: c.enabled ? c.run : null),
    ],
  );
  return <PlatformMenuItem>[
    const PlatformMenu(
      label: 'handuFORGE',
      menus: <PlatformMenuItem>[PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.quit)],
    ),
    menu('File', 'File'),
    menu('Project', 'Project'),
    menu('View', 'View'),
    menu('Network', 'Network'),
    menu('Help', 'Help'),
  ];
}

/// How the primary modifier is written before a key: "⌘K" or "Ctrl+K".
String _modifier(BuildContext context) => Theme.of(context).platform == TargetPlatform.macOS ? '⌘' : 'Ctrl+';

/// The window's title bar: the product and the app menu (macOS uses the
/// system menu bar instead), the project menu, a search box that opens the
/// command palette, and the network state and messages.
class _TitleBar extends StatelessWidget {
  const _TitleBar({required this.commands, required this.showMenu});

  final List<AppCommand> commands;
  final bool showMenu;

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final app = scope.app;
    final c = context.hds;
    final window = scope.window;
    final offline = app.network.offlineMode;
    // The empty parts of the bar move the window; the drag area is under the
    // controls, so they keep their own clicks (ADR-0033).
    return Container(
      key: const ValueKey<String>('title-bar'),
      height: HdsSize.titleBarHeight,
      decoration: BoxDecoration(
        color: c.chrome,
        border: Border(bottom: BorderSide(color: c.chromeBorder)),
      ),
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints box) => Stack(
          children: <Widget>[
            Positioned.fill(
              child: WindowDragArea(window: window, child: const SizedBox.expand()),
            ),
            Positioned.fill(
              child: CustomMultiChildLayout(
                // With the app's own window frame, room on both sides of the
                // search box is kept free to move the window by.
                delegate: _TitleBarLayout(gap: window.buttons == WindowButtons.none ? HdsSpace.md : HdsSpace.xxxl),
                children: <Widget>[
                  LayoutId(
                    id: _TitleSlot.start,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        // As wide as the sidebar, so the project menu lines
                        // up with the page.
                        ConstrainedBox(
                          constraints: const BoxConstraints(minWidth: HdsSize.navWidthExpanded),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: <Widget>[
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  WindowControlsSpace(window: window, leading: true),
                                  if (window.buttons != WindowButtons.leading) const SizedBox(width: HdsSpace.lg),
                                  const IgnorePointer(child: _ProductMark()),
                                ],
                              ),
                              if (showMenu)
                                Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
                                  child: _AppMenu(commands: commands),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: HdsSpace.md),
                        Flexible(
                          child: _ProjectMenu(commands: commands, project: app.project),
                        ),
                      ],
                    ),
                  ),
                  LayoutId(
                    id: _TitleSlot.search,
                    child: LayoutBuilder(
                      builder: (BuildContext context, BoxConstraints slot) => Center(
                        child: _CommandSearch(
                          onTap: () => showCommandPalette(context, commands),
                          shortcut: '${_modifier(context)}K',
                          compact: slot.maxWidth < _TitleBarLayout.searchMin,
                        ),
                      ),
                    ),
                  ),
                  LayoutId(
                    id: _TitleSlot.end,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        _NetworkChip(offline: offline, compact: box.maxWidth < 1100, onTap: () => app.setWorkspace(Workspace.settings)),
                        const SizedBox(width: HdsSpace.xs),
                        _MessagesButton(app: app),
                        const SizedBox(width: HdsSpace.md),
                        WindowControlsSpace(window: window, leading: false),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _TitleSlot { start, search, end }

/// Centers the search box in the window, not between its neighbors, and
/// moves it only as far as they need. Where it has no room it becomes a
/// button beside the end group.
class _TitleBarLayout extends MultiChildLayoutDelegate {
  _TitleBarLayout({required this.gap});

  /// Free space on both sides of the search box.
  final double gap;

  static const double searchMin = 270;
  static const double searchMax = 420;

  /// Narrower windows have the search button only.
  static const double searchFrom = 900;

  @override
  void performLayout(Size size) {
    final height = BoxConstraints(maxWidth: size.width, minHeight: size.height, maxHeight: size.height);
    final end = layoutChild(_TitleSlot.end, height).width;
    final startRoom = size.width - end - gap - HdsSize.iconButton - HdsSpace.xs;
    final start = layoutChild(_TitleSlot.start, height.copyWith(maxWidth: startRoom < 0 ? 0 : startRoom)).width;
    final left = start + gap;
    final right = size.width - end - gap;
    double width;
    double x;
    if (size.width >= searchFrom && right - left >= searchMin) {
      width = (right - left).clamp(searchMin, searchMax);
      x = ((size.width - width) / 2).clamp(left, right - width);
    } else {
      width = HdsSize.iconButton;
      x = size.width - end - HdsSpace.xs - width;
    }
    layoutChild(_TitleSlot.search, BoxConstraints.tight(Size(width, size.height)));
    positionChild(_TitleSlot.start, Offset.zero);
    positionChild(_TitleSlot.search, Offset(x, 0));
    positionChild(_TitleSlot.end, Offset(size.width - end, 0));
  }

  @override
  bool shouldRelayout(_TitleBarLayout old) => old.gap != gap;
}

/// The product's logo, name and running version, at the title bar's left.
class _ProductMark extends StatelessWidget {
  const _ProductMark();

  @override
  Widget build(BuildContext context) {
    final version = AppScope.of(context).engine.appInfo().version;
    return Row(
      key: const ValueKey<String>('product-mark'),
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const BrandLogo(size: 24),
        const SizedBox(width: HdsSpace.md),
        const BrandWordmark(fontSize: HdsType.body),
        const SizedBox(width: HdsSpace.sm),
        Text(
          'v$version',
          key: const ValueKey<String>('version-badge'),
          semanticsLabel: 'Version $version',
          maxLines: 1,
          style: context.text.bodySmall?.copyWith(color: context.hds.chromeMuted),
        ),
      ],
    );
  }
}

List<Widget> _menuItems(List<AppCommand> commands, String category) => <Widget>[
  for (final cmd in commands.where((AppCommand x) => x.category == category))
    MenuItemButton(onPressed: cmd.enabled ? cmd.run : null, shortcut: cmd.shortcut, child: Text(cmd.label)),
];

/// Every command that is not about the project, by category.
class _AppMenu extends StatelessWidget {
  const _AppMenu({required this.commands});

  final List<AppCommand> commands;

  @override
  Widget build(BuildContext context) => MenuAnchor(
    menuChildren: <Widget>[
      for (final category in const <String>['File', 'View', 'Network', 'Help'])
        SubmenuButton(menuChildren: _menuItems(commands, category), child: Text(category)),
    ],
    builder: (BuildContext context, MenuController menu, _) => ToolbarIconButton(
      key: const ValueKey<String>('app-menu'),
      icon: Icons.menu,
      tooltip: 'Menu',
      active: menu.isOpen,
      onPressed: () => menu.isOpen ? menu.close() : menu.open(),
    ),
  );
}

/// The open project; opens the project commands.
class _ProjectMenu extends StatelessWidget {
  const _ProjectMenu({required this.commands, required this.project});

  final List<AppCommand> commands;
  final ProjectSummary? project;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return MenuAnchor(
      menuChildren: _menuItems(commands, 'Project'),
      builder: (BuildContext context, MenuController menu, _) => HdsPressable(
        key: const ValueKey<String>('title-project'),
        onPressed: () => menu.isOpen ? menu.close() : menu.open(),
        tooltip: project?.path ?? 'Open or create a project to keep your work together',
        fill: menu.isOpen ? c.chromeSelection : null,
        padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
        child: ConstrainedBox(
          // Taller where the system's text is larger.
          constraints: const BoxConstraints(minHeight: HdsSize.iconButton),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(project == null ? Icons.folder_off_outlined : Icons.folder_open_outlined, size: HdsSize.iconMd, color: c.chromeMuted),
              const SizedBox(width: HdsSpace.sm),
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 200),
                  child: Text(
                    project?.name ?? 'No project',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodyMedium?.copyWith(color: project == null ? c.chromeMuted : c.chromeText),
                  ),
                ),
              ),
              const SizedBox(width: HdsSpace.xs),
              Icon(Icons.expand_more, size: HdsSize.iconSm, color: c.chromeMuted),
            ],
          ),
        ),
      ),
    );
  }
}

/// Looks like a search field; opens the command palette.
class _CommandSearch extends StatelessWidget {
  const _CommandSearch({required this.onTap, required this.shortcut, this.compact = false});

  final VoidCallback onTap;
  final String shortcut;

  /// Only the search icon, for narrow windows.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    const key = ValueKey<String>('command-search');
    if (compact) {
      return ToolbarIconButton(key: key, icon: Icons.search, tooltip: 'Search or run a command ($shortcut)', onPressed: onTap);
    }
    final c = context.hds;
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(HdsRadius.md),
        border: Border.all(color: c.borderInput),
      ),
      child: HdsPressable(
        key: key,
        onPressed: onTap,
        fill: c.canvas,
        padding: const EdgeInsets.only(left: HdsSpace.md, right: HdsSpace.xs),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: HdsSize.controlHeight),
          child: Row(
            children: <Widget>[
              Icon(Icons.search, size: HdsSize.iconMd, color: c.chromeMuted),
              const SizedBox(width: HdsSpace.sm),
              Expanded(
                child: Text(
                  'Search or run a command',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.bodyMedium?.copyWith(color: c.chromeMuted),
                ),
              ),
              KeyHint(shortcut),
            ],
          ),
        ),
      ),
    );
  }
}

/// Whether the app may use the network; opens the settings.
class _NetworkChip extends StatelessWidget {
  const _NetworkChip({required this.offline, required this.compact, required this.onTap});

  final bool offline;

  /// Only the icon; the word stays in the tooltip and for screen readers.
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final label = offline ? 'Offline' : 'Local-first';
    final color = offline ? c.warning : c.chromeMuted;
    final about = offline
        ? 'Offline mode: no application-initiated network traffic.'
        : 'No accounts, no telemetry. Network is used only for your database connections and update checks.';
    return HdsPressable(
      key: const ValueKey<String>('title-network'),
      onPressed: onTap,
      tooltip: compact && !offline ? '$label. $about' : about,
      semanticsLabel: compact ? label : null,
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.sm),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: HdsSize.iconButton),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(offline ? Icons.cloud_off_outlined : Icons.shield_outlined, size: HdsSize.iconMd, color: color),
            if (!compact) ...<Widget>[
              const SizedBox(width: HdsSpace.sm),
              Text(label, maxLines: 1, style: context.text.bodySmall?.copyWith(color: color)),
            ],
          ],
        ),
      ),
    );
  }
}

/// Opens the Messages panel; a dot says that something is unread.
class _MessagesButton extends StatelessWidget {
  const _MessagesButton({required this.app});

  final AppController app;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final notes = app.notifications;
    final open = app.layout.messagesOpen;
    final unread = notes.unread;
    final what = open ? 'Hide messages' : (unread > 0 ? '$unread unread' : 'Show messages');
    return Stack(
      children: <Widget>[
        ToolbarIconButton(
          key: const ValueKey<String>('title-messages'),
          icon: Icons.notifications_none,
          tooltip: '$what (${_modifier(context)}J)',
          active: open,
          onPressed: app.toggleMessages,
        ),
        if (unread > 0)
          Positioned(
            top: HdsSpace.xs,
            right: HdsSpace.xs,
            child: IgnorePointer(child: HdsDot(color: notes.hasUnreadErrors ? c.danger : c.accent, size: 6)),
          ),
      ],
    );
  }
}

/// Everything the shell chrome renders. Chrome widgets are const children of
/// the shell, so they listen for changes themselves.
Listenable _shellState(AppScope scope) =>
    Listenable.merge(<Listenable>[scope.app, scope.app.notifications, scope.updates, scope.explorer, scope.connections]);

/// Grouped navigation with labels; collapses to an icon strip.
class _NavSidebar extends StatelessWidget {
  const _NavSidebar();

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(listenable: _shellState(scope), builder: (BuildContext context, _) => _build(context, scope));
  }

  Widget _build(BuildContext context, AppScope scope) {
    final app = scope.app;
    final notes = app.notifications;
    final c = context.hds;
    final collapsed = app.layout.navCollapsed;
    final mod = _modifier(context);
    return AnimatedContainer(
      key: const ValueKey<String>('nav-sidebar'),
      duration: HdsMotion.of(context, HdsMotion.sidebar),
      curve: HdsMotion.standard,
      width: collapsed ? HdsSize.navWidthCollapsed : HdsSize.navWidthExpanded,
      decoration: BoxDecoration(
        border: Border(right: BorderSide(color: c.chromeBorder)),
      ),
      child: Material(
        color: c.chrome,
        child: ClipRect(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                child: _ScrollHints(
                  child: ListView(
                    padding: const EdgeInsets.symmetric(vertical: HdsSpace.xs),
                    children: <Widget>[
                      for (final (i, (title, items)) in _navGroups.indexed) ...<Widget>[
                        _NavGroupHeader(title: title, collapsed: collapsed, first: i == 0),
                        for (final w in items)
                          _NavButton(
                            icon: w.icon,
                            label: w.label,
                            collapsed: collapsed,
                            selected: app.workspace == w.workspace,
                            onTap: () => app.setWorkspace(w.workspace),
                          ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: HdsSpace.xs),
              _NavButton(
                icon: Icons.notifications_none,
                label: 'Messages',
                tooltip: 'Messages (${mod}J)',
                collapsed: collapsed,
                open: app.layout.messagesOpen,
                count: notes.unread,
                countIsError: notes.hasUnreadErrors,
                onTap: app.toggleMessages,
              ),
              _NavButton(
                icon: Icons.settings_outlined,
                label: 'Settings',
                collapsed: collapsed,
                selected: app.workspace == Workspace.settings,
                note: scope.updates.updateAvailable ? 'update available' : null,
                onTap: () => app.setWorkspace(Workspace.settings),
              ),
              _NavButton(
                icon: collapsed ? Icons.keyboard_double_arrow_right : Icons.keyboard_double_arrow_left,
                label: collapsed ? 'Expand sidebar' : 'Collapse sidebar',
                tooltip: collapsed ? 'Expand sidebar (${mod}B)' : 'Collapse sidebar (${mod}B)',
                collapsed: collapsed,
                onTap: app.toggleNavCollapsed,
              ),
              const SizedBox(height: HdsSpace.md),
            ],
          ),
        ),
      ),
    );
  }
}

/// Draws a hairline at the edge of a vertical list behind which there is
/// more, so a heading that scrolled away is not simply missing.
class _ScrollHints extends StatefulWidget {
  const _ScrollHints({required this.child});

  final Widget child;

  @override
  State<_ScrollHints> createState() => _ScrollHintsState();
}

class _ScrollHintsState extends State<_ScrollHints> {
  bool _above = false;
  bool _below = false;

  bool _update(ScrollMetrics m) {
    final above = m.extentBefore > 0.5;
    final below = m.extentAfter > 0.5;
    if (mounted && (above != _above || below != _below)) {
      setState(() {
        _above = above;
        _below = below;
      });
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final line = SizedBox(height: 1, child: ColoredBox(color: context.hds.chromeBorder));
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (ScrollMetricsNotification n) => _update(n.metrics),
      child: NotificationListener<ScrollUpdateNotification>(
        onNotification: (ScrollUpdateNotification n) => _update(n.metrics),
        child: Stack(
          children: <Widget>[
            Positioned.fill(child: widget.child),
            if (_above) Positioned(key: const ValueKey<String>('nav-more-above'), top: 0, left: 0, right: 0, child: line),
            if (_below) Positioned(key: const ValueKey<String>('nav-more-below'), bottom: 0, left: 0, right: 0, child: line),
          ],
        ),
      ),
    );
  }
}

class _NavGroupHeader extends StatelessWidget {
  const _NavGroupHeader({required this.title, required this.collapsed, required this.first});

  final String title;
  final bool collapsed;
  final bool first;

  @override
  Widget build(BuildContext context) {
    if (collapsed) {
      return first
          ? const SizedBox(height: HdsSpace.xs)
          : Padding(
              padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.md),
              child: Container(height: 1, color: context.hds.chromeBorder),
            );
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(HdsSpace.xl, first ? HdsSpace.md : HdsSpace.xl, HdsSpace.xl, HdsSpace.xs),
      child: HdsSectionLabel(title),
    );
  }
}

class _NavButton extends StatelessWidget {
  const _NavButton({
    required this.icon,
    required this.label,
    required this.collapsed,
    required this.onTap,
    this.selected = false,
    this.open,
    this.tooltip,
    this.count = 0,
    this.countIsError = false,
    this.note,
  });

  final IconData icon;
  final String label;
  final bool collapsed;
  final VoidCallback onTap;

  /// The page that is shown.
  final bool selected;

  /// For a button that shows and hides a panel: whether it is shown.
  final bool? open;

  /// Shown on hover; when collapsed the label is used if this is null.
  final String? tooltip;

  /// Unread count, at the end of the row when positive.
  final int count;
  final bool countIsError;

  /// Something that wants attention, as a dot; read by assistive technology.
  final String? note;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final marked = count > 0 || note != null;
    final markColor = countIsError ? c.danger : c.accent;
    final glyph = Icon(icon, size: HdsSize.iconMd, color: selected ? c.accent : c.chromeMuted);
    final style = context.text.bodyMedium?.copyWith(
      color: selected ? c.chromeText : c.chromeMuted,
      fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(HdsSpace.md, 0, HdsSpace.md, 1),
      child: HdsPressable(
        onPressed: onTap,
        selected: selected,
        toggled: open,
        marker: true,
        fill: open ?? false ? c.chromeHover : null,
        tooltip: tooltip ?? (collapsed ? label : null),
        semanticsLabel: <String>[label, if (count > 0) '$count unread', ?note].join(', '),
        child: ExcludeSemantics(
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: HdsSize.navTileHeight),
            // The sidebar animates its width, so the label is laid out only
            // when there is room for it.
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints box) {
                if (collapsed || box.maxWidth < 120) {
                  return Center(
                    heightFactor: 1,
                    child: SizedBox(
                      width: HdsSize.iconMd + HdsSpace.md,
                      height: HdsSize.navTileHeight,
                      child: Stack(
                        alignment: Alignment.center,
                        children: <Widget>[
                          glyph,
                          if (marked)
                            Positioned(
                              top: HdsSpace.xs,
                              right: 0,
                              child: HdsDot(color: markColor, size: 6),
                            ),
                        ],
                      ),
                    ),
                  );
                }
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md, vertical: HdsSpace.xxs),
                  child: Row(
                    children: <Widget>[
                      glyph,
                      const SizedBox(width: HdsSpace.md + HdsSpace.xxs),
                      Expanded(
                        child: Text(label, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: style),
                      ),
                      if (count > 0)
                        Text(
                          count > 99 ? '99+' : '$count',
                          key: const ValueKey<String>('nav-unread'),
                          style: context.text.bodySmall?.copyWith(color: countIsError ? c.danger : c.chromeMuted),
                        )
                      else if (note != null)
                        HdsDot(color: markColor, size: 6),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// Session history of notices: results, warnings and errors.
class _MessagesPanel extends StatelessWidget {
  const _MessagesPanel();

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(listenable: _shellState(scope), builder: (BuildContext context, _) => _build(context, scope.app));
  }

  Widget _build(BuildContext context, AppController app) {
    final notes = app.notifications;
    final c = context.hds;
    final records = notes.records;
    return HdsPanel(
      key: const ValueKey<String>('messages-panel'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          PanelHeader(
            title: 'Messages',
            actions: <Widget>[
              ToolbarIconButton(icon: Icons.clear_all, tooltip: 'Clear messages', onPressed: records.isEmpty ? null : notes.clear),
              ToolbarIconButton(icon: Icons.close, tooltip: 'Hide messages', onPressed: app.toggleMessages),
            ],
          ),
          Expanded(
            child: records.isEmpty
                ? Center(
                    child: Text('No messages in this session.', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                  )
                : ListView.builder(
                    itemCount: records.length,
                    itemBuilder: (BuildContext context, int i) => _MessageRow(record: records[i]),
                  ),
          ),
        ],
      ),
    );
  }
}

class _MessageRow extends StatelessWidget {
  const _MessageRow({required this.record});

  final NoticeRecord record;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final n = record.notice;
    final t = record.at;
    String two(int v) => v.toString().padLeft(2, '0');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md, vertical: HdsSpace.xs),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // Centered on the first line of the text.
          SizedBox(
            height: MediaQuery.textScalerOf(context).scale(HdsType.body) * 1.4,
            child: Icon(
              n.isError ? Icons.error_outline : Icons.info_outline,
              size: HdsSize.iconSm,
              color: n.isError ? c.danger : c.textMuted,
            ),
          ),
          const SizedBox(width: HdsSpace.sm),
          Text('${two(t.hour)}:${two(t.minute)}:${two(t.second)}', style: context.mono.copyWith(color: c.textMuted)),
          const SizedBox(width: HdsSpace.md),
          Expanded(
            child: SelectableText(n.message, style: n.isError ? TextStyle(color: c.danger) : null),
          ),
        ],
      ),
    );
  }
}

class _BottomNav extends StatelessWidget {
  const _BottomNav();

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context).app;
    const items = <(Workspace, String, IconData)>[
      (Workspace.home, 'Home', Icons.home_outlined),
      (Workspace.explorer, 'Explorer', Icons.travel_explore),
      (Workspace.connections, 'Connections', Icons.storage_outlined),
      (Workspace.settings, 'Settings', Icons.settings_outlined),
    ];
    return ListenableBuilder(
      listenable: app,
      builder: (BuildContext context, _) {
        final index = items.indexWhere(((Workspace, String, IconData) i) => i.$1 == app.workspace);
        return NavigationBar(
          height: 60,
          selectedIndex: index < 0 ? 0 : index,
          onDestinationSelected: (int i) => app.setWorkspace(items[i].$1),
          destinations: <Widget>[for (final i in items) NavigationDestination(icon: Icon(i.$3), label: i.$2)],
        );
      },
    );
  }
}

/// What the engine is doing now. The project, the version and the network
/// state are in the title bar and are not repeated here.
class _StatusBar extends StatelessWidget {
  const _StatusBar();

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final info = scope.engine.appInfo();
    return ListenableBuilder(listenable: _shellState(scope), builder: (BuildContext context, _) => _bar(context, scope, info));
  }

  Widget _bar(BuildContext context, AppScope scope, AppInfo info) {
    final app = scope.app;
    final c = context.hds;
    return HdsStatusBar(
      leading: <Widget>[
        Row(
          key: const ValueKey<String>('status-engine'),
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            HdsDot(color: app.busy ? c.accent : c.success),
            const SizedBox(width: HdsSpace.sm),
            Text(app.busy ? 'Working…' : 'Engine ready'),
          ],
        ),
        if (app.busy) const SizedBox(width: 60, child: HdsActivityBar()),
        if (scope.explorer.opening) const StatusItem(icon: Icons.hourglass_top, text: 'Opening…'),
        if (scope.connections.sessions.isNotEmpty)
          StatusItem(
            icon: Icons.storage_outlined,
            text: '${countLabel(scope.connections.sessions.length, 'connection')} open',
            color: scope.connections.health.values.any((SessionStatusDto h) => !h.healthy) ? c.danger : null,
            onTap: () => app.setWorkspace(Workspace.connections),
          ),
      ],
      trailing: <Widget>[
        if (scope.updates.updateAvailable)
          StatusItem(
            icon: Icons.system_update_alt,
            text: 'Update ${scope.updates.status?.latestVersion ?? ''} available',
            color: c.accent,
            onTap: () => showUpdateDialog(context),
          ),
        StatusItem(text: 'DuckDB ${info.duckdbVersion}'),
      ],
    );
  }
}
