import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/document_saver.dart';
import '../engine/engine.dart';
import 'alignment.dart';
import 'model_doc.dart';
import 'model_history.dart';
import 'model_index.dart';
import 'model_routes.dart';

/// Data Modeler state: the project's models, the open model, selection,
/// undo history and the engine's validation of the current document.
///
/// Edits change [model] in memory, record an undo step and schedule a
/// save into the open project ([autosaveDelay]); the project is also saved
/// before it is closed or switched, so edits are not lost. A model that
/// cannot be saved stays open, and the project with it, until a save works or
/// the edits are given up ([discardAndClose]). While the engine changes the
/// project the model cannot be edited ([locked]).
class ModelerController extends ChangeNotifier {
  ModelerController(
    this.engine,
    this.app, {
    this.autosaveDelay = const Duration(milliseconds: 800),
    this.validateDelay = const Duration(milliseconds: 250),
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

  /// From this many tables on, a check waits longer after an edit.
  static const int _largeModel = 300;
  static const Duration _largeModelDelay = Duration(seconds: 1);

  List<ModelSummaryDto> models = <ModelSummaryDto>[];
  bool loadingList = false;
  bool listLoaded = false;

  /// The dialects the engine knows; empty until it has said so.
  List<ModelDialectDto> dialects = const <ModelDialectDto>[];

  ModelHistory? _history;
  ModelDoc? get model => _history?.doc;
  final Set<String> selectedEntities = <String>{};
  String? selectedRelationship;
  List<ModelIssueDto> get issues => _issues;
  List<ModelIssueDto> _issues = const <ModelIssueDto>[];
  Map<String, EntityIssues> _issuesOf = const <String, EntityIssues>{};
  bool busy = false;

  /// Changes while tables are dragged, for the canvas alone: the rest of the
  /// page shows nothing that moves.
  final ValueNotifier<int> moves = ValueNotifier<int>(0);
  ModelIndex? _index;

  /// The lines between the tables, kept from one frame to the next.
  final ModelRoutes routes = ModelRoutes();

  late final DocumentSaver _saver = DocumentSaver(
    delay: autosaveDelay,
    current: () => hasProject ? _history?.json : null,
    write: engine.saveModel,
    onError: (String why) {
      if (!_disposed) {
        app.notify('Could not save the data model: $why', isError: true);
      }
    },
    changed: _notify,
  );
  bool _dragging = false;
  Map<String, Offset> _dragOrigin = <String, Offset>{};
  Offset _dragTotal = Offset.zero;
  bool _alignedX = false;
  bool _alignedY = false;

  /// Alignment guides to draw while tables are being dragged.
  List<AlignmentGuide> guides = const <AlignmentGuide>[];
  String? _projectPath;
  Timer? _validateTimer;

  /// The state the engine is checking, and whether another came since.
  ModelSnapshot? _validating;
  bool _validateAgain = false;
  bool _disposed = false;

  bool get hasProject => app.project != null;
  bool get canUndo => _history?.canUndo ?? false;
  bool get canRedo => _history?.canRedo ?? false;
  bool get dirty => _saver.dirty;
  bool get saving => _saver.saving;

  /// Why the open model is not saved, after a save that failed.
  String? get saveError => _saver.error;

  /// Whether edits are refused because the engine is changing the project.
  bool get locked => app.changingProject;
  int get errorCount => issues.where((ModelIssueDto i) => i.severity == 'error').length;
  int get warningCount => issues.length - errorCount;

  /// Issues of one table; null when it has none.
  EntityIssues? issuesOf(String entityId) => _issuesOf[entityId];

  /// The tables that are being dragged.
  Iterable<String> get dragged => _dragOrigin.keys;

  /// The one of them that the pointer holds.
  String? get grabbed => _grabbed;
  String? _grabbed;

  /// The parts of the open model by id and place, as it is now.
  ModelIndex get index => _index ??= ModelIndex(model!);

  /// The state of the open model. It is the same object as long as nothing
  /// changed, and again after an undo.
  Object? get state => _history?.now;

  ModelDialectDto? dialect(String token) => dialects.where((ModelDialectDto d) => d.token == token).firstOrNull;

  EntityDoc? get selectedEntity => selectedEntities.length == 1 ? model?.entity(selectedEntities.first) : null;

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
      listLoaded = false;
      models = <ModelSummaryDto>[];
      _notify();
      if (path != null) {
        unawaited(refresh());
      }
    }
  }

