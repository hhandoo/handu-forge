import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../engine/engine.dart';

/// The kernel of the open notebook.
enum KernelState { none, starting, idle, busy, dead }

/// One cell of the open notebook, as the editor holds it. It notifies when
/// only this cell changed (typing, output of a run), so the rest of the
/// workspace is not rebuilt for it.
class NbCell extends ChangeNotifier {
  NbCell({required this.id, required this.type, required this.source, required this.metadataJson, this.executionCount});

  factory NbCell.fromDto(NotebookCellDto d) =>
      NbCell(id: d.id, type: d.cellType, source: d.source, metadataJson: d.metadataJson, executionCount: d.executionCount)
        ..readOutputs(d.outputsJson);

  final String id;

  /// `code`, `sql`, `markdown` or `raw`.
  String type;
  String source;
  List<Map<String, Object?>> _outputs = <Map<String, Object?>>[];
  String? _outputsJson;
  String metadataJson;
  int? executionCount;

  bool queued = false;
  bool running = false;

  /// `ok` or `error` after a run in this session.
  String? status;
  int? elapsedMs;

  bool _retired = false;

  bool get runs => type == 'code' || type == 'sql';

  /// The outputs. Replace the list to change them; never change it in place.
  List<Map<String, Object?>> get outputs => _outputs;

  set outputs(List<Map<String, Object?>> v) {
    _outputs = v;
    _outputsJson = null;
  }

  /// The outputs as JSON, encoded only when they changed since the last
  /// call: one cell may hold megabytes, and every autosave sends all cells.
  String get outputsJson => _outputsJson ??= jsonEncode(_outputs);

  /// Take outputs that already are JSON text.
  void readOutputs(String? json) {
    final (List<Map<String, Object?>> list, bool complete) = _decodeOutputs(json);
    _outputs = list;
    _outputsJson = complete ? json : null;
  }

  /// Tell the view of this cell that it changed.
  void touch() {
    if (!_retired) {
      notifyListeners();
    }
  }

  /// The cell left the notebook; a run still ending may hold it.
  @override
  void dispose() {
    if (!_retired) {
      _retired = true;
      super.dispose();
    }
  }

  NotebookCellDto toDto() => NotebookCellDto(
    id: id,
    cellType: type,
    source: source,
    executionCount: executionCount,
    outputsJson: outputsJson,
    metadataJson: metadataJson,
  );
}

/// nbformat outputs from JSON; anything that is not a list of objects is dropped.
List<Map<String, Object?>> decodeOutputs(String? json) => _decodeOutputs(json).$1;

/// The outputs in [json], and whether that is all [json] holds.
(List<Map<String, Object?>>, bool) _decodeOutputs(String? json) {
  if (json != null && json.isNotEmpty) {
    try {
      final v = jsonDecode(json);
      if (v is List) {
        final list = <Map<String, Object?>>[
          for (final o in v)
            if (o is Map) o.cast<String, Object?>(),
        ];
        return (list, list.length == v.length);
      }
    } on FormatException {
      // Not JSON: shown as no outputs.
    }
  }
  return (<Map<String, Object?>>[], false);
}

String _newCellId() {
  final r = Random.secure();
  return List<String>.generate(12, (_) => r.nextInt(16).toRadixString(16)).join();
}

/// Why a save did not replace a file that something else changed; what the
/// editor holds stays unsaved.
const String _changedOnDisk = 'the file changed on disk since it was opened, so it was not replaced';

/// What the person chose after a failed save, while something waits to
/// leave the notebook.
enum _Leave {
  /// Try to save again.
  retry,

  /// The edits are in a copy, or were given up.
  resolved,

  /// Stay in the notebook.
  stay,
}

/// State of the Notebooks workspace: the base Python and its environments,
/// the project's notebooks, the open notebook with its kernel, and cell
/// runs. Notebooks made in the app, or trusted after review, may run; any
/// other is shown read-only until the person trusts it.
class NotebookController extends ChangeNotifier {
  NotebookController(this.engine, this.app) {
    app.addBeforeProjectChange(_beforeProjectChange);
    app.addListener(_onApp);
    _projectPath = app.project?.path;
  }

  final Engine engine;
  final AppController app;

  static const Duration autosaveDelay = Duration(milliseconds: 800);

  /// How long after a failed save the next one is tried on its own.
  static const Duration retryDelay = Duration(seconds: 10);

  PythonStatusDto? python;
  List<PythonEnvDto> envs = <PythonEnvDto>[];
  List<NotebookSummaryDto> notebooks = <NotebookSummaryDto>[];
  List<String> warehouses = <String>[];
  bool loaded = false;
  bool loading = false;

