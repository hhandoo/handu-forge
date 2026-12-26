import 'dart:async';
import 'dart:convert';

import 'package:data_grid/data_grid.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/document_saver.dart';
import '../engine/engine.dart';
import '../explorer/explorer_tabs.dart' show ExportCancelled;
import 'recipe_doc.dart';

/// Rows offered for previews. Previews read at most this many rows of the
/// selected step's output, with the same query as a full run.
const List<int> prepPreviewLimits = <int>[100, 1000, 10000];

/// Session ids for Data Preparation's DuckDB sessions, apart from the Data
/// Explorer consoles' (from 1) and SQL Studio's (from 2^20).
const int _sessionBase = 1 << 21;

/// Data Preparation state: the project's recipes, the open recipe, the
/// selected step, undo history, the engine's check of every step and a
/// bounded preview of the selected step's output.
///
/// Edits change [recipe] in memory, record an undo snapshot, schedule a
/// save into the project ([autosaveDelay]) and a new check and preview
/// ([refreshDelay]). The project is saved before it is closed or switched. A
/// recipe that cannot be saved stays open, and the project with it, until a
/// save works or the edits are given up ([discardAndClose]). While the engine
/// changes the project the recipe cannot be edited ([locked]).
class PrepController extends ChangeNotifier {
  PrepController(
    this.engine,
    this.app, {
    this.autosaveDelay = const Duration(milliseconds: 800),
    this.refreshDelay = const Duration(milliseconds: 300),
  }) {
    app.addBeforeProjectChange(_beforeProjectChange);
    app.addDocument(_document);
    app.addListener(_onApp);
    _projectPath = app.project?.path;
  }

  final Engine engine;
  final AppController app;
  final Duration autosaveDelay;
  final Duration refreshDelay;

  static const int maxUndo = 200;

  List<RecipeSummaryDto> recipes = <RecipeSummaryDto>[];
  bool loadingList = false;
  bool listLoaded = false;

  RecipeDoc? recipe;

  /// The step whose output is shown: -1 is the source.
  int selected = -1;

  /// The state after the source (index 0) and after each step (index i + 1).
  List<PrepStepStateDto> states = <PrepStepStateDto>[];
  bool analyzing = false;

  SqlResultDto? preview;
  PagedGridSource? previewSource;
  bool previewLoading = false;
  String? previewError;
  int previewLimit = 1000;

  /// All rows after the selected step, once counted.
  int? rowCount;
  bool counting = false;
  bool running = false;

  bool busy = false;

  /// Database tables (or changed sheets) are being read again.
  bool readingSources = false;

  final List<String> _undo = <String>[];
  final List<String> _redo = <String>[];
  late final DocumentSaver _saver = DocumentSaver(
    delay: autosaveDelay,
    current: () => hasProject ? recipe?.toJson() : null,
    write: engine.saveRecipe,
    onError: (String why) {
      if (!_disposed) {
        app.notify('Could not save the recipe: $why', isError: true);
      }
    },
    changed: _notify,
  );
  String? _projectPath;
  int _listSeq = 0;
  Timer? _refreshTimer;
  int _analyzeSeq = 0;
  int _previewSeq = 0;
  int _opened = 0;
  int? _session;
  bool _runCancelled = false;
  bool _disposed = false;
  final Map<String, Future<List<PrepColumnDto>>> _sourceColumns = <String, Future<List<PrepColumnDto>>>{};

  bool get hasProject => app.project != null;
  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;
  bool get dirty => _saver.dirty;
  bool get saving => _saver.saving;

  /// Why the open recipe is not saved, after a save that failed.
  String? get saveError => _saver.error;

  /// Whether edits are refused because the engine is changing the project.
  bool get locked => app.changingProject;

  /// Whether the open recipe reads a database table.
  bool get readsTables {
    final r = recipe;
    return r != null && <Map<String, Object?>>[r.input, ...r.sources].any(isTableSource);
  }

  /// The session previews and runs of the open recipe use.
  int? get session => _session;

  /// Columns a step reads: the output of the step before it.
  List<PrepColumnDto> inputColumns(int step) => step >= 0 && step < states.length ? states[step].columns : const <PrepColumnDto>[];