  void _reset() {
    _validateTimer?.cancel();
    _history = null;
    _index = null;
    selectedEntities.clear();
    selectedRelationship = null;
    _setIssues(const <ModelIssueDto>[]);
    _stopDrag();
    _saver.opened(null);
  }

  void _setIssues(List<ModelIssueDto> found) {
    _issues = found;
    _issuesOf = issuesByEntity(found);
  }

  Future<void> _beforeProjectChange() async {
    endDrag();
    if (!await flush()) {
      // What can be done about it is on the modeler's page.
      app
        ..setWorkspace(Workspace.modeler)
        ..notify('The project stays open: the data model "${model?.name}" is not saved.', isError: true);
      throw const ProjectChangeCancelled();
    }
  }

  late final OpenDocument _document = OpenDocument(save: _saveForCopy, read: _read, reload: _reload);

  Future<String?> _saveForCopy() async {
    endDrag();
    return await flush() ? null : 'the data model "${model?.name}"';
  }

  Future<String?> _read() async => model == null ? null : await engine.loadModel(model!.id);

  /// Something else, such as a pull, changed the project's files. The page
  /// shows what the file holds now, and closes the data model if it is gone. When
  /// the file is the same, the steps for undo stay.
  Future<void> _reload(String? before) async {
    if (model case final open?) {
      try {
        final text = await engine.loadModel(open.id);
        final doc = ModelDoc.fromJson(text);
        if (text != before && ModelHistory(doc).json != _saver.saved) {
          _open(doc);
          app.notify('The data model "${doc.name}" was changed on disk and is shown as it is there now.');
        }
      } catch (e) {
        _reset();
        _notify();
        app.notify('The data model "${open.name}" was closed: its file cannot be read any more. ${describeError(e)}', isError: true);
      }
    }
    unawaited(refresh());
  }

  // ---- model list -------------------------------------------------------------

  Future<void> refresh() async {
    if (!hasProject) {
      models = <ModelSummaryDto>[];
      listLoaded = true;
      _notify();
      return;
    }
    loadingList = true;
    _notify();
    final project = _projectPath;
    try {
      if (dialects.isEmpty) {
        dialects = await engine.listModelDialects();
      }
      final found = await engine.listModels();
      if (project == _projectPath) {
        models = found;
      }
    } catch (e) {
      app.notify('Could not list data models: ${describeError(e)}', isError: true);
    } finally {
      loadingList = false;
      listLoaded = true;
      _notify();
    }
  }

  /// Make a model in [project], where it was asked for; by default the open one.
  Future<bool> create(String name, String dialect, {String? project}) => _run(() async {
    await _openInstead(() => engine.createModel(name, dialect), project: project);
    await refresh();
  });

  Future<bool> open(String id) => _run(() => _openInstead(() => engine.loadModel(id)));

  /// Another model may only take the place of a saved one, in [project].
  Future<void> _saveOpenModel(String? project) async {
    if (!await flush()) {
      throw Exception('"${model?.name}" is not saved, so it stays open.');
    }
    _checkProject(project);
  }

  /// What was asked for in one project must not happen in the next.
  void _checkProject(String? project) {
    if (locked || project != _projectPath) {
      throw Exception('The project changed meanwhile, so the data model was left as it was.');
    }
  }

  /// Show the model [read] returns in place of the open one, if [project] (by
  /// default the open one) is still open.
  Future<void> _openInstead(Future<String> Function() read, {String? project}) async {
    final from = project ?? _projectPath;
    await _saveOpenModel(from);
    var files = app.filesVersion;
    var doc = ModelDoc.fromJson(await read());
    // The open model could still be edited while the engine worked.
    await _saveOpenModel(from);
    while (files != app.filesVersion) {
      // What was read may be older than the file is now.
      files = app.filesVersion;
      doc = ModelDoc.fromJson(await engine.loadModel(doc.id));
      await _saveOpenModel(from);
    }
    _open(doc);
  }