  /// The open notebook (project-relative path), if any.
  String? path;
  List<NbCell> cells = <NbCell>[];
  String metadataJson = '{}';
  bool trusted = false;
  String? warehouse;
  String? environment;

  /// The engine's code fingerprint of the notebook as last opened, saved or
  /// trusted: sent back with each save, which keeps trust only when it is
  /// the trusted file's (content held from an untrusted version never
  /// becomes trusted by saving it).
  String fingerprint = '';
  String? selectedId;

  KernelDto? kernel;
  KernelState kernelState = KernelState.none;

  bool dirty = false;
  bool saving = false;

  /// Why the last save failed; null once a save succeeded.
  String? saveError;

  /// The `input()` the running cell waits for.
  ({String cellId, String prompt, bool password})? pendingInput;

  /// Values the last run recorded with `hds.output`.
  Map<String, Object?> runOutputs = <String, Object?>{};

  /// The running operation ("Creating environment…"), if any.
  String? busy;

  final List<String> _queue = <String>[];
  bool _draining = false;
  Timer? _saveTimer;

  /// The running save, if any; true when it succeeded. Saves of one notebook
  /// never overlap.
  Future<bool>? _save;

  /// Changes whenever another notebook (or none) is shown: work started for
  /// an earlier one does not touch the present one.
  int _session = 0;

  /// Counts the edits, to see whether any came while something was written.
  int _revision = 0;

  /// Set while leaving waits for the person's choice after a failed save.
  Completer<_Leave>? _ask;
  bool _askForProject = false;
  Future<void>? _projectLeave;
  bool _navigating = false;
  bool _resolving = false;

  /// Everything is saved and the project is about to change: paths would
  /// soon mean files of another project, so nothing is edited or saved.
  bool _locked = false;

  /// Edits given up, or kept in a copy, for a project change. They are
  /// unsaved again if the project stays open after all.
  bool _setAside = false;

  String? _projectPath;
  bool _disposed = false;

  bool get hasProject => app.project != null;
  bool get pythonReady => python?.problem == null && python?.executable != null;
  bool get running => _draining;

  /// Whether another notebook may be opened, created, imported or removed.
  bool get canNavigate => busy == null && !_navigating && !_locked && _ask == null;

  /// Whether editing is held because the project is being changed.
  bool get locked => _locked;

  /// Why the open notebook is not saved, when that needs the person.
  String? get saveProblem => path == null ? null : saveError ?? (_ask == null ? null : 'the save has not finished yet');

  /// Whether leaving the notebook waits for the person's choice.
  bool get leaving => _ask != null;

  /// Whether the notebook can stay open instead. A project change that has
  /// begun only waits.
  bool get canStay => _ask != null && !_askForProject;

  /// Whether the choices after a failed save can be used now.
  bool get canResolve => !_resolving && !(saving && _ask == null);

  NbCell? cell(String id) => cells.where((NbCell c) => c.id == id).firstOrNull;

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  void _onApp() {
    final p = app.project?.path;
    if (p != _projectPath) {
      _projectPath = p;
      // Saved before the change; the paths now mean the new project's files.
      _clear();
      unawaited(_stopKernel());
      notebooks = <NotebookSummaryDto>[];
      loaded = false;
      _notify();
      if (p != null) {
        unawaited(refresh());
      }
    } else if (_locked && !app.busy) {
      // The project was not changed after all.
      _locked = false;
      if (_setAside) {
        _setAside = false;
        dirty = true;
      }
      if (dirty) {
        _scheduleSave();
      }
      if (path == null && hasProject) {
        // A notebook made or imported meanwhile was not opened: list it.
        unawaited(_refreshList());
      }
      _notify();
    }
  }

  Future<void> ensureLoaded() async {
    if (!loaded && !loading) {
      await refresh();
    }
  }

  /// Python status, environments, warehouses and the notebook list.
  Future<void> refresh() async {
    loading = true;
    _notify();
    try {
      final py = await engine.pythonStatus();
      final e = await engine.pythonEnvs();
      final w = await engine.warehouseList();
      final n = hasProject ? await engine.notebooksList() : <NotebookSummaryDto>[];
      if (_disposed) {
        return;
      }
      python = py;
      envs = e;
      warehouses = <String>[for (final x in w) x.name];
      notebooks = n;
      loaded = true;
    } catch (e) {
      app.notify(describeError(e), isError: true);
    } finally {
      loading = false;
      _notify();
    }
  }

  Future<T?> _run<T>(String label, Future<T> Function() op, {String Function(T)? done}) async {
    busy = label;
    _notify();
    try {
      final r = await op();
      if (done != null && !_disposed) {
        app.notify(done(r));
      }
      return r;
    } catch (e) {
      if (!_disposed) {
        app.notify(describeError(e), isError: true);
      }
      return null;
    } finally {
      busy = null;
      _notify();
    }
  }

