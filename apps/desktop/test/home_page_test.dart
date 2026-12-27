// The start page: its actions, the project's name and the recent projects.
import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/home/home_page.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';

class _Engine extends FakeEngine {
  List<RecentProjectDto> recent = const <RecentProjectDto>[];

  @override
  Future<List<RecentProjectDto>> recentProjects() async => recent;

  @override
  Future<void> forgetRecentProject(String path) async {
    recent = <RecentProjectDto>[
      for (final r in recent)
        if (r.path != path) r,
    ];
  }
}

/// Holds back or refuses what the project contains, or refuses the
/// connections, and counts how often it is asked.
class _TroubledEngine extends FakeEngine {
  Future<List<DatasetRefDto>> Function() datasets = () async => const <DatasetRefDto>[];
  bool connectionsFail = false;
  int connectionReads = 0;

  @override
  Future<List<DatasetRefDto>> projectDatasets() => datasets();

  @override
  Future<ConnectionTreeDto> connectionTree() async {
    connectionReads++;
    if (connectionsFail) {
      throw Exception('the metadata is locked');
    }
    return super.connectionTree();
  }
}

const DatasetRefDto _dataset = DatasetRefDto(id: 'd1', name: 'people.csv', sourcePath: '/data/people.csv', format: 'csv');

Future<AppScope> _open(WidgetTester tester, FakeEngine engine, {Size size = const Size(1440, 1200)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null));
  await tester.pumpAndSettle();
  return AppScope.of(tester.element(find.byType(Shell)));
}

Finder _home(Finder f) => find.descendant(of: find.byType(HomePage), matching: f);

HdsPressable _pressable(WidgetTester tester, String text) =>
    tester.widget(find.ancestor(of: _home(find.text(text)), matching: find.byType(HdsPressable)).first);