  /// The check of the source (-1) or of step [step].
  PrepStepStateDto? stateOf(int step) => step + 1 >= 0 && step + 1 < states.length ? states[step + 1] : null;

  /// The first step the engine refused, or null.
  int? get firstError {
    for (var i = 1; i < states.length; i++) {
      if (states[i].error != null && !states[i].blocked) {
        return i - 1;
      }
    }
    return null;
  }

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
      recipes = <RecipeSummaryDto>[];
      _notify();
      if (path != null) {
        unawaited(refresh());
      }
    }
  }

  void _reset() {
    _refreshTimer?.cancel();
    _analyzeSeq++;
    _previewSeq++;
    final s = _session;
    _session = null;
    if (s != null) {
      unawaited(engine.closeSqlSession(s).catchError((Object _) {}));
    }
    recipe = null;
    selected = -1;
    states = <PrepStepStateDto>[];
    analyzing = false;
    _clearPreview();
    _undo.clear();
    _redo.clear();
    _saver.opened(null);
    _sourceColumns.clear();
  }

  void _clearPreview() {
    previewSource?.dispose();
    previewSource = null;
    preview = null;
    previewLoading = false;
    previewError = null;
    rowCount = null;
    counting = false;
  }

  Future<void> _beforeProjectChange() async {
    if (!await flush()) {
      // What can be done about it is on the page.
      app
        ..setWorkspace(Workspace.prep)
        ..notify('The project stays open: the recipe "${recipe?.name}" is not saved.', isError: true);
      throw const ProjectChangeCancelled();
    }
  }

  late final OpenDocument _document = OpenDocument(save: _saveForCopy, read: _read, reload: _reload);

  Future<String?> _saveForCopy() async {
    return await flush() ? null : 'the recipe "${recipe?.name}"';
  }

  Future<String?> _read() async => recipe == null ? null : await engine.loadRecipe(recipe!.id);

  /// Something else, such as a pull, changed the project's files. The page
  /// shows what the file holds now, and closes the recipe if it is gone. When
  /// the file is the same, the steps for undo stay.
  Future<void> _reload(String? before) async {
    if (recipe case final open?) {
      try {
        final text = await engine.loadRecipe(open.id);
        final doc = RecipeDoc.fromJson(text);
        if (text != before && doc.toJson() != _saver.saved) {
          _open(doc);
          app.notify('The recipe "${doc.name}" was changed on disk and is shown as it is there now.');
        }
      } catch (e) {
        _reset();
        _notify();
        app.notify('The recipe "${open.name}" was closed: its file cannot be read any more. ${describeError(e)}', isError: true);
      }
    }
    unawaited(refresh());
  }

  // ---- recipe list ------------------------------------------------------------------------

  Future<void> refresh() async {
    final seq = ++_listSeq;
    if (!hasProject) {
      recipes = <RecipeSummaryDto>[];
      listLoaded = true;
      _notify();
      return;
    }
    loadingList = true;
    _notify();
    try {
      final found = await engine.listRecipes();
      if (seq == _listSeq) {
        recipes = found;
      }
    } catch (e) {
      if (seq == _listSeq) {
        app.notify('Could not list recipes: ${describeError(e)}', isError: true);
      }
    } finally {
      if (seq == _listSeq) {
        loadingList = false;
        listLoaded = true;
        _notify();
      }
    }
  }

  /// A new recipe that reads [sourceJson] (from [Engine.newRecipeSource] or
  /// [Engine.newRecipeTableSource]), in [project], where it was asked for; by
  /// default the open one.
  Future<bool> create(String name, String sourceJson, {String? project}) => _run(() async {
    await _openInstead(() => engine.createRecipe(name, sourceJson), project: project);
    await refresh();
  });

  Future<bool> open(String id) => _run(() => _openInstead(() => engine.loadRecipe(id)));

  /// Another recipe may only take the place of a saved one.
  Future<void> _saveOpen(String? project) async {
    if (!await flush()) {
      throw Exception('"${recipe?.name}" is not saved, so it stays open.');
    }
    _checkProject(project);
  }

  /// What was asked for in one project must not happen in the next.
  void _checkProject(String? project) {
    if (locked || project != _projectPath) {
      throw Exception('The project changed meanwhile, so the recipe was left as it was.');
    }
  }

  /// Show the recipe [read] returns in place of the open one, if [project] (by
  /// default the open one) stays open until then.
  Future<void> _openInstead(Future<String> Function() read, {String? project}) async {
    final from = project ?? _projectPath;
    await _saveOpen(from);
    var files = app.filesVersion;
    var doc = RecipeDoc.fromJson(await read());
    // The open recipe could still be edited while the engine worked.
    await _saveOpen(from);
    while (files != app.filesVersion) {
      // What was read may be older than the file is now.
      files = app.filesVersion;
      doc = RecipeDoc.fromJson(await engine.loadRecipe(doc.id));
      await _saveOpen(from);
    }
    _open(doc);
  }

  void _open(RecipeDoc doc) {
    _reset();
    recipe = doc;
    _saver.opened(doc.toJson());
    _session = _sessionBase + ++_opened;
    selected = doc.steps.isEmpty ? -1 : doc.steps.length - 1;
    _notify();
    _scheduleRefresh(immediate: true);
  }

  /// Save pending edits, release the recipe's session and return to the list.
  /// A recipe that cannot be saved stays open.
  Future<void> close() async {
    if (await closeAll()) {
      await refresh();
    }
  }

  /// Give up the unsaved edits and return to the list; callers confirm first.
  /// The file keeps what was saved last.
  Future<void> discardAndClose() async {
    await _saver.exclusive(() async => _reset());
    _notify();
    await refresh();
  }

  /// Save pending edits and release the session (before the app exits). False
  /// when the recipe cannot be saved; it then stays open.
  Future<bool> closeAll() async {
    if (!await flush()) {
      return false;
    }
    _reset();
    _notify();
    return true;
  }

  /// Move the recipe's file into the project's history; callers confirm first.
  /// It was asked for in [project], by default the open one.
  Future<bool> delete(String id, {String? project}) => _run(() async {
    final from = project ?? _projectPath;
    // The copy in the history is the file, so it must hold the last edits.
    if (recipe?.id == id && !await flush()) {
      throw Exception('"${recipe?.name}" is not saved, so it was not deleted: the copy in the history would lack your changes.');
    }
    await _saver.exclusive(() async {
      _checkProject(from);
      await engine.deleteRecipe(id);
      if (recipe?.id == id) {
        _reset();
      }
    });
    app.notify('Recipe deleted. A copy was kept in the project history.');
    await refresh();
  });

  /// Copy the recipe file at [path] into [project], where it was asked for (by
  /// default the open one), and open it.
  Future<bool> importFile(String path, {String? project}) => _run(() async {
    await _openInstead(() => engine.importRecipeFile(path), project: project);
    await refresh();
  });

  Future<bool> exportFile(String path) => _run(() async {
    final r = recipe;
    if (r != null) {
      await engine.exportRecipeFile(r.toJson(), path);
      app.notify('Exported "${r.name}" to $path');
    }
  });

  // ---- editing ----------------------------------------------------------------------------

  /// Apply [change] to the open recipe as one undoable step. A change that
  /// leaves the recipe as it was records nothing.
  void edit(void Function(RecipeDoc r) change) {
    final r = recipe;
    if (r == null || locked) {
      return;
    }
    final before = r.toJson();
    change(r);
    if (r.toJson() == before) {
      return;
    }
    _undo.add(before);
    if (_undo.length > maxUndo) {
      _undo.removeAt(0);
    }
    _redo.clear();
    _changed();
  }

  void _changed() {
    final r = recipe;
    if (r != null) {
      selected = selected.clamp(-1, r.steps.length - 1);
    }
    rowCount = null;
    _notify();
    _saver.schedule();
    _scheduleRefresh();
  }

  void undo() => _travel(_undo, _redo);

  void redo() => _travel(_redo, _undo);

  void _travel(List<String> from, List<String> to) {
    final r = recipe;
    if (r == null || from.isEmpty || locked) {
      return;
    }
    to.add(r.toJson());
    recipe = RecipeDoc.fromJson(from.removeLast());
    _changed();
  }

  /// Show the output of step [step] (-1: the source).
  void select(int step) {
    final r = recipe;
    if (r == null || step == selected || step < -1 || step >= r.steps.length) {
      return;
    }
    selected = step;
    rowCount = null;
    _notify();
    unawaited(_loadPreview());
  }

  /// Insert a new [op] step after the selected one and select it.
  void addStep(String op) {
    edit((RecipeDoc r) {
      final at = selected + 1;
      r.steps.insert(at, newStep(op, r.freshStepId()));
      selected = at;
    });
  }

  /// Set [key] of step [index] (or, with [item], of entry [item] of the
  /// list [list]) to [value].
  void setParam(int index, String key, Object? value, {String? list, int? item}) {
    edit((RecipeDoc r) {
      if (index < 0 || index >= r.steps.length) {
        return;
      }
      final step = r.steps[index];
      if (list != null && item != null) {
        final entries = (step[list] as List<Object?>?)?.cast<Map<String, Object?>>();
        if (entries == null || item < 0 || item >= entries.length) {
          return;
        }
        entries[item][key] = value;
      } else {
        step[key] = value;
        specFor(step['op'] as String?)?.onChange?.call(step, key);
      }
    });
  }

  void addItem(int index, String list) {
    edit((RecipeDoc r) {
      final step = r.steps[index];
      final field = specFor(step['op'] as String?)?.fields.where((FieldSpec f) => f.key == list).firstOrNull;
      final fresh = field?.newItem;
      if (fresh != null) {
        final entries = step[list] as List<Object?>? ?? <Object?>[];
        step[list] = entries;
        entries.add(fresh());
      }
    });
  }

  void removeItem(int index, String list, int item) {
    edit((RecipeDoc r) {
      final entries = r.steps[index][list] as List<Object?>?;
      if (entries != null && item >= 0 && item < entries.length) {
        entries.removeAt(item);
      }
    });
  }

  void toggleStep(int index) {
    edit((RecipeDoc r) {
      final s = r.steps[index];
      s['enabled'] = s['enabled'] == false;
    });
  }

  void removeStep(int index) {
    edit((RecipeDoc r) {
      if (index < 0 || index >= r.steps.length) {
        return;
      }
      r.steps.removeAt(index);
      _dropUnusedSources(r);
      if (selected >= index) {
        selected--;
      }
    });
  }

  void duplicateStep(int index) {
    edit((RecipeDoc r) {
      final copy = RecipeDoc.fromJson(r.toJson()).steps[index]..['id'] = r.freshStepId();
      r.steps.insert(index + 1, copy);
      selected = index + 1;
    });
  }

  /// Move step [index] by [delta] places; the selection follows it.
  void moveStep(int index, int delta) {
    edit((RecipeDoc r) {
      final j = index + delta;
      if (index < 0 || index >= r.steps.length || j < 0 || j >= r.steps.length) {
        return;
      }
      final s = r.steps.removeAt(index);
      r.steps.insert(j, s);
      if (selected == index) {
        selected = j;
      }
    });
  }

  void rename(String name) {
    final n = name.trim();
    if (n.isNotEmpty) {
      edit((RecipeDoc r) => r.name = n);
    }
  }

  void _dropUnusedSources(RecipeDoc r) {
    final unused = r.unusedSources().toSet();
    r.sources.removeWhere((Map<String, Object?> s) => unused.contains(s['id']));
  }

  /// Add [sourceJson] (from [Engine.newRecipeSource] or
  /// [Engine.newRecipeTableSource]) as a source for join and union steps and
  /// return its id. An existing source that reads the same file, sheet or
  /// table is reused.
  String? addSource(String sourceJson) {
    final r = recipe;
    if (r == null || locked) {
      return null;
    }
    try {
      final source = jsonDecode(sourceJson) as Map<String, Object?>;
      final key = sourceKey(source);
      final existing = r.sources.where((Map<String, Object?> s) => sourceKey(s) == key).firstOrNull;
      if (existing != null) {
        return existing['id']! as String;
      }
      edit((RecipeDoc doc) => doc.sources.add(source));
      return source['id']! as String;
    } catch (e) {
      app.notify(describeError(e), isError: true);
      return null;
    }
  }

  /// The columns of source [id] (for join keys).
  Future<List<PrepColumnDto>> sourceColumns(String id) {
    final r = recipe;
    final s = _session;
    final src = r?.source(id);
    if (r == null || s == null || src == null) {
      return Future<List<PrepColumnDto>>.value(const <PrepColumnDto>[]);
    }
    final key = sourceKey(src);
    return _sourceColumns[key] ??= () async {
      final probe = r.copy();
      probe.input
        ..clear()
        ..addAll(src);
      probe.steps.clear();
      probe.sources.clear();
      try {
        final states = await engine.prepAnalyze(s, probe.toJson());
        return states.isEmpty ? const <PrepColumnDto>[] : states.first.columns;
      } catch (e) {
        unawaited(_sourceColumns.remove(key));
        return const <PrepColumnDto>[];
      }
    }();
  }

  // ---- checking and previews --------------------------------------------------------------

  void _scheduleRefresh({bool immediate = false}) {
    _refreshTimer?.cancel();
    _refreshTimer = Timer(immediate ? Duration.zero : refreshDelay, () => unawaited(_refresh()));
  }

  /// Check every step, then preview the selected one.
  Future<void> _refresh() async {
    final r = recipe;
    final s = _session;
    if (r == null || s == null) {
      return;
    }
    final seq = ++_analyzeSeq;
    final json = r.toJson();
    analyzing = true;
    _notify();
    try {
      final result = await engine.prepAnalyze(s, json);
      if (seq != _analyzeSeq || _disposed) {
        return;
      }
      states = result;
    } catch (e) {
      if (seq != _analyzeSeq || _disposed) {
        return;
      }
      states = <PrepStepStateDto>[];
      app.notify('Could not check the recipe: ${describeError(e)}', isError: true);
    } finally {
      if (seq == _analyzeSeq) {
        analyzing = false;
        _notify();
      }
    }
    if (seq == _analyzeSeq && !_disposed) {
      await _loadPreview();
    }
  }

  Future<void> setPreviewLimit(int limit) async {
    if (limit == previewLimit) {
      return;
    }
    previewLimit = limit;
    _notify();
    await _loadPreview();
  }

  /// Read the first [previewLimit] rows after the selected step.
  Future<void> _loadPreview() async {
    final r = recipe;
    final s = _session;
    if (r == null || s == null) {
      return;
    }
    final seq = ++_previewSeq;
    final step = selected;
    final state = stateOf(step);
    if (state != null && (state.error != null || state.blocked)) {
      _clearPreview();
      previewError = state.blocked ? 'An earlier step has a problem; fix it to see this step.' : state.error;
      _notify();
      return;
    }
    previewLoading = true;
    previewError = null;
    _notify();
    try {
      final out = await engine.prepPreview(s, r.toJson(), step, previewLimit);
      if (seq != _previewSeq || _disposed) {
        return;
      }
      _clearPreview();
      if (out.cancelled) {
        previewError = 'The preview was stopped.';
      } else {
        preview = out;
        final rows = out.result.rows;
        previewSource = PagedGridSource(
          columns: <GridColumn>[for (final c in out.result.columns) GridColumn(name: c.name, dataType: c.dataType)],
          rowCount: rows.length,
          // Previews are bounded by the preview limit; pages come from memory.
          loader: (int offset, int limit) async => GridPage(
            offset: offset,
            rows: rows.sublist(offset.clamp(0, rows.length), (offset + limit).clamp(0, rows.length)),
            totalRows: rows.length,
          ),
        );
      }
    } catch (e) {
      if (seq != _previewSeq || _disposed) {
        return;
      }
      _clearPreview();
      previewError = describeError(e);
    } finally {
      if (seq == _previewSeq && !_disposed) {
        previewLoading = false;
        _notify();
      }
    }
  }

  /// Read the preview again (after the source file changed, say).
  Future<void> reload() async {
    _sourceColumns.clear();
    _refreshTimer?.cancel();
    await _refresh();
  }

  /// Read the recipe's database tables again (and sheets whose file
  /// changed), then check and preview it.
  Future<void> reloadSources() async {
    final r = recipe;
    final s = _session;
    if (r == null || s == null || readingSources) {
      return;
    }
    readingSources = true;
    _notify();
    try {
      final staged = await engine.prepReloadSources(s, r.toJson());
      if (recipe == r && staged.isNotEmpty) {
        final rows = staged.fold<int>(0, (int n, StagedSourceDto t) => n + t.rows);
        app.notify('Read ${staged.length} ${staged.length == 1 ? 'source' : 'sources'} again ($rows ${rows == 1 ? 'row' : 'rows'}).');
      }
    } catch (e) {
      app.notify('Could not read the sources: ${describeError(e)}', isError: true);
    } finally {
      readingSources = false;
      _notify();
    }
    if (recipe == r) {
      await reload();
    }
  }

  /// Stop the preview, count or run in progress.
  Future<void> stop() async {
    final s = _session;
    final r = recipe;
    if (s == null) {
      return;
    }
    if (running) {
      _runCancelled = true;
    }
    // A database table may still be being read into the recipe's session.
    final connections = <String>{
      if (r != null)
        for (final src in <Map<String, Object?>>[r.input, ...r.sources])
          if (src['table'] case {'connection_id': final String id}) id,
    };
    for (final id in connections) {
      unawaited(engine.cancelConnectionWork(id).catchError((Object _) {}));
    }
    try {
      await engine.cancelSql(s);
    } catch (e) {
      app.notify('Could not stop: ${describeError(e)}', isError: true);
    }
  }

  /// Count every row after the selected step.
  Future<void> countRows() async {
    final r = recipe;
    final s = _session;
    if (r == null || s == null || counting) {
      return;
    }
    final json = r.toJson();
    final step = selected;
    counting = true;
    _notify();
    try {
      final n = await engine.prepCount(s, json, step);
      if (recipe?.toJson() == json && selected == step) {
        rowCount = n;
      }
    } catch (e) {
      app.notify('Could not count rows: ${describeError(e)}', isError: true);
    } finally {
      counting = false;
      _notify();
    }
  }

  /// The query for the recipe up to the selected step, or for all of it.
  Future<String?> sql({bool whole = false}) async {
    final r = recipe;
    if (r == null) {
      return null;
    }
    try {
      return await engine.prepSql(r.toJson(), whole ? r.steps.length : selected);
    } catch (e) {
      app.notify('Could not build the query: ${describeError(e)}', isError: true);
      return null;
    }
  }

  /// Run the whole recipe and write every row to [dest]. Throws
  /// [ExportCancelled] when the user stopped it.
  Future<ExportResultDto> runToFile(String dest, ExportFormatDto format, {required bool overwrite, bool neutraliseFormulas = true}) async {
    final r = recipe;
    final s = _session;
    if (r == null || s == null) {
      throw StateError('No recipe is open');
    }
    running = true;
    _runCancelled = false;
    _notify();
    try {
      return await engine.prepRunToFile(
        s,
        r.toJson(),
        dest: dest,
        format: format,
        overwrite: overwrite,
        neutraliseFormulas: neutraliseFormulas,
      );
    } catch (_) {
      if (_runCancelled) {
        throw const ExportCancelled();
      }
      rethrow;
    } finally {
      running = false;
      _notify();
    }
  }

  // ---- persistence ------------------------------------------------------------------------

  /// Save now until nothing is unsaved, edits made during a save included.
  /// False when a save failed. Never throws.
  Future<bool> flush() => _saver.flush();

  /// Runs [action] with [busy] set, reporting failures as notices.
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
    _refreshTimer?.cancel();
    // Best effort: what a save calls back does nothing after this.
    unawaited(_saver.flush());
    final s = _session;
    if (s != null) {
      unawaited(engine.closeSqlSession(s).catchError((Object _) {}));
    }
    previewSource?.dispose();
    super.dispose();
  }
}
