import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../catalog/catalog_controller.dart';
import '../connections/connections_controller.dart';
import '../engine/engine.dart';
import '../explorer/explorer_controller.dart';
import '../modeler/modeler_controller.dart';
import '../sql_studio/sql_studio_controller.dart';
import '../platform/file_dialogs.dart';
import '../pipelines/pipelines_controller.dart';
import '../source_control/source_control_controller.dart';
import '../prep/prep_controller.dart';
import '../shell/brand.dart';
import '../shell/relocation_panel.dart';
import '../shell/shell.dart';
import '../shell/splash.dart';
import '../shell/window_frame.dart';
import '../updates/update_controller.dart';
import '../notebooks/notebook_controller.dart';
import '../python/python_controller.dart';
import '../scheduler/scheduler_controller.dart';
import '../warehouse/warehouse_controller.dart';
import 'app_controller.dart';
import 'document_saver.dart';
import 'open_tabs.dart';
import 'relocation_controller.dart';
import 'scope.dart';
import 'shutdown.dart';
import 'startup_failure.dart';
import 'startup_trace.dart';

class HanduForgeApp extends StatefulWidget {
  const HanduForgeApp({
    super.key,
    required this.engine,
    this.dataDirOverride,
    this.checkUpdatesOnLaunch = true,
    this.dialogs = const FileDialogs(),
    this.healthCheckInterval = const Duration(seconds: 30),
    this.window,
    this.trace,
  });

  final Engine engine;
  final String? dataDirOverride;
  final bool checkUpdatesOnLaunch;
  final FileDialogs dialogs;

  /// Background health check period for open connections; null disables it.
  final Duration? healthCheckInterval;

  /// The app-drawn window frame (ADR-0033); without one the system's frame
  /// stays (tests, mobile).
  final WindowFrame? window;

  /// Times the start; null in tests.
  final StartupTrace? trace;

  @override
  State<HanduForgeApp> createState() => _HanduForgeAppState();
}

class _HanduForgeAppState extends State<HanduForgeApp> {
  late final AppController _app = AppController(widget.engine, trace: widget.trace);
  late final UpdateController _updates = UpdateController(widget.engine);
  late final ExplorerController _explorer = ExplorerController(widget.engine, _app);
  late final ConnectionsController _connections = ConnectionsController(widget.engine, _app, healthInterval: widget.healthCheckInterval);
  late final ModelerController _modeler = ModelerController(widget.engine, _app);
  late final SqlStudioController _sqlStudio = SqlStudioController(widget.engine, _app, _connections);
  late final PrepController _prep = PrepController(widget.engine, _app);
  late final PipelinesController _pipelines = PipelinesController(widget.engine, _app)..beforeRun = _saveBeforeRun;
  late final SourceControlController _sourceControl = SourceControlController(widget.engine, _app);
  late final WarehouseController _warehouse = WarehouseController(widget.engine, _app);
  late final NotebookController _notebooks = NotebookController(widget.engine, _app);
  late final PythonController _python = PythonController(widget.engine, _app);
  late final SchedulerController _scheduler = _SavingScheduler(widget.engine, _app, saveFirst: _saveBeforeSchedule);
  late final CatalogController _catalog = CatalogController(widget.engine, _app);
  late final OpenTabsKeeper _openTabs = OpenTabsKeeper(
    engine: widget.engine,
    app: _app,
    explorer: _explorer,
    sqlStudio: _sqlStudio,
    connections: _connections,
  );

  AppLifecycleListener? _lifecycle;

  /// Set once the app may exit: no input is taken any more, and animations stop
  /// so no frame is drawn while the window is taken down.
  bool _closing = false;
  late final WindowFrame _ownWindow = NoWindowFrame();
  WindowFrame get _window => widget.window ?? _ownWindow;
  final ModalDepthObserver _modals = ModalDepthObserver();

