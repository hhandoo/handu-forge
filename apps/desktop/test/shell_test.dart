import 'package:design_system/design_system.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/layout_prefs.dart';
import 'package:handu_forge/src/app/notifications.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/app/shutdown.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/sql_studio/sql_studio_controller.dart';
import 'package:material_ui/material_ui.dart';
import 'package:handu_forge/src/sql_studio/sql_code_editor.dart';

import 'fake_engine.dart';

Future<AppScope> pumpShell(WidgetTester tester, FakeEngine engine, {Size size = const Size(1600, 1000)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false));
  await tester.pumpAndSettle();
  return AppScope.of(tester.element(find.byType(Shell)));
}

Future<void> pressPrimary(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

const ValueKey<String> _panelKey = ValueKey<String>('messages-panel');
final Finder _unread = find.byKey(const ValueKey<String>('nav-unread'));
const ValueKey<String> _sidebarKey = ValueKey<String>('nav-sidebar');

void main() {
  group('LayoutPrefs', () {
    test('round-trips through JSON', () {
      const prefs = LayoutPrefs(
        navCollapsed: true,
        messagesOpen: true,
        messagesHeight: 240,
        explorerFilesWidth: 300,
        sqlLibraryWidth: 310,
        modelerInspectorWidth: 420,
        prepStepsWidth: 280,
        workspace: Workspace.explorer,
      );
      expect(LayoutPrefs.fromJson(prefs.toJson()), prefs);
    });

    test('falls back to defaults for malformed or out-of-range values', () {
      expect(LayoutPrefs.fromJson('not json'), const LayoutPrefs());
      expect(LayoutPrefs.fromJson('[1, 2]'), const LayoutPrefs());
      const json = '{"navCollapsed": "yes", "messagesHeight": 5, "explorerFilesWidth": "wide", "workspace": "settings"}';
      final odd = LayoutPrefs.fromJson(json);
      expect(odd.navCollapsed, isFalse);
      expect(odd.messagesHeight, 80);
      expect(odd.explorerFilesWidth, LayoutPrefs.defaultExplorerFilesWidth);
      final narrow = LayoutPrefs.fromJson('{"sqlLibraryWidth": 1, "modelerInspectorWidth": 1e9, "prepStepsWidth": null}');
      expect(narrow.sqlLibraryWidth, 120);
      expect(narrow.modelerInspectorWidth, 2000);
      expect(narrow.prepStepsWidth, LayoutPrefs.defaultPrepStepsWidth);
      expect(odd.workspace, Workspace.home, reason: 'only main workspaces are restored');
    });
  });

  group('NotificationCentre', () {
    test('keeps newest first, counts unread and is bounded', () {
      final centre = NotificationCentre(capacity: 3);
      addTearDown(centre.dispose);
      for (var i = 0; i < 5; i++) {
        centre.add(Notice('n$i', isError: i == 4));
      }
      expect(centre.records.map((NoticeRecord r) => r.notice.message), <String>['n4', 'n3', 'n2']);
      expect(centre.unread, 3);
      expect(centre.hasUnreadErrors, isTrue);
      centre.markAllRead();
      expect(centre.unread, 0);
      expect(centre.hasUnreadErrors, isFalse);
      centre.add(const Notice('seen'), read: true);
      expect(centre.unread, 0);
      centre.clear();
      expect(centre.records, isEmpty);
    });
  });

  testWidgets('notices are kept in the Messages panel', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpShell(tester, engine);
    scope.app.notify('Backup saved to /backups/p.hdw');
    scope.app.notify('Could not open /data/x.csv', isError: true);
    await tester.pump();
    expect(find.byTooltip('2 unread (Ctrl+J)'), findsOneWidget, reason: 'the bell in the title bar');
    expect(tester.widget<Text>(_unread).data, '2');
    expect(find.byKey(_panelKey), findsNothing);

    await pressPrimary(tester, LogicalKeyboardKey.keyJ);
    final panel = find.byKey(_panelKey);
    expect(panel, findsOneWidget);
    expect(find.descendant(of: panel, matching: find.text('Backup saved to /backups/p.hdw')), findsOneWidget);
    expect(find.descendant(of: panel, matching: find.text('Could not open /data/x.csv')), findsOneWidget);
    expect(scope.app.notifications.unread, 0);
    expect(_unread, findsNothing);
    expect(LayoutPrefs.fromJson(engine.layout).messagesOpen, isTrue);

    // Notices raised while the panel is open count as read.
    scope.app.notify('Saved query');
    await tester.pump();
    expect(scope.app.notifications.unread, 0);

    await tester.tap(find.byTooltip('Clear messages'));
    await tester.pumpAndSettle();
    expect(find.text('No messages in this session.'), findsOneWidget);

    await tester.tap(find.byTooltip('Hide messages'));
    await tester.pumpAndSettle();
    expect(find.byKey(_panelKey), findsNothing);
    expect(LayoutPrefs.fromJson(engine.layout).messagesOpen, isFalse);
  });

  testWidgets('a notice is a toast: information leaves after 4 s, an error after 15 s or when dismissed', (WidgetTester tester) async {
    final scope = await pumpShell(tester, FakeEngine());
    scope.app.notify('Saved');
    scope.app.notify('Could not open a.csv', isError: true);
    await tester.pump();
    expect(find.text('Saved'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('Saved'), findsNothing);
    expect(find.text('Could not open a.csv'), findsOneWidget, reason: 'errors stay longer');
    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pump();
    expect(find.text('Could not open a.csv'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    // The list keeps both.
    expect(scope.app.notifications.records, hasLength(2));
  });

  testWidgets('the menus hold the commands and run them', (WidgetTester tester) async {
    final scope = await pumpShell(tester, FakeEngine());
    await tester.tap(find.byKey(const ValueKey<String>('app-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('View'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Go to data explorer'));
    await tester.pumpAndSettle();
    expect(scope.app.workspace, Workspace.explorer);

    final project = find.byKey(const ValueKey<String>('title-project'));
    MenuItemButton item(String label) => tester.widget(find.widgetWithText(MenuItemButton, label));
    await tester.tap(project);
    await tester.pumpAndSettle();
    expect(item('New project…').onPressed, isNotNull);
    expect(item('Close project').onPressed, isNull, reason: 'none is open');
    await tester.tap(project);
    await tester.pumpAndSettle();
    await scope.app.createProject('/home/projects', 'Demo');
    await tester.pumpAndSettle();
    expect(find.descendant(of: project, matching: find.text('Demo')), findsOneWidget);
    await tester.tap(project);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(MenuItemButton, 'Close project'));
    await tester.pumpAndSettle();
    expect(scope.app.project, isNull);
  });

  testWidgets('New project asks for a name and creates the project', (WidgetTester tester) async {
    final scope = await pumpShell(tester, FakeEngine(), size: const Size(800, 560));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    final dialog = find.byType(HdsDialog);
    expect(dialog, findsOneWidget);
    final create = find.widgetWithText(FilledButton, 'Create project');
    expect(tester.widget<FilledButton>(create).onPressed, isNull, reason: 'no name yet');
    final fields = find.descendant(of: dialog, matching: find.byType(TextField));
    expect(tester.widget<TextField>(fields.last).controller!.text, '/home/projects');
    await tester.enterText(fields.first, 'Sales');
    await tester.pump();
    await tester.tap(create);
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(scope.app.project!.name, 'Sales');
  });

  testWidgets('the command palette keeps the chosen row in view', (WidgetTester tester) async {
    await pumpShell(tester, FakeEngine());
    await pressPrimary(tester, LogicalKeyboardKey.keyK);
    final palette = find.byKey(const ValueKey<String>('command-palette'));
    Finder chosen() => find.descendant(of: palette, matching: find.byWidgetPredicate((Widget w) => w is HdsPressable && w.selected));
    final list = tester.getRect(find.descendant(of: palette, matching: find.byType(ListView)));
    // Every label is in the middle of its row, with a shortcut or without.
    for (final e in find.descendant(of: palette, matching: find.byType(HdsPressable)).evaluate()) {
      final row = find.byElementPredicate((Element x) => identical(x, e));
      final label = find.descendant(of: row, matching: find.byType(Text)).first;
      expect(tester.getCenter(label).dy, moreOrLessEquals(tester.getCenter(row).dy, epsilon: 1), reason: tester.widget<Text>(label).data);
    }
    // Further than there are commands: it stops at the last one.
    for (var i = 0; i < 60; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(chosen(), findsOneWidget, reason: 'after $i');
      final row = tester.getRect(chosen());
      expect(row.top >= list.top && row.bottom <= list.bottom, isTrue, reason: 'after $i: $row in $list');
    }
    expect(find.descendant(of: chosen(), matching: find.text('About handuFORGE')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(find.descendant(of: chosen(), matching: find.text('Check for updates…')), findsOneWidget);
    for (var i = 0; i < 60; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
    }
    expect(find.descendant(of: chosen(), matching: find.text('Open data file…')), findsOneWidget);
    expect(tester.getRect(chosen()).top, greaterThanOrEqualTo(list.top));
  });

  testWidgets('large text fits the title bar, the sidebar and the palette rows', (WidgetTester tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpShell(tester, FakeEngine()..layout = '{"workspace": "connections"}');
    await pressPrimary(tester, LogicalKeyboardKey.keyK);
    expect(tester.takeException(), isNull);
    final palette = find.byKey(const ValueKey<String>('command-palette'));
    final label = find.descendant(of: palette, matching: find.text('Open data file…'));
    final row = find.ancestor(of: label, matching: find.byType(HdsPressable));
    expect(tester.getSize(row).height, greaterThanOrEqualTo(tester.getSize(label).height));
  });

  testWidgets('large text in the title bar is not cut off', (WidgetTester tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpShell(tester, FakeEngine()..layout = '{"workspace": "connections"}', size: const Size(2400, 1000));
    final bar = find.byKey(const ValueKey<String>('title-bar'));
    for (final label in <String>['No project', 'Search or run a command', 'Local-first']) {
      final text = find.descendant(of: bar, matching: find.text(label));
      final paragraph = tester.renderObject<RenderParagraph>(find.descendant(of: text, matching: find.byType(RichText)));
      expect(paragraph.size.height, greaterThanOrEqualTo(paragraph.getMaxIntrinsicHeight(double.infinity)), reason: label);
      expect(tester.getCenter(text).dy, moreOrLessEquals(tester.getCenter(bar).dy, epsilon: 1), reason: label);
    }
  });

  testWidgets('every page of the sidebar can be opened from the command palette', (WidgetTester tester) async {
    final scope = await pumpShell(tester, FakeEngine());
    for (final w in Workspace.values.where((Workspace w) => w != Workspace.settings)) {
      final page = switch (w) {
        Workspace.home => 'home',
        Workspace.explorer => 'data explorer',
        Workspace.sqlStudio => 'SQL Studio',
        Workspace.notebooks => 'notebooks',
        Workspace.prep => 'data preparation',
        Workspace.pipelines => 'pipelines',
        Workspace.scheduler => 'schedules',
        Workspace.modeler => 'data modeler',
        Workspace.sourceControl => 'source control',
        Workspace.connections => 'connections',
        Workspace.warehouse => 'warehouse',
        Workspace.python => 'Python',
        Workspace.catalog => 'catalog',
        Workspace.settings => throw StateError('its command is called Settings'),
      };
      scope.app.setWorkspace(w == Workspace.home ? Workspace.connections : Workspace.home);
      await tester.pumpAndSettle();
      await pressPrimary(tester, LogicalKeyboardKey.keyK);
      final palette = find.byKey(const ValueKey<String>('command-palette'));
      await tester.enterText(find.descendant(of: palette, matching: find.byType(TextField)), 'go to $page');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(scope.app.workspace, w);
    }
  });

  testWidgets('a short window shows that the sidebar continues', (WidgetTester tester) async {
    await pumpShell(tester, FakeEngine(), size: const Size(900, 460));
    const above = ValueKey<String>('nav-more-above');
    const below = ValueKey<String>('nav-more-below');
    await tester.pump();
    expect(find.byKey(above), findsNothing);
    expect(find.byKey(below), findsOneWidget);
    await tester.drag(find.descendant(of: find.byKey(_sidebarKey), matching: find.byType(ListView)), const Offset(0, -900));
    await tester.pumpAndSettle();
    expect(find.byKey(above), findsOneWidget);
    expect(find.byKey(below), findsNothing);
  });

  testWidgets('the SQL Studio library width is kept between launches', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpShell(tester, engine);
    scope.app.setWorkspace(Workspace.sqlStudio);
    await tester.pumpAndSettle();
    final handle = find.byWidgetPredicate((Widget w) => w is MouseRegion && w.cursor == SystemMouseCursors.resizeColumn).first;
    final x0 = tester.getCenter(handle).dx;
    await tester.drag(handle, const Offset(80, 0));
    await tester.pumpAndSettle();
    final saved = LayoutPrefs.fromJson(engine.layout).sqlLibraryWidth;
    expect(saved, greaterThan(LayoutPrefs.defaultSqlLibraryWidth + 40));
    expect(tester.getCenter(handle).dx - x0, moreOrLessEquals(saved - LayoutPrefs.defaultSqlLibraryWidth));

    await tester.pumpWidget(const SizedBox());
    final next = FakeEngine()..layout = const LayoutPrefs(sqlLibraryWidth: 400, workspace: Workspace.sqlStudio).toJson();
    await pumpShell(tester, next);
    expect(tester.getCenter(handle).dx - x0, moreOrLessEquals(400 - LayoutPrefs.defaultSqlLibraryWidth));
  });

  testWidgets('the Home overview follows the credential store and SQL tab count', (WidgetTester tester) async {
    final scope = await pumpShell(tester, FakeEngine());
    await scope.app.createProject('/home/projects', 'Demo');
    await tester.pumpAndSettle();
    expect(find.text('Test Vault'), findsOneWidget, reason: 'not stuck on "Checking…"');
    expect(find.text('Checking…'), findsNothing);
    final sqlTile = find.ancestor(of: find.text('SQL Studio tabs'), matching: find.byType(StatTile));
    expect(find.descendant(of: sqlTile, matching: find.text('0')), findsOneWidget);
    scope.sqlStudio.newTab();
    await tester.pumpAndSettle();
    expect(find.descendant(of: sqlTile, matching: find.text('1')), findsOneWidget);
  });

  testWidgets('the sidebar collapses, and the layout is restored on the next launch', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpShell(tester, engine);
    final sidebar = find.byKey(_sidebarKey);
    expect(tester.getSize(sidebar).width, HdsSize.navWidthExpanded);
    expect(find.descendant(of: sidebar, matching: find.text('Data explorer')), findsOneWidget);

    await tester.tap(find.text('Collapse sidebar'));
    await tester.pumpAndSettle();
    expect(tester.getSize(sidebar).width, HdsSize.navWidthCollapsed);
    expect(find.descendant(of: sidebar, matching: find.text('Data explorer')), findsNothing);
    expect(LayoutPrefs.fromJson(engine.layout).navCollapsed, isTrue);

    // Collapsed items still work and explain themselves on hover.
    await tester.tap(find.byTooltip('Data explorer'));
    await tester.pumpAndSettle();
    expect(scope.app.workspace, Workspace.explorer);
    expect(LayoutPrefs.fromJson(engine.layout).workspace, Workspace.explorer);

    // A new window starts from the saved layout.
    await tester.pumpWidget(const SizedBox());
    const saved = LayoutPrefs(navCollapsed: true, messagesOpen: true, messagesHeight: 220, workspace: Workspace.explorer);
    final restored = await pumpShell(tester, FakeEngine()..layout = saved.toJson());
    expect(restored.app.workspace, Workspace.explorer);
    expect(tester.getSize(find.byKey(_sidebarKey)).width, HdsSize.navWidthCollapsed);
    expect(tester.getSize(find.byKey(_panelKey)).height, 220);
  });

  testWidgets('keyboard shortcuts switch workspaces and toggle the sidebar', (WidgetTester tester) async {
    final scope = await pumpShell(tester, FakeEngine());
    await pressPrimary(tester, LogicalKeyboardKey.digit2);
    expect(scope.app.workspace, Workspace.explorer);
    await pressPrimary(tester, LogicalKeyboardKey.digit3);
    expect(scope.app.workspace, Workspace.connections);
    await pressPrimary(tester, LogicalKeyboardKey.digit1);
    expect(scope.app.workspace, Workspace.home);
    await pressPrimary(tester, LogicalKeyboardKey.keyB);
    expect(scope.app.layout.navCollapsed, isTrue);
    await pressPrimary(tester, LogicalKeyboardKey.keyB);
    expect(scope.app.layout.navCollapsed, isFalse);
  });

  testWidgets('Ctrl+W closes the SQL Studio tab in use, and never a tab of a page that is not shown', (WidgetTester tester) async {
    final scope = await pumpShell(tester, FakeEngine());
    scope.explorer.openSqlConsole(initialSql: 'SELECT 1');
    await tester.pumpAndSettle();
    scope.app.setWorkspace(Workspace.sqlStudio);
    await tester.pumpAndSettle();
    // The shell itself is not rebuilt when a query tab comes or goes.
    scope.sqlStudio.newTab();
    await tester.pumpAndSettle();
    await pressPrimary(tester, LogicalKeyboardKey.keyW);
    expect(scope.sqlStudio.tabs, isEmpty);
    await pressPrimary(tester, LogicalKeyboardKey.keyW);
    expect(scope.explorer.tabs, hasLength(1), reason: 'the console is on another page');

    // The same when the shell was built while the query tab was open.
    scope.app.setWorkspace(Workspace.home);
    await tester.pumpAndSettle();
    scope.sqlStudio.newTab();
    scope.app.setWorkspace(Workspace.sqlStudio);
    await tester.pumpAndSettle();
    await scope.sqlStudio.closeTab(scope.sqlStudio.active!);
    await tester.pumpAndSettle();
    await pressPrimary(tester, LogicalKeyboardKey.keyW);
    expect(scope.explorer.tabs, hasLength(1), reason: 'the console is on another page');

    scope.app.setWorkspace(Workspace.explorer);
    await tester.pumpAndSettle();
    await pressPrimary(tester, LogicalKeyboardKey.keyW);
    expect(scope.explorer.tabs, isEmpty);
  });

  testWidgets('the app can be used with the keyboard alone', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpShell(tester, engine);

    /// Whether keyboard focus is inside [finder].
    bool focusIn(Finder finder) {
      final ctx = FocusManager.instance.primaryFocus?.context;
      if (ctx == null) {
        return false;
      }
      final targets = finder.evaluate().toSet();
      var inside = false;
      ctx.visitAncestorElements((Element e) {
        inside = targets.contains(e);
        return !inside;
      });
      return inside || targets.contains(ctx as Element);
    }

    /// Press Tab until focus is inside [finder]; fails after [limit] presses.
    Future<void> tabTo(Finder finder, {int limit = 80}) async {
      for (var i = 0; i < limit; i++) {
        if (focusIn(finder)) {
          return;
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      fail('Tab never reached $finder');
    }

    // 1. Tab through the sidebar and open a workspace with Enter.
    final sidebar = find.byKey(_sidebarKey);
    await tabTo(
      find
          .ancestor(
            of: find.descendant(of: sidebar, matching: find.text('SQL Studio')),
            matching: find.byType(InkWell),
          )
          .first,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(scope.app.workspace, Workspace.sqlStudio);

    // 2. The command palette finds and runs a command, and Escape closes it.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    // The palette's search field has focus; text arrives as the keyboard would send it.
    tester.testTextInput.enterText('settings');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(scope.app.workspace, Workspace.settings);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('command-palette')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('command-palette')), findsNothing);

    // 3. A setting is reached with Tab and toggled with Space.
    final offline = find.ancestor(of: find.text('Offline mode'), matching: find.byType(SettingRow)).first;
    expect(scope.app.network.offlineMode, isFalse);
    await tabTo(offline);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(scope.app.network.offlineMode, isTrue);

    // 4. Back to SQL Studio by shortcut: a new query is written and run without the mouse.
    await pressPrimary(tester, LogicalKeyboardKey.digit4);
    expect(scope.app.workspace, Workspace.sqlStudio);
    scope.sqlStudio.newTab();
    await tester.pumpAndSettle();
    await tabTo(find.byType(SqlCodeEditor));
    tester.testTextInput.enterText('SELECT 1');
    await tester.pump();
    expect(scope.sqlStudio.active!.editor.text, 'SELECT 1');
    await pressPrimary(tester, LogicalKeyboardKey.enter);
    expect(find.text('answer'), findsOneWidget, reason: 'the result grid');
  });

  for (final size in const <Size>[Size(1280, 720), Size(3840, 2160)]) {
    testWidgets('every workspace lays out without overflow at ${size.width.toInt()}x${size.height.toInt()}', (WidgetTester tester) async {
      final scope = await pumpShell(tester, FakeEngine(rowCount: 200), size: size);
      scope.app.toggleMessages();
      await tester.pumpAndSettle();
      await scope.explorer.openFile('/data/people.csv');
      final console = scope.explorer.openSqlConsole(initialSql: 'SELECT 42 AS answer');
      await console.run();
      final query = scope.sqlStudio.newTab(sql: 'SELECT 1; SELECT boom; SELECT 3');
      await query.run(RunScope.script);
      for (final collapsed in <bool>[false, true]) {
        if (scope.app.layout.navCollapsed != collapsed) {
          scope.app.toggleNavCollapsed();
        }
        for (final w in <Workspace>[
          Workspace.home,
          Workspace.explorer,
          Workspace.sqlStudio,
          Workspace.modeler,
          Workspace.prep,
          Workspace.pipelines,
          Workspace.connections,
          Workspace.settings,
        ]) {
          scope.app.setWorkspace(w);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: '$w at $size, sidebar collapsed: $collapsed');
        }
      }
    });
  }

  testWidgets('prepareForExit releases tabs, sessions and the project', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpShell(tester, engine);
    await scope.app.createProject('/home/projects', 'Demo');
    await scope.explorer.openFile('/data/people.csv');
    final console = scope.explorer.openSqlConsole(initialSql: 'SELECT 1');
    await console.run();
    final query = scope.sqlStudio.newTab(sql: 'SELECT 2');
    await query.run();
    await tester.pumpAndSettle();

    await prepareForExit(scope);
    await tester.pumpAndSettle();
    expect(scope.explorer.tabs, isEmpty);
    expect(engine.calls, contains('closeDataset:1'));
    expect(engine.calls, contains('closeSqlSession:${console.session}'));
    expect(engine.calls, contains('closeSqlSession:${query.localSession}'));
    expect(scope.sqlStudio.tabs, isEmpty);
    expect(engine.sqlSessions, isEmpty);
    expect(scope.app.project, isNull);
  });
}
