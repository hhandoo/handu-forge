import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:code_editor/code_editor.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:sql_editor/sql_editor.dart' show sqlCodeTokens;

import '../app/app_controller.dart';
import '../app/document_saver.dart';
import '../engine/engine.dart';

/// The kernel of the open notebook.
enum KernelState { none, starting, idle, busy, dead }

/// How the open notebook stands against its file.
enum SaveState {
  saved,
  dirty,
  saving,
  failed,

  /// Something else changed the file: the person decides which version stays.
  conflict,
}

/// One cell of the open notebook, as the editor holds it. It notifies when
/// only this cell changed (typing, output of a run), so the rest of the
/// workspace is not rebuilt for it.
class NbCell extends ChangeNotifier {
  NbCell({required this.id, required String type, required String source, required this.metadataJson, this.executionCount})
    // The language follows the type, see [type].
    // ignore: prefer_initializing_formals
    : _type = type,
      code = CodeController(text: source, language: _language(type), tokenizer: _tokenizer(type)) {
    _known = _first = source;
    code.addListener(_onCode);
  }

  factory NbCell.fromDto(NotebookCellDto d) {
    final c = NbCell(id: d.id, type: d.cellType, source: d.source, metadataJson: d.metadataJson, executionCount: d.executionCount)
      ..readOutputs(d.outputsJson);
    if (c.runs) {
      c._readRun(d.editedSinceRun);
    }
    return c;
  }

  final String id;

  /// The text of the cell, with its caret, its colors and what can be undone.
  /// It is here and not in the view, so that all of that outlives the view:
  /// only the cells in sight have one.
  final CodeController code;

  /// The text the last change left.
  late String _known;

  /// The text the cell came with.
  late final String _first;

  /// Called when the text changed, whatever changed it.
  VoidCallback? onEdited;

  /// How many views show [code].
  int _views = 0;

  String _type;

  /// `code`, `sql`, `markdown` or `raw`.
  String get type => _type;

  set type(String v) {
    _type = v;
    code.setLanguage(_language(v), tokenizer: _tokenizer(v));
  }

  String get source => code.text;

  set source(String v) {
    if (v != code.text) {
      code.value = TextEditingValue(
        text: v,
        selection: TextSelection.collapsed(offset: v.length),
      );
    }
  }

  static CodeLanguage _language(String type) => switch (type) {
    'code' => CodeLanguage.python,
    'sql' => CodeLanguage.sql,
    _ => CodeLanguage.plain,
  };

  static CodeTokenizer? _tokenizer(String type) => type == 'sql' ? sqlCodeTokens : null;

  void _onCode() {
    if (code.text != _known) {
      _known = code.text;
      if (_known.isEmpty) {
        // There is nothing to read, and what is typed next needs the editor.
        previewed = false;
      }
      onEdited?.call();
    }
  }

  /// A selected Markdown cell shows its text as it reads, not its editor.
  bool previewed = false;

  /// What was typed so far as the answer to `input()`.
  String answer = '';

  List<Map<String, Object?>> _outputs = <Map<String, Object?>>[];
  String? _outputsJson;
  String metadataJson;
  int? executionCount;

  bool queued = false;
  bool running = false;

  /// When its code began to run, by [NotebookController.clock]; null while
  /// it does not run, or still waits for the kernel to start.
  Duration? runningSince;

  /// How the last run ended: `ok`, `error` or `aborted`.
  String? status;
  int? elapsedMs;

  /// The source and type that the outputs and the number come from, where
  /// they are known.
  String? _runSource;
  String? _runType;

  /// Whether the cell was edited after a run of an earlier session, whose
  /// source is not known.
  bool _editedBefore = false;

  /// The kernel start the cell ran in ([NotebookController.ranInThisKernel]).
  int? kernelRun;

  bool _retired = false;

  /// Puts back the run that was set aside when the cell became a note.
  VoidCallback? _runBeforeNote;

  bool get runs => type == 'code' || type == 'sql';

  /// The outputs and the number come from another version of this cell.
  /// False when nothing tells, as after a run in Jupyter.
  bool get editedSinceRun => runs && !running && (_runSource == null ? _editedBefore : source != _runSource || type != _runType);

  Map<String, Object?>? get _runRecord => switch (_decodeObject(metadataJson)) {
    {'hds': {'run': final Map<String, Object?> r}} => r,
    _ => null,
  };

  /// Whether the code or the outputs are collapsed. Kept where Jupyter keeps
  /// it, so it shows the same; what may run does not depend on it.
  bool get codeHidden => _hidden.$1;
  bool get outputsHidden => _hidden.$2;

  (bool, bool) get _hidden {
    if (!identical(metadataJson, _hiddenIn)) {
      final meta = _decodeObject(metadataJson);
      final jupyter = switch (meta?['jupyter']) {
        final Map<String, Object?> m => m,
        _ => const <String, Object?>{},
      };
      _hiddenIn = metadataJson;
      _hiddenParts = (jupyter['source_hidden'] == true, jupyter['outputs_hidden'] == true || meta?['collapsed'] == true);
    }
    return _hiddenParts;
  }

  String? _hiddenIn;
  (bool, bool) _hiddenParts = (false, false);