  final GlobalKey<NavigatorState> _navigator = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onExitRequested: _onExitRequested);
    // Before the controllers register theirs: they save what this hands over.
    _app
      ..addBeforeProjectChange(commitFocusedField)
      ..addListener(_onApp);
    if (widget.trace case final StartupTrace trace) {
      unawaited(WidgetsBinding.instance.waitUntilFirstFrameRasterized.then((_) => trace.mark('first_frame')));
    }
    unawaited(_app.start(dataDirOverride: widget.dataDirOverride, findDataDir: _mobileDataDir));
  }

  /// Desktop: the engine finds the platform's folders itself. Mobile: the
  /// app's private support folder (sandboxed, kept across updates).
  static Future<String?> _mobileDataDir() async =>
      Platform.isAndroid || Platform.isIOS ? (await getApplicationSupportDirectory()).path : null;

  /// Runs and schedules read recipes, notebooks and the pipelines a pipeline
  /// calls from their files: what is open is saved first, and what cannot be
  /// is named. Returns why the pipeline [schedule] cannot be scheduled.
  Future<String?> _saveReferenced({String? schedule}) async {
    const limit = Duration(seconds: 5);
    final (pipeline, recipe, notebook) = await (
      _pipelines.flush().timeout(limit, onTimeout: () => false),
      _prep.flush().timeout(limit, onTimeout: () => false),
      _notebooks.flush(limit: limit),
    ).wait;
    if (!pipeline && _pipelines.pipeline?.id == schedule) {
      return '"${_pipelines.pipeline?.name}" is not saved, so the schedule would run an older version. Save it in Pipelines first.';
    }
    final old = <String>[
      if (!pipeline) 'The pipeline "${_pipelines.pipeline?.name}"',
      if (!recipe) 'The recipe "${_prep.recipe?.name}"',
      if (!notebook) 'The notebook ${_notebooks.path}',
    ];
    if (old.isNotEmpty) {
      final what = schedule == null ? 'The run' : 'The schedule';
      _app.notify('${old.map((String o) => '$o is not saved.').join(' ')} $what uses what was saved last.', isError: true);
    }
    return null;
  }

  Future<void> _saveBeforeRun() async => _saveReferenced();

  Future<String?> _saveBeforeSchedule(String pipelineId) => _saveReferenced(schedule: pipelineId);

  /// The page shown last; see [_onApp].
  Workspace? _workspace;

  /// Set once the engine is ready and what depends on it was started.
  bool _workbenchStarted = false;

  void _onApp() {
    _followSplash();
    if (_workspace != _app.workspace) {
      _workspace = _app.workspace;
      // The page goes with the next frame, and text typed in one of its fields
      // would go with it when a shortcut left the page.
      unawaited(commitFocusedField());
    }
    if (_app.ready && !_workbenchStarted) {
      _workbenchStarted = true;
      unawaited(_openTabs.restore());
      // Schedules run while the app is open; a failure to start is shown on
      // the Schedules page and never blocks startup.
      unawaited(_scheduler.start());
      if (widget.checkUpdatesOnLaunch) {
        // Fire-and-forget: never blocks startup or the UI.
        unawaited(_updates.checkOnLaunch());
      }
      if (widget.trace case final StartupTrace trace) {
        unawaited(_reportStart(trace));
      }
    }
  }

  Future<void> _reportStart(StartupTrace trace) async {
    await WidgetsBinding.instance.endOfFrame;
    trace.mark('workbench_frame');
    // On a fast start the splash's own frame may still be on its way.
    await WidgetsBinding.instance.waitUntilFirstFrameRasterized;
    await trace.report(widget.engine, _app.status?.startupStages ?? const <StartupStageDto>[]);
  }

  /// Closing the window again while the first request is still being answered
  /// waits for the same answer.
  Future<AppExitResponse>? _exit;
  Future<AppExitResponse> _onExitRequested() => _exit ??= _prepareExit().whenComplete(() => _exit = null);

  /// The window is closing: save what is open, then stop running schedules
  /// (cancelling scheduled runs in progress) so the scheduler lease is free
  /// for the next launch at once. Work that cannot be saved keeps the app
  /// open unless the person gives it up.
  Future<AppExitResponse> _prepareExit() async {
    Future<void>? stopped;
    var leaving = true;
    if (_app.ready) {
      switch (await _mayLeave()) {
        case null:
          return AppExitResponse.cancel;
        case final bool saved:
          leaving = saved;
          if (!saved) {
            // What is typed from here on would be lost without a question.
            await _freeze();
          }
      }
      stopped = _scheduler.stop();
      final packages = stopPackageWork(widget.engine);
      await stopped.timeout(const Duration(seconds: 8), onTimeout: () {});
      if (!await packages && !await _quitInstalling()) {
        unawaited(stopped.then((_) => mounted ? _scheduler.start() : null));
        return AppExitResponse.cancel;
      }
      if (!leaving && !_closing) {
        await _freeze();
      }
    } else {
      // A move of the data that is cut off would count as a failed one.
      await _app.relocation.close().timeout(const Duration(seconds: 10), onTimeout: () {});
    }
    // The window's size, if it changed a moment ago.
    await _window.flush().timeout(const Duration(milliseconds: 250), onTimeout: () {});
    await _freeze();
    // The window could be used until now. Work given up before is not asked
    // about again.
    if (_app.ready && leaving) {
      switch (await _mayLeave()) {
        case null:
          unawaited(stopped?.then((_) => mounted ? _scheduler.start() : null));
          return AppExitResponse.cancel;
        case true:
          break;
        case false:
          await _freeze();
      }
    }
    final context = _navigator.currentContext;
    if (_app.ready && context != null && context.mounted) {
      await endSessions(AppScope.of(context));
    }
    return AppExitResponse.exit;
  }

  /// Takes no more input, stops every animation and lets the last frame finish
  /// before the engine takes the window down: on Linux a frame still being
  /// drawn as the window goes away could crash the process on its way out
  /// (ISSUE_REGISTER). A minimized or hidden window may draw no frames, so the
  /// wait is capped.
  Future<void> _freeze() async {
    if (mounted) {
      setState(() => _closing = true);
      await WidgetsBinding.instance.endOfFrame.timeout(const Duration(milliseconds: 250), onTimeout: () {});
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
  }

  /// Saves what is open. True when all of it is saved, false when the person
  /// gave up what could not be, null when the app is to stay open.
  Future<bool?> _mayLeave() async {
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) {
      return true;
    }
    final unsaved = await saveOpenWork(AppScope.of(context));
    if (unsaved.isEmpty || !context.mounted) {
      return true;
    }
    return await _quitUnsaved(context, unsaved) ? false : null;
  }

  /// Shows the work that could not be saved and asks what to do. True when
  /// the person gives it up.
  Future<bool> _quitUnsaved(BuildContext context, List<UnsavedWork> unsaved) async {
    if (_closing) {
      setState(() => _closing = false);
    }
    _app.setWorkspace(unsaved.first.workspace);
    final quit = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) => _UnsavedDialog(unsaved: unsaved),
    );
    return quit ?? false;
  }

  /// Packages are still being installed, which cannot be cut short. True when
  /// the person quits nevertheless.
  Future<bool> _quitInstalling() async {
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) {
      return true;
    }
    if (_closing) {
      setState(() => _closing = false);
    }
    final quit = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) => HdsDialog(
        key: const ValueKey<String>('exit-installing'),
        title: 'Packages are still being changed',
        width: HdsSize.dialogSm,
        content: const Text(
          'An environment is in the middle of a change that cannot be cancelled. If you quit now, the environment has to be '
          'repaired in Python afterwards.',
        ),
        actions: <Widget>[
          OutlinedButton(
            key: const ValueKey<String>('exit-installing-anyway'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Quit anyway'),
          ),
          FilledButton(
            key: const ValueKey<String>('exit-installing-stay'),
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep open'),
          ),
        ],
      ),
    );
    return quit ?? false;
  }

  /// The way out of the failure screen, where the window may have no buttons.
  static void _quit() => unawaited(ServicesBinding.instance.exitApplication(AppExitType.cancelable));

  @override
  void dispose() {
    _lifecycle?.dispose();
    _app.removeListener(_onApp);
    _cover?.removeListener(_onCover);
    _openTabs.dispose();
    _prep.dispose();
    _pipelines.dispose();
    _sourceControl.dispose();
    _warehouse.dispose();
    _notebooks.dispose();
    _python.dispose();
    _scheduler.dispose();
    _catalog.dispose();
    _sqlStudio.dispose();
    _connections.dispose();
    _modeler.dispose();
    _explorer.dispose();
    _updates.dispose();
    _app.dispose();
    _modals.dispose();
    if (widget.window == null) {
      _ownWindow.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppScope(
      engine: widget.engine,
      app: _app,
      updates: _updates,
      explorer: _explorer,
      connections: _connections,
      modeler: _modeler,
      sqlStudio: _sqlStudio,
      prep: _prep,
      pipelines: _pipelines,
      sourceControl: _sourceControl,
      warehouse: _warehouse,
      notebooks: _notebooks,
      python: _python,
      scheduler: _scheduler,
      catalog: _catalog,
      openTabs: _openTabs,
      dialogs: widget.dialogs,
      window: _window,
      child: ListenableBuilder(
        listenable: _app,
        builder: (BuildContext context, _) => MaterialApp(
          title: productName,
          debugShowCheckedModeBanner: false,
          theme: buildHdsTheme(Brightness.light),
          darkTheme: buildHdsTheme(Brightness.dark),
          themeMode: _app.themeMode,
          // The chosen theme is known only after the start: without this the
          // workbench would fade in with the desktop's theme and then change.
          themeAnimationDuration: _splashInView ? Duration.zero : kThemeAnimationDuration,
          navigatorKey: _navigator,
          navigatorObservers: <NavigatorObserver>[_modals],
          builder: (BuildContext context, Widget? child) => TickerMode(
            enabled: !_closing,
            child: _window.frame(
              AbsorbPointer(
                absorbing: _closing,
                child: ExcludeFocus(excluding: _closing, child: child ?? const SizedBox.shrink()),
              ),
              modalDepth: _modals.depth,
              // The splash is dark in both themes, and so are the buttons on it.
              chromeOverride: _splashInView ? Brightness.dark : null,
            ),
          ),
          home: Builder(
            builder: (BuildContext context) => AnimatedSwitcher(
              // What comes next fades in over the splash, which stays as it is
              // until it is covered: no moment shows less than both.
              duration: HdsMotion.of(context, _handOver),
              switchInCurve: Curves.easeOut,
              switchOutCurve: const Threshold(0),
              transitionBuilder: _fadeIn,
              child: switch (_app.phase) {
                StartPhase.loading || StartPhase.starting => _Splash(key: const ValueKey<String>('starting'), app: _app, window: _window),
                StartPhase.ready => const Shell(key: ValueKey<String>('shell')),
                StartPhase.failed => StartupFailure(
                  key: const ValueKey<String>('failed'),
                  app: _app,
                  window: _window,
                  onQuit: Platform.isAndroid || Platform.isIOS ? null : _quit,
                ),
              },
            ),
          ),
        ),
      ),
    );
  }

  static const Duration _handOver = Duration(milliseconds: 160);

  bool get _starting => _app.phase == StartPhase.loading || _app.phase == StartPhase.starting;

  /// Whether the window's buttons are still seen on the splash: also for the
  /// first half of the hand-over, or they would vanish for a moment.
  bool _splashInView = true;

  /// How far what covers the splash is seen; watched until it is half way.
  /// The fade itself, not a timer: a busy computer draws its first frame late.
  Animation<double>? _cover;

  Widget _fadeIn(Widget child, Animation<double> animation) {
    if (!_starting && _splashInView && child.key != const ValueKey<String>('starting')) {
      _cover?.removeListener(_onCover);
      _cover = animation..addListener(_onCover);
    }
    return FadeTransition(opacity: animation, child: child);
  }

  void _onCover() {
    if ((_cover?.value ?? 0) < 0.5) {
      return;
    }
    _cover?.removeListener(_onCover);
    _cover = null;
    // Without a fade this is called while the frame is being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_starting) {
        setState(() => _splashInView = false);
      }
    });
  }

  void _followSplash() {
    if (_starting) {
      _cover?.removeListener(_onCover);
      _cover = null;
      _splashInView = true;
    }
  }
}

