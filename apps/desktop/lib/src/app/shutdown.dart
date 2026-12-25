import 'dart:async';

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
  final saved = await Future.wait(<Future<bool>>[
    scope.notebooks.flush(limit: limit),
    bounded(scope.prep.flush()),
    bounded(scope.pipelines.flush()),
    bounded(scope.modeler.flush()),
    bounded(scope.openTabs.save()),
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
  ];
  return <UnsavedWork>[
    for (final (i, ok) in saved.indexed)
      if (!ok) work[i],
  ];
}

/// Release native resources before the process exits (for example when an
/// installer replaces the app): save what is open, stop running schedules
/// (cancelling scheduled runs in progress), close the project, close Explorer
/// and SQL Studio tabs and their engine handles and disconnect database
/// sessions. Failures are reported by the controllers and never block the
/// exit; each step is bounded by [timeout].
///
/// Only work that cannot be saved stops it: then nothing that holds edits is
/// closed, a notice says so and the answer is false. The app must not exit.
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
  var staying = false;
  bool stay() {
    staying = true;
    unawaited(stopped.then((_) => scope.scheduler.start()));
    return false;
  }

  await stopped.timeout(timeout, onTimeout: () {});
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
  return await saved() || stay();
}
