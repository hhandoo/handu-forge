import 'dart:async';

import 'package:data_grid/data_grid.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/document_saver.dart';
import 'package:handu_forge/src/app/layout_prefs.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/explorer/explorer_tabs.dart';
import 'package:handu_forge/src/platform/file_dialogs.dart';
import 'package:handu_forge/src/shell/commands.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';

/// Save dialog stand-in: answers with [answer] and records requests.
class FakeDialogs extends FileDialogs {
  FakeDialogs(this.answer);

  String? answer;
  final List<String> suggested = <String>[];

  @override
  Future<String?> saveLocation({required String suggestedName, required String label, required List<String> extensions}) async {
    suggested.add(suggestedName);
    return answer;
  }
}

Future<AppScope> pumpApp(
  WidgetTester tester,
  FakeEngine engine, {
  bool checkUpdates = false,
  FileDialogs dialogs = const FileDialogs(),
}) async {
  tester.view.physicalSize = const Size(1600, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: checkUpdates, dialogs: dialogs));
  await tester.pumpAndSettle();
  return AppScope.of(tester.element(find.byType(Shell)));
}

/// Holds the answer to opening a project, which is open by then, and counts
/// the changes that run at once.
class _SlowProjects extends FakeEngine {
  Completer<void>? openGate;
  int changing = 0;
  int most = 0;

  @override
  Future<ProjectSummary> openProject(String path) async {
    changing++;
    most = changing > most ? changing : most;
    try {
      if (path.startsWith('/nowhere')) {
        await openGate?.future;
        throw Exception('there is no project at $path');
      }
      final p = await super.openProject(path);
      await openGate?.future;
      return p;
    } finally {
      changing--;
    }
  }
}

/// A document of the open project, as the pages keep one.
class _Document {
  _Document(this.app, this.engine) {
    app
      ..addBeforeProjectChange(save)
      ..addListener(_onApp);
    _project = app.project?.path;
    _saver.opened(text);
  }

  final AppController app;
  final FakeEngine engine;
  String? text = 'saved';
  String? _project;

  /// The project each save went into, with the text.
  final List<(String, String)> writes = <(String, String)>[];
  Completer<void>? gate;
  void Function()? onWrite;
  late final DocumentSaver _saver = DocumentSaver(
    delay: const Duration(milliseconds: 1),
    current: () => app.project == null ? null : text,
    write: (String t) async {
      await gate?.future;
      writes.add((engine.project!.path, t));
      onWrite?.call();
    },
    onError: (_) {},
    changed: () {},
  );

  void edit(String t) {
    text = t;
    _saver.schedule();
  }

  Future<void> save() async {
    if (!await _saver.flush()) {
      throw const ProjectChangeCancelled();
    }
  }

  void _onApp() {
    if (app.project?.path != _project) {
      _project = app.project?.path;
      text = null;
      _saver.opened(null);
    }
  }
}