  void _open(ModelDoc doc) {
    _reset();
    final history = _history = ModelHistory(doc);
    _saver.opened(history.json);
    _notify();
    _scheduleValidate(immediate: true);
  }

  /// Save pending edits and return to the model list. A model that cannot be
  /// saved stays open.
  Future<void> close() async {
    if (await flush()) {
      await _close();
    }
  }

  /// Give up the unsaved edits and return to the model list; callers confirm
  /// first. The file keeps what was saved last.
  Future<void> discardAndClose() async {
    await _saver.exclusive(() async => _reset());
    await _close();
  }

  Future<void> _close() async {
    _reset();
    _notify();
    await refresh();
  }

  /// Move the model's file into the project's history (it can be restored
  /// from there); callers confirm first. It was asked for in [project], by
  /// default the open one.
  Future<bool> delete(String id, {String? project}) => _run(() async {
    final from = project ?? _projectPath;
    // The copy in the history is the file, so it must hold the last edits.
    if (!await flush() && model?.id == id) {
      throw Exception('"${model?.name}" is not saved, so it was not deleted: the copy in the history would lack your changes.');
    }
    await _saver.exclusive(() async {
      _checkProject(from);
      await engine.deleteModel(id);
      if (model?.id == id) {
        _reset();
      }
    });
    app.notify('Data model deleted. A copy was kept in the project history.');
    await refresh();
  });

  /// Copy the model file at [path] into [project], where it was asked for (by
  /// default the open one), and open it. The engine
  /// checks the file before it writes, so a refused one leaves nothing behind.
  Future<bool> importFile(String path, {String? project}) => _run(() async {
    // The stored model itself, not its id; its id may differ from the file's.
    await _openInstead(() => engine.importModelFile(path), project: project);
    await refresh();
  });

  Future<bool> exportFile(String path, {bool overwrite = false}) => _run(() async {
    final m = model;
    if (m != null) {
      await engine.exportModelFile(_history!.json, path, overwrite: overwrite);
      app.notify('Exported "${m.name}" to $path');
    }
  });

  /// Import a database schema from an open connection as a new model of
  /// [project], where it was asked for; by default the open one.
  Future<ModelImportResultDto?> reverseEngineer(
    String connectionId,
    String database,
    String? schema,
    String name, {
    String? project,
  }) async {
    ModelImportResultDto? result;
    final ok = await _run(() async {
      await _openInstead(
        () async => (result = await engine.reverseEngineerModel(connectionId, database, schema, name)).modelJson,
        project: project,
      );
      await refresh();
    });
    return ok ? result : null;
  }

  /// Import the chosen [tables] of an open connection as a new model of
  /// [project], where it was asked for (by default the open one), and open it.
  /// Null when it was cancelled ([cancelImport]); nothing is saved then.
  /// Throws what went wrong. [job] is a number of [nextOperation].
  Future<ModelImportResultDto?> importTables({
    required int job,
    required String connectionId,
    required String database,
    required List<TableRefDto> tables,
    required String name,
    String? project,
    void Function(int done, int total)? onProgress,
  }) => _working(() async {
    final from = project ?? _projectPath;
    await _saveOpenModel(from);
    final files = app.filesVersion;
    final r = await _import(job, connectionId, database, tables, name, null, onProgress);
    if (r != null) {
      var doc = ModelDoc.fromJson(r.modelJson);
      await _saveOpenModel(from);
      if (files != app.filesVersion) {
        doc = ModelDoc.fromJson(await engine.loadModel(doc.id));
        await _saveOpenModel(from);
      }
      _open(doc);
      await refresh();
    }
    return r;
  });

  /// Read [tables] again for the open model. Nothing changes yet: the result
  /// says what would, and [apply] takes it over. Null when it was cancelled.
  Future<ModelImportResultDto?> readAgain({
    required int job,
    required String connectionId,
    required String database,
    required List<TableRefDto> tables,
    void Function(int done, int total)? onProgress,
  }) => _working(() async {
    final h = _history;
    return h == null ? null : _import(job, connectionId, database, tables, h.doc.name, h.json, onProgress);
  });

  final Set<int> _cancelledImports = <int>{};

