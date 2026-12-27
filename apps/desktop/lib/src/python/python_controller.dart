import 'dart:async';
import 'dart:convert';

import 'package:file_selector/file_selector.dart' show XTypeGroup, openFiles;
import 'package:flutter/foundation.dart';

import '../app/app_controller.dart';
import '../engine/engine.dart';
import '../updates/update_dialog.dart' show formatBytes;

/// The groups of the list on the Python page.
enum PythonGroup { runtime, environment, project, deleted }

/// What is selected on the Python page: the id of a [PythonRuntime], the name
/// of an environment, a name the project uses, or the id of a deleted
/// environment.
typedef PythonSelection = ({PythonGroup group, String id});

/// A Python on this computer, from which environments can be made.
class PythonRuntime {
  const PythonRuntime({
    required this.id,
    required this.title,
    required this.origin,
    this.path,
    this.version,
    this.ipykernel,
    this.problem,
    this.current = false,
  });

  final String id;
  final String title;

  /// As [PythonCandidateDto.origin], or `copy`, `development` or `none`
  /// (nothing is set up for notebooks).
  final String origin;
  final String? path;
  final String? version;
  final String? ipykernel;

  /// Why it cannot be used.
  final String? problem;

  /// Notebooks without an environment run on it.
  final bool current;

  /// It came with the app: nothing is ever installed in it.
  bool get protected => origin == 'bundled' || origin == 'copy';
}

/// An operation on environments: the one that runs, or the last one.
class PythonOperation {
  PythonOperation({required this.op, required this.env, required this.title});

  /// The most lines of output that are kept.
  static const int maxLines = 2000;

  final int op;
  final String env;

  /// What it does, such as `Installing packages in "etl"`.
  final String title;
  String phase = '';

  /// The file that is read or copied; empty for the whole.
  String item = '';
  int? done;
  int? total;
  final List<String> log = <String>[];
  bool cancelling = false;
  bool ended = false;

  /// Why it failed, in one sentence; the whole reason ends the [log].
  String? failure;

  /// What the person should know about a change that was made.
  List<String> notes = const <String>[];

  /// Files are being changed: it cannot be stopped any more.
  bool committed = false;

  /// Its end needs no more attention. The [log] stays to be read.
  bool dismissed = false;

  bool get canCancel => !ended && !cancelling && !committed;

  void _add(String text) {
    log.addAll(const LineSplitter().convert(text));
    if (log.length > maxLines) {
      log.removeRange(0, log.length - maxLines);
    }
  }
}

/// Something an operation needs an answer to before it goes on. It waits in
/// [PythonController.question] until the page is shown.
sealed class PythonQuestion {}

/// Planned changes, to look at before they are made.
class PythonReview extends PythonQuestion {
  PythonReview(this.plan, {required this.repair});

  final PythonPlanDto plan;
  final bool repair;
}

/// An environment needs a copy of the Python that came with the app.
class PythonCopyNeeded extends PythonQuestion {
  PythonCopyNeeded(this.text, this._again);

  final String text;
  final Future<void> Function() _again;
}

/// State of the Python workspace: the Pythons and environments of this
/// computer, the packages in them and the operation that changes one.
///
/// One operation runs at a time. It goes on when another page is shown.
class PythonController extends ChangeNotifier {
  PythonController(this.engine, this.app) {
    app.addListener(_onApp);
    _project = app.project?.path;
  }

  final Engine engine;
  final AppController app;
  bool _disposed = false;

  PythonStatusDto? python;
  List<PythonEnvDto> envs = <PythonEnvDto>[];
  List<PythonDeletedEnvDto> deleted = <PythonDeletedEnvDto>[];
  List<PythonRuntimeCopyDto> copies = <PythonRuntimeCopyDto>[];

  /// What the last check of the Python that came with the app found.
  PythonIntegrityDto? integrity;

  /// The Pythons a search found; null before one.
  List<PythonCandidateDto>? candidates;

  bool loaded = false;
  bool loading = false;

  /// Why nothing could be read.
  String? loadError;
  int _loads = 0;

  /// What takes a moment and is no [operation], such as a search.
  String? busy;

  PythonOperation? operation;
  PythonQuestion? question;

  bool get running => operation != null && !operation!.ended;