  /// Like [_run] for operations without a result; returns whether it succeeded.
  Future<bool> _runOk(String label, Future<void> Function() op, {String? done}) async {
    busy = label;
    _notify();
    try {
      await op();
      if (done != null && !_disposed) {
        app.notify(done);
      }
      return true;
    } catch (e) {
      if (!_disposed) {
        app.notify(describeError(e), isError: true);
      }
      return false;
    } finally {
      busy = null;
      _notify();
    }
  }

  // ---- Python -------------------------------------------------------------------------

  Future<void> setInterpreter(String? exe) async {
    final r = await _run<PythonStatusDto>(
      'Checking Python…',
      () => engine.pythonSetInterpreter(exe),
      done: (PythonStatusDto s) => exe == null ? 'Python choice cleared' : 'Using Python ${s.version ?? ''}',
    );
    if (r != null) {
      python = r;
      _notify();
    }
  }

  Future<void> setLimits({int? memoryMb, int? cpuSecs}) async {
    final r = await _run<PythonStatusDto>(
      'Saving kernel limits…',
      () => engine.pythonSetLimits(
        memoryMb: memoryMb == null ? null : BigInt.from(memoryMb),
        cpuSecs: cpuSecs == null ? null : BigInt.from(cpuSecs),
      ),
      done: (PythonStatusDto s) => 'Kernel limits saved; they apply to kernels started from now on',
    );
    if (r != null) {
      python = r;
      _notify();
    }
  }

  Future<void> setBlockNetwork(bool blocked) async {
    final r = await _run<PythonStatusDto>(
      blocked ? 'Blocking network access for Python…' : 'Allowing network access for Python…',
      () => engine.pythonSetBlockNetwork(blocked),
      done: (PythonStatusDto s) => blocked
          ? 'Python kernels started from now on cannot reach the network'
          : s.networkBlocked
          ? 'Saved; Python stays cut off from the network while offline mode is on'
          : 'Python kernels started from now on may reach the network',
    );
    if (r != null) {
      python = r;
      _notify();
    }
  }

  Future<void> createEnv(String name, {required bool inherit}) async {
    final r = await _run<PythonEnvDto>(
      'Creating environment…',
      () => engine.pythonEnvCreate(name.trim(), inherit: inherit),
      done: (PythonEnvDto e) => 'Environment "${e.name}" created',
    );
    if (r != null) {
      envs = await engine.pythonEnvs();
      _notify();
    }
  }

  Future<List<PythonPackageDto>?> packages(String env) =>
      _run<List<PythonPackageDto>>('Listing packages…', () => engine.pythonEnvPackages(env));

  Future<bool> install(
    String env, {
    List<String> wheels = const <String>[],
    String? requirements,
    List<String> findLinks = const <String>[],
  }) async =>
      await _run<String>(
        'Installing offline…',
        () => engine.pythonEnvInstall(env, wheels: wheels, requirements: requirements, findLinks: findLinks),
        done: (String _) => 'Installed into "$env"',
      ) !=
      null;

  Future<bool> uninstall(String env, String package) =>
      _runOk('Removing $package…', () => engine.pythonEnvUninstall(env, package), done: 'Removed $package from "$env"');

  Future<void> exportEnv(String env, String dest) async {
    await _runOk('Exporting…', () => engine.pythonEnvExport(env, dest), done: 'Requirements written to $dest');
  }

  Future<void> retireEnv(String env) async {
    final r = await _run<String>(
      'Removing environment…',
      () => engine.pythonEnvRetire(env),
      done: (String to) => 'Environment moved to $to',
    );
    if (r != null) {
      envs = await engine.pythonEnvs();
      if (environment == env) {
        await setEnvironment(null);
      }
      _notify();
    }
  }

  // ---- notebook files -----------------------------------------------------------------

  void _load(NotebookDocDto d) {
    _reset();
    path = d.path;
    cells = <NbCell>[for (final c in d.cells) NbCell.fromDto(c)];
    metadataJson = d.metadataJson;
    trusted = d.trusted;
    warehouse = d.warehouse;
    environment = d.environment;
    fingerprint = d.fingerprint;
    selectedId = cells.firstOrNull?.id;
  }

  /// Forget the open notebook. Only after its edits are saved or given up.
  void _reset() {
    _saveTimer?.cancel();
    _clearQueue();
    _session++;
    for (final c in cells) {
      c.dispose();
    }
    path = null;
    cells = <NbCell>[];
    selectedId = null;
    dirty = false;
    saving = false;
    _save = null;
    saveError = null;
    pendingInput = null;
    runOutputs = <String, Object?>{};
    _locked = false;
    _setAside = false;
    // Whatever waited to leave this notebook has nothing to wait for any more.
    _answer(_Leave.retry);
  }