  Future<ModelImportResultDto?> _import(
    int job,
    String connectionId,
    String database,
    List<TableRefDto> tables,
    String name,
    String? into,
    void Function(int done, int total)? onProgress,
  ) async {
    try {
      await for (final e in engine.importModelFromConnection(job, connectionId, database, tables, name, intoModelJson: into)) {
        if (e.result != null || e.cancelled) {
          return e.result;
        }
        onProgress?.call(e.done, e.total);
      }
    } catch (_) {
      // Stopping the query under way makes the import fail.
      if (_cancelledImports.contains(job)) {
        return null;
      }
      rethrow;
    } finally {
      _cancelledImports.remove(job);
    }
    throw Exception('The import ended without a result.');
  }

  /// End the import [job] and the query it is waiting for.
  Future<void> cancelImport(int job, String connectionId) async {
    _cancelledImports.add(job);
    try {
      await engine.cancelModelImport(job);
      await engine.cancelConnectionWork(connectionId);
    } catch (e) {
      app.notify('Could not cancel the import: ${describeError(e)}', isError: true);
    }
  }

  /// Take over what the engine made of the open model in [state], as one
  /// step. Refused when the model was edited since: the edits would be lost.
  bool apply(String modelJson, Object? state) {
    try {
      _apply(modelJson, state);
      return true;
    } catch (e) {
      app.notify(describeError(e), isError: true);
      return false;
    }
  }

  void _apply(String modelJson, Object? state) {
    // The engine worked on a copy; the model may be closed by now.
    if (model == null) {
      return;
    }
    if (locked) {
      throw Exception('The project is being changed, so the data model was left as it was.');
    }
    // A move under way is an edit too.
    endDrag();
    if (!identical(state, _history!.now)) {
      throw Exception('The data model was changed meanwhile, so the result was not used. Try again.');
    }
    _replace(ModelDoc.fromJson(modelJson));
  }

  /// The open model for another dialect, and what that changes. Nothing is
  /// changed yet ([apply]).
  Future<ConvertResultDto?> convertTo(String dialect) async {
    final h = _history;
    ConvertResultDto? result;
    if (h != null) {
      await _run(() async => result = await engine.convertModelTypes(h.json, dialect));
    }
    return result;
  }

  // ---- versions -----------------------------------------------------------------

  /// Keep a version of the open model, asked for in [project] (by default the
  /// open one).
  Future<bool> saveVersion(String label, {String? project}) => _run(() async {
    final from = project ?? _projectPath;
    final m = model;
    if (m != null) {
      await flush();
      _checkProject(from);
      await engine.saveModelVersion(_history!.json, label);
      app.notify('Saved version "$label"');
    }
  });

  /// The saved versions of the open model. Throws when they cannot be read:
  /// that is not the same as having none.
  Future<List<ModelVersionDto>> versions() async {
    final m = model;
    return m == null ? const <ModelVersionDto>[] : engine.listModelVersions(m.id);
  }

  /// Replace the open model with a saved version. The replacement can be
  /// undone and is saved like any other edit. It was asked for in [project],
  /// by default the open one.
  Future<bool> restoreVersion(String path, {String? project}) => _run(() async {
    final from = project ?? _projectPath;
    final before = state;
    final json = await engine.loadModelVersion(path);
    _checkProject(from);
    final m = model;
    if (m == null) {
      return;
    }
    if (ModelDoc.fromJson(json).id != m.id) {
      throw StateError('That version belongs to another model');
    }
    _apply(json, before);
  });

  // ---- editing ------------------------------------------------------------------

  /// Apply [change] to the open model as one undoable step. A change that
  /// leaves the model as it was records nothing, so a field that commits the
  /// same value twice (on Enter, then on losing focus) needs one undo.
  ///
  /// [touches] are the ids of the tables and relationships that [change]
  /// alters. Without it every part is compared, which takes a moment in a
  /// large model. What is added or removed need not be named.
  void edit(void Function(ModelDoc m) change, {Iterable<String>? touches}) {
    final h = _history;
    if (h == null || locked) {
      return;
    }
    endDrag();
    change(h.doc);
    if (h.record(touches: touches)) {
      _changed();
    }
  }

  void _replace(ModelDoc doc) {
    final h = _history;
    if (h == null || h.doc.id != doc.id) {
      return;
    }
    endDrag();
    final changed = h.replace(doc);
    _index = null;
    if (changed) {
      _dropStaleSelection();
      _changed();
    }
  }