  /// Nothing else can be started now.
  bool get occupied => running || busy != null || question != null;

  /// The page is in view, and says itself how an operation failed.
  bool shown = false;

  /// Told when the Python or the environments may have changed, for pages
  /// that keep a list of their own.
  VoidCallback? onChanged;

  /// Asks for wheel files, several at once; none when the person cancels.
  Future<List<String>> Function() pickWheels = _openWheels;

  static Future<List<String>> _openWheels() async => <String>[
    for (final f in await openFiles(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(label: 'Wheel files', extensions: <String>['whl']),
      ],
    ))
      f.path,
  ];

  /// The notebook that is open, and its environment, which may not be saved
  /// yet.
  ({String path, String? environment})? Function()? openNotebook;

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _batch?.cancel();
    app.removeListener(_onApp);
    super.dispose();
  }

  // ---- reading ---------------------------------------------------------------

  Future<void> ensureLoaded() async {
    if (!loaded && !loading) {
      await refresh();
    }
  }

  /// Reads everything again. What is shown stays until then.
  Future<void> refresh() async {
    final turn = ++_loads;
    loading = true;
    _notify();
    try {
      late PythonStatusDto status;
      late List<PythonEnvDto> found;
      late List<PythonDeletedEnvDto> gone;
      late List<PythonRuntimeCopyDto> kept;
      late PythonIntegrityDto quick;
      await Future.wait(<Future<void>>[
        engine.pythonStatus().then((PythonStatusDto v) => status = v),
        engine.pythonEnvs().then((List<PythonEnvDto> v) => found = v),
        engine.pythonEnvsDeleted().then((List<PythonDeletedEnvDto> v) => gone = v),
        engine.pythonRuntimeCopies().then((List<PythonRuntimeCopyDto> v) => kept = v),
        engine.pythonIntegrity(full: false).then((PythonIntegrityDto v) => quick = v),
      ]);
      if (_disposed || turn != _loads) {
        return;
      }
      python = status;
      envs = found;
      deleted = gone;
      copies = kept;
      // A full check says more than the quick one, until something changes.
      final full = integrity;
      if (full == null || !full.checkedFull || quick.state != 'ok') {
        integrity = quick;
      }
      loaded = true;
      loadError = null;
    } catch (e) {
      if (_disposed || turn != _loads) {
        return;
      }
      loadError = describeError(e);
      if (loaded) {
        app.notify(loadError!, isError: true);
      }
    } finally {
      if (turn == _loads) {
        loading = false;
        if (_next case final name? when env(name) != null) {
          selection = (group: PythonGroup.environment, id: name);
        }
        _next = null;
        _keepSelection();
        _notify();
      }
    }
    if (_disposed || turn != _loads) {
      return;
    }
    await Future.wait(<Future<void>>[_loadPackages(), refreshProject()]);
  }

  // ---- the list --------------------------------------------------------------

  /// The Python that came with the app, the one notebooks use, and those a
  /// search found.
  List<PythonRuntime> get runtimes {
    final py = python;
    if (py == null) {
      return const <PythonRuntime>[];
    }
    final found = candidates ?? const <PythonCandidateDto>[];
    final own = found.where((PythonCandidateDto p) => p.origin == 'bundled').firstOrNull;
    final usesOwn = py.source == 'bundled' || py.source == 'copy';
    final check = integrity?.state;
    return <PythonRuntime>[
      if (usesOwn || own != null || (check != null && check != 'not_bundled'))
        PythonRuntime(
          id: 'bundled',
          title: 'Bundled Python',
          origin: py.source == 'copy' ? 'copy' : 'bundled',
          path: usesOwn ? py.executable : own?.path,
          version: usesOwn ? py.version : own?.version,
          ipykernel: usesOwn ? py.ipykernel : own?.ipykernel,
          problem: usesOwn ? py.problem : own?.problem,
          current: usesOwn,
        ),
      if (py.source == 'configured' || py.source == 'development')
        PythonRuntime(
          id: 'chosen',
          title: py.source == 'development' ? 'From HDS_PYTHON' : 'Chosen Python',
          origin: py.source == 'development' ? 'development' : 'chosen',
          path: py.executable,
          version: py.version,
          ipykernel: py.ipykernel,
          problem: py.problem,
          current: true,
        ),
      for (final f in found)
        if (f.origin != 'bundled' && f.origin != 'chosen' && f.path != py.executable)
          PythonRuntime(
            id: f.path,
            title: originLabel(f.origin),
            origin: f.origin,
            path: f.path,
            version: f.version,
            ipykernel: f.ipykernel,
            problem: f.problem,
          ),
      // The settings of kernels are there, also when only environments run them.
      if (py.source == 'none' && (envs.isNotEmpty || found.isNotEmpty))
        PythonRuntime(id: 'none', title: 'No Python for notebooks', origin: 'none', problem: py.problem, current: true),
    ];
  }

  static String originLabel(String origin) => switch (origin) {
    'homebrew' => 'Homebrew',
    'python_org' => 'python.org',
    'pyenv' => 'pyenv',
    'uv' => 'uv',
    'conda' => 'conda',
    'path' => 'On the search path',
    _ => 'System',
  };

  PythonSelection? selection;

  /// A new environment, to select once it is listed. Until then what is
  /// selected stays.
  String? _next;

  PythonRuntime? get selectedRuntime =>
      selection?.group == PythonGroup.runtime ? runtimes.where((PythonRuntime r) => r.id == selection!.id).firstOrNull : null;

  PythonEnvDto? get selectedEnv => selection?.group == PythonGroup.environment ? env(selection!.id) : null;

  PythonProjectEnvDto? get selectedProjectEnv =>
      selection?.group == PythonGroup.project ? projectNames.where((PythonProjectEnvDto p) => p.name == selection!.id).firstOrNull : null;

  PythonDeletedEnvDto? get selectedDeleted =>
      selection?.group == PythonGroup.deleted ? deleted.where((PythonDeletedEnvDto d) => d.id == selection!.id).firstOrNull : null;

  PythonEnvDto? env(String name) => envs.where((PythonEnvDto e) => e.name == name).firstOrNull;

  void select(PythonGroup group, String id) {
    final to = (group: group, id: id);
    if (to == selection) {
      return;
    }
    selection = to;
    _next = null;
    _notify();
    unawaited(_loadPackages());
  }

  void selectEnv(String name) => select(PythonGroup.environment, name);

  /// Something is always selected when there is anything.
  void _keepSelection() {
    if (selectedRuntime != null || selectedEnv != null || selectedProjectEnv != null || selectedDeleted != null) {
      return;
    }
    if (envs.isNotEmpty) {
      selection = (group: PythonGroup.environment, id: envs.first.name);
    } else if (runtimes.isNotEmpty) {
      selection = (group: PythonGroup.runtime, id: runtimes.first.id);
    } else {
      selection = null;
    }
  }

  // ---- packages --------------------------------------------------------------

  /// The packages of the selected environment; null while they are read, or
  /// when [packagesError] says why they cannot be.
  List<PythonPackageDto>? packages;
  String? packagesError;
  String? _packagesOf;
  int _listings = 0;

  /// Whether the packages of an environment in this state can be listed.
  static bool readable(PythonEnvDto e) => switch (e.state) {
    'base_missing' || 'too_old' || 'unusable' || 'changing' => false,
    _ => true,
  };

  Future<void> _loadPackages() async {
    final turn = ++_listings;
    final e = selectedEnv;
    if (e?.name != _packagesOf || e == null || !readable(e)) {
      packages = null;
      packagesError = null;
    }
    _packagesOf = e?.name;
    if (e == null || !readable(e)) {
      _notify();
      return;
    }
    List<PythonPackageDto>? list;
    String? error;
    try {
      list = await engine.pythonEnvPackages(e.name);
      list.sort((PythonPackageDto a, PythonPackageDto b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    } catch (x) {
      error = describeError(x);
    }
    if (_disposed || turn != _listings) {
      return;
    }
    packages = list;
    packagesError = error;
    _notify();
  }

  // ---- the open project ------------------------------------------------------

  String? _project;
  List<PythonProjectEnvDto> _described = <PythonProjectEnvDto>[];

  /// Which notebooks and pipelines name an environment, by its name there.
  Map<String, List<String>> uses = <String, List<String>>{};
  int _scans = 0;

  /// The [AppController.filesVersion] the project was read at.
  int _files = 0;

  void _onApp() {
    final now = app.project?.path;
    if (now == _project) {
      if (_files != app.filesVersion && !app.changingProject) {
        // Git may have brought other environments, notebooks and pipelines.
        _files = app.filesVersion;
        if (loaded) {
          unawaited(refreshProject());
        }
      }
      return;
    }
    _project = now;
    _files = app.filesVersion;
    _scans++;
    _described = <PythonProjectEnvDto>[];
    uses = <String, List<String>>{};
    _keepSelection();
    _notify();
    if (loaded) {
      // After the project change: its listeners run in no order.
      unawaited(Future<void>.microtask(refreshProject));
    }
  }

  /// The names the open project uses for environments: those it describes or
  /// for which one was chosen, and those its notebooks and pipelines name.
  List<PythonProjectEnvDto> get projectNames {
    final known = <String>{for (final p in _described) p.name};
    return <PythonProjectEnvDto>[
      ..._described,
      for (final name in uses.keys)
        if (!known.contains(name))
          PythonProjectEnvDto(
            name: name,
            local: name,
            exists: env(name) != null,
            described: false,
            python: '',
            inherit: true,
            requirements: const <String>[],
            locked: false,
          ),
    ]..sort((PythonProjectEnvDto a, PythonProjectEnvDto b) => a.name.compareTo(b.name));
  }

  /// The name by which the open project means the environment [local]; null
  /// when the project uses that name for another one.
  String? projectNameOf(String local) {
    final own = _described.where((PythonProjectEnvDto p) => p.name == local).firstOrNull;
    if (own == null || own.local == local) {
      return local;
    }
    return _described.where((PythonProjectEnvDto p) => p.local == local).firstOrNull?.name;
  }

  /// The notebooks and pipelines of the open project that run in [local].
  List<String> usedBy(String local) => <String>[
    for (final p in projectNames)
      if (p.local == local) ...?uses[p.name],
  ];

  Future<void> refreshProject() async {
    final turn = ++_scans;
    final path = _project;
    bool stale() => _disposed || turn != _scans || app.changingProject || app.project?.path != path;
    if (path == null || stale()) {
      return;
    }
    try {
      final found = await engine.pythonProjectEnvs();
      if (stale()) {
        return;
      }
      _described = found;
      _keepSelection();
      _notify();
      await _scan(stale);
    } catch (e) {
      if (!stale()) {
        app.notify('Could not read the environments of the project: ${describeError(e)}', isError: true);
      }
    }
  }

  Future<void> _scan(bool Function() stale) async {
    final found = <String, List<String>>{};
    void add(String? name, String where) {
      if (name != null && name.isNotEmpty) {
        found.putIfAbsent(name, () => <String>[]).add(where);
      }
    }

    final notebooks = await engine.notebooksList();
    for (final n in notebooks) {
      if (stale()) {
        return;
      }
      if (openNotebook?.call() case final open? when open.path == n.path) {
        add(open.environment, n.path);
        continue;
      }
      add(n.environment, n.path);
    }
    if (stale()) {
      return;
    }
    for (final p in await engine.listPipelines()) {
      if (stale()) {
        return;
      }
      if (p.error != null) {
        continue;
      }
      try {
        final doc = jsonDecode(await engine.loadPipeline(p.id));
        final names = <String>{
          if (doc case {'activities': final List<Object?> activities})
            for (final a in activities)
              if (a case {'environment': final String name}) name,
        };
        for (final name in names) {
          add(name, 'Pipeline "${p.name}"');
        }
      } on Object {
        continue; // The Pipelines page says what is wrong with it.
      }
    }
    if (stale()) {
      return;
    }
    uses = found;
    _keepSelection();
    _notify();
  }

  /// Whether [project], which the person was asked about, is no longer the
  /// open one, or is being changed. Says so: an answer never goes to another
  /// project.
  bool _left(String? project) {
    if (project != app.project?.path) {
      app.notify('Nothing was done: another project was opened meanwhile.', isError: true);
      return true;
    }
    if (app.changingProject) {
      app.notify('Nothing was done: the files of the project are being changed. Try again in a moment.', isError: true);
      return true;
    }
    return false;
  }

  /// Uses the environment [local] where the open [project] says [declared];
  /// null goes back to the one of that name.
  Future<bool> bind(String declared, String? local, {required String? project}) async =>
      !_left(project) && await _act('Saving…', () => engine.pythonEnvBind(declared, local), after: refreshProject);

  /// Describes the environment in the open [project]. False when a
  /// description is there already and [replace] is not set; null when it
  /// failed.
  Future<bool?> saveToProject(String name, {bool replace = false, required String? project}) async {
    if (_left(project)) {
      return null;
    }
    PythonEnvSavedDto? saved;
    await _act('Saving…', () async {
      saved = await engine.pythonEnvSaveToProject(name, replace: replace);
      if (saved!.written) {
        app.notify('Environment "$name" is described in ${saved!.path}');
      }
    }, after: refreshProject);
    return saved?.written;
  }

  // ---- short actions ---------------------------------------------------------

  /// Runs [work], reports a failure and reads what may have changed.
  Future<bool> _act(String label, Future<void> Function() work, {Future<void> Function()? after}) async {
    if (occupied) {
      app.notify('Wait until the current work on Python is done.', isError: true);
      return false;
    }
    busy = label;
    _notify();
    try {
      await work();
      return true;
    } catch (e) {
      if (!_disposed) {
        app.notify(describeError(e), isError: true);
      }
      return false;
    } finally {
      busy = null;
      _notify();
      if (after != null && !_disposed) {
        await after();
      }
    }
  }

  Future<void> _changed() async {
    onChanged?.call();
    await refresh();
  }

  /// Looks for Pythons on this computer. Each one found is run once.
  Future<bool> discover() => _act('Looking for Pythons…', () async {
    final found = await engine.pythonDiscover();
    if (_disposed) {
      return;
    }
    candidates = found;
    _keepSelection();
    final usable = found.where((PythonCandidateDto c) => c.problem == null).length;
    app.notify(usable == 1 ? 'Found 1 usable Python' : 'Found $usable usable Pythons');
  });

  /// The Python for notebooks without an environment; null for the one that
  /// came with the app.
  Future<bool> setInterpreter(String? path) => _act('Checking Python…', () async {
    final now = await engine.pythonSetInterpreter(path);
    if (_disposed) {
      return;
    }
    python = now;
    app.notify(now.version == null ? 'Python choice cleared' : 'Notebooks use Python ${now.version}');
    final current = runtimes.where((PythonRuntime r) => r.current).firstOrNull;
    if (current != null) {
      selection = (group: PythonGroup.runtime, id: current.id);
    }
    _keepSelection();
  }, after: _changed);

  Future<bool> setLimits({int? memoryMb, int? cpuSecs}) => _act('Saving…', () async {
    python = await engine.pythonSetLimits(
      memoryMb: memoryMb == null ? null : BigInt.from(memoryMb),
      cpuSecs: cpuSecs == null ? null : BigInt.from(cpuSecs),
    );
    app.notify('Kernel limits saved; they apply to kernels started from now on');
  }, after: _changed);

  Future<bool> setBlockNetwork(bool blocked) =>
      _act('Saving…', () async => python = await engine.pythonSetBlockNetwork(blocked), after: _changed);

  /// Compares every file of the Python that came with the app.
  Future<bool> checkBundled() => _act('Checking the bundled Python…', () async => integrity = await engine.pythonIntegrity(full: true));

  /// Notes that were typed and not saved, by environment. They stay while
  /// other environments and pages are shown.
  final Map<String, String> _typedNotes = <String, String>{};

  /// The note of [e] as the person left it.
  String noteOf(PythonEnvDto e) => _typedNotes[e.name] ?? e.note;

  /// Keeps what is typed as the note of [name], until it is saved.
  void typeNote(String name, String text) {
    if (text.trim() == env(name)?.note) {
      _typedNotes.remove(name);
    } else {
      _typedNotes[name] = text;
    }
  }

  Future<void> _saveNote(String name, String note) async {
    await engine.pythonEnvSetNote(name, note);
    if (_typedNotes[name]?.trim() == note) {
      _typedNotes.remove(name);
    }
  }

  Future<bool> setNote(String name, String note) => _act('Saving…', () => _saveNote(name, note), after: refresh);

  /// The environment whose note [flushNotes] could not save, and why.
  (String, String)? unsavedNote;

  /// Saves the notes that were typed, for an app that is about to close.
  /// False when one could not be saved; [unsavedNote] says which.
  Future<bool> flushNotes() async {
    unsavedNote = null;
    var saved = false;
    for (final MapEntry(key: name, value: text) in Map<String, String>.of(_typedNotes).entries) {
      if (env(name) == null) {
        continue; // Another program removed it.
      }
      try {
        await _saveNote(name, text.trim());
        saved = true;
      } catch (e) {
        unsavedNote ??= (name, describeError(e));
      }
    }
    if (saved && !_disposed) {
      unawaited(refresh()); // For an app that stays open.
    }
    return unsavedNote == null;
  }

  Future<bool> acceptBase(String name) => _act('Saving…', () => engine.pythonEnvAcceptBase(name), after: _changed);

  Future<bool> export(String name, String dest, {bool overwrite = false}) => _act('Exporting…', () async {
    await engine.pythonEnvExport(name, dest, overwrite: overwrite);
    app.notify('Requirements written to $dest');
  });

  Future<bool> retire(String name) => _act('Removing…', () async {
    // It goes with the environment, and comes back with it. One that is
    // broken may not take a note, and can still be removed.
    final typed = _typedNotes[name]?.trim();
    String? unsaved;
    if (typed != null) {
      try {
        await _saveNote(name, typed);
      } catch (e) {
        unsaved = describeError(e);
      }
    }
    await engine.pythonEnvRetire(name);
    if (unsaved == null) {
      app.notify('Environment "$name" is in the deleted environments');
      return;
    }
    _typedNotes.remove(name);
    app.notify('Environment "$name" is in the deleted environments. Its note "$typed" could not be saved: $unsaved', isError: true);
  }, after: _changed);

  Future<bool> restore(PythonDeletedEnvDto d) => _act('Restoring…', () async {
    final back = await engine.pythonEnvRestore(d.id);
    _next = back.name;
    app.notify('Environment "${back.name}" restored');
  }, after: _changed);

  Future<bool> erase(PythonDeletedEnvDto d, String typedName) => _act('Deleting…', () async {
    final bytes = await engine.pythonEnvErase(d.id, typedName: typedName);
    app.notify('Deleted "${d.name}"; ${formatBytes(bytes)} are free now');
  }, after: refresh);

  Future<bool> removeCopy(PythonRuntimeCopyDto c) => _act('Deleting…', () async {
    final bytes = await engine.pythonRuntimeCopyRemove(c.id);
    app.notify('Deleted the copy of Python; ${formatBytes(bytes)} are free now');
  }, after: refresh);

  // ---- operations ------------------------------------------------------------

  Timer? _batch;

  /// Output comes in many lines; the page is told ten times a second.
  void _soon() => _batch ??= Timer(const Duration(milliseconds: 100), () {
    _batch = null;
    _notify();
  });

  /// Runs an operation to its end and returns its last event; null when it
  /// did not start. Without [canCopy], needing a copy of Python is a failure.
  Future<PythonOpEventDto?> _run(String title, String env, Stream<PythonOpEventDto> Function(int op) start, {bool canCopy = false}) async {
    if (occupied) {
      app.notify('Wait until the current work on Python is done.', isError: true);
      return null;
    }
    final o = operation = PythonOperation(op: nextOperation(), env: env, title: title);
    _notify();
    PythonOpEventDto? end;
    String? thrown;
    try {
      await for (final e in start(o.op)) {
        switch (e.kind) {
          case 'phase':
            o
              ..phase = e.phase ?? ''
              ..item = ''
              ..done = null
              ..total = null
              ..committed = o.committed || e.phase == 'installing';
            _notify();
          case 'item':
            o
              ..item = e.name ?? ''
              ..done = e.done
              ..total = e.total;
            _soon();
          case 'log':
            o._add(e.text ?? '');
            _soon();
          default:
            end = e;
        }
      }
    } catch (e) {
      thrown = describeError(e);
    }
    _batch?.cancel();
    _batch = null;
    o.ended = true;
    if (_disposed) {
      return null;
    }
    end ??= PythonOpEventDto(kind: 'failed', text: thrown ?? 'It ended without a result.', notes: const <String>[]);
    switch (end.kind == 'copy_needed' && !canCopy ? 'failed' : end.kind) {
      case 'failed':
        final reason = end.text ?? 'It failed without a reason.';
        o
          .._add(reason)
          ..failure = explainFailure(reason);
        final text = '$title failed: ${o.failure}';
        if (shown) {
          app.notifications.add(Notice(text, isError: true), read: true);
        } else {
          app.notify(text, isError: true);
        }
      case 'cancelled':
        o.dismissed = true;
        app.notify('$title was stopped. No environment was changed.');
      case 'done':
        o
          ..notes = end.notes
          ..dismissed = end.notes.isEmpty;
      default:
        o.dismissed = true; // A question follows.
    }
    _notify();
    return end;
  }

  /// An operation that changes environments. [done] is the message then.
  Future<bool> _change(
    String title,
    String env,
    String done,
    Stream<PythonOpEventDto> Function(int op) start, {
    Future<void> Function()? withCopy,
  }) async {
    final before = <String>{for (final c in copies) c.id};
    final end = await _run(title, env, start, canCopy: withCopy != null);
    if (end == null) {
      return false;
    }
    if (end.kind == 'copy_needed' && withCopy != null) {
      question = PythonCopyNeeded(end.text ?? 'This needs a copy of the Python that came with the app.', withCopy);
      _notify();
      return false;
    }
    final ok = end.kind == 'done';
    if (ok) {
      app.notify(done);
      if (this.env(env) == null || selection?.group == PythonGroup.project) {
        _next = end.name ?? env;
      }
    }
    // A change that failed may have left the environment to be repaired.
    onChanged?.call();
    await refresh();
    if (end.kind == 'cancelled' && !_disposed) {
      for (final c in copies.where((PythonRuntimeCopyDto c) => !before.contains(c.id) && c.usedBy.isEmpty)) {
        app.notify(
          'The copy of Python that was made for it stays (${formatBytes(c.bytes)}). '
          'It can be deleted on the Python page, under Copies for environments.',
        );
      }
    }
    return ok;
  }

  /// Makes an environment, then plans to install [requirements] in it from
  /// the wheel files in [findLinks]. With a name for the project, [project]
  /// is the one that was open when the person was asked.
  Future<void> create(
    PythonNewEnvDto spec, {
    String? project,
    List<String> requirements = const <String>[],
    List<String> findLinks = const <String>[],
  }) async {
    if (spec.projectName != null && _left(project)) {
      return;
    }
    final made = await _change(
      'Creating "${spec.name}"',
      spec.name,
      'Environment "${spec.name}" created',
      (int op) => engine.pythonEnvCreate(op, spec),
      withCopy: () => create(
        PythonNewEnvDto(
          name: spec.name,
          base: spec.base,
          inherit: spec.inherit,
          note: spec.note,
          copyRuntime: true,
          projectName: spec.projectName,
        ),
        project: project,
        requirements: requirements,
        findLinks: findLinks,
      ),
    );
    if (made && requirements.isNotEmpty && findLinks.isNotEmpty && !_disposed) {
      await install(spec.name, requirements: requirements, findLinks: findLinks);
    }
  }

  Future<void> recreate(
    String name, {
    String? base,
    required bool inherit,
    required bool sameVersions,
    List<String> findLinks = const <String>[],
    bool copyRuntime = false,
  }) => _change(
    'Recreating "$name"',
    name,
    'Environment "$name" recreated. The old one is in the deleted environments.',
    (int op) => engine.pythonEnvRecreate(
      op,
      name,
      base: base,
      inherit: inherit,
      sameVersions: sameVersions,
      copyRuntime: copyRuntime,
      findLinks: findLinks,
    ),
    withCopy: () => recreate(name, base: base, inherit: inherit, sameVersions: sameVersions, findLinks: findLinks, copyRuntime: true),
  );

  Future<void> duplicate(String from, String to, {List<String> findLinks = const <String>[]}) => _change(
    'Copying "$from" to "$to"',
    to,
    'Environment "$to" created from "$from"',
    (int op) => engine.pythonEnvDuplicate(op, from, to, findLinks: findLinks),
  );

  Future<void> install(
    String env, {
    List<String> requirements = const <String>[],
    String? requirementsFile,
    List<String> wheels = const <String>[],
    List<String> findLinks = const <String>[],
    bool upgrade = false,
  }) => _plan(
    PythonPlanRequestDto(
      env: env,
      action: 'install',
      requirements: requirements,
      requirementsFile: requirementsFile,
      wheels: wheels,
      upgrade: upgrade,
      packages: const <String>[],
      findLinks: findLinks,
    ),
  );

  Future<void> uninstall(String env, List<String> names) => _plan(
    PythonPlanRequestDto(
      env: env,
      action: 'uninstall',
      requirements: const <String>[],
      wheels: const <String>[],
      upgrade: false,
      packages: names,
      findLinks: const <String>[],
    ),
  );

  /// Plans to go back to what was there before a change that did not finish.
  Future<void> repair(String env, {List<String> findLinks = const <String>[]}) => _plan(
    PythonPlanRequestDto(
      env: env,
      action: 'repair',
      requirements: const <String>[],
      wheels: const <String>[],
      upgrade: false,
      packages: const <String>[],
      findLinks: findLinks,
    ),
  );

  /// Works out the changes; they wait in [question] to be looked at.
  Future<void> _plan(PythonPlanRequestDto request) async {
    final end = await _run('Working out the changes of "${request.env}"', request.env, (int op) => engine.pythonPlan(op, request));
    final plan = end?.plan;
    if (plan == null) {
      return;
    }
    final repair = request.action == 'repair';
    // A repair without changes still says that the environment is whole.
    if (plan.items.isEmpty && plan.warnings.isEmpty && !repair) {
      app.notify('"${plan.env}" already has these packages.');
    } else {
      question = PythonReview(plan, repair: repair);
    }
    _notify();
  }

  /// Goes on with what [asked] is about, or drops it. An answer to a
  /// question that is no longer there does nothing.
  Future<void> answer(PythonQuestion asked, {required bool yes}) async {
    if (!identical(asked, question)) {
      return;
    }
    question = null;
    _notify();
    if (!yes) {
      return;
    }
    switch (asked) {
      case PythonReview(:final plan, :final repair):
        await _change(
          '${repair ? 'Repairing' : 'Changing the packages of'} "${plan.env}"',
          plan.env,
          repair ? 'Environment "${plan.env}" repaired' : 'Packages of "${plan.env}" changed',
          (int op) => engine.pythonApply(op, plan.id),
        );
      case PythonCopyNeeded(:final _again):
        await _again();
    }
  }

  Future<void> cancel() async {
    final o = operation;
    if (o == null || !o.canCancel) {
      return;
    }
    o.cancelling = true;
    _notify();
    try {
      await engine.pythonOpCancel(o.op);
    } catch (e) {
      o.cancelling = false;
      if (!_disposed) {
        app.notify(describeError(e), isError: true);
        _notify();
      }
    }
  }

  /// Takes the end of the last operation off the page.
  void dismiss() {
    if (operation?.ended ?? false) {
      operation!.dismissed = true;
      _notify();
    }
  }
}

/// One sentence about why an operation failed. pip's own words stay in the
/// output.
String explainFailure(String reason) {
  final missing = RegExp(r'No matching distribution found for ([^\s(]+)').firstMatch(reason)?.group(1);
  if (missing != null) {
    return 'No wheel file of $missing for this Python was found. Add the folder that has it.';
  }
  final wheel = RegExp(r'(\S+\.whl) is not a supported wheel').firstMatch(reason)?.group(1);
  if (wheel != null) {
    return '$wheel is not for this Python or this kind of computer.';
  }
  if (reason.contains('ResolutionImpossible') || reason.contains('conflicting dependencies')) {
    return 'The packages need versions of each other that do not fit together.';
  }
  if (reason.contains('No space left on device') || reason.contains('os error 28') || reason.contains('os error 112')) {
    return 'There is not enough free space on the disk.';
  }
  final lines = reason.trim().split('\n').where((String l) => l.trim().isNotEmpty).toList();
  return lines.isEmpty ? 'It failed without a reason.' : lines.first.trim();
}