void main() {
  group('project change', () {
    Future<(AppController, _SlowProjects)> start() async {
      final engine = _SlowProjects();
      final app = AppController(engine);
      addTearDown(app.dispose);
      await app.start();
      await app.openProject('/home/projects/first.hdw');
      return (app, engine);
    }

    test('saves again what was edited while another document was being saved', () async {
      final (app, engine) = await start();
      final a = _Document(app, engine);
      final b = _Document(app, engine)..gate = Completer<void>();
      b.edit('b');
      final closing = app.closeProject();
      await pumpEventQueue();
      a.text = 'edited late';
      b.gate!.complete();
      await closing;
      expect(app.project, isNull);
      expect(a.writes.map(((String, String) w) => w.$2), <String>['edited late']);
      expect(b.writes.map(((String, String) w) => w.$2), <String>['b']);
    });

    test('is called off when the edits do not come to an end', () async {
      final (app, engine) = await start();
      var n = 0;
      final a = _Document(app, engine);
      final b = _Document(app, engine);
      // Each is clean when its own save ends, and dirty when the other's does.
      a.onWrite = () => scheduleMicrotask(() => b.text = 'edit ${++n}');
      b.onWrite = () => scheduleMicrotask(() => a.text = 'edit ${++n}');
      a.text = 'edit';
      await app.closeProject();
      expect(app.project, isNotNull);
      expect(app.busy, isFalse);
      expect(app.changingProject, isFalse);
      expect(app.notifications.records.map((r) => r.notice.message), contains(startsWith('The project stays open')));
    });

    test('an autosave never writes into the project that opens', () async {
      final (app, engine) = await start();
      final a = _Document(app, engine);
      engine.openGate = Completer<void>();
      final opening = app.openProject('/home/projects/second.hdw');
      await pumpEventQueue();
      expect(app.changingProject, isTrue);
      a.edit('too late');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(a.writes, isEmpty);
      engine.openGate!.complete();
      expect(await opening, isTrue);
      await pumpEventQueue();
      expect(a.writes, isEmpty);
    });

    test('one that fails lets the document be saved where it belongs', () async {
      final (app, engine) = await start();
      final a = _Document(app, engine);
      engine.openGate = Completer<void>();
      final opening = app.openProject('/nowhere/missing.hdw');
      await pumpEventQueue();
      a.edit('kept');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      engine.openGate!.complete();
      expect(await opening, isFalse);
      await pumpEventQueue();
      expect(app.changingProject, isFalse);
      expect(a.writes, <(String, String)>[('/home/projects/first.hdw', 'kept')]);
      a.edit('and later');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(a.writes.last.$2, 'and later');
    });

    test('a new name asked for in one project is not given to the next', () async {
      final (app, engine) = await start();
      engine.openGate = Completer<void>();
      final opening = app.openProject('/home/projects/second.hdw');
      await pumpEventQueue();
      final renaming = app.renameProject('First, renamed');
      await pumpEventQueue();
      engine.openGate!.complete();
      await opening;
      await renaming;
      expect(engine.project!.path, '/home/projects/second.hdw');
      expect(engine.project!.name, isNot('First, renamed'));
      expect(app.project!.name, engine.project!.name);
      expect(app.notifications.records.map((r) => r.notice.message), contains(contains('was not renamed')));
      await app.renameProject('Second, renamed');
      expect(app.project!.name, 'Second, renamed');
    });

    test('two at once run one after the other', () async {
      final (app, engine) = await start();
      engine.openGate = Completer<void>();
      final second = app.openProject('/home/projects/second.hdw');
      final third = app.openProject('/home/projects/third.hdw');
      await pumpEventQueue();
      engine.openGate!.complete();
      await Future.wait(<Future<bool>>[second, third]);
      expect(engine.most, 1);
      expect(app.project!.path, '/home/projects/third.hdw');
      expect(engine.project!.path, '/home/projects/third.hdw');
    });
  });

  testWidgets('starts on the home workspace with primary actions', (WidgetTester tester) async {
    final engine = FakeEngine();
    await pumpApp(tester, engine);
    expect(engine.calls, contains('init'));
    expect(find.text('New project'), findsOneWidget);
    expect(find.text('Open data file'), findsWidgets);
    expect(find.text('Welcome to ${FakeEngine.info.name}'), findsOneWidget);
    // No update traffic when the launch check is disabled.
    expect(engine.calls.where((String c) => c.startsWith('checkUpdates')), isEmpty);
  });

  testWidgets('opens a CSV in a paged grid and sorts by header click', (WidgetTester tester) async {
    final engine = FakeEngine(rowCount: 100000);
    final scope = await pumpApp(tester, engine);
    scope.app.setWorkspace(Workspace.explorer);
    await scope.explorer.openFile('/data/people.csv');
    await tester.pumpAndSettle();

    expect(find.byType(DataGrid), findsOneWidget);
    expect(find.text('people.csv'), findsWidgets);
    expect(find.textContaining('100,000 rows'), findsOneWidget);
    // Only a page is requested, never the whole dataset.
    final pages = engine.calls.where((String c) => c.startsWith('page:')).toList();
    expect(pages, isNotEmpty);
    for (final p in pages) {
      expect(int.parse(p.split(':')[2]), lessThanOrEqualTo(1000));
    }

    final tab = scope.explorer.activeTab! as DatasetTab;
    tab.toggleSort('name');
    await tester.pumpAndSettle();
    expect(engine.calls.last, contains('name+'));
    tab.toggleSort('name');
    await tester.pumpAndSettle();
    expect(engine.calls.last, contains('name-'));

    await scope.explorer.closeActive();
    await tester.pumpAndSettle();
    expect(engine.calls, contains('closeDataset:1'));
    expect(find.byType(DataGrid), findsNothing);
  });

  testWidgets('column filters narrow rows and are sent to the engine', (WidgetTester tester) async {
    final engine = FakeEngine(rowCount: 500);
    final scope = await pumpApp(tester, engine);
    scope.app.setWorkspace(Workspace.explorer);
    await scope.explorer.openFile('/data/people.csv');
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Add column filter'));
    await tester.pumpAndSettle();
    expect(find.text('Add filter'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey<String>('filter-value')), 'ada');
    // Let the text field's pending tap timer expire before tapping elsewhere.
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.widgetWithText(FilledButton, 'Apply'));
    await tester.pumpAndSettle();

    expect(engine.calls.last, endsWith(':id contains ada'));
    expect(find.text('id contains "ada"'), findsOneWidget);
    expect(find.textContaining('1 of 500 rows match'), findsOneWidget);

    await tester.tap(find.text('Clear filters'));
    await tester.pumpAndSettle();
    expect(find.text('id contains "ada"'), findsNothing);
    expect(find.textContaining('500 rows'), findsOneWidget);
  });

  testWidgets('export never replaces an existing file without confirmation', (WidgetTester tester) async {
    final engine = FakeEngine(rowCount: 500)..existingFiles.add('/out/people.csv');
    final dialogs = FakeDialogs('/out/people.csv');
    final scope = await pumpApp(tester, engine, dialogs: dialogs);
    scope.app.setWorkspace(Workspace.explorer);
    await scope.explorer.openFile('/data/people.csv');
    await tester.pumpAndSettle();
    final tab = scope.explorer.activeTab! as DatasetTab;
    tab.toggleColumn('name');
    await tester.pumpAndSettle();

    Future<void> exportCsv() async {
      await tester.tap(find.byTooltip('Export rows'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export as CSV…'));
      await tester.pumpAndSettle();
    }

    // Declining keeps the file: only the non-overwriting attempt is made.
    await exportCsv();
    expect(dialogs.suggested.last, 'people.csv');
    expect(find.text('Replace existing file?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.calls.where((String c) => c.startsWith('exportDataset:')), <String>['exportDataset:/out/people.csv:csv:false:id:']);
    expect(engine.written, isEmpty);

    // Confirming replaces it, exporting only the visible columns.
    await exportCsv();
    await tester.tap(find.text('Replace'));
    await tester.pumpAndSettle();
    expect(engine.calls.last, 'exportDataset:/out/people.csv:csv:true:id:');
    expect(engine.written['/out/people.csv'], 500);

    // A new destination is written without asking.
    dialogs.answer = '/out/fresh';
    await exportCsv();
    expect(find.text('Replace existing file?'), findsNothing);
    expect(engine.written['/out/fresh.csv'], 500);
  });

  testWidgets('CSV exports mark formulas by default; the export menu turns it off and remembers it', (WidgetTester tester) async {
    final engine = FakeEngine(rowCount: 5);
    final dialogs = FakeDialogs('/out/people.csv');
    final scope = await pumpApp(tester, engine, dialogs: dialogs);
    scope.app.setWorkspace(Workspace.explorer);
    await scope.explorer.openFile('/data/people.csv');
    await tester.pumpAndSettle();
    expect(scope.app.layout.neutraliseCsvFormulas, isTrue);

    Future<void> exportCsv() async {
      await tester.tap(find.byTooltip('Export rows'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export as CSV…'));
      await tester.pumpAndSettle();
    }

    await exportCsv();
    expect(engine.exportNeutralise, <bool>[true]);

    // The option is in the export menu, checked.
    await tester.tap(find.byTooltip('Export rows'));
    await tester.pumpAndSettle();
    final option = find.widgetWithText(CheckboxMenuButton, 'Mark text that starts like a formula (CSV)');
    expect(tester.widget<CheckboxMenuButton>(option).value, isTrue);
    await tester.tap(option);
    await tester.pumpAndSettle();
    expect(scope.app.layout.neutraliseCsvFormulas, isFalse);
    expect(LayoutPrefs.fromJson(engine.layout).neutraliseCsvFormulas, isFalse, reason: 'remembered');
    if (find.text('Export as CSV…').evaluate().isEmpty) {
      await tester.tap(find.byTooltip('Export rows'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('Export as CSV…'));
    await tester.pumpAndSettle();
    expect(engine.exportNeutralise, <bool>[true, false]);
  });

  test('layout preferences written before the option existed keep formulas marked', () {
    expect(LayoutPrefs.fromJson('{"navCollapsed": true}').neutraliseCsvFormulas, isTrue);
    expect(LayoutPrefs.fromJson('{"neutraliseCsvFormulas": false}').neutraliseCsvFormulas, isFalse);
    expect(const LayoutPrefs().neutraliseCsvFormulas, isTrue);
  });

  testWidgets('database files list tables and open them read-only', (WidgetTester tester) async {
    final engine = FakeEngine(rowCount: 20);
    final scope = await pumpApp(tester, engine);
    scope.app.setWorkspace(Workspace.explorer);
    await scope.explorer.openFile('/data/shop.db');
    await tester.pumpAndSettle();

    expect(engine.calls, contains('listDb:/data/shop.db'));
    expect(find.text('customers'), findsOneWidget);
    expect(find.text('big_customers'), findsOneWidget);
    expect(find.textContaining('read-only'), findsOneWidget);

    await tester.tap(find.text('customers'));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('openTable:main.customers'));
    final tab = scope.explorer.activeTab! as DatasetTab;
    expect(tab.databasePath, '/data/shop.db');
    expect(find.byType(DataGrid), findsOneWidget);
    // SQLite tables: no profile, no console query; CSV export only.
    final profile = tester.widget<InkWell>(
      find.descendant(of: find.byTooltip('Column profiles are available for files and DuckDB tables'), matching: find.byType(InkWell)),
    );
    expect(profile.onTap, isNull);
    expect(tab.opened.exportFormats, <ExportFormatDto>[ExportFormatDto.csv]);

    // Opening the same object again focuses the existing tab.
    final count = scope.explorer.tabs.length;
    await scope.explorer.openDatabaseObject(
      scope.explorer.tabs.first as DatabaseTab,
      const DbObjectDto(schema: 'main', name: 'customers', isView: false),
    );
    expect(scope.explorer.tabs.length, count);
  });

  testWidgets('SQL console exports the full result of the last query', (WidgetTester tester) async {
    final engine = FakeEngine();
    final dialogs = FakeDialogs('/out/result.parquet');
    final scope = await pumpApp(tester, engine, dialogs: dialogs);
    scope.app.setWorkspace(Workspace.explorer);
    final tab = scope.explorer.openSqlConsole(initialSql: 'SELECT 42 AS answer');
    await tester.pumpAndSettle();
    expect(tab.exportableSql, isNull);
    await tab.run();
    await tester.pumpAndSettle();
    expect(tab.exportableSql, 'SELECT 42 AS answer');

    await tester.tap(find.byTooltip('Export the full result (ignores the row limit)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export as Parquet…'));
    await tester.pumpAndSettle();
    expect(engine.calls.last, 'exportSql:${tab.session}:SELECT 42 AS answer:/out/result.parquet:parquet:false');
  });

  testWidgets('each SQL console has its own engine session', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpApp(tester, engine);
    scope.app.setWorkspace(Workspace.explorer);
    final first = scope.explorer.openSqlConsole(initialSql: 'SELECT 1');
    final second = scope.explorer.openSqlConsole(initialSql: 'SELECT 2');
    await tester.pumpAndSettle();
    expect(first.session, isNot(second.session));

    await first.run();
    await second.run();
    expect(engine.sqlSessions, <int>{first.session, second.session});

    await second.cancel();
    expect(engine.calls.where((String c) => c.startsWith('cancelSql')), <String>['cancelSql:${second.session}']);

    await scope.explorer.closeTab(scope.explorer.tabs.indexOf(second));
    await tester.pumpAndSettle();
    expect(engine.sqlSessions, <int>{first.session});
  });

  testWidgets('closing a SQL console while its query runs is safe', (WidgetTester tester) async {
    final engine = FakeEngine()..sqlGate = Completer<void>();
    final scope = await pumpApp(tester, engine);
    scope.app.setWorkspace(Workspace.explorer);
    final tab = scope.explorer.openSqlConsole(initialSql: 'SELECT 42 AS answer');
    await tester.pumpAndSettle();
    final running = tab.run();
    await tester.pump();
    expect(tab.running, isTrue);
    expect(find.text('Running query'), findsOneWidget);
    expect(find.text('0:00'), findsOneWidget);

    await scope.explorer.closeActive();
    expect(engine.calls, contains('closeSqlSession:${tab.session}'));
    engine.sqlGate!.complete();
    await running;
    await tester.pumpAndSettle();
    expect(tab.isClosed, isTrue);
    expect(tab.resultSource, isNull, reason: 'no grid source is created for a closed tab');
    expect(tester.takeException(), isNull);
  });

  testWidgets('opening the same file twice concurrently creates one tab', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpApp(tester, engine);
    scope.app.setWorkspace(Workspace.explorer);
    await Future.wait(<Future<void>>[scope.explorer.openFile('/data/people.csv'), scope.explorer.openFile('/data/people.csv')]);
    await tester.pumpAndSettle();
    expect(scope.explorer.tabs.length, 1);
    expect(engine.calls.where((String c) => c == 'open:/data/people.csv').length, 1);
    expect(scope.explorer.opening, isFalse);
  });

  testWidgets('unsupported files explain why instead of failing', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpApp(tester, engine);
    scope.app.setWorkspace(Workspace.explorer);
    await scope.explorer.openFile('/data/archive.bin');
    await tester.pumpAndSettle();
    expect(find.text('Planned for a later phase.'), findsOneWidget);
  });

  testWidgets('SQL console runs queries and shows errors', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpApp(tester, engine);
    scope.app.setWorkspace(Workspace.explorer);
    final tab = scope.explorer.openSqlConsole(initialSql: 'SELECT 42 AS answer');
    await tester.pumpAndSettle();
    await tab.run();
    await tester.pumpAndSettle();
    expect(engine.calls, contains('sql:SELECT 42 AS answer'));
    expect(find.text('42'), findsOneWidget);
    expect(find.textContaining(RegExp(r'\b1 row\b')), findsOneWidget);

    tab.editor.text = 'SELECT boom';
    await tab.run();
    await tester.pumpAndSettle();
    expect(find.textContaining('syntax error'), findsOneWidget);
  });

  testWidgets('offline mode is a user-visible switch persisted through the engine', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpApp(tester, engine);
    scope.app.setWorkspace(Workspace.settings);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Offline mode'));
    await tester.pumpAndSettle();
    expect(engine.network.offlineMode, isTrue);
    expect(scope.app.network.offlineMode, isTrue);
    final tile = tester.widget<HdsSwitch>(
      find.descendant(of: find.widgetWithText(SettingRow, 'Offline mode'), matching: find.byType(HdsSwitch)),
    );
    expect(tile.value, isTrue);
    // The status bar shows the offline indicator.
    expect(find.textContaining('Offline'), findsWidgets);
  });

  testWidgets('available update prompts with all four choices and never auto-installs', (WidgetTester tester) async {
    final engine = FakeEngine(
      update: const UpdateStatus(
        state: UpdateState.available,
        currentVersion: '0.1.0',
        latestVersion: '0.2.0',
        releaseNotes: 'Faster grids.',
        artifactName: 'handu-forge-0.2.0-linux-x64.AppImage',
        artifactSize: 1024,
        prerelease: false,
        message: 'Version 0.2.0 is available.',
        shouldNotify: true,
      ),
    );
    await pumpApp(tester, engine, checkUpdates: true);
    await tester.pumpAndSettle();
    expect(engine.calls, contains('checkUpdates:false'));
    expect(find.text('Download update'), findsOneWidget);
    expect(find.text('View release notes'), findsOneWidget);
    expect(find.text('Remind me later'), findsOneWidget);
    expect(find.text('Skip this version'), findsOneWidget);

    await tester.tap(find.text('Skip this version'));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('skip:0.2.0'));
    expect(engine.calls.where((String c) => c.startsWith('install')), isEmpty);
  });

  test('guarded commands report sync and async failures instead of throwing', () async {
    final errors = <Object>[];
    final failing = <VoidCallback>[
      AppCommand(id: 'a', label: 'Async', run: () async => throw StateError('async')).guarded(errors.add).run,
      AppCommand(id: 's', label: 'Sync', run: () => throw StateError('sync')).guarded(errors.add).run,
    ];
    for (final run in failing) {
      run();
    }
    await Future<void>.delayed(Duration.zero);
    expect(errors.map((Object e) => (e as StateError).message), unorderedEquals(<String>['async', 'sync']));
  });

  test('describeError strips bridge wrappers', () {
    expect(describeError(Exception('nope')), 'nope');
    expect(
      describeError(Exception('Binder Error: no column "x"\n\nStack backtrace:\n   0: anyhow::error\n   1: main')),
      'Binder Error: no column "x"',
    );
  });

  test('describeTime shows engine timestamps as local minutes', () {
    final local = DateTime.utc(2026, 12, 18, 14, 5, 29).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    expect(
      describeTime('2026-12-18T14:05:29.078904544+00:00'),
      '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}',
    );
    expect(describeTime(''), '');
    expect(describeTime('yesterday'), 'yesterday');
  });
}