  /// [check] is false when only places changed: no rule looks at them.
  void _changed({bool check = true}) {
    _index = null;
    _notify();
    _saver.schedule();
    if (check) {
      _scheduleValidate();
    }
  }

  void undo() => _step((ModelHistory h) => h.undo());

  void redo() => _step((ModelHistory h) => h.redo());

  void _step(bool Function(ModelHistory h) go) {
    final h = _history;
    if (h == null || locked) {
      return;
    }
    endDrag();
    if (go(h)) {
      _dropStaleSelection();
      _changed();
    }
  }

  void _dropStaleSelection() {
    final m = model;
    final ids = <String>{for (final e in m?.entities ?? const <EntityDoc>[]) e.id};
    selectedEntities.removeWhere((String id) => !ids.contains(id));
    if (selectedRelationship != null && m?.relationship(selectedRelationship!) == null) {
      selectedRelationship = null;
    }
  }

  // Selection ----------------------------------------------------------------------

  void selectEntity(String id, {bool additive = false}) {
    selectedRelationship = null;
    if (additive) {
      if (!selectedEntities.remove(id)) {
        selectedEntities.add(id);
      }
    } else {
      selectedEntities
        ..clear()
        ..add(id);
    }
    _notify();
  }

  void selectRelationship(String id) {
    selectedEntities.clear();
    selectedRelationship = id;
    _notify();
  }

  void selectAll() {
    final m = model;
    if (m == null) {
      return;
    }
    selectedRelationship = null;
    selectedEntities
      ..clear()
      ..addAll(m.entities.map((EntityDoc e) => e.id));
    _notify();
  }

  void clearSelection() {
    if (selectedEntities.isEmpty && selectedRelationship == null) {
      return;
    }
    selectedEntities.clear();
    selectedRelationship = null;
    _notify();
  }

  // Dragging: one undo step per drag, not per frame --------------------------------

  void beginDrag(String entityId) {
    if (model == null || locked) {
      return;
    }
    endDrag();
    if (!selectedEntities.contains(entityId)) {
      selectedEntities
        ..clear()
        ..add(entityId);
      selectedRelationship = null;
    }
    _dragging = true;
    _grabbed = entityId;
    _dragOrigin = <String, Offset>{
      for (final id in selectedEntities)
        if (index.entity(id) case final e?) id: Offset(e.x, e.y),
    };
    _dragTotal = Offset.zero;
    _notify();
  }

  void _stopDrag() {
    _dragging = false;
    _grabbed = null;
    guides = const <AlignmentGuide>[];
    _dragOrigin = <String, Offset>{};
    _alignedX = _alignedY = false;
  }

  /// Tables stay on the canvas. One that an import put further out can move
  /// there, and does not jump back.
  Offset _within(Offset at, Offset origin) =>
      Offset(at.dx.clamp(0, math.max(maxCoordinate, origin.dx)), at.dy.clamp(0, math.max(maxCoordinate, origin.dy)));

  /// How far away tables are that a dragged one is lined up with.
  static const double _alignReach = 1600;

  /// Move the selected tables by [delta] from where the drag started. When
  /// the group comes within a few pixels of lining up with another table
  /// (edges or centres), it is pulled into line and [guides] show it.
  void dragBy(Offset delta) {
    if (model == null || !_dragging || locked) {
      return;
    }
    final all = index;
    _dragTotal += delta;
    Rect? moving;
    final raw = <String, Offset>{};
    for (final MapEntry(key: id, value: origin) in _dragOrigin.entries) {
      final e = all.entity(id);
      if (e == null) {
        continue;
      }
      final at = _within(origin + _dragTotal, origin);
      raw[id] = at;
      final r = at & Size(CardMetrics.width, CardMetrics.height(e.columns.length));
      moving = moving?.expandToInclude(r) ?? r;
    }
    var adjust = Offset.zero;
    if (moving != null) {
      final others = <Rect>[
        for (final i in all.cards.query(moving.inflate(_alignReach)))
          if (!_dragOrigin.containsKey(all.model.entities[i].id)) all.cards[i],
      ];
      final a = alignTo(moving, others);
      adjust = a.adjust;
      guides = a.guides;
      _alignedX = a.alignedX;
      _alignedY = a.alignedY;
    }
    for (final MapEntry(key: id, value: at) in raw.entries) {
      final to = _within(at + adjust, _dragOrigin[id]!);
      all.entity(id)!
        ..x = to.dx
        ..y = to.dy;
      all.moved(id);
    }
    moves.value++;
  }

