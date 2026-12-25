import 'dart:async';

import 'package:flutter/foundation.dart';

import 'app_controller.dart';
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
  // `dirty` rather than the calls' results: a save that hangs has none.
  Future<void> bounded(Future<void> save) async {
    try {
      await save.timeout(limit);
    } on Object {
      // Too late, or failed: the answer below says what is not saved.
    }
  }

  final hasProject = scope.app.project != null;
  var late = false;
  // The recipe's and the pipeline's flush neither waits for a save that is
  // running nor saves again what was edited during it: the older text could
  // then reach the file last.
  Future<void> settle(
    Listenable of, {
    required bool Function() saving,
    required bool Function() dirty,
    required String? Function() error,
    required Future<void> Function() flush,
  }) async {
    do {
      await _until(of, () => !saving());
      await flush();
    } while (hasProject && !late && error() == null && (saving() || dirty()));
  }

  final prep = scope.prep;
  final pipelines = scope.pipelines;
  final notebook = scope.notebooks.flush(limit: limit);
  await Future.wait(<Future<void>>[
    bounded(notebook),
    bounded(settle(prep, saving: () => prep.saving, dirty: () => prep.dirty, error: () => prep.saveError, flush: prep.flush)),
    bounded(
      settle(
        pipelines,
        saving: () => pipelines.saving,
        dirty: () => pipelines.dirty,
        error: () => pipelines.saveError,
        flush: pipelines.flush,
      ),
    ),
    bounded(scope.modeler.flush()),
    bounded(scope.openTabs.save()),
  ]);
  late = true;
  final project = scope.app.project != null;
  return <UnsavedWork>[
    if (!await notebook) UnsavedWork(what: 'The notebook', workspace: Workspace.notebooks, error: scope.notebooks.saveError),
    if (project && (prep.dirty || prep.saving)) UnsavedWork(what: 'The recipe', workspace: Workspace.prep, error: prep.saveError),
    if (project && (pipelines.dirty || pipelines.saving))
      UnsavedWork(what: 'The pipeline', workspace: Workspace.pipelines, error: pipelines.saveError),
    if (project && scope.modeler.dirty) UnsavedWork(what: 'The data model', workspace: Workspace.modeler, error: scope.modeler.saveError),
  ];
}

/// Completes when [holds] does, which is asked again on each change of [of].
Future<void> _until(Listenable of, bool Function() holds) {
  final done = Completer<void>();
  void check() {
    if (!done.isCompleted && holds()) {
      of.removeListener(check);
      done.complete();
    }
  }

  of.addListener(check);
  check();
  return done.future;
}

/// Release native resources before the process exits (for example when an
/// installer replaces the app): save what is open, close Explorer and SQL
/// Studio tabs and their engine handles, stop running schedules (cancelling
/// scheduled runs in progress), disconnect database sessions and close the
/// project. Failures are reported by the controllers and never block the
/// exit; the whole sequence is bounded by [timeout].
///
/// Only work that cannot be saved stops it: then nothing is closed, a notice
/// says so and the answer is false. The app must not exit.
Future<bool> prepareForExit(AppScope scope, {Duration timeout = const Duration(seconds: 5)}) async {
  final unsaved = await saveOpenWork(scope, limit: timeout);
  if (unsaved.isNotEmpty) {
    scope.app.setWorkspace(unsaved.first.workspace);
    scope.app.notify(
      '${unsaved.map((UnsavedWork w) => w.what).join(', ')}: not saved yet. The app stays open so that no change is lost.',
      isError: true,
    );
    return false;
  }

  Future<void> run() async {
    // Remember the open tabs before they are closed.
    await scope.openTabs.stop();
    await scope.explorer.closeAll();
    await scope.sqlStudio.closeAll();
    await scope.prep.closeAll();
    await scope.pipelines.closeAll();
    await scope.scheduler.stop();
    for (final id in scope.connections.sessions.keys.toList()) {
      await scope.connections.disconnect(id);
    }
    if (scope.app.project != null) {
      await scope.app.closeProject();
    }
  }

  await run().timeout(timeout, onTimeout: () {});
  return true;
}