  /// Collapses or expands; false when nothing changed.
  bool hide({bool? code, bool? outputs}) {
    final (bool wasCode, bool wasOutputs) = _hidden;
    final meta = _decodeObject(metadataJson);
    if (meta == null || ((code ?? wasCode) == wasCode && (outputs ?? wasOutputs) == wasOutputs)) {
      return false;
    }
    final old = meta['jupyter'];
    final jupyter = <String, Object?>{if (old is Map<String, Object?>) ...old}
      ..remove('source_hidden')
      ..remove('outputs_hidden');
    // The older name of the same thing.
    meta.remove('collapsed');
    if (code ?? wasCode) {
      jupyter['source_hidden'] = true;
    }
    if (outputs ?? wasOutputs) {
      jupyter['outputs_hidden'] = true;
    }
    if (jupyter.isEmpty) {
      meta.remove('jupyter');
    } else {
      meta['jupyter'] = jupyter;
    }
    metadataJson = jsonEncode(meta);
    return true;
  }

  /// Whether the lines are still those that ran, as far as can be known: of a
  /// run in Jupyter only that the cell did not change since it was opened.
  bool get linesAsRun => runs && !editedSinceRun && (_runSource != null || source == _first);

  /// Take over what the file says about the last run. A record that another
  /// program's run has overtaken says nothing: Jupyter keeps the record but
  /// gives the cell a new number.
  void _readRun(bool? edited) {
    final run = _runRecord;
    final overtaken = run != null && run['execution_count'] != executionCount;
    if (!overtaken) {
      if (run?['status'] case final String v) {
        status = v;
      }
      if (run?['elapsed_ms'] case final int v) {
        elapsedMs = v;
      }
      if (edited == false) {
        _runSource = source;
        _runType = type;
      }
      _editedBefore = edited ?? false;
    }
    if (status == null && _outputs.any((Map<String, Object?> o) => o['output_type'] == 'error')) {
      status = 'error';
    }
  }

  /// A run of [ran] ended; [status], [elapsedMs] and [executionCount] are
  /// its. [hash] is the engine's of [ran]: kept in the metadata, it tells
  /// after reopening whether the cell was edited since.
  void recordRun(String ran, {String? hash}) {
    _runSource = ran;
    _runType = type;
    _writeRun(<String, Object?>{'source_sha256': ?hash, 'status': ?status, 'elapsed_ms': ?elapsedMs, 'execution_count': ?executionCount});
  }

  /// Remembers the last run and its outputs; the result puts them back, for
  /// a cell that was not run after all.
  VoidCallback keepRun() {
    final (outs, json, meta, count) = (_outputs, _outputsJson, metadataJson, executionCount);
    final run = _runRecord;
    final (st, ms, kernel) = (status, elapsedMs, kernelRun);
    final (source, type, before) = (_runSource, _runType, _editedBefore);
    return () {
      _outputs = outs;
      _outputsJson = json;
      if (metadataJson != meta) {
        // Only the record of the run: the cell may have been collapsed since.
        _writeRun(run);
      }
      executionCount = count;
      status = st;
      elapsedMs = ms;
      kernelRun = kernel;
      _runSource = source;
      _runType = type;
      _editedBefore = before;
    };
  }

  /// The cell changed its type: a note has no run, but gets it back when it
  /// becomes code again.
  void _followType() {
    if (runs) {
      _runBeforeNote?.call();
      _runBeforeNote = null;
    } else if (_runBeforeNote == null) {
      final back = keepRun();
      clearRun();
      _runBeforeNote = back;
    }
  }

  /// Forget the last run, together with its outputs.
  void clearRun() {
    _runBeforeNote = null;
    outputs = <Map<String, Object?>>[];
    executionCount = null;
    status = null;
    elapsedMs = null;
    kernelRun = null;
    _runSource = null;
    _runType = null;
    _editedBefore = false;
    _writeRun(null);
  }

  void _writeRun(Map<String, Object?>? run) {
    final meta = _decodeObject(metadataJson);
    if (meta == null) {
      return;
    }
    final old = meta['hds'];
    final hds = <String, Object?>{if (old is Map<String, Object?>) ...old};
    if (run == null && !hds.containsKey('run')) {
      return;
    }
    if (run == null) {
      hds.remove('run');
    } else {
      hds['run'] = run;
    }
    if (hds.isEmpty) {
      meta.remove('hds');
    } else {
      meta['hds'] = hds;
    }
    metadataJson = jsonEncode(meta);
  }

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

  /// A view shows [code] from now on.
  void hold() => _views++;

  /// A view does not show [code] any more.
  void release() {
    _views--;
    if (_retired && _views == 0) {
      code.dispose();
    }
  }

