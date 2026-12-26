import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/document_saver.dart';
import '../engine/engine.dart';
import 'pipeline_doc.dart';

/// The text of the dialog that asks the person to approve [items] (from
/// [Engine.pipelineRunReview] or [Engine.schedulerReviewPipeline]).
String reviewMessage(List<RunReviewItemDto> items) {
  final lines = <String>[
    for (final i in items) '• ${i.activityName.isEmpty ? i.activityId : i.activityName} (${i.pipelineId}, ${i.target}): ${i.message}',
  ];
  return '${items.length == 1 ? 'This activity' : 'These ${items.length} activities'} can change data or files, '
      'and a pipeline may come from someone else. Check them before you approve:\n\n${lines.join('\n')}\n\n'
      'Approval is kept until an activity changes.';
}

/// Pipelines state: the project's pipelines, the open pipeline with undo
/// history and autosave, the engine's validation, and the runs of the open
/// pipeline, followed while one is in progress.
///
/// A pipeline that cannot be saved stays open, and the project with it, until
/// a save works or the edits are given up ([discardAndClose]). While the
/// engine changes the project the pipeline cannot be edited ([locked]).
class PipelinesController extends ChangeNotifier {
  PipelinesController(
    this.engine,
    this.app, {
    this.autosaveDelay = const Duration(milliseconds: 800),
    this.validateDelay = const Duration(milliseconds: 300),
    this.pollInterval = const Duration(milliseconds: 500),
  }) {
    app.addBeforeProjectChange(_beforeProjectChange);
    app.addDocument(_document);
    app.addListener(_onApp);
    _projectPath = app.project?.path;
  }

  final Engine engine;
  final AppController app;
  final Duration autosaveDelay;
  final Duration validateDelay;
  final Duration pollInterval;

  static const int maxUndo = 200;

  List<PipelineSummaryDto> pipelines = <PipelineSummaryDto>[];
  bool loadingList = false;
  bool listLoaded = false;
  bool busy = false;

  PipelineDoc? pipeline;

  /// The selected activity, if any.
  String? selected;

  /// What stops the open pipeline from running.
  List<PipelineIssueDto> issues = <PipelineIssueDto>[];
  bool validating = false;

  List<PipelineRunDto> runs = <PipelineRunDto>[];

  /// The run shown in the monitor and on the canvas.
  int? shownRun;
  List<ActivityAttemptDto> attempts = <ActivityAttemptDto>[];

  final List<String> _undo = <String>[];
  final List<String> _redo = <String>[];
  String? _moveStart;
  late final DocumentSaver _saver = DocumentSaver(
    delay: autosaveDelay,
    current: () => hasProject ? pipeline?.toJson() : null,
    write: engine.savePipeline,
    onError: (String why) {
      if (!_disposed) {
        app.notify('Could not save the pipeline: $why', isError: true);
      }
    },
    changed: _notify,
  );
  String? _projectPath;
  int _listSeq = 0;
  Timer? _validateTimer;
  Timer? _pollTimer;
  int _validateSeq = 0;
  bool _disposed = false;

  bool get hasProject => app.project != null;
  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;
  bool get dirty => _saver.dirty;
  bool get saving => _saver.saving;

  /// Why the open pipeline is not saved, after a save that failed.
  String? get saveError => _saver.error;

  /// Whether edits are refused because the engine is changing the project.
  bool get locked => app.changingProject;
  bool get running => runs.any((PipelineRunDto r) => r.status == 'running');
  PipelineRunDto? get shown => runs.where((PipelineRunDto r) => r.id == shownRun).firstOrNull;

  /// Issues about one activity.
  List<String> issuesOf(String activity) => <String>[
    for (final i in issues)
      if (i.activity == activity) i.message,
  ];

