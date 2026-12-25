import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppExitResponse;

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/app/shutdown.dart';
import 'package:handu_forge/src/explorer/explorer_tabs.dart';
import 'package:handu_forge/src/modeler/model_doc.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/sql_studio/sql_studio_controller.dart';
import 'package:material_ui/material_ui.dart';

import 'connections_test.dart' show request;
import 'fake_engine.dart';

Future<AppScope> _pump(WidgetTester tester, FakeEngine engine) async {
  tester.view.physicalSize = const Size(1600, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null));
  await tester.pumpAndSettle();
  return AppScope.of(tester.element(find.byType(Shell)));
}

/// Refuses or holds saves of the open tabs on demand.
class _TroubledEngine extends FakeEngine {
  String? failure;

  /// Why the saved tabs cannot be read.
  String? readFailure;

  /// Why data models cannot be saved.
  String? modelFailure;

  /// Called when a console or a recipe gives up its session.
  VoidCallback? onSessionClosed;

  @override
  Future<String> openTabs() async {
    if (readFailure case final String why) {
      throw Exception(why);
    }
    return super.openTabs();
  }

  @override
  Future<void> saveModel(String modelJson) async {
    if (modelFailure case final String why) {
      throw Exception(why);
    }
    await super.saveModel(modelJson);
  }

  @override
  Future<void> closeSqlSession(int session) async {
    onSessionClosed?.call();
    await super.closeSqlSession(session);
  }

  /// The saves that wait, in the order they came, when [hold] is set.
  bool hold = false;
  final List<Completer<void>> held = <Completer<void>>[];

  @override
  Future<void> setOpenTabs(String json) async {
    if (failure case final String why) {
      throw Exception(why);
    }
    if (hold) {
      final gate = Completer<void>();
      held.add(gate);
      await gate.future;
    }
    await super.setOpenTabs(json);
  }
}

/// A second launch: a fresh widget tree on an engine holding what the first saved.
Future<AppScope> _relaunch(WidgetTester tester, FakeEngine engine) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pumpAndSettle();
  return _pump(tester, engine);
}