  /// Snap the moved entities to the grid and record the move.
  void endDrag() {
    final h = _history;
    if (h == null || !_dragging) {
      return;
    }
    // An axis that lines up with another table keeps that alignment;
    // the other axis snaps to the grid.
    final moved = _dragOrigin.keys.toList();
    if (_dragTotal != Offset.zero) {
      for (final id in moved) {
        final e = index.entity(id);
        if (e != null) {
          e
            ..x = _alignedX ? e.x : snap(e.x)
            ..y = _alignedY ? e.y : snap(e.y);
        }
      }
    }
    _stopDrag();
    if (h.record(touches: moved)) {
      _changed(check: false);
    } else {
      // The tables may have snapped back to where they were.
      _index = null;
      _notify();
    }
  }

  static const double grid = 16;
  static const double maxCoordinate = 100000;

  static double snap(double v) => (v / grid).round() * grid;

  // Model operations ----------------------------------------------------------------

  /// Add a table with an `id` primary key at [at] (canvas coordinates).
  String? addEntity(Offset at) {
    String? id;
    edit((ModelDoc m) {
      id = m.freshId('e');
      final name = m.freshEntityName('new_table');
      final col = ColumnDoc(id: '${id}c1', name: 'id', dataType: 'integer', nullable: false, primaryKey: true);
      m.entities.add(EntityDoc(id: id!, name: name, columns: <ColumnDoc>[col], x: snap(at.dx), y: snap(at.dy)));
    }, touches: const <String>[]);
    if (id != null) {
      selectEntity(id!);
    }
    return id;
  }

  /// Delete the selected entities (with their relationships) or the
  /// selected relationship.
  void deleteSelection() {
    final rel = selectedRelationship;
    if (rel != null) {
      edit((ModelDoc m) => m.relationships.removeWhere((RelationshipDoc r) => r.id == rel), touches: const <String>[]);
      selectedRelationship = null;
      _notify();
      return;
    }
    if (selectedEntities.isEmpty) {
      return;
    }
    final ids = Set<String>.of(selectedEntities);
    edit((ModelDoc m) => m.removeEntities(ids), touches: const <String>[]);
    selectedEntities.clear();
    _notify();
  }

  void addColumn(String entityId) {
    edit((ModelDoc m) {
      final e = m.entity(entityId);
      if (e == null) {
        return;
      }
      final names = <String>{for (final c in e.columns) c.name.toLowerCase()};
      var n = e.columns.length + 1;
      while (names.contains('column_$n')) {
        n++;
      }
      e.columns.add(ColumnDoc(id: m.freshId('${e.id}c'), name: 'column_$n', dataType: 'varchar(255)'));
    }, touches: <String>[entityId]);
  }

  /// Remove a column with everything that names it.
  void removeColumn(String entityId, String columnId) => edit(
    (ModelDoc m) => m.removeColumn(entityId, columnId),
    touches: <String>[entityId, for (final r in index.relationshipsOf(entityId)) r.id],
  );

  void moveColumn(String entityId, String columnId, int delta) {
    edit((ModelDoc m) {
      final cols = m.entity(entityId)?.columns;
      if (cols == null) {
        return;
      }
      final i = cols.indexWhere((ColumnDoc c) => c.id == columnId);
      final j = i + delta;
      if (i < 0 || j < 0 || j >= cols.length) {
        return;
      }
      final c = cols.removeAt(i);
      cols.insert(j, c);
    }, touches: <String>[entityId]);
  }

