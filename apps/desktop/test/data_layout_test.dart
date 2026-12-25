// The Explorer, the Warehouse and Data preparation with real content: they
// fit the smallest window, their rows work from the keyboard, and their text
// follows docs/DESIGN.md.
import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/explorer/explorer_tabs.dart';
import 'package:handu_forge/src/explorer/workspace_parts.dart';
import 'package:handu_forge/src/prep/recipe_doc.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/warehouse/warehouse_controller.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
import 'prep_test.dart' show QueueDialogs, openRecipe, settle;
import 'warehouse_test.dart' show key, tab, withSales;

const Size smallest = Size(800, 560);

Future<AppScope> pumpAt(WidgetTester tester, FakeEngine engine, Size size, Workspace workspace) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null, dialogs: QueueDialogs()));
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  scope.app.setWorkspace(workspace);
  await settle(tester);
  return scope;
}

/// Presses Tab until the widget found by [target] holds the focus.
Future<void> tabTo(WidgetTester tester, Finder target) async {
  for (var i = 0; i < 80; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final at = FocusManager.instance.primaryFocus?.context;
    if (at != null && find.descendant(of: target, matching: find.byWidget(at.widget), matchRoot: true).evaluate().contains(at)) {
      return;
    }
  }
  fail('Tab never reached $target');
}

/// Column types, which the engine writes in capitals.
const Set<String> _types = <String>{'BIGINT', 'VARCHAR', 'DOUBLE', 'DATE', 'INTEGER', 'BOOLEAN'};

/// No text on the screen joins facts with dots or is written in capitals.
void expectPlainText(WidgetTester tester, String where) {
  final seen = <String>[
    for (final e in find.byType(RichText).evaluate())
      // The user's data keeps its own form.
      if (e.findAncestorWidgetOfExactType<EditableText>() == null) (e.widget as RichText).text.toPlainText(),
  ];
  for (final s in seen) {
    expect(s, isNot(contains(' · ')), reason: where);
    if (!_types.contains(s)) {
      expect(RegExp(r'^[A-Z][A-Z ]{5,}$').hasMatch(s), isFalse, reason: '$where: $s');
    }
  }
}

