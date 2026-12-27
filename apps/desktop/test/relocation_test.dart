// The move of an earlier version's data: the question before the start, every
// state of the move, the notice on the start page and Settings > Storage.
// Nothing here is a real folder of the app; the engine is the fake one.
import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/relocation_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/settings/storage_section.dart';
import 'package:handu_forge/src/shell/folders.dart';
import 'package:handu_forge/src/shell/relocation_panel.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
import 'golden_fonts.dart';
import 'prep_test.dart' show QueueDialogs;

/// An engine whose look and move wait for the test, or fail as it says.
class MoveEngine extends FakeEngine {
  Completer<void>? planGate;
  Object? planError;
  Object? storageError;

  /// Holds back answers of [storageInfo]: each says what was so when asked.
  Completer<void>? storageGate;

  /// The running move; [say] sends its events.
  StreamController<RelocationProgressDto>? running;
  bool scripted = false;

  /// What [relocationStartOver] leaves, or throws.
  List<String> kept = const <String>[];
  Object? startOverError;
  Object? acknowledgeError;

  /// Holds back [acknowledgeRelocation], as the engine does while it still
  /// checks the moved environments.
  Completer<void>? acknowledgeGate;

  @override
  Future<EngineStatus> init({String? dataDirOverride}) {
    calls.add('dataDir:$dataDirOverride');
    return super.init(dataDirOverride: dataDirOverride);
  }

  @override
  Future<RelocationPlanDto?> relocationPlan() async {
    final plan = await super.relocationPlan();
    await planGate?.future;
    if (planError case final Object e) {
      throw e;
    }
    return plan;
  }

  @override
  Stream<RelocationProgressDto> runRelocation() {
    if (!scripted) {
      return super.runRelocation();
    }
    calls.add('runRelocation');
    return (running = StreamController<RelocationProgressDto>()).stream;
  }

  void say(String phase, {int done = 0, int total = 0, String item = ''}) =>
      running!.add(RelocationProgressDto(phase: phase, doneBytes: done, totalBytes: total, item: item, finished: false, cancelled: false));

  Future<void> end({String? error, String? kind, bool cancelled = false}) async {
    running!.add(ended(error: error, kind: kind, cancelled: cancelled));
    await running!.close();
  }

  @override
  Future<StorageInfoDto> storageInfo() async {
    calls.add('storageInfo');
    if (storageError case final Object e) {
      throw e;
    }
    final now = await super.storageInfo();
    await storageGate?.future;
    return now;
  }

  @override
  Future<List<String>> relocationStartOver() async {
    await super.relocationStartOver();
    if (startOverError case final Object e) {
      throw e;
    }
    return kept;
  }

  @override
  Future<void> acknowledgeRelocation() async {
    await acknowledgeGate?.future;
    if (acknowledgeError case final Object e) {
      calls.add('acknowledgeRelocation');
      throw e;
    }
    await super.acknowledgeRelocation();
  }

  int count(String call) => calls.where((String c) => c == call).length;
}

RelocationProgressDto ended({String? error, String? kind, bool cancelled = false}) => RelocationProgressDto(
  phase: 'checking',
  doneBytes: 0,
  totalBytes: 0,
  item: '',
  finished: true,
  error: error,
  blockedKind: kind,
  cancelled: cancelled,
);

const String oldFolder = '/home/someone/.local/share/old-name';
const String newFolder = '/home/someone/.local/share/new-name';

RelocationPlanDto planOf({
  String? blocked,
  String? kind,
  bool autoStart = true,
  String? lastProblem,
  List<String> linked = const <String>[],
}) => RelocationPlanDto(
  from: oldFolder,
  to: newFolder,
  projectsTo: '/home/someone/projects',
  bytes: 1181116006,
  files: 1234,
  projectNames: const <String>['Sales', 'Shop', 'Weather', 'Trains', 'Budget', 'Books'],
  environments: const <String>['etl', 'reports'],
  linked: linked,
  blocked: blocked,
  blockedKind: kind,
  autoStart: autoStart,
  lastProblem: lastProblem,
);

RelocationReceiptDto receipt({
  bool seen = false,
  bool needed = false,
  List<String> notes = const <String>[],
  List<String> paused = const <String>[],
  List<RelocationItemDto> environments = const <RelocationItemDto>[],
  List<RelocationItemDto> projects = const <RelocationItemDto>[],
  List<RelocationPointerDto> pointing = const <RelocationPointerDto>[],
  int more = 0,
  List<String> leftBehind = const <String>[],
  List<String> earlier = const <String>[],
  String unit = 'none',
  String? unitProblem,
}) => RelocationReceiptDto(
  finishedAt: '2026-12-26T10:00:00Z',
  appVersion: '0.3.0',
  from: oldFolder,
  to: newFolder,
  files: 1234,
  bytes: 1181116006,
  projects: projects,
  environments: environments,
  leftBehind: leftBehind,
  linked: const <String>[],
  stillPointing: pointing,
  stillPointingMore: more,
  pausedSchedules: paused,
  setAside: const <String>[],
  earlierCopies: earlier,
  notes: notes,
  unit: unit,
  unitProblem: unitProblem,
  seen: seen,
  oldFolderNeeded: needed,
);

StorageInfoDto oldInUse({String? lastProblem}) => StorageInfoDto(
  configDir: oldFolder,
  dataDir: oldFolder,
  stateDir: oldFolder,
  logDir: '$oldFolder/logs',
  cacheDir: '/cache',
  runtimesDir: '$oldFolder/runtimes',
  pythonEnvsDir: '$oldFolder/python-envs',
  projectsDir: '$oldFolder/projects',
  projectsDirIsDefault: true,
  isOverride: false,
  usingOldFolder: true,
  alsoFound: const <String>[],
  lastProblem: lastProblem,
);

