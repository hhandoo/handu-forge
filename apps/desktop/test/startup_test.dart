import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/app/shutdown.dart';
import 'package:handu_forge/src/app/startup_failure.dart';
import 'package:handu_forge/src/app/startup_trace.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/shell/splash.dart';
import 'package:handu_forge/src/shell/window_frame.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
import 'notebook_test.dart' show SaveEngine, code, openAnalysis, pumpNotebooks, twoNotebooks;

/// An engine whose start waits for the test, or fails where the test says.
class StartEngine extends FakeEngine {
  Completer<void>? loadGate;
  Completer<void>? initGate;
  Completer<void>? layoutGate;
  Object? loadError;
  Object? initError;
  Object? networkError;
  bool logging = true;
  String logDir = '/data/logs';

  @override
  Future<void> load() async {
    await super.load();
    await loadGate?.future;
    if (loadError case final Object e) {
      throw e;
    }
  }

  @override
  AppInfo appInfo() {
    calls.add('appInfo');
    return super.appInfo();
  }

  @override
  Future<EngineStatus> init({String? dataDirOverride}) async {
    calls.add('dataDir:$dataDirOverride');
    final status = await super.init(dataDirOverride: dataDirOverride);
    await initGate?.future;
    if (initError case final Object e) {
      throw e;
    }
    return status;
  }

  @override
  Future<String> uiLayout() async {
    await layoutGate?.future;
    return super.uiLayout();
  }

  @override
  Future<NetworkSettingsDto> networkSettings() async {
    if (networkError case final Object e) {
      throw e;
    }
    return super.networkSettings();
  }

  @override
  Future<StartupPathsDto> startupPaths({String? dataDirOverride}) async {
    calls.add('startupPaths');
    return StartupPathsDto(dataDir: '/data', logDir: logDir, logging: logging);
  }

  int count(String call) => calls.where((String c) => c == call).length;
}

/// An engine that takes its time to stop the schedules and to save a recipe.
class ExitEngine extends SaveEngine {
  /// Why recipes and pipelines cannot be saved.
  String? documentFailure;

  Completer<void>? stopGate;

  /// Whether packages are being installed, which cannot be cancelled.
  bool installing = false;

  @override
  Future<bool> pythonOpsStop(Duration timeout) async {
    await super.pythonOpsStop(timeout);
    return !installing;
  }

  /// Each save of a recipe takes one of these and waits for it.
  final List<Completer<void>> recipeGates = <Completer<void>>[];

  @override
  Future<void> schedulerStop() async {
    await stopGate?.future;
    await super.schedulerStop();
  }

  @override
  Future<void> savePipeline(String pipelineJson) async {
    if (documentFailure case final String why) {
      throw Exception(why);
    }
    await super.savePipeline(pipelineJson);
  }

  @override
  Future<void> saveRecipe(String recipeJson) async {
    if (documentFailure case final String why) {
      throw Exception(why);
    }
    if (recipeGates.isNotEmpty) {
      await recipeGates.removeAt(0).future;
    }
    await super.saveRecipe(recipeJson);
  }
}

/// A window with the app's own buttons.
class _Window extends NoWindowFrame {
  final List<String> calls = <String>[];

  @override
  WindowButtons get buttons => WindowButtons.trailing;
  @override
  Future<void> close() async => calls.add('close');
  @override
  Future<void> startDragging() async => calls.add('drag');
}

Finder key(String k) => find.byKey(ValueKey<String>(k));

Future<void> pumpStart(
  WidgetTester tester,
  FakeEngine engine, {
  WindowFrame? window,
  Size size = const Size(1280, 800),
  StartupTrace? trace,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null, window: window, trace: trace),
  );
}