/// Schedules take a pipeline from its file, so an open one is saved first.
class _SavingScheduler extends SchedulerController {
  _SavingScheduler(super.engine, super.app, {required this.saveFirst});

  /// Why the pipeline with this id cannot be scheduled as it is on screen.
  final Future<String?> Function(String pipelineId) saveFirst;

  @override
  Future<String?> save({
    String? id,
    required String name,
    required String definitionJson,
    required bool enabled,
    required String pipelineId,
    required int maxConcurrent,
    String sourceCommit = '',
  }) async {
    // A schedule of a commit runs what the commit holds.
    final refused = sourceCommit.isEmpty ? await saveFirst(pipelineId) : null;
    return refused ??
        await super.save(
          id: id,
          name: name,
          definitionJson: definitionJson,
          enabled: enabled,
          pipelineId: pipelineId,
          maxConcurrent: maxConcurrent,
          sourceCommit: sourceCommit,
        );
  }
}

/// The splash in its window: the top of it moves the window, and the window's
/// buttons are drawn above it ([WindowFrame.frame]).
class _Splash extends StatelessWidget {
  const _Splash({super.key, required this.app, required this.window});

  final AppController app;
  final WindowFrame window;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: HdsColors.dark.splash,
    body: Stack(
      fit: StackFit.expand,
      children: <Widget>[
        ListenableBuilder(
          listenable: app.relocation,
          builder: (BuildContext context, _) => SplashView(
            status: app.startupStatus,
            version: app.version,
            child: switch (app.relocation.step) {
              RelocationStep.idle || RelocationStep.looking => null,
              _ => RelocationPanel(controller: app.relocation),
            },
          ),
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: HdsSize.titleBarHeight,
          child: WindowDragArea(window: window, child: const SizedBox.expand()),
        ),
      ],
    ),
  );
}

/// Asks before the app closes with work that could not be saved.
class _UnsavedDialog extends StatelessWidget {
  const _UnsavedDialog({required this.unsaved});

  final List<UnsavedWork> unsaved;

  @override
  Widget build(BuildContext context) => HdsDialog(
    key: const ValueKey<String>('exit-unsaved'),
    title: 'Some changes are not saved',
    width: HdsSize.dialogSm,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final UnsavedWork w in unsaved) ...<Widget>[
          SelectableText(w.error == null ? '${w.what} could not be saved in time.' : '${w.what} could not be saved: ${w.error}'),
          const SizedBox(height: HdsSpace.md),
        ],
        const Text('If you quit now, these changes are lost.'),
      ],
    ),
    actions: <Widget>[
      OutlinedButton(
        key: const ValueKey<String>('exit-anyway'),
        onPressed: () => Navigator.pop(context, true),
        child: const Text('Quit without saving'),
      ),
      FilledButton(
        key: const ValueKey<String>('exit-stay'),
        autofocus: true,
        onPressed: () => Navigator.pop(context, false),
        child: const Text('Keep editing'),
      ),
    ],
  );
}