  /// The latest attempt of each activity in the shown run.
  Map<String, ActivityAttemptDto> get latestAttempts => <String, ActivityAttemptDto>{for (final a in attempts) a.activityId: a};

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  void _onApp() {
    final path = app.project?.path;
    if (path != _projectPath) {
      _projectPath = path;
      _reset();
      // What an earlier project held does not belong here.
      _listSeq++;
      loadingList = false;
      listLoaded = false;
      pipelines = <PipelineSummaryDto>[];
      _notify();
      if (path != null) {
        unawaited(refresh());
      }
    }
  }

  void _reset() {
    _validateTimer?.cancel();
    _pollTimer?.cancel();
    _validateSeq++;
    pipeline = null;
    selected = null;
    issues = <PipelineIssueDto>[];
    runs = <PipelineRunDto>[];
    shownRun = null;
    attempts = <ActivityAttemptDto>[];
    _undo.clear();
    _redo.clear();
    _moveStart = null;
    _saver.opened(null);
  }

  Future<void> _beforeProjectChange() async {
    endMove();
    if (!await flush()) {
      // What can be done about it is on the page.
      app
        ..setWorkspace(Workspace.pipelines)
        ..notify('The project stays open: the pipeline "${pipeline?.name}" is not saved.', isError: true);
      throw const ProjectChangeCancelled();
    }
  }

  late final OpenDocument _document = OpenDocument(save: _saveForCopy, read: _read, reload: _reload);

  Future<String?> _saveForCopy() async {
    endMove();
    return await flush() ? null : 'the pipeline "${pipeline?.name}"';
  }

  Future<String?> _read() async => pipeline == null ? null : await engine.loadPipeline(pipeline!.id);

  /// Something else, such as a pull, changed the project's files. The page
  /// shows what the file holds now, and closes the pipeline if it is gone. When
  /// the file is the same, the steps for undo stay.
  Future<void> _reload(String? before) async {
    if (pipeline case final open?) {
      try {
        final text = await engine.loadPipeline(open.id);
        final doc = PipelineDoc.fromJson(text);
        if (text != before && doc.toJson() != _saver.saved) {
          _open(doc);
          app.notify('The pipeline "${doc.name}" was changed on disk and is shown as it is there now.');
        }
      } catch (e) {
        _reset();
        _notify();
        app.notify('The pipeline "${open.name}" was closed: its file cannot be read any more. ${describeError(e)}', isError: true);
      }
    }
    unawaited(refresh());
  }

  // ---- list ------------------------------------------------------------------------------

  Future<void> refresh() async {
    final seq = ++_listSeq;
    if (!hasProject) {
      pipelines = <PipelineSummaryDto>[];
      listLoaded = true;
      _notify();
      return;
    }
    loadingList = true;
    _notify();
    try {
      final found = await engine.listPipelines();
      if (seq == _listSeq) {
        pipelines = found;
      }
    } catch (e) {
      if (seq == _listSeq) {
        app.notify('Could not list pipelines: ${describeError(e)}', isError: true);
      }
    } finally {
      if (seq == _listSeq) {
        loadingList = false;
        listLoaded = true;
        _notify();
      }
    }
  }

  /// A new pipeline in [project], where it was asked for; by default the open one.
  Future<bool> create(String name, {String? project}) => _run(() async {
    await _openInstead(() => engine.createPipeline(name), project: project);
    await refresh();
  });

  Future<bool> open(String id) => _run(() => _openInstead(() => engine.loadPipeline(id)));

  /// Another pipeline may only take the place of a saved one.
  Future<void> _saveOpen(String? project) async {
    if (!await flush()) {
      throw Exception('"${pipeline?.name}" is not saved, so it stays open.');
    }
    _checkProject(project);
  }

  /// What was asked for in one project must not happen in the next.
  void _checkProject(String? project) {
    if (locked || project != _projectPath) {
      throw Exception('The project changed meanwhile, so the pipeline was left as it was.');
    }
  }