  /// The cell left the notebook; a run still ending may hold it, and a view
  /// until the next frame.
  @override
  void dispose() {
    if (!_retired) {
      _retired = true;
      onEdited = null;
      if (_views == 0) {
        code.dispose();
      }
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

/// The JSON object in [json], or null when it holds none.
Map<String, Object?>? _decodeObject(String json) {
  try {
    final v = jsonDecode(json);
    return v is Map<String, Object?> ? v : null;
  } on FormatException {
    return null;
  }
}

String _newCellId() {
  final r = Random.secure();
  return List<String>.generate(12, (_) => r.nextInt(16).toRadixString(16)).join();
}

/// A deleted cell, and where it was: its place, and the cells around it.
typedef _Deleted = ({NbCell cell, int index, String? before, String? after});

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
    app.addDocument(_document);
    app.addListener(_onApp);
    _projectPath = app.project?.path;
  }

  final Engine engine;
  final AppController app;

  static const Duration autosaveDelay = Duration(milliseconds: 800);

  /// How long after a failed save the next one is tried on its own.
  static const Duration retryDelay = Duration(seconds: 10);

  /// How many deleted cells are kept to be brought back.
  static const int maxDeleted = 50;

  static final Stopwatch _watch = Stopwatch()..start();

  /// A clock that only goes forward, for how long a cell has been running.
  Duration Function() clock = () => _watch.elapsed;

  PythonStatusDto? python;
  List<PythonEnvDto> envs = <PythonEnvDto>[];
  List<NotebookSummaryDto> notebooks = <NotebookSummaryDto>[];
  List<String> warehouses = <String>[];
  bool loaded = false;
  bool loading = false;

  /// The environments the open project chose under a name of its own: the
  /// one on this computer, by the project's name.
  Map<String, String> _bindings = const <String, String>{};

  /// Counts the times the environments were read; only the last one counts.
  int _envReads = 0;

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

  /// Changes with each change of a cell's text and of which cells there are.
  final ValueNotifier<int> textRevision = ValueNotifier<int>(0);

  KernelDto? kernel;
  KernelState kernelState = KernelState.none;

  bool dirty = false;
  bool saving = false;

  /// Why the last save failed; null once a save succeeded.
  String? saveError;

  /// Something else changed the file. Nothing is saved until the person
  /// chose: open it again, overwrite it, or save a copy.
  bool conflict = false;

  /// The `input()` the running cell waits for.
  ({String cellId, String prompt, bool password})? get pendingInput => _pendingInput;
  ({String cellId, String prompt, bool password})? _pendingInput;

  /// What was typed for one question, perhaps a password, is not for the next.
  set _asked(({String cellId, String prompt, bool password})? v) {
    if (_pendingInput case final old?) {
      cell(old.cellId)?.answer = '';
    }
    _pendingInput = v;
  }

  /// Values the last run recorded with `hds.output`.
  Map<String, Object?> runOutputs = <String, Object?>{};

  /// The running operation ("Creating environment…"), if any.
  String? busy;

  /// Cells that were deleted since the notebook was opened, the last one at
  /// the end. They keep their outputs and what can be undone in them.
  final List<_Deleted> _deleted = <_Deleted>[];
  bool _deletedShown = false;

  /// Set while the notebook is being trusted: what was read is fixed then.
  bool _trusting = false;

  final List<String> _queue = <String>[];
  bool _draining = false;

  /// Ends when the queue was worked off.
  Future<void>? _drained;

  /// Counts how often the queue was dropped: a cell taken from it that has
  /// not started yet does not start then.
  int _drops = 0;

  /// Set while every cell is to run as soon as the kernel is there again.
  bool _runAllNext = false;

  /// The kernel's restart, while it runs.
  Future<void>? _restarting;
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
  Future<void>? _projectLeave;
  bool _navigating = false;
  bool _resolving = false;

  /// Set while the saved notebook is read to replace given-up edits: the
  /// engine then takes the file as seen, so those edits must not be saved.
  bool _discarding = false;

  /// What was read for that, held back while the project may change.
  NotebookDocDto? _reread;

  /// The cell that is to get the keyboard focus: its editor, or the cell
  /// itself, where keys are commands and not text.
  ({String id, bool outside})? _focus;

  /// Counts the kernel starts, to tell in which one a cell ran.
  int _kernelRun = 0;

  /// Counts how often the kernel was shut down: one that was still starting
  /// then is not used.
  int _kernelStops = 0;

  /// The warehouse of the SQL cell that runs now.
  String? _sqlWarehouse;

  /// Everything is saved and the project is about to change: paths would
  /// soon mean files of another project, so nothing is edited or saved.
  bool _locked = false;

  /// Tells a project change that a cell ended after the notebook was saved for
  /// it and [_locked]: the change then runs [_beforeProjectChange] again. This
  /// controller saves by itself, so it never has anything to write.
  late final DocumentSaver _late = DocumentSaver(
    delay: autosaveDelay,
    current: () => _hasLateResult ? '' : null,
    write: (_) async {},
    onError: (_) {},
    changed: () {},
  );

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

  /// Whether a cell ended after everything was saved for a project change. A
  /// result that belongs to edits that were given up is given up with them.
  bool get _hasLateResult => _locked && dirty && path != null && !_setAside && !_discarding && _reread == null;

  SaveState get saveState => saving
      ? SaveState.saving
      : conflict
      ? SaveState.conflict
      : saveError != null
      ? SaveState.failed
      : dirty
      ? SaveState.dirty
      : SaveState.saved;

  /// Why the open notebook is not saved, when that needs the person.
  String? get saveProblem => path == null ? null : saveError ?? (_ask == null ? null : 'the save has not finished yet');

  /// Whether leaving the notebook waits for the person's choice.
  bool get leaving => _ask != null;

  /// Whether the choices after a failed save can be used now.
  bool get canResolve => !_resolving && !(saving && _ask == null);

  /// The cell that waits for the focus, for the view of the cells.
  ({String id, bool outside})? get focusRequest => _focus;

  /// The view gave the focus, or cannot.
  void focusDone() => _focus = null;

  /// How many deleted cells can be brought back.
  int get deletedCount => _deleted.length;

  /// The cell [undoDelete] brings back.
  NbCell? get lastDeleted => _deleted.lastOrNull?.cell;

  /// Whether to say that cells were deleted.
  bool get deletedShown => _deletedShown && _deleted.isNotEmpty;

  /// Whether the notebook's environment is not on this computer, as far as
  /// is known.
  bool get environmentMissing => loaded && environment != null && !_onThisComputer(environment!);

  bool _onThisComputer(String name) {
    final local = _bindings[name] ?? name;
    return envs.any((PythonEnvDto e) => e.name == local);
  }

  /// Whether the variables of [c]'s last run are still in the kernel.
  bool ranInThisKernel(NbCell c) =>
      c.kernelRun == _kernelRun && kernel != null && kernelState != KernelState.dead && kernelState != KernelState.starting;

  NbCell? get _runningCell => cells.where((NbCell c) => c.running).firstOrNull;

  /// The running cell is SQL, which the warehouse stops, not the kernel.
  bool get runningSql => _runningCell?.type == 'sql';

  /// Python cells cannot be interrupted on Windows (HDS-041).
  bool get interruptUnsupported => !runningSql && kernelState != KernelState.starting && defaultTargetPlatform == TargetPlatform.windows;

  /// While the kernel starts nothing runs in it yet: Stop holds the cells back.
  bool get canInterrupt =>
      (_draining || _runAllNext) &&
      (runningSql ? _sqlWarehouse != null : kernelState == KernelState.starting || (kernel != null && !interruptUnsupported));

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
      if (_hasLateResult) {
        app.notify('The result of a cell in $path is not in the file: the cell ended while the project was changing.', isError: true);
      }
      // Saved before the change; the paths now mean the new project's files.
      _clear();
      unawaited(_stopKernel());
      notebooks = <NotebookSummaryDto>[];
      _bindings = const <String, String>{};
      loaded = false;
      _notify();
      if (p != null) {
        unawaited(refresh());
      }
    } else if (_locked && !app.busy) {
      // The project was not changed after all.
      _locked = false;
      if (_reread case final d?) {
        // The edits were given up, and the engine takes the file as seen.
        _replaceWith(d);
      }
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
      await _readEnvironments();
      final w = await engine.warehouseList();
      final n = hasProject ? await engine.notebooksList() : <NotebookSummaryDto>[];
      if (_disposed) {
        return;
      }
      python = py;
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

  /// Reads the environments again: other pages and programs change them.
  Future<void> refreshEnvironments() async {
    try {
      await _readEnvironments();
      _notify();
    } catch (e) {
      if (!_disposed) {
        app.notify(describeError(e), isError: true);
      }
    }
  }

  Future<void> _readEnvironments() async {
    final turn = ++_envReads;
    final project = _projectPath;
    final found = await engine.pythonEnvs();
    var bindings = const <String, String>{};
    if (project != null && !_disposed && project == _projectPath) {
      try {
        bindings = <String, String>{for (final p in await engine.pythonProjectEnvs()) p.name: p.local};
      } catch (_) {
        // The Python page says what is wrong with them.
        bindings = _bindings;
      }
    }
    if (_disposed || turn != _envReads) {
      return;
    }
    final had = environment != null && _onThisComputer(environment!);
    envs = found;
    if (project == _projectPath) {
      _bindings = bindings;
    }
    if (had && !_onThisComputer(environment!)) {
      unawaited(_environmentGone());
    }
  }

  /// The open notebook's environment was removed. The notebook keeps the
  /// name: the environment can be brought back, or made again.
  Future<void> _environmentGone() async {
    final live = kernel != null || kernelState == KernelState.starting;
    app.notify(
      'The environment "$environment" is no longer on this computer. The open notebook still names it'
      '${live ? ', and its kernel was stopped' : ''}. Restore the environment or choose another one to run Python cells.',
      isError: true,
    );
    if (live) {
      _clearQueue();
      await _stopKernel();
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

  // ---- notebook files -----------------------------------------------------------------

  void _load(NotebookDocDto d) {
    _reset();
    path = d.path;
    cells = <NbCell>[for (final c in d.cells) _own(NbCell.fromDto(c))];
    textRevision.value++;
    metadataJson = d.metadataJson;
    trusted = d.trusted;
    warehouse = d.warehouse;
    environment = d.environment;
    fingerprint = d.fingerprint;
    selectedId = cells.firstOrNull?.id;
    if (cells.firstOrNull case final NbCell first when first.type == 'markdown' && first.source.isNotEmpty) {
      // A note at the start is there to be read first.
      first.previewed = true;
    }
  }

  NbCell _own(NbCell c) => c..onEdited = () => _onText(c);

  /// Forget the open notebook. Only after its edits are saved or given up.
  void _reset() {
    _saveTimer?.cancel();
    _clearQueue();
    _session++;
    for (final c in cells) {
      c.dispose();
    }
    _forgetDeleted();
    path = null;
    cells = <NbCell>[];
    selectedId = null;
    dirty = false;
    saving = false;
    _save = null;
    saveError = null;
    conflict = false;
    _reread = null;
    _focus = null;
    _sqlWarehouse = null;
    // The next notebook has a kernel of its own.
    _restarting = null;
    _asked = null;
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

  /// Show [d] in place of the open notebook, whose edits were given up. The
  /// kernel goes on, unless a cell was running.
  void _replaceWith(NotebookDocDto d) {
    final before = <String, NbCell>{for (final c in cells) c.id: c};
    final wasRunning = _draining;
    _load(d);
    for (final c in cells) {
      final old = before[c.id];
      if (old != null && old.executionCount == c.executionCount) {
        c.kernelRun = old.kernelRun;
      }
    }
    if (wasRunning) {
      unawaited(_stopKernel());
    }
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

  /// For a copy of the project. A save finds out by itself that something
  /// else changed the file.
  late final OpenDocument _document = OpenDocument(save: () async => await flush() ? null : 'the open notebook');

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
      if (_locked || _discarding) {
        return false;
      }
      if (!await _startSave()) {
        return s != _session;
      }
    }
    return true;
  }

  Future<bool> _startSave({bool overwrite = false}) {
    late final Future<bool> f;
    f = _write(overwrite: overwrite).whenComplete(() {
      if (identical(_save, f)) {
        _save = null;
      }
    });
    return _save = f;
  }

  Future<bool> _write({required bool overwrite}) async {
    _saveTimer?.cancel();
    final s = _session;
    final project = _projectPath;
    final doc = _doc();
    dirty = false;
    saving = true;
    _notify();
    var ok = false;
    var clash = false;
    try {
      final saved = await engine.notebookSave(doc, overwrite: overwrite);
      if (saved.conflict) {
        clash = true;
        throw Exception(_changedOnDisk);
      }
      ok = true;
      if (s == _session) {
        trusted = saved.trusted;
        fingerprint = saved.fingerprint;
        saveError = null;
        conflict = false;
      }
      if (project == _projectPath) {
        // Keep the list's cell count current without rereading every file.
        notebooks = <NotebookSummaryDto>[
          for (final n in notebooks)
            n.path == doc.path
                ? NotebookSummaryDto(
                    path: n.path,
                    name: n.name,
                    cells: doc.cells.length,
                    modified: n.modified,
                    environment: doc.environment,
                    error: n.error,
                  )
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
        // An overwrite that failed leaves the same question open.
        conflict = clash || overwrite;
      }
    }
    if (s == _session) {
      saving = false;
      if (dirty && !conflict && !(_saveTimer?.isActive ?? false)) {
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
    if (path == null || !dirty || _locked || conflict) {
      return;
    }
    if (_save != null || _resolving) {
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
    textRevision.value++;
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
  /// Throws [ProjectChangeCancelled] when the person chose to stay.
  Future<void> _beforeProjectChange() => _projectLeave ??= _leaveProject().whenComplete(() => _projectLeave = null);

  Future<void> _leaveProject() async {
    if (_hasLateResult) {
      // The engine has not begun yet, so the file is still this project's.
      _locked = false;
    }
    // Takes part in the change; nothing is late now, so this does no more.
    await _late.flush();
    if (path == null) {
      // One may still be opening.
      _locked = true;
      _notify();
      return;
    }
    _clearQueue();
    final back = app.workspace;
    final may = await _mayLeave(forProject: true);
    if (_disposed) {
      return;
    }
    if (!may) {
      throw const ProjectChangeCancelled();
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

  /// Keep the notebook open instead of leaving it; a project change that
  /// waits is called off.
  void stay() {
    _answer(_Leave.stay);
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
    _discarding = true;
    final s = _session;
    try {
      final d = await _run<NotebookDocDto>('Reading the saved notebook…', () => engine.notebookOpen(p));
      if (_disposed || s != _session) {
        return;
      }
      if (d == null) {
        _scheduleSave(retryDelay);
      } else if (_locked) {
        _reread = d;
      } else {
        _replaceWith(d);
      }
    } finally {
      _resolving = false;
      _discarding = false;
      _notify();
    }
  }

  /// Save over what something else wrote; the engine first copies that
  /// version to `notebooks/.history`. Whatever waited to leave then goes on.
  Future<void> overwriteFile() async {
    if (path == null || !conflict || !canResolve || _locked) {
      return;
    }
    _resolving = true;
    _notify();
    final s = _session;
    try {
      while (_save != null) {
        // Another save may start as soon as one ends; they never overlap.
        await _save;
      }
      if (_disposed || s != _session || _locked || !conflict) {
        return;
      }
      if (await _startSave(overwrite: true) && s == _session && _ask != null) {
        _answer(_Leave.retry);
      }
    } finally {
      _resolving = false;
      _notify();
    }
  }

  void _leaveWithoutSaving() {
    _setAside = true;
    dirty = false;
    if (conflict) {
      // Found again by the next save, if the project stays open after all.
      conflict = false;
      saveError = null;
    }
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
          _copyLeft(made.path);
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
        _copyLeft(made.path);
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
        conflict = false;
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

  /// The notebook was saved after all, and left, while its copy was written.
  void _copyLeft(String copy) {
    if (!_disposed) {
      app.notify('The notebook itself could be saved after all. A copy, "$copy", may also be in the project.');
      if (hasProject) {
        unawaited(_refreshList());
      }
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
    if (p == null || _trusting) {
      return;
    }
    _trusting = true;
    try {
      await _trust(p);
    } finally {
      _trusting = false;
    }
  }

  Future<void> _trust(String p) async {
    _saveTimer?.cancel();
    if (!await _settle() || path != p) {
      return;
    }
    final s = _session;
    // Nobody reviewed these.
    final unread = <NbCell>{for (final d in _deleted) d.cell};
    var changed = false;
    final ok = await _runOk('Trusting…', () async {
      try {
        await engine.notebookTrust(_doc());
      } catch (e) {
        // The engine's words; it has no other sign for this.
        changed = describeError(e).contains('changed on disk');
        rethrow;
      }
    }, done: 'This notebook may now run');
    if (changed && s == _session) {
      // Offers to open it again, which is what has to happen.
      conflict = true;
      _notify();
    }
    // The engine trusted the file because its code is the one shown, so the
    // fingerprint stays. The file is not read again: outputs or text that
    // something else wrote would then count as seen, and a save would
    // replace them unasked (HDS-153).
    if (ok && s == _session) {
      trusted = true;
      _forgetDeleted(unread);
      _notify();
    }
  }

  // ---- editing ------------------------------------------------------------------------

  void select(String id) {
    if (selectedId != id) {
      cell(selectedId ?? '')?.previewed = false;
      selectedId = id;
    }
    _notify();
  }

  /// Select a cell and put the keyboard focus in its editor.
  void focusCell(String id) {
    final c = cell(id);
    if (!_locked && c != null) {
      c.previewed = false;
      _focus = (id: id, outside: false);
      select(id);
    }
  }

  /// Select a cell and put the keyboard focus on it but not in its editor,
  /// where keys are commands. A note is shown as it reads.
  void focusOutside(String id) {
    final c = cell(id);
    if (!_locked && c != null) {
      c.previewed = c.type == 'markdown' && c.source.isNotEmpty;
      _focus = (id: id, outside: true);
      select(id);
    }
  }

  /// Shows a selected Markdown cell as it reads, or its editor again.
  void preview(String id, {required bool on}) {
    final c = cell(id);
    if (c == null || _locked) {
      return;
    }
    if (!on) {
      focusCell(id);
      return;
    }
    select(id);
    c.previewed = true;
    _focus = (id: id, outside: true);
    _notify();
  }

  /// Collapses or expands a cell's code or outputs.
  void hide(String id, {bool? code, bool? outputs}) {
    final c = cell(id);
    if (!_locked && c != null && c.hide(code: code, outputs: outputs)) {
      _markDirty();
      _notify();
    }
  }

  void setSource(String id, String text) => cell(id)?.source = text;

  void _onText(NbCell c) {
    final first = !dirty;
    _markDirty();
    textRevision.value++;
    c.touch();
    if (first) {
      // The save state changes once; further typing concerns only the cell.
      _notify();
    }
  }

  /// A new cell of [type] after the selected one (or at the end), or
  /// [after] or [before] another one.
  String addCell(String type, {String? after, String? before}) {
    final anchor = after ?? selectedId;
    final at = before != null
        ? cells.indexWhere((NbCell c) => c.id == before)
        : anchor == null
        ? cells.length
        : cells.indexWhere((NbCell c) => c.id == anchor) + 1;
    final c = _own(NbCell(id: _newCellId(), type: type, source: '', metadataJson: type == 'sql' ? '{"hds":{"language":"sql"}}' : '{}'));
    cells.insert(at < 0 || (at == 0 && before == null) ? cells.length : at, c);
    selectedId = c.id;
    _edited();
    return c.id;
  }

  /// Deletes a cell. One that holds something can be brought back with
  /// [undoDelete], as long as the notebook is open.
  void deleteCell(String id) {
    final i = cells.indexWhere((NbCell c) => c.id == id);
    if (_locked || i < 0 || cells[i].running) {
      return;
    }
    final c = cells.removeAt(i);
    c.queued = false;
    _queue.remove(id);
    if (c.source.trim().isEmpty && c.outputs.isEmpty) {
      c.dispose();
    } else {
      c.onEdited = null;
      _deleted.add((cell: c, index: i, before: i == 0 ? null : cells[i - 1].id, after: i < cells.length ? cells[i].id : null));
      if (_deleted.length > maxDeleted) {
        _deleted.removeAt(0).cell.dispose();
      }
      _deletedShown = true;
    }
    if (selectedId == id) {
      selectedId = cells.isEmpty ? null : cells[i.clamp(0, cells.length - 1)].id;
    }
    _edited();
  }

  /// Brings back the cell that was deleted last, with its outputs. Not while
  /// the notebook is being trusted: nobody read that cell.
  void undoDelete() {
    if (_locked || _trusting || _deleted.isEmpty) {
      return;
    }
    final d = _deleted.removeLast();
    final before = cells.indexWhere((NbCell c) => c.id == d.before);
    final after = cells.indexWhere((NbCell c) => c.id == d.after);
    cells.insert(
      before >= 0
          ? before + 1
          : after >= 0
          ? after
          : min(d.index, cells.length),
      // What find marked in it may be over.
      _own(d.cell)..code.setMatches(const <TextRange>[]),
    );
    _edited();
    focusOutside(d.cell.id);
  }

  /// Do not say any more that cells were deleted. They can still be brought back.
  void dismissDeleted() {
    _deletedShown = false;
    _notify();
  }

  /// Gives up the deleted cells, or only those in [only].
  void _forgetDeleted([Set<NbCell>? only]) {
    _deleted.removeWhere((_Deleted d) {
      final gone = only == null || only.contains(d.cell);
      if (gone) {
        d.cell.dispose();
      }
      return gone;
    });
    _deletedShown = _deletedShown && _deleted.isNotEmpty;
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
    c
      ..type = type
      ..previewed = false
      .._followType();
    if (!c.runs) {
      c.queued = false;
      _queue.remove(id);
    }
    _edited();
  }

  void clearOutput(String id) {
    final c = cell(id);
    if (c != null && !c.running && !c.queued) {
      c.clearRun();
      _edited();
    }
  }

  void clearOutputs() {
    for (final c in cells) {
      c.clearRun();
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
    _kernelStops++;
    kernel = null;
    kernelState = KernelState.none;
    _asked = null;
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
    if (_restarting case final r?) {
      final s = _session;
      await r;
      if (_disposed || s != _session) {
        return false;
      }
    }
    if (kernel != null && kernelState != KernelState.dead) {
      return true;
    }
    final p = path;
    if (p == null) {
      return false;
    }
    final s = _session;
    if (kernel != null) {
      // Dead: a fresh one takes its place.
      await _stopKernel();
      if (_disposed || s != _session) {
        return false;
      }
    }
    final stops = _kernelStops;
    kernelState = KernelState.starting;
    _notify();
    try {
      final k = await engine.kernelStart(p, environment: environment);
      if (_disposed || s != _session || stops != _kernelStops) {
        await engine.kernelShutdown(k.id);
        return false;
      }
      kernel = k;
      _kernelRun++;
      kernelState = KernelState.idle;
      _notify();
      return true;
    } catch (e) {
      if (s != _session || stops != _kernelStops) {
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

  /// Whether a cell above [id] runs.
  bool runsAbove(String id) => cells.takeWhile((NbCell c) => c.id != id).any((NbCell c) => c.runs);

  /// Whether [id] or a cell below it runs.
  bool runsBelow(String id) => cells.skipWhile((NbCell c) => c.id != id).any((NbCell c) => c.runs);

  /// Run every cell above [id], in order.
  Future<void> runAbove(String id) => _enqueue(<String>[
    for (final c in cells.takeWhile((NbCell c) => c.id != id))
      if (c.runs) c.id,
  ]);

  /// Run [id] and every cell below it, in order.
  Future<void> runBelow(String id) => _enqueue(<String>[
    for (final c in cells.skipWhile((NbCell c) => c.id != id))
      if (c.runs) c.id,
  ]);

  /// Run every cell in a kernel without variables of earlier runs. A cell
  /// that runs now is stopped.
  Future<void> restartAndRunAll() async {
    final s = _session;
    if (!trusted || _locked) {
      return runAll(); // says why not
    }
    if (runningSql) {
      await interrupt();
      if (_disposed || s != _session) {
        return;
      }
    }
    var drops = _drops;
    if (kernel != null && kernelState != KernelState.dead) {
      _runAllNext = true;
      try {
        final restarted = restart();
        drops = _drops;
        if (!await restarted) {
          return;
        }
      } finally {
        _runAllNext = false;
        _notify();
      }
    }
    // The stopped cell is still to say how it ended.
    await _drained;
    if (!_disposed && s == _session && !_locked && drops == _drops) {
      await runAll();
    }
  }

  /// Run the selected cell, if it runs, and go on writing in the next one;
  /// after the last cell, or to [insert] one, that is a new Python cell, as
  /// in Jupyter.
  Future<void> runSelectedAndAdvance({bool insert = false}) async {
    final id = selectedId;
    final c = id == null ? null : cell(id);
    if (c == null || _locked) {
      return;
    }
    if (!c.runs || trusted) {
      final next = cells.indexOf(c) + 1;
      focusCell(!insert && next < cells.length ? cells[next].id : addCell('code', after: c.id));
    }
    if (c.runs) {
      await runCell(c.id);
    }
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
    _drops++;
    for (final id in _queue) {
      cell(id)?.queued = false;
    }
    _queue.clear();
  }

  Future<void> _drain() async {
    if (!_draining) {
      await (_drained = _work());
    }
  }

  Future<void> _work() async {
    _draining = true;
    try {
      while (_queue.isNotEmpty && !_disposed) {
        final c = cell(_queue.removeAt(0));
        if (c == null) {
          continue;
        }
        c.queued = false;
        final s = _session;
        final drops = _drops;
        // Stop has emptied the queue already: what is in it now was asked for since.
        if (!await _execute(c) && s == _session && drops == _drops) {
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
    final drops = _drops;
    if (dirty) {
      await save();
    }
    if (gone() || _locked || !trusted || drops != _drops) {
      return false;
    }
    if (!identical(cell(c.id), c) || !c.runs) {
      // Deleted, or made a note, while the notebook was saved.
      return true;
    }
    final undo = c.keepRun();
    var ran = false;
    // Whether the cell got as far as to touch its last result.
    var begun = true;
    c.running = true;
    c.status = null;
    if (c.type == 'sql') {
      c.runningSince = clock();
    }
    _notify();
    try {
      if (c.type == 'sql') {
        final source = c.source;
        _sqlWarehouse = warehouse;
        final r = await engine.notebookRunSql(path!, warehouse, source);
        if (gone()) {
          return false;
        }
        c.readOutputs(r.outputsJson);
        c.executionCount = null;
        c.kernelRun = null;
        c.status = r.ok ? 'ok' : 'error';
        c.elapsedMs = r.elapsedMs;
        c.recordRun(source, hash: _sqlHash(c.outputs));
        return r.ok;
      }
      if (!await _ensureKernel() || gone() || drops != _drops) {
        begun = false;
        if (!gone()) {
          undo();
        }
        return false;
      }
      final k = kernel!;
      final kernelRun = _kernelRun;
      final source = c.source;
      kernelState = KernelState.busy;
      c.clearRun();
      c.runningSince = clock();
      _notify();
      var ok = false;
      await for (final ev in engine.kernelExecute(k.id, source, warehouse: warehouse, paramsJson: parametersJson)) {
        if (gone()) {
          return false;
        }
        ran = true;
        switch (ev.kind) {
          case 'outputs':
            c.readOutputs(ev.outputsJson);
            c.touch();
            continue;
          case 'input':
            _asked = (cellId: c.id, prompt: ev.prompt ?? '', password: ev.password);
          case 'done':
            _asked = null;
            c.readOutputs(ev.outputsJson);
            c.executionCount = ev.executionCount;
            c.elapsedMs = ev.elapsedMs;
            c.status = ev.status;
            c.kernelRun = kernelRun;
            c.recordRun(source, hash: ev.sourceHash);
            ok = ev.status == 'ok';
            try {
              final o = jsonDecode(ev.runOutputsJson ?? '{}');
              if (o is Map && o.isNotEmpty) {
                runOutputs = o.cast<String, Object?>();
              }
            } on FormatException {
              // Not produced by the bridge; ignored.
            }
            // A kernel that was shut down on purpose is not reported.
            if (ev.message != null && identical(kernel, k)) {
              kernelState = KernelState.dead;
              app.notify(ev.message!, isError: true);
            }
        }
        _notify();
      }
      if (gone()) {
        return false;
      }
      if (!ran) {
        // The stream ended without a word from the engine.
        undo();
        app.notify('The cell was not run.', isError: true);
      }
      return ok;
    } catch (e) {
      if (gone()) {
        return false;
      }
      if (ran) {
        c.status = 'error';
      } else {
        // Refused: the last result stands.
        undo();
      }
      app.notify(ran ? describeError(e) : 'The cell was not run: ${describeError(e)}', isError: true);
      return false;
    } finally {
      c.running = false;
      c.runningSince = null;
      if (!gone()) {
        if (kernelState == KernelState.busy) {
          kernelState = KernelState.idle;
        }
        if (begun) {
          _markDirty();
        }
      }
      _notify();
    }
  }

  /// The hash the engine leaves in a SQL result; an error has none.
  static String? _sqlHash(List<Map<String, Object?>> outputs) => switch (outputs.firstOrNull) {
    {'metadata': {'hds': {'source_sha256': final String h}}} => h,
    _ => null,
  };

  Future<void> replyInput(String value) async {
    final k = kernel;
    if (k == null || pendingInput == null) {
      return;
    }
    _asked = null;
    _notify();
    try {
      await engine.kernelInputReply(k.id, value);
    } catch (e) {
      app.notify(describeError(e), isError: true);
    }
  }

  /// Stop the running cell and drop the queued ones.
  Future<void> interrupt() async {
    final k = kernel;
    _clearQueue();
    if (runningSql) {
      final w = _sqlWarehouse;
      _notify();
      if (w != null) {
        try {
          await engine.notebookCancelSql(w);
        } catch (e) {
          app.notify(describeError(e), isError: true);
        }
      }
      return;
    }
    // Nothing runs while the notebook is saved before a cell or the kernel starts.
    if (k == null || kernelState == KernelState.starting || interruptUnsupported || _runningCell == null) {
      _notify();
      return;
    }
    _asked = null;
    _notify();
    try {
      await engine.kernelInterrupt(k.id);
    } catch (e) {
      app.notify(describeError(e), isError: true);
    }
  }

  /// Restart the kernel: every variable is lost. True when it runs again.
  Future<bool> restart() async {
    final k = kernel;
    if (k == null) {
      return false;
    }
    _clearQueue();
    _asked = null;
    kernelState = KernelState.starting;
    _notify();
    final done = Completer<void>();
    _restarting = done.future;
    try {
      final fresh = await engine.kernelRestart(k.id);
      if (_disposed || !identical(kernel, k)) {
        // Shut down, or its notebook left, meanwhile.
        await engine.kernelShutdown(fresh.id);
        return false;
      }
      kernel = fresh;
      _kernelRun++;
      kernelState = KernelState.idle;
      app.notify('Kernel restarted');
      return true;
    } catch (e) {
      if (!_disposed && identical(kernel, k)) {
        kernelState = KernelState.dead;
        app.notify(describeError(e), isError: true);
      }
      return false;
    } finally {
      if (identical(_restarting, done.future)) {
        _restarting = null;
      }
      done.complete();
      _notify();
    }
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
    app.removeDocument(_document);
    app.removeListener(_onApp);
    // The last chance for edits: the write is handed to the engine at once,
    // or follows the one still running.
    unawaited(_saveAll());
    _answer(_Leave.stay);
    _forgetDeleted();
    for (final c in cells) {
      c.dispose();
    }
    textRevision.dispose();
    final k = kernel;
    if (k != null) {
      unawaited(engine.kernelShutdown(k.id).catchError((Object _) {}));
    }
    super.dispose();
  }
}