  void _clear() {
    _reset();
    _notify();
  }

  /// Save the open notebook, close it, then do [next]. When it cannot be
  /// saved it stays open until the person chose what happens to the edits.
  Future<void> _navigate(Future<void> Function() next) async {
    if (_navigating || _locked) {
      return;
    }
    _navigating = true;
    _notify();
    final project = _projectPath;
    try {
      if (!await _mayLeave() || _disposed || _locked || project != _projectPath) {
        return;
      }
      _clear();
      await _stopKernel();
      if (!_disposed && !_locked && project == _projectPath) {
        await next();
      }
    } finally {
      _navigating = false;
      _notify();
    }
  }

  /// Show what [op] opened, unless the project changed or began to change meanwhile.
  Future<bool> _show(String label, Future<NotebookDocDto> Function() op, {String Function(NotebookDocDto)? done}) async {
    final project = _projectPath;
    final d = await _run<NotebookDocDto>(label, op, done: done);
    if (d == null || _disposed || _locked || project != _projectPath) {
      return false;
    }
    _load(d);
    _notify();
    return true;
  }

  Future<void> _refreshList() async {
    final project = _projectPath;
    try {
      final n = await engine.notebooksList();
      if (!_disposed && project == _projectPath) {
        notebooks = n;
        _notify();
      }
    } catch (e) {
      app.notify(describeError(e), isError: true);
    }
  }

  Future<void> open(String p) async {
    if (p == path) {
      return;
    }
    await _navigate(() => _show('Opening…', () => engine.notebookOpen(p)));
  }

  Future<void> create(String name) => _navigate(() async {
    if (await _show('Creating…', () => engine.notebookCreate(name.trim()))) {
      await _refreshList();
    }
  });

  Future<void> importFile(String source) => _navigate(() async {
    final ok = await _show(
      'Importing…',
      () => engine.notebookImport(source),
      done: (NotebookDocDto d) => 'Imported as ${d.path}. Review its code, then trust it to run it.',
    );
    if (ok) {
      await _refreshList();
    }
  });

  Future<void> delete(String p) async {
    Future<void> remove() async {
      final r = await _run<String>('Removing…', () => engine.notebookDelete(p), done: (String to) => 'Notebook moved to $to');
      if (r != null) {
        await _refreshList();
      }
    }

    await (p == path ? _navigate(remove) : remove());
  }

  NotebookDocDto _doc() => NotebookDocDto(
    path: path!,
    cells: <NotebookCellDto>[for (final c in cells) c.toDto()],
    metadataJson: metadataJson,
    trusted: trusted,
    warehouse: warehouse,
    environment: environment,
    fingerprint: fingerprint,
  );

  // ---- saving -------------------------------------------------------------------------

  /// Save now. Saving never makes an untrusted notebook trusted.
  Future<void> save() async {
    _saveTimer?.cancel();
    await _settle();
  }

  /// Save everything, including edits made during a running save and what a
  /// running cell has printed so far. True when nothing is unsaved any more;
  /// false when a save failed or [limit] passed. Never throws.
  Future<bool> flush({Duration limit = const Duration(seconds: 5)}) => _saveAll().timeout(limit, onTimeout: () => false);

  Future<bool> _saveAll() {
    if (!_locked && cells.any((NbCell c) => c.running)) {
      dirty = true;
    }
    return _settle();
  }

  /// Wait for the running save and save again until nothing is unsaved;
  /// false after a failure.
  Future<bool> _settle() async {
    final s = _session;
    while (s == _session && path != null) {
      final running = _save;
      if (running != null) {
        await running;
        continue;
      }
      if (!dirty) {
        return true;
      }
      if (_locked) {
        return false;
      }
      if (!await _startSave()) {
        return s != _session;
      }
    }
    return true;
  }

  Future<bool> _startSave() {
    late final Future<bool> f;
    f = _write().whenComplete(() {
      if (identical(_save, f)) {
        _save = null;
      }
    });
    return _save = f;
  }

  Future<bool> _write() async {
    _saveTimer?.cancel();
    final s = _session;
    final project = _projectPath;
    final doc = _doc();
    dirty = false;
    saving = true;
    _notify();
    var ok = false;
    try {
      final saved = await engine.notebookSave(doc);
      if (saved.conflict) {
        throw Exception(_changedOnDisk);
      }
      ok = true;
      if (s == _session) {
        trusted = saved.trusted;
        fingerprint = saved.fingerprint;
        saveError = null;
      }
      if (project == _projectPath) {
        // Keep the list's cell count current without rereading every file.
        notebooks = <NotebookSummaryDto>[
          for (final n in notebooks)
            n.path == doc.path
                ? NotebookSummaryDto(path: n.path, name: n.name, cells: doc.cells.length, modified: n.modified, error: n.error)
                : n,
        ];
      }
    } catch (e) {
      if (s == _session) {
        dirty = true;
        final why = describeError(e);
        if (why != saveError) {
          // Said once, not again for each retry.
          app.notify('The notebook could not be saved: $why', isError: true);
        }
        saveError = why;
      }
    }
    if (s == _session) {
      saving = false;
      if (dirty && !(_saveTimer?.isActive ?? false)) {
        _scheduleSave(ok ? autosaveDelay : retryDelay);
      }
      if (ok && !dirty) {
        // Saved after all: whatever waited to leave goes on.
        _answer(_Leave.retry);
      }
    }
    _notify();
    return ok;
  }