  /// Add a relationship from [parentId] to [childId]. For one-to-one and
  /// one-to-many the child gets a foreign key column per parent key column
  /// (an existing column of the same name is reused).
  String? addRelationship(String parentId, String childId, String cardinality, {String onDelete = 'no_action'}) {
    String? id;
    edit((ModelDoc m) {
      final parent = m.entity(parentId);
      final child = m.entity(childId);
      if (parent == null || child == null) {
        return;
      }
      id = m.freshId('r');
      final rel = RelationshipDoc(id: id!, parent: parentId, child: childId, cardinality: cardinality, onDelete: onDelete);
      if (cardinality != 'many_to_many') {
        for (final key in parent.primaryKey) {
          final fkName = '${singular(parent.name)}_${key.name}';
          var fk = child.columns.where((ColumnDoc c) => c.name.toLowerCase() == fkName.toLowerCase()).firstOrNull;
          if (fk == null) {
            fk = ColumnDoc(
              id: m.freshId('${child.id}c'),
              name: fkName,
              dataType: key.dataType,
              nullable: onDelete == 'set_null',
              // As resolve_many_to_many does in the engine: the type is exact only with these.
              extra: <String, Object?>{
                for (final k in const <String>['native', 'collation'])
                  if (key.extra[k] case final Object v) k: v,
              },
            );
            child.columns.add(fk);
          }
          if (cardinality == 'one_to_one' && !fk.primaryKey) {
            fk.unique = true;
          }
          rel.columns.add(ColumnPairDoc(parent: key.id, child: fk.id));
        }
      }
      m.relationships.add(rel);
    }, touches: <String>[childId]);
    if (id != null) {
      selectRelationship(id!);
    }
    return id;
  }

  /// Singular, lower-case form of a table name for its foreign keys
  /// (`customers` → `customer`). The same rules as `singular` in
  /// `crates/modeler/src/suggest.rs`, so a key made here has the name the
  /// engine gives it and looks for.
  static String singular(String name) {
    final n = name.toLowerCase();
    if (n.endsWith('ies')) {
      return '${n.substring(0, n.length - 3)}y';
    }
    if (const <String>['sses', 'xes', 'ches', 'shes'].any(n.endsWith)) {
      return n.substring(0, n.length - 2);
    }
    if (n.endsWith('s') && !n.endsWith('ss') && !n.endsWith('us')) {
      return n.substring(0, n.length - 1);
    }
    return n;
  }

  Future<bool> autoLayout() => _run(() async {
    final h = _history;
    if (h != null) {
      final before = h.now;
      _apply(await engine.autoLayoutModel(h.json), before);
    }
  });

  /// Likely relationships of the open model. Throws when the engine cannot
  /// say, which is not the same as finding none.
  Future<List<RelationshipSuggestionDto>> suggestions() async {
    final h = _history;
    return h == null ? const <RelationshipSuggestionDto>[] : engine.suggestModelRelationships(h.json);
  }

  /// Tables that look like they only connect two others and are not marked as
  /// such yet.
  Future<List<String>> bridgeCandidates() async {
    final h = _history;
    if (h == null) {
      return const <String>[];
    }
    final ids = await engine.modelBridgeCandidates(h.json);
    return <String>[
      for (final id in ids)
        if (h.doc.entity(id)?.role == 'table') id,
    ];
  }

  /// Look up a sample of a suggested key in the parent table. Reads only.
  Future<DataCheckDto?> checkAgainstData(String connectionId, String database, RelationshipSuggestionDto s) async {
    final h = _history;
    return h == null ? null : engine.checkModelRelationship(connectionId, database, h.json, s);
  }

  /// Stop what a connection is doing for this page.
  Future<void> cancelWork(String connectionId) async {
    try {
      await engine.cancelConnectionWork(connectionId);
    } catch (e) {
      app.notify('Could not stop the query: ${describeError(e)}', isError: true);
    }
  }

  /// The model, or only the tables [only], as text in [format]. Throws.
  Future<ModelExportDto?> exportText(String format, {List<String>? only}) async {
    final h = _history;
    return h == null ? null : engine.exportModelText(h.json, format, entityIds: only);
  }

  /// The same into the file [path]; an existing one only with [overwrite].
  Future<bool> exportTextFile(String format, String path, {List<String>? only, bool overwrite = false}) => _run(() async {
    final h = _history;
    if (h != null) {
      await engine.exportModelTextFile(h.json, format, path, entityIds: only, overwrite: overwrite);
      app.notify('Exported "${h.doc.name}" to $path');
    }
  });