  /// Show the pipeline [read] returns in place of the open one, if [project] (by
  /// default the open one) stays open until then.
  Future<void> _openInstead(Future<String> Function() read, {String? project}) async {
    final from = project ?? _projectPath;
    await _saveOpen(from);
    var files = app.filesVersion;
    var doc = PipelineDoc.fromJson(await read());
    // The open pipeline could still be edited while the engine worked.
    await _saveOpen(from);
    while (files != app.filesVersion) {
      // What was read may be older than the file is now.
      files = app.filesVersion;
      doc = PipelineDoc.fromJson(await engine.loadPipeline(doc.id));
      await _saveOpen(from);
    }
    _open(doc);
  }

  void _open(PipelineDoc doc) {
    _reset();
    pipeline = doc;
    _saver.opened(doc.toJson());
    _notify();
    _scheduleValidate(immediate: true);
    unawaited(refreshRuns());
  }

  /// Save pending edits and return to the list. A pipeline that cannot be
  /// saved stays open.
  Future<void> close() async {
    if (await flush()) {
      await _close();
    }
  }

  /// Give up the unsaved edits and return to the list; callers confirm first.
  /// The file keeps what was saved last.
  Future<void> discardAndClose() async {
    await _saver.exclusive(() async => _reset());
    await _close();
  }

  Future<void> _close() async {
    _reset();
    _notify();
    await refresh();
  }

  /// Move the pipeline's file into the project history; callers confirm first.
  /// It was asked for in [project], by default the open one.
  Future<bool> delete(String id, {String? project}) => _run(() async {
    final from = project ?? _projectPath;
    // The copy in the history is the file, so it must hold the last edits.
    if (pipeline?.id == id && !await flush()) {
      throw Exception('"${pipeline?.name}" is not saved, so it was not deleted: the copy in the history would lack your changes.');
    }
    await _saver.exclusive(() async {
      _checkProject(from);
      await engine.deletePipeline(id);
      if (pipeline?.id == id) {
        _reset();
      }
    });
    app.notify('Pipeline deleted. A copy was kept in the project history.');
    await refresh();
  });

  /// Copy the pipeline file at [path] into [project], where it was asked for (by
  /// default the open one), and open it.
  Future<bool> importFile(String path, {String? project}) => _run(() async {
    await _openInstead(() => engine.importPipelineFile(path), project: project);
    await refresh();
  });

  Future<bool> exportFile(String path) => _run(() async {
    final p = pipeline;
    if (p != null) {
      await engine.exportPipelineFile(p.toJson(), path);
      app.notify('Exported "${p.name}" to $path');
    }
  });

  // ---- editing ---------------------------------------------------------------------------

  /// Apply [change] as one undoable step; a change that alters nothing records nothing.
  void edit(void Function(PipelineDoc p) change) {
    final p = pipeline;
    if (p == null || locked) {
      return;
    }
    final before = p.toJson();
    change(p);
    if (p.toJson() == before) {
      return;
    }
    _push(before);
    _changed();
  }

  void _push(String before) {
    _undo.add(before);
    if (_undo.length > maxUndo) {
      _undo.removeAt(0);
    }
    _redo.clear();
  }

  void _changed() {
    final p = pipeline;
    if (p != null && selected != null && p.activity(selected!) == null) {
      selected = null;
    }
    _notify();
    _saver.schedule();
    _scheduleValidate();
  }

  void undo() => _travel(_undo, _redo);

  void redo() => _travel(_redo, _undo);

  void _travel(List<String> from, List<String> to) {
    final p = pipeline;
    if (p == null || from.isEmpty || locked) {
      return;
    }
    to.add(p.toJson());
    pipeline = PipelineDoc.fromJson(from.removeLast());
    _changed();
  }

  void select(String? id) {
    if (id != selected) {
      selected = id;
      _notify();
    }
  }

  void rename(String name) {
    final n = name.trim();
    if (n.isNotEmpty) {
      edit((PipelineDoc p) => p.name = n);
    }
  }