  void _scheduleSave([Duration delay = autosaveDelay]) {
    _saveTimer?.cancel();
    if (!_disposed) {
      _saveTimer = Timer(delay, _autosave);
    }
  }

  void _autosave() {
    if (path == null || !dirty || _locked) {
      return;
    }
    if (_save != null) {
      _scheduleSave();
      return;
    }
    unawaited(_startSave());
  }

  void _markDirty() {
    dirty = true;
    _revision++;
    _scheduleSave();
  }

  void _edited() {
    _markDirty();
    _notify();
  }

  // ---- leaving a notebook that cannot be saved ----------------------------------------

  /// Whether the open notebook may be closed: its edits are saved, in a
  /// copy, or given up by the person. Asks and waits when a save fails.
  Future<bool> _mayLeave({bool forProject = false}) async {
    final s = _session;
    while (path != null && s == _session) {
      if (await flush()) {
        return true;
      }
      if (_disposed) {
        return false;
      }
      if (_ask != null) {
        if (!forProject) {
          return false;
        }
        _answer(_Leave.stay);
      }
      final ask = Completer<_Leave>();
      _ask = ask;
      _askForProject = forProject;
      if (forProject) {
        // The choices are on the notebook's page.
        app.setWorkspace(Workspace.notebooks);
      }
      _notify();
      switch (await ask.future) {
        case _Leave.retry:
          continue;
        case _Leave.resolved:
          return true;
        case _Leave.stay:
          return false;
      }
    }
    return true;
  }

  void _answer(_Leave choice) {
    final ask = _ask;
    if (ask != null) {
      _ask = null;
      _notify();
      ask.complete(choice);
    }
  }

  /// The project closes, changes or is copied only after the notebook was
  /// dealt with: afterwards its path would mean a file of another project.
  Future<void> _beforeProjectChange() => _projectLeave ??= _leaveProject().whenComplete(() => _projectLeave = null);

  Future<void> _leaveProject() async {
    if (path == null) {
      // One may still be opening.
      _locked = true;
      _notify();
      return;
    }
    _clearQueue();
    final back = app.workspace;
    await _mayLeave(forProject: true);
    if (_disposed) {
      return;
    }
    _locked = true;
    _saveTimer?.cancel();
    if (back != Workspace.notebooks && app.workspace == Workspace.notebooks) {
      app.setWorkspace(back);
    }
    _notify();
  }

  /// Try the failed save again; whatever waited to leave then goes on.
  Future<void> retrySave() async {
    if (_ask != null) {
      _answer(_Leave.retry);
    } else {
      await flush();
    }
  }

  /// Keep the notebook open instead of leaving it.
  void stay() {
    if (canStay) {
      _answer(_Leave.stay);
    }
  }

  /// Give up the unsaved edits: whatever waited to leave goes on, or else
  /// the notebook is read again from its file.
  Future<void> discardChanges() async {
    final p = path;
    if (p == null || !canResolve) {
      return;
    }
    _saveTimer?.cancel();
    if (_ask != null) {
      _leaveWithoutSaving();
      return;
    }
    _resolving = true;
    final s = _session;
    try {
      final d = await _run<NotebookDocDto>('Reading the saved notebook…', () => engine.notebookOpen(p));
      if (_disposed || _locked || s != _session) {
        return;
      }
      if (d == null) {
        _scheduleSave(retryDelay);
        return;
      }
      final wasRunning = _draining;
      _load(d);
      if (wasRunning) {
        await _stopKernel();
      }
    } finally {
      _resolving = false;
      _notify();
    }
  }

  void _leaveWithoutSaving() {
    _setAside = true;
    dirty = false;
    _answer(_Leave.resolved);
  }