Finder key(String k) => find.byKey(ValueKey<String>(k));

Future<void> pumpMove(
  WidgetTester tester,
  FakeEngine engine, {
  Size size = const Size(800, 560),
  String? dataDir,
  QueueDialogs? dialogs,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    HanduForgeApp(
      engine: engine,
      checkUpdatesOnLaunch: false,
      healthCheckInterval: null,
      dataDirOverride: dataDir,
      dialogs: dialogs ?? QueueDialogs(),
    ),
  );
  await frames(tester);
}

/// A moving bar never settles.
Future<void> frames(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

AppScope scopeOf(WidgetTester tester) => AppScope.of(tester.element(find.byType(Shell)));

/// The app opened its data, after everything named in [before].
void expectOpened(WidgetTester tester, FakeEngine engine) {
  expect(find.byType(Shell), findsOneWidget);
  expect(find.byType(RelocationPanel), findsNothing);
  expect(engine.calls.where((String c) => c == 'init'), hasLength(1));
}

/// Everything the panel offers can be seen and pressed in the smallest window.
void expectButtons(WidgetTester tester, List<String> keys) {
  expect(tester.takeException(), isNull);
  final all = find.descendant(
    of: find.byType(RelocationPanel),
    matching: find.byWidgetPredicate((Widget w) => w is FilledButton || w is OutlinedButton),
  );
  expect(<String>[for (final e in all.evaluate()) (e.widget.key! as ValueKey<String>).value], keys);
  for (final k in keys) {
    final r = tester.getRect(key(k));
    expect(r.top >= 0 && r.bottom <= 560, isTrue, reason: '$k is at $r');
    expect(key(k).hitTestable(), findsOneWidget, reason: k);
  }
}

bool enabled(WidgetTester tester, String k) => tester.widget<ButtonStyleButton>(key(k)).onPressed != null;

void main() {
  // What fits a small window depends on the real letters.
  setUpAll(() => loadGoldenFonts('../../packages/design_system/fonts'));

  group('before the start', () {
    testWidgets('without old data the engine opens at once, and is asked first', (WidgetTester tester) async {
      final engine = MoveEngine();
      await pumpMove(tester, engine);
      expectOpened(tester, engine);
      expect(engine.calls.indexOf('relocationPlan'), lessThan(engine.calls.indexOf('init')));
      expect(engine.calls, isNot(contains('runRelocation')));
    });

    testWidgets('with a data folder given as an argument nothing is looked for', (WidgetTester tester) async {
      final engine = MoveEngine()..relocation = planOf();
      await pumpMove(tester, engine, dataDir: '/given');
      expectOpened(tester, engine);
      expect(engine.calls, contains('dataDir:/given'));
      expect(engine.calls, isNot(contains('relocationPlan')));
    });

    testWidgets('the move is offered and never starts by itself', (WidgetTester tester) async {
      final engine = MoveEngine()..relocation = planOf(linked: const <String>['/mnt/big/warehouses']);
      await pumpMove(tester, engine);
      await tester.pump(const Duration(minutes: 5));
      expect(key('relocation-offered'), findsOneWidget);
      expect(engine.calls, isNot(contains('runRelocation')));
      expect(engine.calls, isNot(contains('init')));
      expect(find.text(oldFolder), findsOneWidget);
      expect(find.text(newFolder), findsOneWidget);
      expect(find.text('Sales, Shop, Weather and 3 more'), findsOneWidget);
      expect(find.text('1.1 GB in 1,234 files'), findsOneWidget);
      expect(find.text('/mnt/big/warehouses'), findsOneWidget);
      expect(find.textContaining('original files stay where they are'), findsOneWidget);
      expect(key('relocation-warning'), findsNothing);
      expectButtons(tester, <String>['relocation-move', 'relocation-old-folder']);

      await tester.tap(key('relocation-old-folder'));
      await tester.pumpAndSettle();
      expectOpened(tester, engine);
      expect(engine.calls, isNot(contains('runRelocation')));
      expect(engine.calls, isNot(contains('cancelRelocation')), reason: 'nothing ran');
    });

    testWidgets('an interrupted attempt is named, and can begin anew', (WidgetTester tester) async {
      final engine = MoveEngine()
        ..relocation = planOf(lastProblem: 'the app ended while it moved the data')
        ..kept = const <String>['/home/someone/projects/Sales.hdw'];
      await pumpMove(tester, engine);
      expect(find.textContaining('The app ended while it moved the data.'), findsOneWidget);
      expectButtons(tester, <String>['relocation-move', 'relocation-old-folder', 'relocation-start-over']);
      await tester.tap(key('relocation-start-over'));
      await frames(tester);
      expect(find.text('Delete the unfinished copy?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await frames(tester);
      expect(engine.count('relocationStartOver'), 0, reason: 'it was not agreed to');
      expectButtons(tester, <String>['relocation-move', 'relocation-old-folder', 'relocation-start-over']);
      await tester.tap(key('relocation-start-over'));
      await frames(tester);
      await tester.tap(find.text('Delete the copy'));
      await frames(tester);
      expect(engine.count('relocationStartOver'), 1);
      expect(engine.count('relocationPlan'), 2, reason: 'offered again');
      expect(
        find.descendant(of: key('relocation-kept'), matching: find.textContaining('/home/someone/projects/Sales.hdw')),
        findsOneWidget,
      );
      expect(engine.calls, isNot(contains('runRelocation')));
    });

    testWidgets('after several failures the old folder is the first choice', (WidgetTester tester) async {
      final engine = MoveEngine()..relocation = planOf(autoStart: false, lastProblem: 'the disk was removed');
      await pumpMove(tester, engine);
      expect(
        find.textContaining('Several attempts in a row did not work. The last attempt did not work: The disk was removed.'),
        findsOneWidget,
      );
      expectButtons(tester, <String>['relocation-old-folder', 'relocation-move', 'relocation-start-over']);
      expect(tester.widget(key('relocation-old-folder')), isA<FilledButton>());
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expectOpened(tester, engine);
      expect(engine.calls, isNot(contains('runRelocation')));
    });

    testWidgets('data that cannot be looked at does not lock the app', (WidgetTester tester) async {
      final engine = MoveEngine()
        ..relocation = planOf()
        ..planError = Exception('$oldFolder: Permission denied');
      await pumpMove(tester, engine);
      expect(key('relocation-failed'), findsOneWidget);
      expect(find.text('$oldFolder: Permission denied.'), findsOneWidget);
      expectButtons(tester, <String>['relocation-retry', 'relocation-old-folder']);
      engine.planError = null;
      await tester.tap(key('relocation-retry'));
      await frames(tester);
      expect(key('relocation-offered'), findsOneWidget, reason: 'nobody has asked for the move yet');
      expect(engine.calls, isNot(contains('runRelocation')));
    });

    testWidgets('a start that failed offers the move again', (WidgetTester tester) async {
      final engine = _FailingInit()..relocation = planOf();
      await pumpMove(tester, engine);
      await tester.tap(key('relocation-old-folder'));
      await tester.pumpAndSettle();
      await tester.tap(key('startup-retry'));
      await frames(tester);
      expect(key('relocation-offered'), findsOneWidget);
    });
  });

  group('moving', () {
    testWidgets('shows real progress, then opens the data and says where it is', (WidgetTester tester) async {
      final semantics = tester.ensureSemantics();
      final engine = MoveEngine()
        ..relocation = planOf()
        ..scripted = true;
      await pumpMove(tester, engine);
      await tester.tap(key('relocation-move'));
      await frames(tester);
      expect(find.text('Checking your data'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing, reason: 'nothing is counted yet');
      expectButtons(tester, <String>['relocation-old-folder']);

      engine.say('waiting', item: '2 background runs');
      await frames(tester);
      expect(find.text('Waiting for 2 background runs to finish'), findsOneWidget);

      engine.say('copying', done: 432013312, total: 1181116006, item: 'projects/Sales.hdw');
      await frames(tester);
      expect(find.text('Copying'), findsOneWidget);
      expect(find.text('projects/Sales.hdw'), findsOneWidget);
      expect(find.text('412.0 MB of 1.1 GB'), findsOneWidget);
      expect(find.text('37%'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('projects/Sales')), findsNothing, reason: 'not read out for every file');
      expect(tester.getSemantics(key('relocation-phase')), isSemantics(isLiveRegion: true, label: 'Copying'));
      expectButtons(tester, <String>['relocation-old-folder']);

      for (final (phase, text) in <(String, String)>[
        ('verifying', 'Comparing the copy with the original'),
        ('updating', 'Updating the copy'),
        ('switching', 'Changing to the new folder'),
        ('finishing', 'Finishing'),
      ]) {
        engine.say(phase);
        await frames(tester);
        expect(find.text(text), findsOneWidget);
        expect(tester.takeException(), isNull);
        expect(enabled(tester, 'relocation-old-folder'), phase == 'verifying' || phase == 'updating', reason: phase);
      }
      expect(engine.calls, isNot(contains('init')), reason: 'the data is not opened while it moves');

      engine.storage = engine.storageWith(relocation: receipt());
      await engine.end();
      await tester.pumpAndSettle();
      expectOpened(tester, engine);
      final said = scopeOf(tester).app.notifications.records.map((r) => r.notice.message);
      expect(said, contains('Your data is now in $newFolder. The original is still in $oldFolder.'));
      expect(key('home-moved'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('the old folder can be chosen while it copies: the move ends before the data opens', (WidgetTester tester) async {
      final engine = MoveEngine()
        ..relocation = planOf()
        ..scripted = true;
      await pumpMove(tester, engine);
      await tester.tap(key('relocation-move'));
      await frames(tester);
      engine.say('copying', done: 1, total: 2);
      await frames(tester);
      await tester.tap(key('relocation-old-folder'));
      await frames(tester);
      expect(engine.calls, contains('cancelRelocation'));
      expect(find.text('Stopping…'), findsOneWidget);
      expect(enabled(tester, 'relocation-old-folder'), isFalse);
      expect(engine.calls, isNot(contains('init')));
      // The engine may have missed the first one.
      await tester.pump(const Duration(seconds: 1));
      expect(engine.count('cancelRelocation'), greaterThan(1));
      await engine.end(cancelled: true);
      await tester.pumpAndSettle();
      expectOpened(tester, engine);
    });

    testWidgets('a move that was stopped can go on', (WidgetTester tester) async {
      final engine = MoveEngine()
        ..relocation = planOf()
        ..scripted = true;
      await pumpMove(tester, engine);
      await tester.tap(key('relocation-move'));
      await frames(tester);
      await engine.end(cancelled: true);
      await frames(tester);
      expect(key('relocation-cancelled'), findsOneWidget);
      expectButtons(tester, <String>['relocation-retry', 'relocation-old-folder']);
      expect(engine.calls, isNot(contains('init')));
      await tester.tap(key('relocation-retry'));
      await frames(tester);
      expect(engine.count('runRelocation'), 2);
      await engine.end();
      await tester.pumpAndSettle();
      expectOpened(tester, engine);
    });

    testWidgets('a damaged project stops the move; it is named, and the app goes on without it', (WidgetTester tester) async {
      const why = 'projects/Sales.hdw/metadata.sqlite: database disk image is malformed';
      final engine = MoveEngine()
        ..relocation = planOf()
        ..scripted = true;
      await pumpMove(tester, engine);
      await tester.tap(key('relocation-move'));
      await frames(tester);
      await engine.end(error: why);
      await frames(tester);
      expect(key('relocation-failed'), findsOneWidget);
      expect(find.text('$why.'), findsOneWidget, reason: 'the name of a file is not changed');
      // The desktop is light in a test; the splash is dark in both themes.
      final reason = tester.widget<EditableText>(find.descendant(of: key('relocation-problem'), matching: find.byType(EditableText)));
      expect(reason.style.color, HdsColors.dark.text);
      expect(find.textContaining('old folder was not changed'), findsOneWidget);
      expectButtons(tester, <String>['relocation-retry', 'relocation-start-over', 'relocation-old-folder']);

      // Trying again moves at once: it was asked for.
      await tester.tap(key('relocation-retry'));
      await frames(tester);
      expect(engine.count('runRelocation'), 2);
      await engine.end(error: why);
      await frames(tester);

      engine.startOverError = Exception('another handuFORGE window is moving your data');
      await tester.tap(key('relocation-start-over'));
      await frames(tester);
      await tester.tap(find.text('Delete the copy'));
      await frames(tester);
      expect(find.text('Another handuFORGE window is moving your data.'), findsOneWidget);

      await tester.tap(key('relocation-old-folder'));
      await tester.pumpAndSettle();
      expectOpened(tester, engine);
    });

    testWidgets('a move that ends without an answer, or breaks, is a failed one', (WidgetTester tester) async {
      final engine = MoveEngine()
        ..relocation = planOf()
        ..scripted = true;
      await pumpMove(tester, engine);
      await tester.tap(key('relocation-move'));
      await frames(tester);
      await engine.running!.close();
      await frames(tester);
      expect(find.text('The move ended without an answer.'), findsOneWidget);
      await tester.tap(key('relocation-retry'));
      await frames(tester);
      engine.running!.addError(Exception('the engine panicked'));
      await frames(tester);
      expect(find.text('The engine panicked.'), findsOneWidget);
      expect(engine.calls, isNot(contains('init')));
    });

    for (final (kind, why, title, buttons) in <(String, String, String, List<String>)>[
      (
        'app_open',
        'handuFORGE is open in another window (process 42). Close it first',
        'handuFORGE is open in another window',
        <String>['relocation-retry', 'relocation-old-folder'],
      ),
      (
        'runs_in_progress',
        '2 background runs have not finished yet',
        'Background runs are not finished',
        <String>['relocation-move', 'relocation-old-folder'],
      ),
      (
        'runtime_wont_stop',
        'the background runtime (process 42) does not stop',
        'The background runtime does not stop',
        <String>['relocation-retry', 'relocation-old-folder'],
      ),
      (
        'no_space',
        'there is not enough space at $newFolder: 1200 MB are needed, 90 MB are free',
        'There is not enough space',
        <String>['relocation-retry', 'relocation-old-folder'],
      ),
      (
        'not_writable',
        '$newFolder cannot be written to: Permission denied',
        'The new folder cannot be written to',
        <String>['relocation-retry', 'relocation-old-folder'],
      ),
      ('something_new', 'the moon is full', 'Your data cannot be moved now', <String>['relocation-retry', 'relocation-old-folder']),
    ]) {
      testWidgets('blocked: $kind', (WidgetTester tester) async {
        final engine = MoveEngine()
          ..relocation = planOf(blocked: why, kind: kind)
          ..scripted = true;
        await pumpMove(tester, engine);
        expect(key('relocation-blocked'), findsOneWidget);
        expect(find.text(title), findsOneWidget);
        expect(find.text(asSentence(why)), findsOneWidget);
        expectButtons(tester, buttons);

        if (kind == 'runs_in_progress') {
          await tester.tap(key('relocation-move'));
          await frames(tester);
          expect(engine.count('runRelocation'), 1, reason: 'the move waits for them itself');
          await engine.end(cancelled: true);
          await frames(tester);
          return;
        }
        // Still in the way, then gone: it is offered, not started.
        await tester.tap(key('relocation-retry'));
        await frames(tester);
        expect(key('relocation-blocked'), findsOneWidget);
        engine.relocation = planOf();
        await tester.tap(key('relocation-retry'));
        await frames(tester);
        expect(key('relocation-offered'), findsOneWidget);
        expect(engine.calls, isNot(contains('runRelocation')));

        // In the way when the move begins: trying again moves.
        await tester.tap(key('relocation-move'));
        await frames(tester);
        await engine.end(error: why, kind: kind);
        await frames(tester);
        expect(key('relocation-blocked'), findsOneWidget);
        await tester.tap(key('relocation-retry'));
        await frames(tester);
        expect(engine.count('runRelocation'), 2);
        await engine.end();
        await tester.pumpAndSettle();
        expectOpened(tester, engine);
      });
    }

    testWidgets('while another window moves the data this one waits and then opens it', (WidgetTester tester) async {
      final engine = MoveEngine()..relocation = planOf(blocked: 'another handuFORGE window is moving your data', kind: 'being_moved');
      await pumpMove(tester, engine);
      expect(find.text('Another window is moving your data'), findsOneWidget);
      expectButtons(tester, const <String>[]);
      await tester.pump(const Duration(seconds: 5));
      await frames(tester);
      expect(engine.count('relocationPlan'), greaterThan(1));
      expect(engine.calls, isNot(contains('init')));
      engine.relocation = null;
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expectOpened(tester, engine);
    });

    testWidgets('every state fits the smallest window with large text', (WidgetTester tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final engine = MoveEngine()
        ..relocation = planOf(autoStart: false, lastProblem: 'the disk was removed ' * 10, linked: const <String>['/mnt/big/warehouses'])
        ..scripted = true;
      await pumpMove(tester, engine);
      Future<void> reach(String k) async {
        await tester.ensureVisible(key(k));
        await frames(tester);
        expect(tester.takeException(), isNull);
        expect(key(k).hitTestable(), findsOneWidget, reason: k);
      }

      await reach('relocation-move');
      await tester.tap(key('relocation-move'));
      await frames(tester);
      engine.say('copying', done: 1, total: 2, item: 'projects/${'long name ' * 20}');
      await frames(tester);
      await reach('relocation-old-folder');
      await engine.end(error: 'nothing works ' * 40);
      await frames(tester);
      await reach('relocation-start-over');
      await tester.ensureVisible(key('relocation-retry'));
      await tester.tap(key('relocation-retry'));
      await frames(tester);
      await engine.end(error: 'no space ' * 40, kind: 'no_space');
      await frames(tester);
      await reach('relocation-old-folder');
    });
  });

  group('closing the window', () {
    Future<AppExitResponse> closed(WidgetTester tester, Future<AppExitResponse> request, {int seconds = 1}) async {
      AppExitResponse? answer;
      unawaited(request.then((AppExitResponse r) => answer = r));
      for (var i = 0; i < seconds * 10 && answer == null; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(answer, isNotNull);
      return answer!;
    }

    testWidgets('at the question changes nothing', (WidgetTester tester) async {
      final engine = MoveEngine()..relocation = planOf();
      await pumpMove(tester, engine);
      expect(await closed(tester, tester.binding.handleRequestAppExit()), AppExitResponse.exit);
      await frames(tester);
      expect(engine.calls, isNot(contains('init')));
      expect(engine.calls, isNot(contains('runRelocation')));
    });

    testWidgets('stops a move first and never opens the data', (WidgetTester tester) async {
      final engine = MoveEngine()
        ..relocation = planOf()
        ..scripted = true;
      await pumpMove(tester, engine);
      await tester.tap(key('relocation-move'));
      await frames(tester);
      engine.say('copying', done: 1, total: 2);
      await frames(tester);
      AppExitResponse? answer;
      unawaited(tester.binding.handleRequestAppExit().then((AppExitResponse r) => answer = r));
      await frames(tester);
      expect(engine.calls, contains('cancelRelocation'));
      expect(answer, isNull, reason: 'a move that is cut off counts as a failed one');
      await engine.end(cancelled: true);
      await tester.pump(const Duration(seconds: 1));
      await frames(tester);
      expect(answer, AppExitResponse.exit);
      expect(engine.calls, isNot(contains('init')));
    });

    testWidgets('does not open data whose move was done at that moment, nor wait for ever', (WidgetTester tester) async {
      final engine = MoveEngine()
        ..relocation = planOf()
        ..scripted = true;
      await pumpMove(tester, engine);
      await tester.tap(key('relocation-move'));
      await frames(tester);
      engine.say('switching');
      final request = tester.binding.handleRequestAppExit();
      await frames(tester);
      await engine.end();
      expect(await closed(tester, request, seconds: 2), AppExitResponse.exit);
      expect(engine.calls, isNot(contains('init')));
    });

    testWidgets('gives up on a move that does not stop', (WidgetTester tester) async {
      final engine = MoveEngine()
        ..relocation = planOf()
        ..scripted = true;
      await pumpMove(tester, engine);
      await tester.tap(key('relocation-move'));
      await frames(tester);
      expect(await closed(tester, tester.binding.handleRequestAppExit(), seconds: 12), AppExitResponse.exit);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('stops a look at the data', (WidgetTester tester) async {
      final gate = Completer<void>();
      final engine = MoveEngine()
        ..relocation = planOf()
        ..planGate = gate;
      await pumpMove(tester, engine);
      expect(find.byType(RelocationPanel), findsNothing, reason: 'the splash goes on while it is looked for');
      final request = tester.binding.handleRequestAppExit();
      await frames(tester);
      expect(engine.calls, contains('cancelRelocation'));
      engine.planError = Exception('cancelled');
      gate.complete();
      expect(await closed(tester, request), AppExitResponse.exit);
      expect(engine.calls, isNot(contains('init')));
    });

    test('an app that goes away stays silent at every step', () async {
      for (final step in <String>['looking', 'offered', 'moving']) {
        final gate = Completer<void>();
        final engine = MoveEngine()
          ..relocation = planOf()
          ..scripted = true;
        if (step == 'looking') {
          engine.planGate = gate;
        }
        final app = AppController(engine);
        final started = app.start();
        await pumpEventQueue();
        if (step == 'moving') {
          unawaited(app.relocation.move());
          await pumpEventQueue();
        }
        expect(app.relocation.step.name, step);
        app.dispose();
        gate.complete();
        engine.running?.add(ended());
        await started; // A notification now would throw in debug builds.
        await pumpEventQueue();
        expect(engine.calls, isNot(contains('init')), reason: step);
      }
    });
  });

  group('start page', () {
    Future<MoveEngine> open(WidgetTester tester, RelocationReceiptDto r, {Size size = const Size(800, 560)}) async {
      final engine = MoveEngine();
      engine.storage = engine.storageWith(relocation: r);
      await pumpMove(tester, engine, size: size);
      return engine;
    }

    Finder card(Finder f) => find.descendant(of: key('home-moved'), matching: f);

    testWidgets('names what is left to do and keeps the old folder', (WidgetTester tester) async {
      await open(
        tester,
        receipt(
          needed: true,
          paused: const <String>['Nightly', 'Weekly'],
          environments: const <RelocationItemDto>[
            RelocationItemDto(name: 'etl', state: 'needs_recreate', detail: 'its Python is gone'),
            RelocationItemDto(name: 'fine', state: 'ok', detail: ''),
          ],
          projects: const <RelocationItemDto>[
            RelocationItemDto(name: 'Sales', state: 'copied', detail: '/p/Sales.hdw'),
            RelocationItemDto(name: 'Huge', state: 'kept', detail: '$oldFolder/projects/Huge.hdw'),
          ],
          pointing: <RelocationPointerDto>[for (var i = 1; i <= 9; i++) RelocationPointerDto(what: 'recipe $i', path: '$oldFolder/$i.csv')],
          more: 5,
          leftBehind: const <String>['logs', 'python-envs/.deleted/old-1'],
          notes: const <String>['Project Sales: 2 files were too large to be searched for the old folder'],
          unit: 'pending',
          unitProblem: 'systemd does not answer',
        ),
      );
      expect(tester.takeException(), isNull);
      expect(card(find.textContaining('Nightly\nWeekly')), findsOneWidget);
      expect(card(find.text('etl: its Python is gone')), findsOneWidget);
      expect(card(find.textContaining('fine')), findsNothing);
      expect(card(find.text('Huge: $oldFolder/projects/Huge.hdw')), findsOneWidget);
      expect(card(find.textContaining('recipe 3: $oldFolder/3.csv\nand 11 more')), findsOneWidget);
      expect(card(find.textContaining('Deleted environments and warehouses were not copied')), findsOneWidget);
      expect(card(find.textContaining('Project Sales: 2 files were too large to be searched')), findsOneWidget);
      expect(card(find.textContaining('Systemd does not answer.')), findsOneWidget);
      expect(card(find.text('Do not delete the old folder: something above still needs it.')), findsOneWidget);
      expect(card(find.textContaining('you can delete it')), findsNothing);
      await tester.pumpWidget(const SizedBox()); // Ends the reads for the pending entry.
    });

    testWidgets('says that the old folder can go only when nothing needs it, and names the notes with it', (WidgetTester tester) async {
      const note = 'Project Sales: 2 files were too large to be searched for the old folder';
      final engine = await open(tester, receipt(notes: const <String>[note]));
      expect(card(find.text('$note.')), findsOneWidget);
      expect(card(find.textContaining('and the points above first; then you can delete it yourself.')), findsOneWidget);
      expect(card(find.textContaining('Projects kept in other places were not looked into.')), findsOneWidget);

      Future<void> dismiss() async {
        // Nothing may cover the button, such as the notice of a failure.
        await tester.pump(const Duration(seconds: 20));
        await tester.pumpAndSettle();
        await tester.drag(find.byType(ListView).last, const Offset(0, -5000));
        await tester.ensureVisible(key('home-moved-dismiss'));
        await tester.pumpAndSettle();
        await tester.tap(key('home-moved-dismiss'));
        await tester.pumpAndSettle();
      }

      engine.acknowledgeError = Exception('the disk is full');
      await dismiss();
      expect(engine.calls, contains('acknowledgeRelocation'));
      expect(key('home-moved'), findsOneWidget, reason: 'it was not noted');
      engine.acknowledgeError = null;
      await dismiss();
      expect(key('home-moved'), findsNothing);
    });

    testWidgets('a notice that was seen does not come back', (WidgetTester tester) async {
      await open(tester, receipt(seen: true));
      expect(key('home-moved'), findsNothing);
    });

    testWidgets('Details opens Settings at Storage', (WidgetTester tester) async {
      await open(tester, receipt(), size: const Size(1440, 900));
      await tester.tap(key('home-moved-details'));
      await tester.pumpAndSettle();
      final scope = scopeOf(tester);
      expect(scope.app.workspace, Workspace.settings);
      expect(scope.app.settingsSection, isNull);
      final list = tester.getRect(key('settings-sections'));
      expect(list.contains(tester.getRect(key('storage-projects')).center), isTrue);
    });

    testWidgets('is read again until the engine has looked at the environments', (WidgetTester tester) async {
      final engine = await open(
        tester,
        receipt(
          needed: true,
          environments: const <RelocationItemDto>[RelocationItemDto(name: 'etl', state: 'unchecked', detail: '')],
        ),
      );
      expect(card(find.text('Environments that are still being checked')), findsOneWidget);
      engine.storage = engine.storageWith(relocation: receipt());
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(card(find.textContaining('you can delete it yourself')), findsOneWidget);
      final reads = engine.count('storageInfo');
      await tester.pump(const Duration(seconds: 10));
      expect(engine.count('storageInfo'), reads, reason: 'nothing is left to wait for');
    });
  });

  group('storage', () {
    Future<AppScope> openStorage(WidgetTester tester, MoveEngine engine, {Size size = const Size(800, 560), QueueDialogs? dialogs}) async {
      await pumpMove(tester, engine, size: size, dialogs: dialogs);
      await tester.pumpAndSettle();
      final scope = scopeOf(tester);
      scope.app.openSettings('storage');
      await tester.pumpAndSettle();
      return scope;
    }

    Future<void> press(WidgetTester tester, String k) async {
      await tester.ensureVisible(key(k));
      await tester.pumpAndSettle();
      await tester.tap(key(k));
      await tester.pumpAndSettle();
    }

    testWidgets('changes the folder for new projects, and new projects go there', (WidgetTester tester) async {
      final engine = MoveEngine();
      final dialogs = QueueDialogs()..folders.addAll(<String?>[null, 'not a folder', '/work/projects']);
      final scope = await openStorage(tester, engine, dialogs: dialogs);
      expect(tester.takeException(), isNull);
      expect(key('storage-projects-default'), findsNothing);
      await press(tester, 'storage-projects-change');
      expect(engine.calls.where((String c) => c.startsWith('setProjectsDir')), isEmpty, reason: 'the dialog was closed');
      await press(tester, 'storage-projects-change');
      expect(scope.app.notifications.records.first.notice.message, 'not a folder is not a folder');
      expect(scope.app.projectsDir, '/home/projects');
      await press(tester, 'storage-projects-change');
      expect(scope.app.projectsDir, '/work/projects');
      expect(find.textContaining('/work/projects'), findsWidgets);
      expect(key('storage-projects-default'), findsOneWidget);

      scope.app.setWorkspace(Workspace.home);
      await tester.pump(const Duration(seconds: 20));
      await tester.pumpAndSettle();
      await tester.tap(find.text('New project').first);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, '/work/projects'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });

    testWidgets('Dismiss on the start page does not hold up a change of the folder', (WidgetTester tester) async {
      final engine = MoveEngine()..acknowledgeGate = Completer<void>();
      engine.storage = engine.storageWith(relocation: receipt());
      final dialogs = QueueDialogs()..folders.add('/work/projects');
      await pumpMove(tester, engine, size: const Size(1440, 1200), dialogs: dialogs);
      await tester.pumpAndSettle();
      await tester.tap(key('home-moved-dismiss'));
      await tester.pumpAndSettle();
      expect(key('home-moved'), findsNothing);
      final app = scopeOf(tester).app;
      expect(app.busy, isFalse);
      app.openSettings('storage');
      await tester.pumpAndSettle();
      await press(tester, 'storage-projects-change');
      expect(app.projectsDir, '/work/projects');

      // The late answer keeps the folder and notes that it was read.
      engine.acknowledgeGate!.complete();
      await tester.pumpAndSettle();
      expect(engine.calls, contains('acknowledgeRelocation'));
      expect(app.storage!.relocation!.seen, isTrue);
      expect(app.projectsDir, '/work/projects');
    });

    testWidgets('an answer from before a change does not undo it on screen', (WidgetTester tester) async {
      final engine = MoveEngine();
      final scope = await openStorage(tester, engine);
      final late = engine.storageGate = Completer<void>();
      final reading = scope.app.refreshStorage();
      engine.storageGate = null;
      expect(await scope.app.setProjectsDir('/work/projects'), isTrue);
      late.complete();
      await reading;
      expect(scope.app.projectsDir, '/work/projects');

      // The same for a notice that was read meanwhile.
      engine.storage = engine.storageWith(relocation: receipt());
      await scope.app.refreshStorage();
      final slow = engine.storageGate = Completer<void>();
      final again = scope.app.refreshStorage();
      engine.storageGate = null;
      expect(await scope.app.acknowledgeRelocation(), isTrue);
      slow.complete();
      await again;
      expect(scope.app.storage!.relocation!.seen, isTrue);
      await tester.pumpAndSettle();
    });

    testWidgets('goes back to the default folder', (WidgetTester tester) async {
      final engine = MoveEngine();
      engine.storage = engine.storageWith(projectsDir: '/work/projects');
      await openStorage(tester, engine);
      await press(tester, 'storage-projects-default');
      expect(engine.calls, contains('setProjectsDir:null'));
    });

    testWidgets('while the old folder is in use the projects folder stays, and the move can be prepared', (WidgetTester tester) async {
      final engine = MoveEngine()
        ..storage = oldInUse(lastProblem: 'projects/Sales.hdw is damaged')
        ..kept = const <String>['/home/someone/projects/Shop.hdw'];
      await openStorage(tester, engine);
      expect(tester.takeException(), isNull);
      expect(enabled(tester, 'storage-projects-change'), isFalse);
      expect(find.textContaining('once your data is in its new folder'), findsOneWidget);
      expect(find.textContaining('The last attempt did not work: projects/Sales.hdw is damaged.'), findsOneWidget);
      expect(find.text('Settings'), findsWidgets);
      expect(find.text('State of the app'), findsNothing, reason: 'it is the same folder');
      await press(tester, 'storage-try-again');
      expect(engine.calls, contains('retryRelocationAtNextStart'));

      await press(tester, 'storage-start-over');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(engine.calls, isNot(contains('relocationStartOver')), reason: 'deleting is asked about');
      await press(tester, 'storage-start-over');
      await tester.tap(find.text('Delete the copy'));
      await tester.pumpAndSettle();
      expect(engine.count('relocationStartOver'), 1);
      expect(find.textContaining('/home/someone/projects/Shop.hdw'), findsOneWidget);
    });

    testWidgets('folders given from outside cannot be changed', (WidgetTester tester) async {
      final s = MoveEngine().storage;
      final engine = MoveEngine()
        ..storage = StorageInfoDto(
          configDir: s.configDir,
          dataDir: s.dataDir,
          stateDir: s.stateDir,
          logDir: s.logDir,
          cacheDir: s.cacheDir,
          runtimesDir: s.runtimesDir,
          pythonEnvsDir: s.pythonEnvsDir,
          projectsDir: s.projectsDir,
          projectsDirIsDefault: true,
          isOverride: true,
          usingOldFolder: false,
          alsoFound: const <String>['/home/someone/.local/share/older'],
        );
      await openStorage(tester, engine);
      expect(key('storage-projects-change'), findsNothing);
      expect(find.textContaining('given when handuFORGE was started'), findsOneWidget);
      expect(find.text('/home/someone/.local/share/older'), findsOneWidget);
      // It is not known whether projects are still used there (HDS-256).
      expect(find.text('Folder of an earlier version, may still hold projects'), findsOneWidget);
    });

    testWidgets('a chosen folder that is gone is said at the start and here', (WidgetTester tester) async {
      final engine = MoveEngine();
      engine.storage = engine.storageWith(lastProblem: 'the chosen projects folder cannot be used: it is gone');
      final scope = await openStorage(tester, engine);
      const text = 'The chosen projects folder cannot be used: it is gone.';
      expect(scope.app.notifications.records.map((r) => r.notice.message), contains(text));
      expect(find.descendant(of: key('storage-warning'), matching: find.text(text)), findsOneWidget);
    });

    testWidgets('shows the whole receipt, without a way to delete the old folder', (WidgetTester tester) async {
      final engine = MoveEngine();
      engine.storage = engine.storageWith(
        relocation: receipt(
          seen: true,
          needed: true,
          pointing: <RelocationPointerDto>[for (var i = 1; i <= 9; i++) RelocationPointerDto(what: 'recipe $i', path: '$oldFolder/$i.csv')],
          leftBehind: const <String>['logs', 'kernels'],
          earlier: const <String>['/home/someone/projects/Sales.hdw'],
        ),
      );
      await openStorage(tester, engine);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('1.1 GB in 1,234 files'), findsOneWidget);
      expect(find.textContaining('recipe 9: $oldFolder/9.csv'), findsOneWidget);
      expect(find.text('logs\nkernels'), findsOneWidget);
      expect(find.text('/home/someone/projects/Sales.hdw'), findsOneWidget);
      expect(key('storage-open-$oldFolder'), findsOneWidget);
      expect(find.textContaining('Delete'), findsNothing);
    });

    testWidgets('folders that cannot be read stop nothing', (WidgetTester tester) async {
      final engine = MoveEngine()..storageError = Exception('locked');
      final scope = await openStorage(tester, engine);
      expect(scope.app.projectsDir, '/home/projects', reason: 'what the start said');
      expect(find.text('The folders could not be read.'), findsOneWidget);
      engine.storageError = null;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(key('storage-projects'), findsOneWidget);
    });

    testWidgets('Open shows a folder that is there, and says when one is not', (WidgetTester tester) async {
      final there = Directory.systemTemp.createTempSync('hf-storage');
      addTearDown(() => there.deleteSync(recursive: true));
      final engine = MoveEngine();
      engine.storage = engine.storageWith(projectsDir: there.path);
      await pumpMove(tester, engine, size: const Size(1440, 900));
      await tester.pumpAndSettle();
      final scope = scopeOf(tester);
      final opened = <String>[];
      var works = true;
      unawaited(
        Navigator.of(tester.element(find.byType(Shell))).push<void>(
          MaterialPageRoute<void>(
            builder: (BuildContext context) => Scaffold(
              body: SingleChildScrollView(
                child: StorageSection(
                  open: (String path) async {
                    opened.add(path);
                    return works;
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(String k) async {
        await tester.runAsync(() async {
          await tester.tap(key(k));
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();
      }

      await tap('storage-open-projects');
      expect(opened, <String>[there.path]);
      works = false;
      await tap('storage-open-projects');
      expect(scope.app.notifications.records.first.notice.message, '${there.path} could not be opened.');
      engine.storage = engine.storageWith(projectsDir: '${there.path}/later');
      await scope.app.refreshStorage();
      await tester.pumpAndSettle();
      await tap('storage-open-projects');
      expect(opened, hasLength(2));
      expect(scope.app.notifications.records.first.notice.message, contains('does not exist yet'));
    });
  });

  test('a file dialog starts at the nearest folder that exists', () async {
    final base = Directory.systemTemp.createTempSync('hf-nearest');
    addTearDown(() => base.deleteSync(recursive: true));
    expect(await nearestFolder(base.path), base.path);
    expect(await nearestFolder('${base.path}/not/there'), base.path);
    expect(await nearestFolder(''), isNull);
    expect(await nearestFolder('relative/folder'), isNull);
  });

  test('engine texts become sentences without changing names', () {
    expect(asSentence('a background run has not finished yet'), 'A background run has not finished yet.');
    expect(asSentence('another window, too'), 'Another window, too.');
    expect(asSentence('handuFORGE is open. Close it first'), 'handuFORGE is open. Close it first.');
    expect(asSentence('projects/Sales.hdw: damaged'), 'projects/Sales.hdw: damaged.');
    expect(asSentence('/home/x: denied!'), '/home/x: denied!');
    expect(asSentence('  '), '');
  });
}

/// The first start fails.
class _FailingInit extends MoveEngine {
  bool _failed = false;

  @override
  Future<EngineStatus> init({String? dataDirOverride}) async {
    final status = await super.init(dataDirOverride: dataDirOverride);
    if (!_failed) {
      _failed = true;
      throw Exception('the disk is full');
    }
    return status;
  }
}