  /// Add the relationships the user accepted, and mark the tables [bridges] as
  /// what they are, as one undoable step.
  void acceptSuggestions(List<RelationshipSuggestionDto> accepted, {Iterable<String> bridges = const <String>[]}) {
    if (accepted.isEmpty && bridges.isEmpty) {
      return;
    }
    edit((ModelDoc m) {
      for (final id in bridges) {
        m.entity(id)?.role = 'bridge';
      }
      final fresh = m.freshIds('r');
      for (final s in accepted) {
        final rel = RelationshipDoc(
          id: fresh(),
          parent: s.parentId,
          child: s.childId,
          cardinality: s.cardinality,
          columns: <ColumnPairDoc>[for (final p in s.columns) ColumnPairDoc(parent: p.parent, child: p.child)],
          extra: <String, Object?>{'origin': 'suggested'},
        );
        m.relationships.add(rel);
      }
    }, touches: bridges);
  }

  Future<bool> resolveManyToMany(String relationshipId) => _run(() async {
    final h = _history;
    if (h != null) {
      final before = h.now;
      _apply(await engine.resolveModelManyToMany(h.json, relationshipId), before);
      selectedRelationship = null;
      _notify();
    }
  });

  Future<DdlResultDto?> generateDdl() async {
    final h = _history;
    if (h == null) {
      return null;
    }
    try {
      return await engine.generateModelDdl(h.json);
    } catch (e) {
      app.notify('Could not generate DDL: ${describeError(e)}', isError: true);
      return null;
    }
  }

  /// The statements that would bring a connection's tables in line with the
  /// open model. Nothing is run.
  Future<MigrationPlanDto?> compareWithDatabase(
    String connectionId,
    String database,
    String? schema, {
    bool dropMissingTables = false,
  }) async {
    final h = _history;
    if (h == null) {
      return null;
    }
    busy = true;
    _notify();
    try {
      return await engine.diffModelWithConnection(h.json, connectionId, database, schema, dropMissingTables: dropMissingTables);
    } catch (e) {
      app.notify('Could not compare with the database: ${describeError(e)}', isError: true);
      return null;
    } finally {
      busy = false;
      _notify();
    }
  }

  // ---- persistence ----------------------------------------------------------------

  /// Save now until nothing is unsaved, edits made during a save included.
  /// False when a save failed. Never throws.
  Future<bool> flush() => _saver.flush();

  void _scheduleValidate({bool immediate = false}) {
    _validateTimer?.cancel();
    final large = (model?.entities.length ?? 0) > _largeModel && validateDelay < _largeModelDelay;
    _validateTimer = Timer(
      immediate
          ? Duration.zero
          : large
          ? _largeModelDelay
          : validateDelay,
      () => unawaited(_validate()),
    );
  }

  /// Checks do not overlap: the state at the end of one is checked next.
  Future<void> _validate() async {
    final h = _history;
    if (h == null) {
      return;
    }
    if (_validating != null) {
      _validateAgain = true;
      return;
    }
    final state = _validating = h.now;
    try {
      final result = await engine.validateModel(h.json);
      // Until the next check is done, an older answer is better than none.
      if (identical(h, _history) && !_disposed) {
        _setIssues(result);
        _notify();
      }
    } catch (e) {
      if (!_disposed) {
        app.notify('Could not check the data model: ${describeError(e)}', isError: true);
      }
    } finally {
      _validating = null;
      if (_validateAgain && !_disposed) {
        _validateAgain = false;
        if (!identical(state, _history?.now)) {
          unawaited(_validate());
        }
      }
    }
  }

  /// Runs [action] with [busy] set, reporting failures as notices.
  Future<bool> _run(Future<void> Function() action) async {
    try {
      await _working(action);
      return true;
    } catch (e) {
      app.notify(describeError(e), isError: true);
      return false;
    }
  }

  /// Runs [action] with [busy] set. The caller shows what it throws.
  Future<T> _working<T>(Future<T> Function() action) async {
    busy = true;
    _notify();
    try {
      return await action();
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
    // Best effort: what a save calls back does nothing after this.
    unawaited(_saver.flush());
    moves.dispose();
    super.dispose();
  }
}