  /// Add an activity of [type] (at [at] on the canvas) and select it.
  void addActivity(String type, {Offset? at}) {
    final t = activityType(type);
    if (t == null) {
      return;
    }
    edit((PipelineDoc p) {
      final id = p.freshActivityId(type);
      p.activities.add(<String, Object?>{'id': id, 'name': '${t.label} ${p.activities.length + 1}', 'type': type, ...t.defaults()});
      p.setPosition(id, at ?? Offset(40 + (p.activities.length - 1) % 4 * 240.0, 40 + (p.activities.length - 1) ~/ 4 * 110.0));
      selected = id;
    });
  }

  void removeActivity(String id) => edit((PipelineDoc p) => p.removeActivity(id));

  void duplicateActivity(String id) {
    edit((PipelineDoc p) {
      final a = p.copy().activity(id);
      if (a == null) {
        return;
      }
      final fresh = p.freshActivityId(a['type']! as String);
      a
        ..['id'] = fresh
        ..['name'] = '${a['name']} (copy)'
        ..remove('depends_on');
      p.activities.add(a);
      p.setPosition(fresh, p.positionOf(id) + const Offset(30, 30));
      selected = fresh;
    });
  }

  /// Set parameter [key] of activity [id]; null removes it.
  void setField(String id, String key, Object? value) {
    edit((PipelineDoc p) {
      final a = p.activity(id);
      if (a == null) {
        return;
      }
      if (value == null) {
        a.remove(key);
      } else {
        a[key] = value;
      }
    });
  }

  /// Set [key] of the retry policy of activity [id].
  void setRetry(String id, String key, num value) {
    edit((PipelineDoc p) {
      final a = p.activity(id);
      if (a == null) {
        return;
      }
      final retry = (a['retry'] as Map<String, Object?>?) ?? <String, Object?>{'count': 0, 'interval_secs': 0, 'backoff': 1.0};
      retry[key] = value;
      if ((retry['count'] as num? ?? 0) == 0) {
        a.remove('retry');
      } else {
        a['retry'] = retry;
      }
    });
  }

  /// Make [to] depend on [from], as when a link is dragged from one box to
  /// another. Returns why it was refused, or null when it was added.
  String? connect(String from, String to) {
    final p = pipeline;
    final target = p?.activity(to);
    if (p == null || target == null || p.activity(from) == null || locked) {
      return null;
    }
    if (from == to) {
      return 'An activity cannot depend on itself';
    }
    if (PipelineDoc.dependencies(target).any((Map<String, Object?> d) => d['activity'] == from)) {
      return '${target['name'] ?? to} already depends on ${p.activity(from)!['name'] ?? from}';
    }
    // `from` must not already wait for `to`, directly or through others.
    final seen = <String>{};
    final stack = <String>[from];
    while (stack.isNotEmpty) {
      final at = stack.removeLast();
      if (at == to) {
        return 'That link would make a loop: ${p.activity(from)!['name'] ?? from} already waits for ${target['name'] ?? to}';
      }
      if (seen.add(at)) {
        final a = p.activity(at);
        if (a != null) {
          stack.addAll(PipelineDoc.dependencies(a).map((Map<String, Object?> d) => '${d['activity']}'));
        }
      }
    }
    addDependency(to, from);
    return null;
  }

  void addDependency(String id, String on, {String condition = 'succeeded'}) {
    if (id == on) {
      return;
    }
    edit((PipelineDoc p) {
      final a = p.activity(id);
      if (a == null || PipelineDoc.dependencies(a).any((Map<String, Object?> d) => d['activity'] == on)) {
        return;
      }
      final deps = (a['depends_on'] as List<Object?>?) ?? <Object?>[];
      a['depends_on'] = deps..add(<String, Object?>{'activity': on, 'condition': condition});
    });
  }

  void setDependencyCondition(String id, String on, String condition) {
    edit((PipelineDoc p) {
      final a = p.activity(id);
      for (final d in a == null ? const <Map<String, Object?>>[] : PipelineDoc.dependencies(a)) {
        if (d['activity'] == on) {
          d['condition'] = condition;
        }
      }
    });
  }