  /// Write the notebook with its edits to a new file. Whatever waited to
  /// leave then goes on; otherwise the copy becomes the open notebook. The
  /// copy is not trusted: its code was never compared with a trusted file.
  Future<void> saveCopy() async {
    if (path == null || !canResolve) {
      return;
    }
    _resolving = true;
    _notify();
    final s = _session;
    NotebookDocDto? made;
    try {
      made = await engine.notebookCreate(await _copyName());
      NotebookSavedDto saved;
      var from = made.fingerprint;
      int written;
      do {
        if (_disposed || s != _session) {
          return;
        }
        written = _revision;
        saved = await engine.notebookSave(
          NotebookDocDto(
            path: made.path,
            cells: <NotebookCellDto>[for (final c in cells) c.toDto()],
            metadataJson: metadataJson,
            trusted: false,
            warehouse: warehouse,
            environment: environment,
            fingerprint: from,
          ),
        );
        if (saved.conflict) {
          throw Exception(_changedOnDisk);
        }
        from = saved.fingerprint;
      } while (written != _revision);
      if (_disposed || s != _session) {
        return;
      }
      // The engine keeps attached images in the file only; the editor has none to copy.
      final images = cells.any((NbCell c) => c.type == 'markdown' && c.source.contains('](attachment:'));
      app.notify(
        'Your changes are saved in ${made.path}.${images ? ' Images attached to its notes are only in the original notebook.' : ''}',
      );
      if (_ask != null) {
        _leaveWithoutSaving();
      } else {
        _saveTimer?.cancel();
        _clearQueue();
        _session++;
        _save = null;
        saving = false;
        path = made.path;
        trusted = saved.trusted;
        fingerprint = saved.fingerprint;
        dirty = false;
        saveError = null;
        await _stopKernel();
      }
      await _refreshList();
    } catch (e) {
      app.notify('The copy could not be saved: ${describeError(e)}', isError: true);
      if (made != null) {
        try {
          // Not left behind empty; the engine moves it to notebooks/.history.
          await engine.notebookDelete(made.path);
        } catch (_) {
          // The failure above is the one that matters.
        }
      }
    } finally {
      _resolving = false;
      _notify();
    }
  }

  /// "Orders copy" for "Orders", or the next free "Orders copy 2"; made of characters the
  /// engine accepts, whatever the file was called outside the app.
  Future<String> _copyName() async {
    final taken = <String>{for (final n in await engine.notebooksList()) n.path.toLowerCase()};
    final file = path!.split('/').last.replaceAll(RegExp(r'\.ipynb$'), '');
    final clean = file.replaceAll(RegExp(r'[^\p{Alphabetic}\p{N} _.\-]', unicode: true), '_').replaceFirst(RegExp(r'^[ .\-]+'), '');
    final base = '${String.fromCharCodes(clean.runes.take(80))} copy'.trim();
    var name = base;
    for (var i = 2; taken.contains('notebooks/$name.ipynb'.toLowerCase()); i++) {
      name = '$base $i';
    }
    return name;
  }

  /// The person reviewed the code and allows the notebook to run.
  Future<void> trust() async {
    final p = path;
    if (p == null) {
      return;
    }
    _saveTimer?.cancel();
    if (!await _settle() || path != p) {
      return;
    }
    final s = _session;
    final ok = await _runOk('Trusting…', () => engine.notebookTrust(_doc()), done: 'This notebook may now run');
    // The engine trusted the file because its code is the one shown, so the
    // fingerprint stays. The file is not read again: outputs or text that
    // something else wrote would then count as seen, and a save would
    // replace them unasked (HDS-153).
    if (ok && s == _session) {
      trusted = true;
      _notify();
    }
  }

  // ---- editing ------------------------------------------------------------------------

  void select(String id) {
    selectedId = id;
    _notify();
  }

  void setSource(String id, String text) {
    final c = cell(id);
    if (c != null && c.source != text) {
      c.source = text;
      final first = !dirty;
      _markDirty();
      c.touch();
      if (first) {
        // The save state changes once; further typing concerns only the cell.
        _notify();
      }
    }
  }

  /// A new cell of [type] after the selected one (or at the end).
  String addCell(String type, {String? after}) {
    final anchor = after ?? selectedId;
    final at = anchor == null ? cells.length : cells.indexWhere((NbCell c) => c.id == anchor) + 1;
    final c = NbCell(id: _newCellId(), type: type, source: '', metadataJson: type == 'sql' ? '{"hds":{"language":"sql"}}' : '{}');
    cells.insert(at <= 0 ? cells.length : at, c);
    selectedId = c.id;
    _edited();
    return c.id;
  }

  void deleteCell(String id) {
    final i = cells.indexWhere((NbCell c) => c.id == id);
    if (i < 0 || cells[i].running) {
      return;
    }
    cells.removeAt(i).dispose();
    if (selectedId == id) {
      selectedId = cells.isEmpty ? null : cells[i.clamp(0, cells.length - 1)].id;
    }
    _edited();
  }

