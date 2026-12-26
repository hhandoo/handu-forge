import 'dart:async';

import '../engine/engine.dart';
import 'app_controller.dart';
import 'document_saver.dart';
import 'scope.dart';

/// Open work that could not be saved.
class UnsavedWork {
  const UnsavedWork({required this.what, required this.workspace, this.error});

  final String what;

  /// Where it is open.
  final Workspace workspace;

  /// Why, when the save failed; null when it did not finish in time.
  final String? error;
}

/// Saves everything that is being edited, for an app that is about to close:
/// autosave waits a moment after the last edit. Returns what is still not
/// saved, because it failed or [limit] passed. Never throws.
Future<List<UnsavedWork>> saveOpenWork(AppScope scope, {Duration limit = const Duration(seconds: 5)}) async {
  await commitFocusedField();
  Future<bool> bounded(Future<bool> save) => save.timeout(limit, onTimeout: () => false);
  // While Git changes files no save starts, and a pull can take long. What
  // has nothing to save does not wait for it.
  Future<bool> document(bool unsaved, Future<bool> Function() flush) async => !unsaved || await bounded(flush());
  final saved = await Future.wait(<Future<bool>>[
    scope.notebooks.flush(limit: limit),
    document(scope.prep.dirty || scope.prep.saving, scope.prep.flush),
    document(scope.pipelines.dirty || scope.pipelines.saving, scope.pipelines.flush),
    document(scope.modeler.dirty || scope.modeler.saving, scope.modeler.flush),
    bounded(scope.openTabs.save()),
    bounded(scope.python.flushNotes()),
  ]);
  final sqlStudio = scope.sqlStudio.tabs.isNotEmpty || scope.explorer.tabs.isEmpty;
  final work = <UnsavedWork>[
    UnsavedWork(what: 'The notebook', workspace: Workspace.notebooks, error: scope.notebooks.saveError),
    UnsavedWork(what: 'The recipe', workspace: Workspace.prep, error: scope.prep.saveError),
    UnsavedWork(what: 'The pipeline', workspace: Workspace.pipelines, error: scope.pipelines.saveError),
    UnsavedWork(what: 'The data model', workspace: Workspace.modeler, error: scope.modeler.saveError),
    UnsavedWork(
      what: 'The list of open files and SQL tabs, with the SQL in them,',
      workspace: sqlStudio ? Workspace.sqlStudio : Workspace.explorer,
      error: scope.openTabs.saveError,
    ),
    UnsavedWork(
      what: switch (scope.python.unsavedNote) {
        (final String env, _) => 'The note of the environment "$env"',
        null => 'A note of a Python environment',
      },
      workspace: Workspace.python,
      error: scope.python.unsavedNote?.$2,
    ),
  ];
  return <UnsavedWork>[
    for (final (i, ok) in saved.indexed)
      if (!ok) work[i],
  ];
}

/// Stops the operations on Python environments. False when one is still at
/// work after [limit]: packages that are being installed cannot be left half
/// way, and an app that closes then leaves an environment to be repaired.
Future<bool> stopPackageWork(Engine engine, {Duration limit = const Duration(seconds: 8)}) async {
  try {
    // The engine keeps to the limit itself; the rest is for the answer.
    return await engine.pythonOpsStop(limit).timeout(limit + const Duration(seconds: 1), onTimeout: () => false);
  } on Object {
    return true; // It could not be asked, so it does no such work.
  }
}

/// Ends the notebook's kernel, with its files, and what runs on a warehouse.
/// For an app that closes for certain: their results are gone. Never throws.
Future<void> endSessions(AppScope scope, {Duration limit = const Duration(seconds: 3)}) async {
  final kernel = scope.notebooks.kernel;
  final warehouse = scope.warehouse;
  await Future.wait(
    <Future<void>>[
      if (scope.notebooks.runningSql) scope.notebooks.interrupt(),
      if (kernel != null) scope.engine.kernelShutdown(kernel.id),
      if (warehouse.sqlRunning || warehouse.busy != null) warehouse.cancel(),
    ].map((Future<void> f) => f.catchError((Object _) {})),
  ).timeout(limit, onTimeout: () => <void>[]);
}

/// Release native resources before the process exits (for example when an
/// installer replaces the app): save what is open, stop running schedules
/// (cancelling scheduled runs in progress) and operations on environments, close the project, close Explorer
/// and SQL Studio tabs and their engine handles and disconnect database
/// sessions. Failures are reported by the controllers and never block the
/// exit; each step is bounded by [timeout].
///
/// Work that cannot be saved stops it: then nothing that holds edits is
/// closed, a notice says so and the answer is false. The app must not exit.
/// Neither must it while packages are being installed.
Future<bool> prepareForExit(AppScope scope, {Duration timeout = const Duration(seconds: 5)}) async {
  /// Whether all work is saved; else says what is not.
  Future<bool> saved() async {
    final unsaved = await saveOpenWork(scope, limit: timeout);
    if (unsaved.isEmpty) {
      return true;
    }
    scope.app
      ..setWorkspace(unsaved.first.workspace)
      ..notify(
        '${unsaved.map((UnsavedWork w) => w.what).join(', ')}: not saved yet. The app stays open so that no change is lost.',
        isError: true,
      );
    return false;
  }

  if (!await saved()) {
    return false;
  }
  final stopped = scope.scheduler.stop();
  final packages = stopPackageWork(scope.engine, limit: timeout);
  var staying = false;
  bool stay() {
    staying = true;
    unawaited(stopped.then((_) => scope.scheduler.start()));
    return false;
  }

  await stopped.timeout(timeout, onTimeout: () {});
  if (!await packages) {
    scope.app.notify(
      'Packages of an environment are still being changed. The app stays open until that is done; then try again.',
      isError: true,
    );
    return stay();
  }
  // The window could still be used meanwhile.
  if (!await saved()) {
    return stay();
  }

  Future<void> run() async {
    if (!await scope.prep.closeAll() || !await scope.pipelines.closeAll()) {
      return;
    }
    // Before the tabs, which must stay if work in the project cannot be saved.
    if (scope.app.project != null) {
      await scope.app.closeProject();
      if (scope.app.project != null && (await saveOpenWork(scope, limit: timeout)).isNotEmpty) {
        return;
      }
    }
    // Remember the open tabs before they are closed. This may still be waiting
    // when the app was told to stay open.
    if (staying || !await scope.openTabs.stop(cancelled: () => staying)) {
      return;
    }
    await scope.explorer.closeAll();
    await scope.sqlStudio.closeAll();
    for (final id in scope.connections.sessions.keys.toList()) {
      await scope.connections.disconnect(id);
    }
  }

  await run().timeout(timeout, onTimeout: () {});
  if (!await saved()) {
    return stay();
  }
  await endSessions(scope);
  return true;
}