  void removeDependency(String id, String on) {
    edit((PipelineDoc p) {
      final a = p.activity(id);
      final deps = a?['depends_on'] as List<Object?>?;
      deps?.removeWhere((Object? d) => (d as Map<String, Object?>?)?['activity'] == on);
      if (deps != null && deps.isEmpty) {
        a!.remove('depends_on');
      }
    });
  }

  /// Dragging a box: [beginMove], any number of [moveTo], then [endMove]
  /// records one undo step.
  void beginMove() => _moveStart = locked ? null : pipeline?.toJson();

  void moveTo(String id, Offset at) {
    final p = pipeline;
    if (p == null || locked) {
      return;
    }
    // The start is recorded and forgotten when the project is about to change.
    _moveStart ??= p.toJson();
    p.setPosition(id, Offset(at.dx.clamp(0, 20000), at.dy.clamp(0, 20000)));
    _notify();
  }

  void endMove() {
    final before = _moveStart;
    _moveStart = null;
    if (before != null && pipeline != null && pipeline!.toJson() != before) {
      _push(before);
      _notify();
      _saver.schedule();
    }
  }

  // ---- validation ------------------------------------------------------------------------

  void _scheduleValidate({bool immediate = false}) {
    _validateTimer?.cancel();
    _validateTimer = Timer(immediate ? Duration.zero : validateDelay, () => unawaited(_validate()));
  }

  Future<void> _validate() async {
    final p = pipeline;
    if (p == null) {
      return;
    }
    final seq = ++_validateSeq;
    validating = true;
    _notify();
    try {
      final result = await engine.validatePipeline(p.toJson());
      if (seq == _validateSeq && !_disposed) {
        issues = result;
      }
    } catch (e) {
      if (seq == _validateSeq && !_disposed) {
        issues = <PipelineIssueDto>[PipelineIssueDto(message: describeError(e))];
      }
    } finally {
      if (seq == _validateSeq) {
        validating = false;
        _notify();
      }
    }
  }

  // ---- runs ------------------------------------------------------------------------------

  /// Saves other open documents a run reads from their files, and says which
  /// could not be; set by the app.
  Future<void> Function()? beforeRun;

  /// Save, then run the pipeline as it is (a debug run). With [resumeFrom],
  /// what succeeded in that run is reused. What runs is what is on screen: a
  /// pipeline that cannot be saved, or changes meanwhile, is not run.
  Future<void> startRun({int? resumeFrom}) async {
    final id = pipeline?.id;
    if (id == null || busy) {
      return;
    }
    final project = _projectPath;
    // A copy of the project has a pipeline with the same id.
    bool same() => !_disposed && !locked && project == _projectPath && pipeline?.id == id;
    await _run(() async {
      await commitFocusedField();
      if (!await flush()) {
        app.notify('"${pipeline?.name}" was not run, because it is not saved.', isError: true);
        return;
      }
      await beforeRun?.call();
      final json = pipeline?.toJson();
      _validateTimer?.cancel();
      await _validate();
      if (json == null || !same()) {
        _runDropped(project);
        return;
      }
      if (issues.isNotEmpty) {
        app.notify('Fix the problems listed before running the pipeline.', isError: true);
        return;
      }
      if (!await _approve(json, same)) {
        _runDropped(project);
        return;
      }
      int? run;
      // The engine takes recipes and rules from the project that is open once the
      // run is prepared, so the project does not change before it has started.
      await _saver.exclusive(() async {
        if (!same()) {
          _runDropped(project);
        } else if (pipeline!.toJson() != json) {
          app.notify('"${pipeline!.name}" changed while it was being checked, so it was not run. Run it again.', isError: true);
        } else {
          run = await engine.startPipelineRun(json, resumeFrom: resumeFrom);
        }
      });
      if (run == null || !same()) {
        return;
      }
      shownRun = run;
      await refreshRuns();
    });
  }