  void moveCell(String id, int delta) {
    final i = cells.indexWhere((NbCell c) => c.id == id);
    final j = i + delta;
    if (i < 0 || j < 0 || j >= cells.length) {
      return;
    }
    final c = cells.removeAt(i);
    cells.insert(j, c);
    _edited();
  }

  void setCellType(String id, String type) {
    final c = cell(id);
    if (c == null || c.type == type || c.running) {
      return;
    }
    c.type = type;
    if (!c.runs) {
      c.outputs = <Map<String, Object?>>[];
      c.executionCount = null;
    }
    _edited();
  }

  void clearOutputs() {
    for (final c in cells) {
      c.outputs = <Map<String, Object?>>[];
      c.executionCount = null;
      c.status = null;
      c.elapsedMs = null;
    }
    _edited();
  }

  void setWarehouse(String? w) {
    warehouse = w;
    _edited();
  }

  /// The notebook's parameters (`hds.params()`), as a JSON object text.
  String get parametersJson {
    try {
      final m = jsonDecode(metadataJson);
      final p = m is Map ? (m['hds'] is Map ? (m['hds'] as Map)['parameters'] : null) : null;
      return p is Map ? const JsonEncoder.withIndent('  ').convert(p) : '{}';
    } on FormatException {
      return '{}';
    }
  }

  /// Returns an error message, or null when [json] was stored.
  String? setParameters(String json) {
    Object? v;
    try {
      v = jsonDecode(json.trim().isEmpty ? '{}' : json);
    } on FormatException catch (e) {
      return 'Not valid JSON: ${e.message}';
    }
    if (v is! Map) {
      return 'Parameters must be a JSON object, such as {"day": "2026-12-19"}';
    }
    Map<String, Object?> meta;
    try {
      final m = jsonDecode(metadataJson);
      meta = m is Map ? m.cast<String, Object?>() : <String, Object?>{};
    } on FormatException {
      meta = <String, Object?>{};
    }
    final hds = meta['hds'] is Map ? (meta['hds']! as Map).cast<String, Object?>() : <String, Object?>{};
    if (v.isEmpty) {
      hds.remove('parameters');
    } else {
      hds['parameters'] = v;
    }
    meta['hds'] = hds;
    metadataJson = jsonEncode(meta);
    _edited();
    return null;
  }

  /// Switch the notebook's environment; a running kernel is stopped.
  Future<void> setEnvironment(String? env) async {
    if (env == environment) {
      return;
    }
    environment = env;
    _edited();
    await _stopKernel();
  }

  // ---- kernel and runs ----------------------------------------------------------------

  Future<void> _stopKernel() async {
    final k = kernel;
    kernel = null;
    kernelState = KernelState.none;
    pendingInput = null;
    if (k != null) {
      try {
        await engine.kernelShutdown(k.id);
      } catch (e) {
        app.notify(describeError(e), isError: true);
      }
    }
    _notify();
  }

  Future<bool> _ensureKernel() async {
    if (kernel != null && kernelState != KernelState.dead) {
      return true;
    }
    final p = path;
    if (p == null) {
      return false;
    }
    final s = _session;
    if (kernel != null) {
      await _stopKernel();
      if (_disposed || s != _session) {
        return false;
      }
    }
    kernelState = KernelState.starting;
    _notify();
    try {
      final k = await engine.kernelStart(p, environment: environment);
      if (_disposed || s != _session) {
        await engine.kernelShutdown(k.id);
        return false;
      }
      kernel = k;
      kernelState = KernelState.idle;
      _notify();
      return true;
    } catch (e) {
      if (s != _session) {
        return false;
      }
      kernelState = KernelState.none;
      app.notify(describeError(e), isError: true);
      _notify();
      return false;
    }
  }

  /// Run one cell (queued behind any cell already running).
  Future<void> runCell(String id) => _enqueue(<String>[id]);

  /// Run every code and SQL cell in order; stops at the first error.
  Future<void> runAll() => _enqueue(<String>[
    for (final c in cells)
      if (c.runs) c.id,
  ]);

  /// Run the selected cell and select the next one.
  Future<void> runSelectedAndAdvance() async {
    final id = selectedId;
    if (id == null) {
      return;
    }
    final i = cells.indexWhere((NbCell c) => c.id == id);
    if (i + 1 < cells.length) {
      selectedId = cells[i + 1].id;
    }
    await runCell(id);
  }

  Future<void> _enqueue(List<String> ids) async {
    if (!trusted) {
      app.notify('Review this notebook\'s code and choose Trust before running it.', isError: true);
      return;
    }
    for (final id in ids) {
      final c = cell(id);
      if (c != null && c.runs && !_queue.contains(id) && !c.running) {
        c.queued = true;
        _queue.add(id);
      }
    }
    _notify();
    await _drain();
  }