void main() {
  testWidgets('open tabs are saved and reopened on the next launch, without connecting', (WidgetTester tester) async {
    final engine = FakeEngine();
    var scope = await _pump(tester, engine);
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.explorer.openFile('/data/people.csv');
    scope.explorer.openSqlConsole(initialSql: 'SELECT 42');
    scope.explorer.activate(0);
    final local = scope.sqlStudio.newTab(sql: 'SELECT * FROM t');
    local.setMaxRows(1000);
    scope.sqlStudio.newTab(target: ConnectionTarget(profile!.id), sql: 'SELECT now()');
    scope.sqlStudio.activate(local);
    await tester.pumpAndSettle();
    await scope.openTabs.save();

    final saved = jsonDecode(engine.openTabsJson) as Map<String, Object?>;
    expect(saved['format'], 1);
    expect(jsonEncode(saved['explorer']), contains('/data/people.csv'));

    engine.calls.clear();
    scope = await _relaunch(tester, engine);
    await tester.pumpAndSettle();

    final ex = scope.explorer;
    expect(ex.tabs.map((ExplorerTab t) => t.runtimeType), <Type>[DatasetTab, SqlTab]);
    expect(ex.tabs.first.path, '/data/people.csv');
    expect((ex.tabs[1] as SqlTab).editor.text, 'SELECT 42');
    expect(ex.active, 0);

    final sql = scope.sqlStudio;
    expect(sql.tabs.map((SqlStudioTab t) => t.editor.text), <String>['SELECT * FROM t', 'SELECT now()']);
    expect(sql.tabs.first.maxRows, 1000);
    expect(sql.tabs[1].target, ConnectionTarget(profile.id));
    expect(sql.active, sql.tabs.first);
    // Restoring reads files and the local profile list; it connects to nothing.
    expect(engine.calls.where((String c) => c.startsWith('connect:')), isEmpty);
    expect(sql.tabs[1].unavailableReason, contains('Warehouse'));
    // New tabs don't repeat restored titles.
    expect(sql.newTab().title, isNot(anyOf(sql.tabs.first.title, sql.tabs[1].title)));
  });

  testWidgets('a moved file is reported once and the other tabs still open', (WidgetTester tester) async {
    final engine = FakeEngine()
      ..openTabsJson = jsonEncode(<String, Object?>{
        'format': 1,
        'explorer': <String, Object?>{
          'active': 1,
          'tabs': <Object?>[
            <String, Object?>{'kind': 'file', 'path': '/gone/a.csv'},
            <String, Object?>{'kind': 'file', 'path': '/data/people.csv'},
            <String, Object?>{'kind': 'nonsense'},
          ],
        },
      })
      ..missingFiles.add('/gone/a.csv');
    final scope = await _pump(tester, engine);
    await tester.pumpAndSettle();
    expect(scope.explorer.tabs.map((ExplorerTab t) => t.path), <String?>['/data/people.csv']);
    expect(scope.explorer.active, 0, reason: 'the saved active tab maps to its restored position');
    final notices = scope.app.notifications.records.where((r) => r.notice.message.contains('could not be reopened')).toList();
    expect(notices, hasLength(1));
    expect(notices.single.notice.message, startsWith('2 tabs'));
  });

  testWidgets('unknown formats and broken JSON are ignored', (WidgetTester tester) async {
    for (final json in <String>['{"format": 99, "explorer": {"tabs": [{"kind": "file", "path": "/data/people.csv"}]}}', 'not json', '[]']) {
      final engine = FakeEngine()..openTabsJson = json;
      final scope = await _relaunch(tester, engine);
      await tester.pumpAndSettle();
      expect(scope.explorer.tabs, isEmpty, reason: json);
      expect(scope.app.notifications.records, isEmpty, reason: json);
    }
  });

  testWidgets('exiting keeps the list of what was open', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await _pump(tester, engine);
    scope.sqlStudio.newTab(sql: 'SELECT 1');
    await tester.pumpAndSettle();
    await prepareForExit(scope);
    await tester.pumpAndSettle();
    expect(scope.sqlStudio.tabs, isEmpty, reason: 'the tabs were closed');
    expect(engine.openTabsJson, contains('SELECT 1'), reason: 'but closing them was not saved as "nothing open"');
  });

  testWidgets('edits are saved after a short pause, not on every keystroke', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await _pump(tester, engine);
    final writes = engine.openTabsWrites;
    final tab = scope.sqlStudio.newTab();
    for (final ch in 'SELECT 1'.split('')) {
      tab.editor.text += ch;
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(engine.openTabsWrites, writes, reason: 'still typing');
    await tester.pump(const Duration(seconds: 1));
    expect(engine.openTabsWrites, writes + 1);
    expect(engine.openTabsJson, contains('SELECT 1'));
  });

  testWidgets('open tabs that cannot be saved are asked about before the app closes', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await _pump(tester, engine);
    scope.sqlStudio.newTab(sql: 'SELECT precious');
    engine.failure = 'the disk is full';
    AppExitResponse? answer;
    unawaited(tester.binding.handleRequestAppExit().then((AppExitResponse r) => answer = r));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const ValueKey<String>('exit-unsaved')), findsOneWidget);
    expect(find.textContaining('SQL tabs'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('exit-stay')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(answer, AppExitResponse.cancel);
    expect(scope.app.workspace, Workspace.sqlStudio);

    // An installer does not close the app either, and the tabs stay.
    expect(await prepareForExit(scope), isFalse);
    expect(scope.sqlStudio.tabs.single.editor.text, 'SELECT precious');

    // It goes on being saved afterwards.
    engine.failure = null;
    scope.sqlStudio.tabs.single.editor.text = 'SELECT saved';
    await tester.pump(const Duration(seconds: 1));
    expect(engine.openTabsJson, contains('SELECT saved'));
    await tester.pumpAndSettle();
  });

  testWidgets('saves of the open tabs never overlap', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await _pump(tester, engine);
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 1');
    engine.hold = true;
    final first = scope.openTabs.save();
    tab.editor.text = 'SELECT 2';
    final second = scope.openTabs.save();
    await tester.pump();
    expect(engine.held, hasLength(1), reason: 'an older save must not be able to finish last');
    engine.hold = false;
    engine.held.single.complete();
    await first;
    await second;
    expect(engine.openTabsJson, contains('SELECT 2'));
    await tester.pumpAndSettle();
  });

  testWidgets('saved tabs that could not be read at launch are not replaced by what is opened later', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    var scope = await _pump(tester, engine);
    scope.sqlStudio.newTab(sql: 'SELECT precious');
    await scope.openTabs.save();

    engine.readFailure = 'the database is locked';
    scope = await _relaunch(tester, engine);
    expect(scope.sqlStudio.tabs, isEmpty);
    scope.sqlStudio.newTab(sql: 'SELECT newer');
    await tester.pump(const Duration(seconds: 1));
    expect(engine.openTabsJson, contains('SELECT precious'), reason: 'the only copy');
    expect(await scope.openTabs.save(), isFalse, reason: 'the new tab is not saved, and exit must say so');

    // It can be read again: both are open, and both are saved.
    engine.readFailure = null;
    expect(await scope.openTabs.save(), isTrue);
    expect(scope.sqlStudio.tabs.map((SqlStudioTab t) => t.editor.text), unorderedEquals(<String>['SELECT newer', 'SELECT precious']));
    expect(scope.sqlStudio.active?.editor.text, 'SELECT newer', reason: 'the tab in use stays in front');
    expect(engine.openTabsJson, allOf(contains('SELECT newer'), contains('SELECT precious')));
    await tester.pumpAndSettle();
  });

  testWidgets('an exit that is given up late leaves the open tabs open and saved', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await _pump(tester, engine);
    await scope.app.createProject('/home/projects', 'Demo');
    expect(await scope.modeler.create('Shop', 'sqlite'), isTrue);
    expect(await scope.prep.create('Sales', await engine.newRecipeSource('/data/sales.csv')), isTrue);
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 1');
    scope.explorer.openSqlConsole(initialSql: 'SELECT 2');
    await tester.pumpAndSettle();

    // The model is edited, and cannot be saved, once the closing has begun.
    engine.onSessionClosed = () {
      engine
        ..onSessionClosed = null
        ..modelFailure = 'the disk is full';
      scope.modeler.edit((ModelDoc m) => m.name = 'Late');
    };
    expect(await prepareForExit(scope), isFalse);
    expect(scope.modeler.model?.name, 'Late');
    expect(scope.app.project, isNotNull);
    expect(scope.sqlStudio.tabs, <SqlStudioTab>[tab]);
    expect(scope.explorer.tabs, hasLength(1));

    tab.editor.text = 'SELECT after';
    await tester.pump(const Duration(seconds: 1));
    expect(engine.openTabsJson, contains('SELECT after'));
    engine.modelFailure = null;
    expect(await scope.modeler.flush(), isTrue);
    await tester.pumpAndSettle();
  });

  testWidgets('a slow closing that was given up does not close the tabs later', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await _pump(tester, engine);
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 1');
    await scope.openTabs.save();
    await scope.app.createProject('/home/projects', 'Demo');
    expect(await scope.prep.create('Sales', await engine.newRecipeSource('/data/sales.csv')), isTrue);
    await tester.pumpAndSettle();

    // The tabs are changed once the closing has begun, and their save hangs.
    engine.onSessionClosed = () {
      engine
        ..onSessionClosed = null
        ..hold = true;
      tab.editor.text = 'SELECT late';
    };
    bool? ready;
    unawaited(prepareForExit(scope).then((bool r) => ready = r));
    for (var i = 0; i < 30 && ready == null; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    expect(ready, isFalse);
    engine.hold = false;
    engine.held.single.complete();
    await tester.pumpAndSettle();
    expect(scope.sqlStudio.tabs, <SqlStudioTab>[tab]);
    tab.editor.text = 'SELECT after';
    await tester.pump(const Duration(seconds: 1));
    expect(engine.openTabsJson, contains('SELECT after'));
    await tester.pumpAndSettle();
  });
}