void main() {
  test('counts read as words', () {
    expect(groupDigits(999), '999');
    expect(groupDigits(1234567), '1,234,567');
    expect(groupDigits(-1234), '-1,234');
    expect(countLabel(1, 'row'), '1 row');
    expect(countLabel(0, 'row'), '0 rows');
    expect(countLabel(1200, 'row'), '1,200 rows');
  });

  for (final size in const <Size>[smallest, Size(1440, 900)]) {
    final at = '${size.width.toInt()}×${size.height.toInt()}';

    testWidgets('every kind of Explorer tab fits $at', (WidgetTester tester) async {
      final scope = await pumpAt(tester, FakeEngine(rowCount: 100000), size, Workspace.explorer);
      final ex = scope.explorer;
      for (final path in <String>['/data/people.csv', '/data/shop.db', '/data/app.log', '/data/archive.bin']) {
        await ex.openFile(path);
        await settle(tester);
        expect(tester.takeException(), isNull, reason: path);
        expectPlainText(tester, path);
      }
      final dataset = ex.tabs.first as DatasetTab;
      ex.activate(0);
      dataset.addFilter(const FilterDto(column: 'name', op: FilterOperator.contains, value: 'ada'));
      await dataset.loadProfile();
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'filter and profile');

      await tester.tap(find.byTooltip('Show or hide columns'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'columns menu');
      expect(find.byType(ColumnLabel), findsNWidgets(dataset.opened.columns.length));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Add column filter'));
      await tester.pumpAndSettle();
      expect(find.byType(HdsDialog), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'filter dialog');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      final console = ex.openSqlConsole(initialSql: 'SELECT 42 AS answer');
      await console.run();
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'console');
      expectPlainText(tester, 'console');
    });

    testWidgets('every Warehouse view and dialog fits $at', (WidgetTester tester) async {
      final engine = withSales();
      final long = 'a_table_with_a_name_that_is_longer_than_the_panel_beside_it';
      engine.warehouses['sales']!.objects['main.$long'] = FakeWarehouseObject('main', long, 'table', <String>[
        for (var i = 0; i < 120; i++) 'column_number_$i',
      ], <List<String?>>[]);
      final scope = await pumpAt(tester, engine, size, Workspace.warehouse);
      final ctl = scope.warehouse;
      await ctl.select('main', long);
      await settle(tester);
      expect(tester.takeException(), isNull, reason: '120 columns');
      await ctl.backup();
      for (final t in WarehouseTab.values) {
        ctl.setTab(t);
        await settle(tester);
        expect(tester.takeException(), isNull, reason: t.name);
        expectPlainText(tester, t.name);
      }
      for (final (open, choices) in const <(String, List<String>)>[
        ('wh-load', <String>['A query', 'A file on this computer', 'Merge', 'Incremental']),
        ('wh-scd2', <String>['A file on this computer']),
        ('wh-external', <String>['CSV']),
      ]) {
        await tester.tap(find.byKey(key(open)));
        await tester.pumpAndSettle();
        expect(find.byType(HdsDialog), findsOneWidget, reason: open);
        for (final choice in choices) {
          await tester.ensureVisible(tab(choice));
          await tester.pumpAndSettle();
          await tester.tap(tab(choice));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: '$open: $choice');
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byType(HdsDialog), findsNothing, reason: open);
      }
    });

    testWidgets('a recipe with every step fits $at', (WidgetTester tester) async {
      final engine = FakeEngine();
      final scope = await pumpAt(tester, engine, size, Workspace.prep);
      await scope.app.createProject('/home/projects', 'Demo');
      await openRecipe(tester, scope, engine, const <Map<String, Object?>>[]);
      final ctl = scope.prep..rename('A recipe with a name that is much longer than the toolbar has room for');
      for (final spec in stepSpecs) {
        ctl.addStep(spec.op);
        await settle(tester);
        expect(tester.takeException(), isNull, reason: spec.op);
      }
      expectPlainText(tester, 'recipe');
      await tester.tap(find.byKey(key('add-step')).first);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'step menu');
      expectPlainText(tester, 'step menu');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Show the query'));
      await tester.pumpAndSettle();
      expect(find.byKey(key('prep-sql-text')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'query dialog');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await ctl.close();
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'recipe list');
      expect(find.textContaining('${stepSpecs.length} steps'), findsOneWidget);
      expectPlainText(tester, 'recipe list');
      await tester.tap(find.byTooltip('New recipe'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'new recipe dialog');
    });
  }

  testWidgets('tables, files and steps are reached and opened with the keyboard', (WidgetTester tester) async {
    final engine = withSales();
    final scope = await pumpAt(tester, engine, const Size(1440, 900), Workspace.warehouse);
    scope.warehouse.setTab(WarehouseTab.loads);
    await tester.pumpAndSettle();
    await tabTo(tester, find.byKey(key('wh-object-main.orders')));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(scope.warehouse.selected, ('main', 'orders'));

    scope.app.setWorkspace(Workspace.explorer);
    await scope.explorer.openFile('/data/people.csv');
    await scope.explorer.openFile('/data/shop.db');
    await tester.pumpAndSettle();
    await tabTo(tester, find.byKey(key('explorer-file-/data/people.csv')));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(scope.explorer.activeTab!.path, '/data/people.csv');

    await scope.app.createProject('/home/projects', 'Demo');
    scope.app.setWorkspace(Workspace.prep);
    await openRecipe(tester, scope, engine, <Map<String, Object?>>[newStep('distinct', 's1')]);
    expect(scope.prep.selected, 0);
    await tabTo(tester, find.byKey(key('step-source')));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(scope.prep.selected, -1);
  });

  testWidgets('the load dialog enables its button as the source is typed', (WidgetTester tester) async {
    await pumpAt(tester, withSales(), const Size(1440, 900), Workspace.warehouse);
    await tester.tap(find.byKey(key('wh-load')));
    await tester.pumpAndSettle();
    VoidCallback? confirm() => tester.widget<FilledButton>(find.byKey(key('wh-load-confirm'))).onPressed;
    await tester.enterText(find.byKey(key('wh-load-table')), 'orders');
    await tester.pumpAndSettle();
    expect(confirm(), isNull);
    // The source is the last thing entered; nothing else rebuilds the dialog.
    await tester.enterText(find.byKey(key('wh-load-path')), '/data/orders.csv');
    await tester.pumpAndSettle();
    expect(confirm(), isNotNull);
  });

  testWidgets('a query is saved under a name, and not without one', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpAt(tester, engine, const Size(1440, 900), Workspace.explorer);
    await scope.app.createProject('/home/projects', 'Demo');
    scope.explorer.openSqlConsole(initialSql: 'SELECT 1');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Save query to project'));
    await tester.pumpAndSettle();
    final save = find.widgetWithText(FilledButton, 'Save query');
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.enterText(find.byKey(key('ask-name')), ' Daily check ');
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(scope.app.notifications.records.first.notice.message, 'Saved query "Daily check" to the project.');
  });
}