void main() {
  group('splash', () {
    testWidgets('is the first frame, before the engine is loaded', (WidgetTester tester) async {
      final engine = StartEngine()
        ..loadGate = Completer<void>()
        ..initGate = Completer<void>();
      final window = _Window();
      await pumpStart(tester, engine, window: window);
      expect(key('splash'), findsOneWidget);
      expect(key('splash-logo'), findsOneWidget);
      expect(find.text('handuFORGE'), findsOneWidget);
      expect(find.textContaining('v0'), findsNothing, reason: 'the engine cannot be asked yet');
      expect(engine.calls, <String>['load'], reason: 'nothing else is asked of a library that is not loaded');
      expect(tester.widget<ColoredBox>(key('splash')).color, const Color(0xFF0C0C0E));

      // The logo is exactly in the middle, and stays there.
      final before = tester.getRect(key('splash-logo'));
      expect(before.center, const Offset(640, 400));
      expect(before.width, splashLogoSize(800));

      engine.loadGate!.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('v${FakeEngine.info.version}'), findsOneWidget);
      expect(tester.getRect(key('splash-logo')), before);

      // The window can be moved and closed meanwhile.
      await tester.tap(key('window-close'));
      await tester.drag(key('window-drag').first, const Offset(60, 0));
      expect(window.calls, <String>['close', 'drag']);

      engine.initGate!.complete();
      await tester.pumpAndSettle();
      expect(key('splash'), findsNothing);
      expect(find.byType(Shell), findsOneWidget);
    });

    testWidgets('shows a line and the stage only when the start is slow', (WidgetTester tester) async {
      final engine = StartEngine()..initGate = Completer<void>();
      await pumpStart(tester, engine);
      await tester.pump(const Duration(milliseconds: 1100));
      expect(key('splash-bar'), findsNothing);
      expect(key('splash-status'), findsNothing);
      final logo = tester.getRect(key('splash-logo'));

      engine.progress = const StartupProgressDto(stage: 'metadata', elapsedMs: 1200);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(key('splash-bar'), findsOneWidget);
      expect(find.text('Opening your data…'), findsOneWidget);
      expect(tester.getRect(key('splash-logo')), logo, reason: 'nothing moves');
      expect(find.bySemanticsLabel('handuFORGE is starting. Opening your data…'), findsOneWidget);

      engine.progress = const StartupProgressDto(stage: 'metadata', elapsedMs: 12300);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(find.text('Still working: Opening your data… (12 s)'), findsOneWidget);

      engine.initGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(Shell), findsOneWidget);
    });

    testWidgets('never holds a fast start up', (WidgetTester tester) async {
      await pumpStart(tester, FakeEngine());
      await tester.pump();
      await tester.pump();
      expect(find.byType(Shell), findsOneWidget, reason: 'the workbench is there as soon as the engine is');
      expect(key('splash'), findsOneWidget, reason: 'covered while the workbench fades in');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(key('splash'), findsNothing);
      await tester.pumpAndSettle();
    });

    testWidgets('keeps the window buttons readable until it is mostly covered', (WidgetTester tester) async {
      Brightness buttons() => Theme.of(tester.element(find.byType(WindowControls))).brightness;
      await pumpStart(tester, FakeEngine()..theme = 'light', window: _Window());
      expect(buttons(), Brightness.dark);
      await tester.pump();
      await tester.pump();
      expect(find.byType(Shell), findsOneWidget);
      expect(buttons(), Brightness.dark);
      await tester.pump(const Duration(milliseconds: 90));
      await tester.pump();
      expect(buttons(), Brightness.light);
      await tester.pumpAndSettle();
    });

    testWidgets('the workbench fades in with the chosen theme, not from that of the desktop', (WidgetTester tester) async {
      Color page() => Theme.of(tester.element(find.byType(Shell))).scaffoldBackgroundColor;
      // The desktop is light in a test.
      await pumpStart(tester, FakeEngine()..theme = 'dark');
      await tester.pump();
      await tester.pump();
      expect(page(), buildHdsTheme(Brightness.dark).scaffoldBackgroundColor);
      await tester.pumpAndSettle();
      expect(page(), buildHdsTheme(Brightness.dark).scaffoldBackgroundColor);
    });

    testWidgets('keeps them readable also when the workbench draws late', (WidgetTester tester) async {
      Brightness buttons() => Theme.of(tester.element(find.byType(WindowControls))).brightness;
      final engine = StartEngine()
        ..theme = 'light'
        ..initGate = Completer<void>();
      await pumpStart(tester, engine, window: _Window());
      await tester.pump();
      engine.initGate!.complete();
      await tester.idle();
      // The next frame comes only now: the workbench is there, but not seen.
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.byType(Shell), findsOneWidget);
      expect(buttons(), Brightness.dark);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(buttons(), Brightness.light);
      await tester.pumpAndSettle();
    });

    testWidgets('gives way at once with reduced motion', (WidgetTester tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await pumpStart(tester, FakeEngine()..theme = 'light', window: _Window());
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(key('splash'), findsNothing);
      expect(Theme.of(tester.element(find.byType(WindowControls))).brightness, Brightness.light);
      await tester.pumpAndSettle();
    });

    testWidgets('fits the smallest window with large text, and a panel in place of the line', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 560);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Widget splash({Widget? child}) => MaterialApp(
        builder: (BuildContext context, Widget? w) => MediaQuery.withClampedTextScaling(minScaleFactor: 2, child: w!),
        home: Scaffold(
          body: SplashView(status: 'Opening your data…', version: '1.2.3', child: child),
        ),
      );
      await tester.pumpWidget(splash());
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
      expect(tester.getCenter(key('splash-logo')), const Offset(400, 280));
      await tester.pumpWidget(splash(child: const SizedBox(key: ValueKey<String>('panel'), height: 600)));
      expect(tester.takeException(), isNull);
      expect(key('panel'), findsOneWidget);
      expect(key('splash-bar'), findsNothing);
    });

    test('the Linux runner draws the same picture before Flutter does', () {
      final native = File('linux/runner/native_splash.cc').readAsStringSync();
      expect(HdsColors.dark.splash, const Color(0xFF0C0C0E));
      expect(HdsColors.light.splash, HdsColors.dark.splash);
      expect(native, contains('kBackground[] = {0x0C / 255.0, 0x0C / 255.0, 0x0E / 255.0}'));
      expect(native, contains('CLAMP(window_height * 0.45, 120.0, 340.0)'));
      final runner = File('linux/runner/my_application.cc').readAsStringSync();
      expect(runner, contains('kBackgroundColor[] = "#0C0C0E"'));
      expect(runner, contains('"${splashLogoAsset.split('/').last}"'));
    });

    test('the logo grows with the window, between two limits', () {
      expect(splashLogoSize(100), 120);
      expect(splashLogoSize(560), 252);
      expect(splashLogoSize(2000), 340);
    });

    testWidgets('a missing logo does not hold the app up', (WidgetTester tester) async {
      await tester.runAsync(() => SplashView.precacheLogo().timeout(const Duration(seconds: 5)));
    });
  });

  group('failure', () {
    testWidgets('a damaged installation says so, without folders', (WidgetTester tester) async {
      final engine = StartEngine()..loadError = Exception('cannot open libhds_bridge.so');
      await pumpStart(tester, engine);
      await tester.pumpAndSettle();
      expect(find.byType(StartupFailure), findsOneWidget);
      expect(find.text('cannot open libhds_bridge.so'), findsOneWidget);
      expect(find.textContaining('The installation may be damaged'), findsOneWidget);
      expect(find.textContaining('Data folder'), findsNothing);
      expect(key('startup-logs'), findsNothing);
      expect(engine.calls, <String>['load'], reason: 'a library that is not there is not asked');
    });

    testWidgets('names the folders and the log only when there is one, and can try again', (WidgetTester tester) async {
      final logs = await tester.runAsync(() => Directory.systemTemp.createTemp('hf-startup'));
      addTearDown(() => logs!.deleteSync());
      final engine = StartEngine()
        ..initError = Exception('the disk is full')
        ..logDir = logs!.path;
      await pumpStart(tester, engine);
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(find.text('the disk is full'), findsOneWidget);
      expect(find.textContaining('No user data was changed'), findsNothing, reason: 'an upgrade step may have run');
      expect(find.textContaining('Details are in the log file.'), findsOneWidget);
      expect(find.text('Data folder: /data'), findsOneWidget);
      expect(key('startup-logs'), findsOneWidget);
      expect(engine.calls, isNot(contains('schedulerStart')));

      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall c) async {
        if (c.method == 'Clipboard.setData') {
          copied.add((c.arguments as Map<Object?, Object?>)['text']! as String);
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.tap(key('startup-copy'));
      await tester.pumpAndSettle();
      expect(copied.single, allOf(contains('the disk is full'), contains(FakeEngine.info.version), contains('Log folder: ${logs.path}')));
      expect(find.text('Details copied.'), findsOneWidget);

      // The same failure without a log promises none.
      engine.logging = false;
      await tester.tap(key('startup-retry'));
      await tester.pumpAndSettle();
      expect(find.textContaining('log file'), findsNothing);

      engine.initError = null;
      await tester.tap(key('startup-retry'));
      await tester.pumpAndSettle();
      expect(find.byType(Shell), findsOneWidget);
      expect(engine.count('init'), 3);
    });

    testWidgets('fits the smallest window with a long message and large text', (WidgetTester tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final engine = StartEngine()..initError = Exception('the data folder cannot be opened. ' * 20);
      await pumpStart(tester, engine, window: _Window(), size: const Size(800, 560));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(key('startup-quit'));
      await tester.pumpAndSettle();
      expect(key('startup-quit').hitTestable(), findsOneWidget);
    });

    testWidgets('settings that cannot be read are a failed start, not a half one', (WidgetTester tester) async {
      final engine = StartEngine()..networkError = Exception('settings are locked');
      final app = AppController(engine);
      addTearDown(app.dispose);
      await app.start();
      expect(app.phase, StartPhase.failed);
      expect(app.ready, isFalse);
      expect(app.status, isNull);
      expect(app.startupPaths, isNotNull);
      engine.networkError = null;
      await app.retry();
      expect(app.ready, isTrue);
      expect(app.startupError, isNull);
      await app.retry();
      expect(engine.count('init'), 2, reason: 'only a failed start is repeated');
    });
  });

  group('controller', () {
    test('is ready only once every setting is read, and starts once', () async {
      final engine = StartEngine()..layoutGate = Completer<void>();
      final app = AppController(engine);
      final phases = <StartPhase>[];
      app.addListener(() {
        if (phases.isEmpty || phases.last != app.phase) {
          phases.add(app.phase);
        }
      });
      final first = app.start(findDataDir: () async => '/mobile');
      final second = app.start(findDataDir: () async => '/mobile');
      await pumpEventQueue();
      expect(app.ready, isFalse);
      engine.layoutGate!.complete();
      await Future.wait(<Future<void>>[first, second]);
      expect(phases, <StartPhase>[StartPhase.loading, StartPhase.starting, StartPhase.ready]);
      expect(engine.count('init'), 1);
      expect(engine.calls, contains('dataDir:/mobile'));
      app.dispose();
    });

    test('disposed while starting, it stays silent at every step', () async {
      for (final gate in <void Function(StartEngine, Completer<void>)>[
        (StartEngine e, Completer<void> c) => e.loadGate = c,
        (StartEngine e, Completer<void> c) => e.initGate = c,
        (StartEngine e, Completer<void> c) => e.layoutGate = c,
      ]) {
        final engine = StartEngine();
        final held = Completer<void>();
        gate(engine, held);
        final app = AppController(engine);
        final started = app.start();
        await pumpEventQueue();
        app.dispose();
        held.complete();
        await started; // A notification now would throw in debug builds.
        expect(app.ready, isFalse);
      }
    });

    test('a project change can be refused by whoever holds unsaved work', () async {
      final engine = FakeEngine();
      final app = AppController(engine);
      addTearDown(app.dispose);
      await app.start();
      await app.createProject('/home/projects', 'Demo');
      Future<void> refuse() async => throw const ProjectChangeCancelled();
      app.addBeforeProjectChange(refuse);
      final said = <String>[];
      final sub = app.notices.listen((Notice n) => said.add(n.message));
      await app.closeProject();
      expect(app.project, isNotNull);
      expect(app.busy, isFalse);
      app.removeBeforeProjectChange(refuse);
      await app.closeProject();
      expect(app.project, isNull);
      await sub.cancel();
      expect(said, isEmpty, reason: 'the person chose it');
    });

    test('busy lasts until the last of several changes is done', () async {
      final app = AppController(FakeEngine());
      addTearDown(app.dispose);
      await app.start();
      final held = Completer<void>();
      app.addBeforeProjectChange(() => held.future);
      final change = app.createProject('/home/projects', 'Demo');
      await pumpEventQueue();
      await app.setNetwork(const NetworkSettingsDto(offlineMode: true, blockDatabaseConnections: false, updateChecksEnabled: true));
      expect(app.busy, isTrue);
      held.complete();
      await change;
      expect(app.busy, isFalse);
    });
  });

  group('trace', () {
    test('counts from the process start, or says that it cannot', () async {
      var now = 5000;
      final trace = StartupTrace(processStart: 1000, clock: () => now);
      now = 9000;
      trace.mark('window_ready');
      expect(trace.fromProcessStart, isTrue);
      expect(trace.marks, <String, int>{'dart_main': 4000, 'window_ready': 8000});

      for (final bad in <int?>[null, 6000, -const Duration(hours: 1).inMicroseconds]) {
        final t = StartupTrace(processStart: bad, clock: () => 5000);
        expect(t.fromProcessStart, isFalse);
        expect(t.marks, <String, int>{'dart_main': 0});
      }

      final engine = FakeEngine();
      final out = StringBuffer();
      const stages = <StartupStageDto>[StartupStageDto(name: 'metadata', micros: 70)];
      await trace.report(engine, stages, environment: const <String, String>{}, sink: out);
      expect(out.toString(), isEmpty);
      expect(engine.startupRecords.single.map((StartupStageDto s) => (s.name, s.micros)), <(String, int)>[
        ('dart_main', 4000),
        ('window_ready', 8000),
        ('metadata', 70),
      ]);
      await trace.report(engine, stages, environment: const <String, String>{'HDS_STARTUP_TRACE': '1'}, sink: out);
      expect(
        out.toString(),
        'hf-dart {"from":"process start","marks_us":{"dart_main":4000,"window_ready":8000},"engine_us":{"metadata":70}}\n',
      );
    });

    testWidgets('a start notes its steps in order', (WidgetTester tester) async {
      final trace = StartupTrace();
      await pumpStart(tester, FakeEngine(), trace: trace);
      await tester.pumpAndSettle();
      final marks = trace.marks;
      expect(
        marks.keys,
        containsAllInOrder(<String>['dart_main', 'library_loaded', 'engine_ready', 'preferences_ready', 'workbench_frame']),
      );
      final times = marks.values.toList();
      expect(times, List<int>.of(times)..sort());
    });
  });

  group('exit', () {
    Future<AppExitResponse> requestExit(WidgetTester tester, {Duration wait = const Duration(seconds: 1)}) async {
      AppExitResponse? answer;
      unawaited(tester.binding.handleRequestAppExit().then((AppExitResponse r) => answer = r));
      await tester.pump();
      for (var i = 0; i < 20 && answer == null; i++) {
        await tester.pump(wait ~/ 10);
      }
      expect(answer, isNotNull);
      return answer!;
    }

    testWidgets('during the start neither waits nor stops a scheduler that never ran', (WidgetTester tester) async {
      final engine = StartEngine()..initGate = Completer<void>();
      final window = _Window();
      await pumpStart(tester, engine, window: window);
      expect(await requestExit(tester), AppExitResponse.exit);
      expect(engine.calls, isNot(contains('schedulerStop')));
      engine.initGate!.complete();
      await tester.pumpAndSettle();
    });

    testWidgets('saves an edit made a moment ago', (WidgetTester tester) async {
      final engine = twoNotebooks();
      final scope = await pumpNotebooks(tester, engine);
      await openAnalysis(tester);
      scope.notebooks.setSource('a', 'just typed');
      expect(await requestExit(tester), AppExitResponse.exit);
      expect(engine.sourceOf('analysis'), 'just typed');
      await tester.pumpAndSettle();
    });

    testWidgets('asks before it loses an edit that cannot be saved', (WidgetTester tester) async {
      final engine = twoNotebooks();
      final scope = await pumpNotebooks(tester, engine);
      await openAnalysis(tester);
      engine.saveFailure = 'the disk is full';
      scope.notebooks.setSource('a', 'precious');
      scope.app.setWorkspace(Workspace.home);

      AppExitResponse? answer;
      Future<void> ask() async {
        answer = null;
        unawaited(tester.binding.handleRequestAppExit().then((AppExitResponse r) => answer = r));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
      }

      await ask();
      expect(key('exit-unsaved'), findsOneWidget);
      expect(find.descendant(of: key('exit-unsaved'), matching: find.textContaining('the disk is full')), findsOneWidget);
      expect(answer, isNull);
      // The window's close button again does not ask twice.
      final again = tester.binding.handleRequestAppExit();
      await tester.pump();
      expect(key('exit-unsaved'), findsOneWidget);

      await tester.tap(key('exit-stay'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(answer, AppExitResponse.cancel);
      expect(await again, AppExitResponse.cancel);
      expect(scope.app.workspace, Workspace.notebooks, reason: 'the unsaved work is in view');
      expect(scope.notebooks.dirty, isTrue);
      expect(engine.calls, isNot(contains('schedulerStop')));

      await ask();
      await tester.tap(key('exit-anyway'));
      for (var i = 0; i < 20 && answer == null; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(answer, AppExitResponse.exit);
      engine.saveFailure = null;
    });

    testWidgets('a save that hangs is asked about after five seconds', (WidgetTester tester) async {
      final engine = twoNotebooks();
      final scope = await pumpNotebooks(tester, engine);
      await openAnalysis(tester);
      final gate = engine.saveGate = Completer<void>();
      scope.notebooks.setSource('a', 'slow');
      unawaited(tester.binding.handleRequestAppExit());
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(key('exit-unsaved'), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.textContaining('could not be saved in time'), findsOneWidget);
      await tester.tap(key('exit-stay'));
      engine.saveGate = null;
      gate.complete();
      await tester.pumpAndSettle();
      expect(engine.sourceOf('analysis'), 'slow');
    });

    testWidgets('saves what is typed while the schedules are stopped', (WidgetTester tester) async {
      final engine = ExitEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', 'saved')]);
      final scope = await pumpNotebooks(tester, engine);
      await openAnalysis(tester);
      final gate = engine.stopGate = Completer<void>();
      AppExitResponse? answer;
      unawaited(tester.binding.handleRequestAppExit().then((AppExitResponse r) => answer = r));
      await tester.pump();
      scope.notebooks.setSource('a', 'typed late');
      gate.complete();
      for (var i = 0; i < 20 && answer == null; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(answer, AppExitResponse.exit);
      expect(engine.sourceOf('analysis'), 'typed late');
      await tester.pumpAndSettle();
    });

    testWidgets('late work that cannot be saved keeps the app open, with its schedules', (WidgetTester tester) async {
      final engine = ExitEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', 'saved')]);
      final scope = await pumpNotebooks(tester, engine);
      await openAnalysis(tester);
      final gate = engine.stopGate = Completer<void>();
      AppExitResponse? answer;
      unawaited(tester.binding.handleRequestAppExit().then((AppExitResponse r) => answer = r));
      await tester.pump();
      engine.saveFailure = 'the disk is full';
      scope.notebooks.setSource('a', 'typed late');
      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(key('exit-unsaved'), findsOneWidget);
      expect(engine.schedulerRunning, isFalse);
      await tester.tap(key('exit-stay'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(answer, AppExitResponse.cancel);
      expect(engine.schedulerRunning, isTrue, reason: 'the app goes on, and so do its schedules');
      engine.saveFailure = null;
      await scope.notebooks.flush();
      await tester.pumpAndSettle();
    });

    testWidgets('waits for a running save, so that the last edit is the one kept', (WidgetTester tester) async {
      final engine = ExitEngine();
      await pumpStart(tester, engine);
      await tester.pumpAndSettle();
      final scope = AppScope.of(tester.element(find.byType(Shell)));
      await scope.app.createProject('/home/projects', 'Demo');
      final prep = scope.prep;
      expect(await prep.create('Sales', await engine.newRecipeSource('/data/sales.csv')), isTrue);
      final slow = Completer<void>();
      engine.recipeGates.add(slow);
      prep.rename('First');
      final autosave = prep.flush();
      prep.rename('Second');
      List<UnsavedWork>? unsaved;
      unawaited(saveOpenWork(scope).then((List<UnsavedWork> u) => unsaved = u));
      await tester.pump(const Duration(milliseconds: 50));
      slow.complete();
      await autosave;
      await tester.pump(const Duration(milliseconds: 50));
      expect(unsaved, isEmpty);
      expect(engine.recipeFiles.values.single, contains('"Second"'));
      await tester.pumpAndSettle();
    });

    testWidgets('asks about a recipe and a pipeline that cannot be saved', (WidgetTester tester) async {
      final engine = ExitEngine();
      await pumpStart(tester, engine);
      await tester.pumpAndSettle();
      final scope = AppScope.of(tester.element(find.byType(Shell)));
      await scope.app.createProject('/home/projects', 'Demo');
      expect(await scope.prep.create('Sales', await engine.newRecipeSource('/data/sales.csv')), isTrue);
      expect(await scope.pipelines.create('Nightly'), isTrue);
      engine.documentFailure = 'the disk is full';
      scope.prep.rename('Kept');
      scope.pipelines.rename('Kept too');
      final unsaved = await saveOpenWork(scope);
      expect(unsaved.map((UnsavedWork w) => w.workspace), <Workspace>[Workspace.prep, Workspace.pipelines]);
      expect(unsaved.map((UnsavedWork w) => w.error), everyElement('the disk is full'));
      expect(await prepareForExit(scope), isFalse);
      expect(scope.prep.recipe?.name, 'Kept');
      expect(scope.pipelines.pipeline?.name, 'Kept too');
      await tester.pumpAndSettle();
    });

    testWidgets('an installer waits for what is edited while the schedules are stopped', (WidgetTester tester) async {
      final engine = ExitEngine();
      await pumpStart(tester, engine);
      await tester.pumpAndSettle();
      final scope = AppScope.of(tester.element(find.byType(Shell)));
      await scope.app.createProject('/home/projects', 'Demo');
      expect(await scope.prep.create('Sales', await engine.newRecipeSource('/data/sales.csv')), isTrue);
      final gate = engine.stopGate = Completer<void>();
      bool? ready;
      unawaited(prepareForExit(scope).then((bool r) => ready = r));
      await tester.pump(const Duration(milliseconds: 50));
      scope.prep.rename('Typed late');
      engine.documentFailure = 'the disk is full';
      gate.complete();
      await tester.pump(const Duration(milliseconds: 50));
      expect(ready, isFalse);
      expect(scope.prep.recipe?.name, 'Typed late');
      expect(engine.schedulerRunning, isTrue, reason: 'the app goes on, and so do its schedules');
      engine.documentFailure = null;
      await scope.prep.flush();
      await tester.pumpAndSettle();
    });

    testWidgets('saves text that is still being typed in a field', (WidgetTester tester) async {
      final engine = ExitEngine();
      await pumpStart(tester, engine);
      await tester.pumpAndSettle();
      final scope = AppScope.of(tester.element(find.byType(Shell)));
      await scope.app.createProject('/home/projects', 'Demo');
      expect(await scope.pipelines.create('Nightly'), isTrue);
      scope.app.setWorkspace(Workspace.pipelines);
      scope.pipelines.addActivity('sql');
      await tester.pumpAndSettle();
      await tester.enterText(find.descendant(of: key('field-sql_1-sql'), matching: find.byType(TextField)), 'SELECT 42');
      expect(await requestExit(tester), AppExitResponse.exit);
      expect(engine.pipelineFiles.values.single, contains('SELECT 42'));
      await tester.pumpAndSettle();
    });

    testWidgets('saves text that is still being typed in a data model when the project closes', (WidgetTester tester) async {
      final engine = ExitEngine();
      await pumpStart(tester, engine);
      await tester.pumpAndSettle();
      final scope = AppScope.of(tester.element(find.byType(Shell)));
      await scope.app.createProject('/home/projects', 'Demo');
      expect(await scope.modeler.create('Shop', 'sqlite'), isTrue);
      scope.app.setWorkspace(Workspace.modeler);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Add table'));
      await tester.pumpAndSettle();
      await tester.enterText(key('entity-name-${scope.modeler.model!.entities.single.id}'), 'customers');
      await scope.app.closeProject();
      expect(engine.modelFiles.values.single, contains('"customers"'));
      await tester.pumpAndSettle();
    });

    testWidgets('takes no more input once unsaved work was given up', (WidgetTester tester) async {
      final engine = ExitEngine();
      await pumpStart(tester, engine);
      await tester.pumpAndSettle();
      final scope = AppScope.of(tester.element(find.byType(Shell)));
      await scope.app.createProject('/home/projects', 'Demo');
      expect(await scope.pipelines.create('Nightly'), isTrue);
      engine.documentFailure = 'the disk is full';
      scope.pipelines.rename('Given up');
      final gate = engine.stopGate = Completer<void>();
      AppExitResponse? answer;
      unawaited(tester.binding.handleRequestAppExit().then((AppExitResponse r) => answer = r));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(key('exit-anyway'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(answer, isNull, reason: 'the schedules are still being stopped');
      expect(find.byType(Shell).hitTestable(), findsNothing, reason: 'what is typed now would be lost without a word');
      gate.complete();
      for (var i = 0; i < 20 && answer == null; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(answer, AppExitResponse.exit);
      engine.documentFailure = null;
      await tester.pumpAndSettle();
    });

    testWidgets('keeps an edit made just before the window goes', (WidgetTester tester) async {
      final engine = ExitEngine();
      await pumpStart(tester, engine);
      await tester.pumpAndSettle();
      final scope = AppScope.of(tester.element(find.byType(Shell)));
      await scope.app.createProject('/home/projects', 'Demo');
      expect(await scope.prep.create('Sales', await engine.newRecipeSource('/data/sales.csv')), isTrue);
      await tester.pumpAndSettle();
      AppExitResponse? answer;
      unawaited(tester.binding.handleRequestAppExit().then((AppExitResponse r) => answer = r));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(answer, isNull);
      scope.prep.rename('Last');
      for (var i = 0; i < 20 && answer == null; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(answer, AppExitResponse.exit);
      expect(engine.recipeFiles.values.single, contains('"Last"'));
      await tester.pumpAndSettle();
    });

    testWidgets('stops package operations, and the kernel only when it is certain', (WidgetTester tester) async {
      final engine = ExitEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', 'saved')]);
      final scope = await pumpNotebooks(tester, engine);
      await openAnalysis(tester);
      final kernel = scope.notebooks.kernel = await engine.kernelStart(scope.notebooks.path!);
      final shut = 'kernelShutdown:${kernel.id}';
      engine.installing = true;

      AppExitResponse? answer;
      Future<void> ask() async {
        answer = null;
        unawaited(tester.binding.handleRequestAppExit().then((AppExitResponse r) => answer = r));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
      }

      await ask();
      expect(engine.calls, contains('pythonOpsStop'));
      expect(key('exit-installing'), findsOneWidget);
      await tester.tap(key('exit-installing-stay'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(answer, AppExitResponse.cancel);
      expect(engine.schedulerRunning, isTrue, reason: 'the app goes on, and so do its schedules');
      expect(engine.calls, isNot(contains(shut)), reason: 'its variables are still wanted');

      await ask();
      await tester.tap(key('exit-installing-anyway'));
      for (var i = 0; i < 20 && answer == null; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(answer, AppExitResponse.exit);
      expect(engine.calls, contains(shut));
      await tester.pumpAndSettle();
    });

    testWidgets('an installer waits until packages are installed, then ends the kernel', (WidgetTester tester) async {
      final engine = ExitEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', 'saved')]);
      final scope = await pumpNotebooks(tester, engine);
      await openAnalysis(tester);
      final kernel = scope.notebooks.kernel = await engine.kernelStart(scope.notebooks.path!);
      engine.installing = true;
      expect(await prepareForExit(scope), isFalse);
      await tester.pump();
      expect(scope.app.project, isNotNull, reason: 'nothing was closed');
      expect(scope.app.notifications.records.first.notice.message, contains('Packages of an environment are still being changed'));
      expect(engine.schedulerRunning, isTrue);
      engine.installing = false;
      expect(await prepareForExit(scope), isTrue);
      expect(engine.calls, contains('kernelShutdown:${kernel.id}'));
      await tester.pumpAndSettle();
    });

    testWidgets('an installer does not close an app with unsaved work', (WidgetTester tester) async {
      final engine = twoNotebooks();
      final scope = await pumpNotebooks(tester, engine);
      await openAnalysis(tester);
      engine.saveFailure = 'the disk is full';
      scope.notebooks.setSource('a', 'precious');
      expect(await prepareForExit(scope), isFalse);
      await tester.pump();
      expect(scope.app.project, isNotNull);
      expect(scope.notebooks.dirty, isTrue);
      expect(engine.calls, isNot(contains('schedulerStop')));

      engine.saveFailure = null;
      expect(await prepareForExit(scope), isTrue);
      expect(engine.sourceOf('analysis'), 'precious');
      expect(scope.app.project, isNull);
      await tester.pumpAndSettle();
    });
  });
}