  void _clearQueue() {
    for (final id in _queue) {
      cell(id)?.queued = false;
    }
    _queue.clear();
  }

  Future<void> _drain() async {
    if (_draining) {
      return;
    }
    _draining = true;
    try {
      while (_queue.isNotEmpty && !_disposed) {
        final c = cell(_queue.removeAt(0));
        if (c == null) {
          continue;
        }
        c.queued = false;
        final s = _session;
        if (!await _execute(c) && s == _session) {
          _clearQueue();
        }
      }
    } finally {
      _draining = false;
      _notify();
    }
  }

  Future<bool> _execute(NbCell c) async {
    final s = _session;
    // The notebook was closed or another one opened: the result has no place.
    bool gone() => _disposed || s != _session;
    if (_locked) {
      return false;
    }
    if (dirty) {
      await save();
    }
    if (gone() || _locked || !trusted) {
      return false;
    }
    c.running = true;
    c.status = null;
    _notify();
    try {
      if (c.type == 'sql') {
        final r = await engine.notebookRunSql(path!, warehouse, c.source);
        if (gone()) {
          return false;
        }
        c.readOutputs(r.outputsJson);
        c.status = r.ok ? 'ok' : 'error';
        c.elapsedMs = r.elapsedMs;
        return r.ok;
      }
      if (!await _ensureKernel() || gone()) {
        return false;
      }
      final k = kernel!;
      kernelState = KernelState.busy;
      c.outputs = <Map<String, Object?>>[];
      _notify();
      var ok = false;
      await for (final ev in engine.kernelExecute(k.id, c.source, warehouse: warehouse, paramsJson: parametersJson)) {
        if (gone()) {
          return false;
        }
        switch (ev.kind) {
          case 'outputs':
            c.readOutputs(ev.outputsJson);
            c.touch();
            continue;
          case 'input':
            pendingInput = (cellId: c.id, prompt: ev.prompt ?? '', password: ev.password);
          case 'done':
            pendingInput = null;
            c.readOutputs(ev.outputsJson);
            c.executionCount = ev.executionCount ?? c.executionCount;
            c.elapsedMs = ev.elapsedMs;
            c.status = ev.status;
            ok = ev.status == 'ok';
            try {
              final o = jsonDecode(ev.runOutputsJson ?? '{}');
              if (o is Map && o.isNotEmpty) {
                runOutputs = o.cast<String, Object?>();
              }
            } on FormatException {
              // Not produced by the bridge; ignored.
            }
            if (ev.message != null) {
              kernelState = KernelState.dead;
              app.notify(ev.message!, isError: true);
            }
        }
        _notify();
      }
      if (gone()) {
        return false;
      }
      if (kernelState == KernelState.busy) {
        kernelState = KernelState.idle;
      }
      return ok;
    } catch (e) {
      if (gone()) {
        return false;
      }
      c.status = 'error';
      app.notify(describeError(e), isError: true);
      return false;
    } finally {
      c.running = false;
      if (!gone()) {
        _markDirty();
      }
      _notify();
    }
  }

  Future<void> replyInput(String value) async {
    final k = kernel;
    if (k == null || pendingInput == null) {
      return;
    }
    pendingInput = null;
    _notify();
    try {
      await engine.kernelInputReply(k.id, value);
    } catch (e) {
      app.notify(describeError(e), isError: true);
    }
  }

  Future<void> interrupt() async {
    final k = kernel;
    _clearQueue();
    if (k == null) {
      _notify();
      return;
    }
    pendingInput = null;
    _notify();
    try {
      await engine.kernelInterrupt(k.id);
    } catch (e) {
      app.notify(describeError(e), isError: true);
    }
  }

  /// Restart the kernel: every variable is lost.
  Future<void> restart() async {
    final k = kernel;
    if (k == null) {
      return;
    }
    _clearQueue();
    pendingInput = null;
    kernelState = KernelState.starting;
    _notify();
    try {
      kernel = await engine.kernelRestart(k.id);
      kernelState = KernelState.idle;
      app.notify('Kernel restarted');
    } catch (e) {
      kernelState = KernelState.dead;
      app.notify(describeError(e), isError: true);
    }
    _notify();
  }

  Future<void> stopKernel() async {
    _clearQueue();
    await _stopKernel();
  }

  @override
  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    app.removeBeforeProjectChange(_beforeProjectChange);
    app.removeListener(_onApp);
    // The last chance for edits: the write is handed to the engine at once,
    // or follows the one still running.
    unawaited(_saveAll());
    _answer(_Leave.stay);
    for (final c in cells) {
      c.dispose();
    }
    final k = kernel;
    if (k != null) {
      unawaited(engine.kernelShutdown(k.id).catchError((Object _) {}));
    }
    super.dispose();
  }
}