void main() {
  testWidgets('without a project it welcomes, and says what the disabled actions need', (WidgetTester tester) async {
    await _open(tester, FakeEngine());
    expect(_home(find.text('Welcome to handuFORGE')), findsOneWidget);
    expect(_home(find.text(FakeEngine.info.tagline)), findsNothing);
    expect(_home(find.text('New project')), findsOneWidget);
    expect(_pressable(tester, 'Open data file').onPressed, isNotNull);
    expect(_pressable(tester, 'New recipe').onPressed, isNull);
    expect(_pressable(tester, 'New data model').onPressed, isNull);
    expect(_home(find.text('Open or create a project first')), findsNWidgets(2));
  });

  testWidgets('the text of an empty section starts where its title row starts', (WidgetTester tester) async {
    await _open(tester, FakeEngine());
    final icon = tester.getTopLeft(_home(find.byIcon(Icons.history)));
    expect(tester.getTopLeft(_home(find.textContaining('No recent projects.'))).dx, icon.dx);
  });

  testWidgets('a project is renamed; an empty name cannot be sent', (WidgetTester tester) async {
    final scope = await _open(tester, FakeEngine());
    await scope.app.createProject('/home/projects', 'Demo');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey<String>('rename-project'));
    final confirm = find.widgetWithText(FilledButton, 'Rename');
    expect(tester.widget<TextField>(field).controller!.text, 'Demo');

    await tester.enterText(field, '  ');
    await tester.pump();
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(field, findsOneWidget);

    await tester.enterText(field, 'Sales');
    await tester.pump();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(field, findsNothing);
    expect(scope.app.project!.name, 'Sales');
  });

  testWidgets('a recent project that is gone cannot be opened, but can be removed from the list', (WidgetTester tester) async {
    final engine = _Engine()
      ..recent = const <RecentProjectDto>[
        RecentProjectDto(path: '/p/here', name: 'Here', lastOpenedAt: '2026-01-02T03:04:05Z', exists: true),
        RecentProjectDto(path: '/p/gone', name: 'Gone', lastOpenedAt: '2026-01-02T03:04:05Z', exists: false),
      ];
    await _open(tester, engine);
    expect(_pressable(tester, 'Here').onPressed, isNotNull);
    expect(_pressable(tester, 'Gone').onPressed, isNull);
    final remove = _home(find.byTooltip('Remove from list (the project is not deleted)'));
    expect(remove, findsNWidgets(2));
    await tester.tap(remove.last);
    await tester.pumpAndSettle();
    expect(_home(find.text('Gone')), findsNothing);
    expect(_home(find.text('Here')), findsOneWidget);
  });

  testWidgets('an action is started with the keyboard', (WidgetTester tester) async {
    final scope = await _open(tester, FakeEngine());
    Focus.of(tester.element(_home(find.text('New SQL query')))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(scope.sqlStudio.tabs, hasLength(1));
  });

  testWidgets('it fits the smallest window, with and without a project', (WidgetTester tester) async {
    final scope = await _open(tester, FakeEngine(), size: const Size(800, 560));
    expect(tester.takeException(), isNull);
    await scope.app.createProject('/home/projects', 'Demo');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  for (final project in <bool>[false, true]) {
    testWidgets('large text fits the smallest window${project ? ' with a project' : ''}, and everything can be reached', (
      WidgetTester tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final engine = _Engine()
        ..recent = const <RecentProjectDto>[
          RecentProjectDto(path: '/p/a/long/path/here', name: 'Here', lastOpenedAt: '2026-01-02T03:04:05Z', exists: true),
        ];
      final scope = await _open(tester, engine, size: const Size(800, 560));
      if (project) {
        await scope.app.createProject('/home/projects', 'Demo');
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
      final scroll = find.descendant(of: find.byType(HomePage), matching: find.byType(Scrollable)).first;
      for (final text in <String>[if (!project) 'New project', 'Open data file', 'New data model', 'Recent projects', 'Settings']) {
        await tester.scrollUntilVisible(_home(find.text(text)).first, 100, scrollable: scroll);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: text);
      }
      // The description of an action is not cut off by its card.
      await tester.scrollUntilVisible(_home(find.text('Open data file')), -100, scrollable: scroll);
      final card = tester.getRect(find.ancestor(of: _home(find.text('Open data file')), matching: find.byType(HdsPressable)).first);
      final about = tester.getRect(_home(find.textContaining('CSV, Parquet')));
      expect(about.bottom, lessThanOrEqualTo(card.bottom));
      expect(about.height, greaterThan(50), reason: 'two lines of it');
    });
  }

  testWidgets('connections that cannot be read are asked for once, not on every frame', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final engine = _TroubledEngine()..connectionsFail = true;
    await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final reads = engine.connectionReads;
    expect(reads, greaterThan(0));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(engine.connectionReads, reads);
  });

  testWidgets('the contents show no number before they are read, and a failed read can be tried again', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await _open(tester, engine);
    final first = Completer<List<DatasetRefDto>>();
    engine.datasets = () => first.future;
    await scope.app.createProject('/home/projects', 'Demo');
    await tester.pump(const Duration(milliseconds: 300));
    expect(_home(find.text('Datasets')), findsOneWidget);
    expect(_home(find.text('Datasets (0)')), findsNothing);

    first.completeError(Exception('the project is locked'));
    await tester.pumpAndSettle();
    expect(_home(find.text('the project is locked')), findsOneWidget);

    engine.datasets = () async => const <DatasetRefDto>[_dataset];
    await tester.tap(_home(find.byTooltip('Refresh')));
    await tester.pumpAndSettle();
    expect(_home(find.text('the project is locked')), findsNothing);
    expect(_home(find.text('Datasets (1)')), findsOneWidget);
    expect(_home(find.text('people.csv')), findsOneWidget);
  });

  testWidgets('another project never shows the datasets of the one before', (WidgetTester tester) async {
    final engine = _TroubledEngine()..datasets = () async => const <DatasetRefDto>[_dataset];
    final scope = await _open(tester, engine);
    await scope.app.createProject('/home/projects', 'Demo');
    await tester.pumpAndSettle();
    expect(_home(find.text('people.csv')), findsOneWidget);

    final next = Completer<List<DatasetRefDto>>();
    engine.datasets = () => next.future;
    await scope.app.createProject('/home/projects', 'Other');
    await tester.pump(const Duration(milliseconds: 300));
    expect(_home(find.text('people.csv')), findsNothing);
    next.complete(const <DatasetRefDto>[]);
    await tester.pumpAndSettle();
    expect(_home(find.text('Datasets (0)')), findsOneWidget);
  });
}