  /// Say that a run asked for in [project] did not start, if that is why.
  void _runDropped(String? project) {
    if (!_disposed && (locked || project != _projectPath)) {
      app.notify('The project changed meanwhile, so the pipeline was not run.', isError: true);
    }
  }

  /// Asks the person to approve what a run needs approved (see
  /// [Engine.pipelineRunReview]); set by the Pipelines page while it is
  /// shown. Without it such a run is refused.
  Future<bool> Function(String title, String message)? confirmReview;

  /// Ask for and record approval of what a run of the pipeline in [json] needs
  /// approved; true when the run may start. Not when it is no longer the
  /// [same] one that is open.
  Future<bool> _approve(String json, bool Function() same) async {
    final items = await engine.pipelineRunReview(json);
    if (!same()) {
      return false;
    }
    if (items.isEmpty) {
      return true;
    }
    final confirm = confirmReview;
    if (confirm == null) {
      app.notify('This pipeline changes data or files and needs your approval; open Pipelines to run it.', isError: true);
      return false;
    }
    final ok = await confirm('Run these activities?', reviewMessage(items));
    if (!ok || !same()) {
      return false;
    }
    await engine.approvePipelineActivities(<String>[for (final i in items) i.fingerprint]);
    return same();
  }

  Future<void> cancelRun() async {
    final r = runs.where((PipelineRunDto r) => r.status == 'running').firstOrNull;
    if (r == null) {
      return;
    }
    try {
      await engine.cancelPipelineRun(r.id);
    } catch (e) {
      app.notify('Could not stop the run: ${describeError(e)}', isError: true);
    }
    await refreshRuns();
  }

  /// Show run [id] in the monitor and on the canvas.
  Future<void> showRun(int id) async {
    shownRun = id;
    _notify();
    await _loadAttempts();
  }

  /// Read the runs of the open pipeline (and the shown run's attempts); keep
  /// reading while one is in progress.
  Future<void> refreshRuns() async {
    final p = pipeline;
    if (p == null) {
      return;
    }
    try {
      final list = await engine.pipelineRuns(p.id);
      if (pipeline?.id != p.id || _disposed) {
        return;
      }
      runs = list;
      shownRun ??= list.firstOrNull?.id;
      await _loadAttempts();
    } catch (e) {
      app.notify('Could not read the runs: ${describeError(e)}', isError: true);
    }
    _pollTimer?.cancel();
    if (running && !_disposed) {
      _pollTimer = Timer(pollInterval, () => unawaited(refreshRuns()));
    }
    _notify();
  }

  Future<void> _loadAttempts() async {
    final id = shownRun;
    if (id == null) {
      attempts = <ActivityAttemptDto>[];
      return;
    }
    final list = await engine.pipelineRunAttempts(id);
    if (shownRun == id && !_disposed) {
      attempts = list;
      _notify();
    }
  }

  // ---- saving ----------------------------------------------------------------------------

  /// Save now until nothing is unsaved, edits made during a save included.
  /// False when a save failed. Never throws.
  Future<bool> flush() => _saver.flush();

  /// Save pending edits and stop a run in progress before the app exits. False
  /// when the pipeline cannot be saved; it then stays open.
  Future<bool> closeAll() async {
    if (running) {
      await cancelRun();
    }
    if (!await flush()) {
      return false;
    }
    _reset();
    _notify();
    return true;
  }

  Future<bool> _run(Future<void> Function() action) async {
    busy = true;
    _notify();
    try {
      await action();
      return true;
    } catch (e) {
      app.notify(describeError(e), isError: true);
      return false;
    } finally {
      busy = false;
      _notify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    app.removeBeforeProjectChange(_beforeProjectChange);
    app.removeDocument(_document);
    app.removeListener(_onApp);
    _validateTimer?.cancel();
    _pollTimer?.cancel();
    // Best effort: what a save calls back does nothing after this.
    unawaited(_saver.flush());
    super.dispose();
  }
}
