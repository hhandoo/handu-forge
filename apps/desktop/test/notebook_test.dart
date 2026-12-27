import 'dart:async';
import 'dart:convert';

import 'package:code_editor/code_editor.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/notebooks/notebook_controller.dart';
import 'package:handu_forge/src/notebooks/notebook_page.dart' show NotebookPage;
import 'package:handu_forge/src/notebooks/notebook_outputs.dart';
import 'package:handu_forge/src/notebooks/notebook_text.dart' show AnsiColor, AnsiLook, parseAnsi;
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
import 'prep_test.dart' show QueueDialogs, settle;

/// File dialogs that also answer folder requests ([QueueDialogs.folders]).
class NbDialogs extends QueueDialogs {}

Future<AppScope> pumpNotebooks(
  WidgetTester tester,
  FakeEngine engine, {
  bool project = true,
  NbDialogs? dialogs,
  Size size = const Size(1600, 1000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null, dialogs: dialogs ?? NbDialogs()),
  );
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  if (project) {
    await scope.app.createProject('/home/projects', 'Demo');
  }
  scope.app.setWorkspace(Workspace.notebooks);
  await settle(tester);
  return scope;
}

/// A fake engine whose saves can be held or made to fail.
class SaveEngine extends FakeEngine {
  /// While set, saves wait for it.
  Completer<void>? saveGate;

  /// Why saving fails, for paths [failPath] accepts.
  String? saveFailure;

  /// While set, opening a notebook waits for it.
  Completer<void>? openGate;
  bool Function(String path) failPath = (String _) => true;

  /// While set, opening another project waits for it.
  Completer<void>? projectGate;

  /// While set, a kernel starts only after it.
  Completer<void>? startGate;

  /// The project path each save was made in: a notebook path means a file of
  /// the project open at that moment.
  final List<(String?, String)> savedIn = <(String?, String)>[];
  String? _project;

  @override
  Future<ProjectSummary> createProject(String parentDir, String name) async {
    final p = await super.createProject(parentDir, name);
    _project = p.path;
    return p;
  }

  @override
  Future<ProjectSummary> openProject(String path) async {
    await projectGate?.future;
    if (path.contains('missing')) {
      throw Exception('no project at $path');
    }
    final p = await super.openProject(path);
    _project = p.path;
    return p;
  }

  @override
  Future<void> closeProject() async {
    await super.closeProject();
    _project = null;
  }

  @override
  Future<NotebookSavedDto> notebookSave(NotebookDocDto notebook, {bool overwrite = false}) async {
    savedIn.add((_project, notebook.path));
    await saveGate?.future;
    if (saveFailure != null && failPath(notebook.path)) {
      calls.add('notebookSaveFailed:${notebook.path}');
      throw Exception(saveFailure);
    }
    return super.notebookSave(notebook, overwrite: overwrite);
  }

  @override
  Future<NotebookDocDto> notebookOpen(String path) async {
    final d = await super.notebookOpen(path);
    await openGate?.future;
    return d;
  }

  @override
  Future<KernelDto> kernelStart(String notebook, {String? environment}) async {
    await startGate?.future;
    return super.kernelStart(notebook, environment: environment);
  }

  String sourceOf(String name) => notebookFiles['notebooks/$name.ipynb']!.cells.first.source;
}

/// An engine whose Python cells can be refused the way the real one does it:
/// the stream holds the reason and no event. A restart can be held.
class RefusingEngine extends SaveEngine {
  bool refuse = false;
  Completer<void>? restartGate;

  @override
  Stream<CellEventDto> kernelExecute(int id, String code, {String? warehouse, String paramsJson = '{}'}) => refuse
      ? Stream<CellEventDto>.error(Exception('review its code and choose Trust'))
      : super.kernelExecute(id, code, warehouse: warehouse, paramsJson: paramsJson);

  @override
  Future<KernelDto> kernelRestart(int id) async {
    await restartGate?.future;
    return super.kernelRestart(id);
  }
}

/// An engine that takes a while to record that a notebook is trusted.
class TrustEngine extends FakeEngine {
  Completer<void>? trustGate;

  @override
  Future<void> notebookTrust(NotebookDocDto notebook) async {
    await super.notebookTrust(notebook);
    await trustGate?.future;
  }
}

/// A [SaveEngine] with notebooks "analysis" and "other".
SaveEngine twoNotebooks() {
  final e = SaveEngine();
  e.addNotebook('analysis', <NotebookCellDto>[code('a', 'saved')]);
  e.addNotebook('other', <NotebookCellDto>[code('o', 'other')]);
  return e;
}

Future<void> tapKey(WidgetTester tester, String k) async {
  await tester.tap(find.byKey(key(k)));
  await settle(tester);
}

Iterable<String> notices(AppScope scope) => scope.app.notifications.records.map((r) => r.notice.message);

ValueKey<String> key(String k) => ValueKey<String>(k);

bool noticed(AppScope scope, String part) => scope.app.notifications.records.any((r) => r.notice.message.contains(part));

/// Something outside the app writes notebook "analysis": other code when
/// [source] is given, else only another output.
void writeOutside(FakeEngine engine, {String? source}) {
  final d = engine.notebookFiles['notebooks/analysis.ipynb']!;
  final first = d.cells.first;
  final cells = <NotebookCellDto>[
    NotebookCellDto(
      id: first.id,
      cellType: first.cellType,
      source: source ?? first.source,
      outputsJson: '[{"output_type":"stream","name":"stdout","text":"from Jupyter"}]',
      metadataJson: first.metadataJson,
    ),
  ];
  engine.notebookFiles[d.path] = NotebookDocDto(
    path: d.path,
    cells: cells,
    metadataJson: d.metadataJson,
    trusted: source == null && d.trusted,
    fingerprint: FakeEngine.notebookFingerprint(cells, d.warehouse, d.environment),
  );
}

/// Starts a kernel when the test says so.
class SlowStart extends FakeEngine {
  final Completer<void> started = Completer<void>();

  @override
  Future<KernelDto> kernelStart(String notebook, {String? environment}) async {
    final k = await super.kernelStart(notebook, environment: environment);
    await started.future;
    return k;
  }
}

/// An engine whose SQL cells wait for [cellGate]; stopping them ends the wait.
class SqlEngine extends FakeEngine {
  Completer<void>? cellGate;
  bool _stopped = false;

  /// Why SQL cells are refused before they run, as without a warehouse.
  String? refusal;

  @override
  Future<SqlCellResultDto> notebookRunSql(String notebook, String? warehouse, String sql) async {
    if (refusal != null) {
      throw Exception(refusal);
    }
    final r = await super.notebookRunSql(notebook, warehouse, sql);
    await cellGate?.future;
    if (_stopped) {
      return const SqlCellResultDto(
        outputsJson: '[{"output_type":"error","ename":"SQL error","evalue":"the query was canceled","traceback":[]}]',
        ok: false,
        elapsedMs: 7,
      );
    }
    // The real engine leaves the hash of the statement in its result.
    final outputs = jsonDecode(r.outputsJson) as List<Object?>;
    (outputs.first! as Map<String, Object?>)['metadata'] = <String, Object?>{
      'hds': <String, Object?>{'source_sha256': FakeEngine.sourceHash(sql)},
    };
    return SqlCellResultDto(outputsJson: jsonEncode(outputs), ok: r.ok, elapsedMs: r.elapsedMs);
  }

  @override
  Future<void> notebookCancelSql(String warehouse) async {
    await super.notebookCancelSql(warehouse);
    _stopped = true;
    cellGate?.complete();
  }
}

Future<void> press(WidgetTester tester, LogicalKeyboardKey k, {LogicalKeyboardKey? hold}) async {
  if (hold != null) {
    await tester.sendKeyDownEvent(hold);
  }
  await tester.sendKeyEvent(k);
  if (hold != null) {
    await tester.sendKeyUpEvent(hold);
  }
  await settle(tester);
}

FocusNode editorNode(WidgetTester tester, String id) => tester
    .widget<CodeEditor>(
      find.descendant(of: find.byKey(key('nb-editor-$id'), skipOffstage: false), matching: find.byType(CodeEditor), skipOffstage: false),
    )
    .focusNode!;

bool editing(WidgetTester tester, String id) => editorNode(tester, id).hasPrimaryFocus;

String saveWord(WidgetTester tester) => tester.widget<Text>(find.byKey(key('nb-save-state'))).data!;

NotebookCellDto code(String id, String source, {String type = 'code'}) => NotebookCellDto(
  id: id,
  cellType: type,
  source: source,
  outputsJson: '[]',
  metadataJson: type == 'sql' ? '{"hds":{"language":"sql"}}' : '{}',
);

/// An engine whose project holds notebook "analysis" with the given cells.
FakeEngine withNotebook(List<NotebookCellDto> cells, {bool trusted = true}) {
  final e = FakeEngine();
  e.addNotebook('analysis', cells, trusted: trusted);
  return e;
}

Future<void> openAnalysis(WidgetTester tester) async {
  await tester.tap(find.byKey(key('nb-item-analysis')));
  await settle(tester);
}

String badge(WidgetTester tester, String k) => tester.widget<StatusBadge>(find.byKey(key(k))).label;

String countOf(WidgetTester tester, String id) => tester.widget<Text>(find.byKey(key('nb-count-$id'))).data!;

bool enabled(WidgetTester tester, String k) => tester.widget<ToolbarIconButton>(find.byKey(key(k))).onPressed != null;

void main() {
  testWidgets('without a project the workspace asks for one, and Ctrl+9 opens it', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpNotebooks(tester, engine, project: false);
    expect(find.text('Open a project to use notebooks'), findsOneWidget);
    scope.app.setWorkspace(Workspace.home);
    await settle(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit9);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await settle(tester);
    expect(scope.app.workspace, Workspace.notebooks);
  });

  testWidgets('a new notebook runs Python, keeps the count, and saves itself', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpNotebooks(tester, engine);
    expect(find.text('No notebooks yet'), findsOneWidget);
    expect(find.text('Python 3.12.3'), findsOneWidget);

    await tester.tap(find.byKey(key('nb-new-empty')));
    await settle(tester);
    await tester.enterText(find.byKey(key('field-Name')), '../escape');
    await tester.tap(find.byKey(key('fields-confirm')));
    await settle(tester);
    expect(noticed(scope, 'not a valid notebook name'), isTrue);
    expect(engine.notebookFiles, isEmpty);

    await tester.tap(find.byKey(key('nb-new-empty')));
    await settle(tester);
    await tester.enterText(find.byKey(key('field-Name')), 'first');
    await tester.tap(find.byKey(key('fields-confirm')));
    await settle(tester);
    expect(find.byKey(key('nb-item-first')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(key('nb-title'))).data, 'first');
    expect(find.byKey(key('nb-trust-banner')), findsNothing);
    expect(badge(tester, 'nb-kernel-state'), 'No kernel');

    await tester.enterText(find.byKey(key('nb-editor-first-cell')), 'print("hello")');
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(key('nb-save-state'))).data, 'Unsaved changes');
    await tester.tap(find.byKey(key('nb-run-first-cell')));
    await settle(tester);
    expect(find.text('hello'), findsOneWidget);
    expect(countOf(tester, 'first-cell'), '[1]');
    expect(badge(tester, 'nb-kernel-state'), 'Idle');
    expect(engine.calls.where((String c) => c.startsWith('kernelStart')), hasLength(1));

    // Shift+Enter in the editor of the last cell runs it and adds the next one.
    scope.notebooks.addCell('code');
    await settle(tester);
    final second = scope.notebooks.cells[1].id;
    await tester.enterText(find.byKey(key('nb-editor-$second')), '40 + 2');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
    await settle(tester);
    expect(countOf(tester, second), '[2]');
    expect(find.text('40 + 2'), findsNWidgets(2)); // the editor and the result
    expect(find.byKey(key('nb-elapsed-$second')), findsOneWidget);

    // The run was saved with its outputs; one kernel served both cells.
    final saved = engine.notebookFiles['notebooks/first.ipynb']!;
    expect(saved.cells.map((NotebookCellDto c) => c.executionCount), <int?>[1, 2, null]);
    expect(jsonDecode(saved.cells.first.outputsJson), isNotEmpty);
    expect(tester.widget<Text>(find.byKey(key('nb-save-state'))).data, 'Saved');
    expect(engine.calls.where((String c) => c.startsWith('kernelStart')), hasLength(1));

    // Leaving the project shuts the kernel down.
    await scope.app.closeProject();
    await settle(tester);
    expect(engine.kernels, isEmpty);
  });

  testWidgets('an imported notebook is read-only until it is trusted', (WidgetTester tester) async {
    final engine = FakeEngine();
    engine.importable['/downloads/shared.ipynb'] = <NotebookCellDto>[code('a', 'print("from elsewhere")')];
    final dialogs = NbDialogs()..opens.add('/downloads/shared.ipynb');
    final scope = await pumpNotebooks(tester, engine, dialogs: dialogs);

    await tester.tap(find.byKey(key('nb-import')));
    await settle(tester);
    expect(noticed(scope, 'Imported as notebooks/shared.ipynb'), isTrue);
    expect(find.byKey(key('nb-trust-banner')), findsOneWidget);
    expect(enabled(tester, 'nb-run-a'), isFalse);
    expect(enabled(tester, 'nb-run-all'), isFalse);

    // Running anyway (Ctrl+Enter) is refused without starting a kernel.
    await tester.tap(find.byKey(key('nb-editor-a')));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await settle(tester);
    expect(noticed(scope, 'choose Trust before running it'), isTrue);
    expect(engine.kernels, isEmpty);

    // Editing and saving never trusts it.
    await tester.enterText(find.byKey(key('nb-editor-a')), 'print("edited")');
    await settle(tester);
    expect(engine.calls, contains('notebookSave:notebooks/shared.ipynb'));
    expect(scope.notebooks.trusted, isFalse);

    // Trust asks first; cancelling changes nothing.
    await tester.tap(find.byKey(key('nb-trust')));
    await settle(tester);
    expect(find.text('Trust this notebook?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(scope.notebooks.trusted, isFalse);

    await tester.tap(find.byKey(key('nb-trust')));
    await settle(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Trust'));
    await settle(tester);
    expect(find.byKey(key('nb-trust-banner')), findsNothing);
    await tester.tap(find.byKey(key('nb-run-a')));
    await settle(tester);
    expect(find.text('edited'), findsOneWidget);

    // A second import of the same file gets a new name and is untrusted again.
    dialogs.opens.add('/downloads/shared.ipynb');
    await tester.tap(find.byKey(key('nb-import')));
    await settle(tester);
    expect(scope.notebooks.path, 'notebooks/shared 2.ipynb');
    expect(scope.notebooks.trusted, isFalse);
  });

  testWidgets('saving keeps trust for edits of trusted content only (F16)', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', 'print(1)')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    expect(scope.notebooks.trusted, isTrue);

    // Edits of the trusted notebook stay trusted, save after save.
    await tester.enterText(find.byKey(key('nb-editor-a')), 'print(2)');
    await settle(tester);
    await tester.enterText(find.byKey(key('nb-editor-a')), 'print(3)');
    await settle(tester);
    expect(engine.calls.where((String c) => c == 'notebookSave:notebooks/analysis.ipynb'), hasLength(2));
    expect(scope.notebooks.trusted, isTrue);
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.trusted, isTrue);

    // The file is replaced by a trusted version the editor never showed (a
    // branch switch). It is not replaced, and the edit stays unsaved.
    final other = <NotebookCellDto>[code('a', 'print("other branch")')];
    engine.notebookFiles['notebooks/analysis.ipynb'] = NotebookDocDto(
      path: 'notebooks/analysis.ipynb',
      cells: other,
      metadataJson: '{}',
      trusted: true,
      fingerprint: FakeEngine.notebookFingerprint(other, null, null),
    );
    await tester.enterText(find.byKey(key('nb-editor-a')), 'print(4)');
    await settle(tester);
    expect(noticed(scope, 'changed on disk'), isTrue);
    expect(scope.notebooks.saveError, contains('changed on disk'));
    expect(scope.notebooks.dirty, isTrue);
    expect(scope.notebooks.cells.single.source, 'print(4)');
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.cells, other);

    // What the editor holds can go to a new notebook, which is not trusted.
    await scope.notebooks.saveCopy();
    await settle(tester);
    expect(scope.notebooks.path, isNot('notebooks/analysis.ipynb'));
    expect(engine.notebookFiles[scope.notebooks.path]!.cells.single.source, 'print(4)');
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.cells, other);
    expect(scope.notebooks.trusted, isFalse);
    expect(find.byKey(key('nb-trust-banner')), findsOneWidget);
  });

  testWidgets('trusting does not hide that outputs changed on disk (HDS-153)', (WidgetTester tester) async {
    const p = 'notebooks/analysis.ipynb';
    final engine = withNotebook(<NotebookCellDto>[code('a', 'print(1)')], trusted: false);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    expect(scope.notebooks.trusted, isFalse);

    // Jupyter runs the same code and saves its result.
    final d = engine.notebookFiles[p]!;
    final theirs = <NotebookCellDto>[
      const NotebookCellDto(
        id: 'a',
        cellType: 'code',
        source: 'print(1)',
        outputsJson: '[{"output_type":"stream","name":"stdout","text":"from Jupyter"}]',
        metadataJson: '{}',
      ),
    ];
    engine.notebookFiles[p] = NotebookDocDto(
      path: p,
      cells: theirs,
      metadataJson: d.metadataJson,
      trusted: false,
      fingerprint: d.fingerprint,
    );
    await scope.notebooks.trust();
    await settle(tester);
    expect(scope.notebooks.trusted, isTrue);

    scope.notebooks.setSource('a', 'print(2)');
    await settle(tester);
    expect(scope.notebooks.saveError, contains('changed on disk'));
    expect(engine.notebookFiles[p]!.cells, theirs);
    expect(scope.notebooks.cells.single.source, 'print(2)');
  });

  testWidgets('SQL cells need a warehouse and show their result as a table', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('q', 'SELECT * FROM orders', type: 'sql')]);
    engine.warehouses['sales'] = FakeWarehouse();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);

    await tester.tap(find.byKey(key('nb-run-q')));
    await settle(tester);
    expect(find.textContaining('Choose a warehouse for SQL cells'), findsOneWidget);
    expect(scope.notebooks.cell('q')!.status, 'error');
    expect(engine.kernels, isEmpty, reason: 'SQL cells do not need a kernel');

    await tester.tap(find.byKey(key('nb-warehouse')));
    await settle(tester);
    await tester.tap(find.text('sales').last);
    await settle(tester);
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.warehouse, 'sales');

    await tester.tap(find.byKey(key('nb-run-q')));
    await settle(tester);
    expect(engine.calls, contains('notebookRunSql:notebooks/analysis.ipynb:sales'));
    expect(find.text('ada'), findsOneWidget);
    expect(find.text('NULL'), findsOneWidget);
    expect(scope.notebooks.cell('q')!.status, 'ok');
  });

  testWidgets('input() is answered in the cell, and Run All stops at the first error', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[
      code('ask', 'name = input("Your name: ")'),
      code('bad', 'raise ValueError("bad value")'),
      code('after', 'print("never")'),
      code('note', '# Notes', type: 'markdown'),
    ]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);

    await tester.tap(find.byKey(key('nb-run-all')));
    await settle(tester);
    expect(find.text('Your name: '), findsOneWidget);
    expect(countOf(tester, 'ask'), '[*]');
    expect(countOf(tester, 'bad'), '[…]');
    expect(badge(tester, 'nb-kernel-state'), 'Busy');

    await tester.enterText(find.byKey(key('nb-input-field')), 'Ada');
    await tester.tap(find.byKey(key('nb-input-send')));
    await settle(tester);
    expect(find.text('got Ada'), findsOneWidget);
    expect(find.byKey(key('nb-input-field')), findsNothing);

    // The error is shown without terminal colour codes, and the queue stopped.
    expect(find.textContaining('ValueError: bad value'), findsOneWidget);
    expect(find.textContaining('\u001b'), findsNothing);
    expect(scope.notebooks.cell('bad')!.status, 'error');
    expect(countOf(tester, 'after'), '[ ]');
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute')), hasLength(2));
    expect(badge(tester, 'nb-kernel-state'), 'Idle');
    // Markdown cells do not run and are shown rendered when not selected.
    expect(find.byKey(key('nb-run-note')), findsNothing);
  });

  testWidgets('a long cell is interrupted, a crashed kernel is reported, and restart asks first', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('slow', 'time.sleep(60)'), code('exit', 'os._exit(3)')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);

    engine.kernelGate = Completer<void>();
    await tester.tap(find.byKey(key('nb-run-slow')));
    await settle(tester);
    expect(enabled(tester, 'nb-interrupt'), isTrue);
    expect(enabled(tester, 'nb-stop'), isFalse, reason: 'shut down waits for the run');
    await tester.tap(find.byKey(key('nb-interrupt')));
    await settle(tester);
    expect(find.textContaining('KeyboardInterrupt'), findsWidgets);
    expect(scope.notebooks.cell('slow')!.status, 'error');
    engine.kernelGate = null;

    // Restart is confirmed: cancelling keeps the kernel.
    final before = scope.notebooks.kernel!.id;
    await tester.tap(find.byKey(key('nb-restart')));
    await settle(tester);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(scope.notebooks.kernel!.id, before);
    await tester.tap(find.byKey(key('nb-restart')));
    await settle(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Restart'));
    await settle(tester);
    expect(scope.notebooks.kernel!.id, isNot(before));
    expect(noticed(scope, 'Kernel restarted'), isTrue);

    // The process exits: the kernel is shown stopped and the next run starts a new one.
    await tester.tap(find.byKey(key('nb-run-exit')));
    await settle(tester);
    expect(badge(tester, 'nb-kernel-state'), 'Stopped');
    expect(noticed(scope, 'The kernel stopped (exit code 3)'), isTrue);
    final starts = engine.calls.where((String c) => c.startsWith('kernelStart')).length;
    await tester.tap(find.byKey(key('nb-run-slow')));
    await settle(tester);
    expect(engine.calls.where((String c) => c.startsWith('kernelStart')).length, starts + 1);
    expect(badge(tester, 'nb-kernel-state'), 'Idle');

    await tester.tap(find.byKey(key('nb-stop')));
    await settle(tester);
    expect(engine.kernels, isEmpty);
    expect(badge(tester, 'nb-kernel-state'), 'No kernel');
  });

  testWidgets('a kernel that cannot start is reported, and nothing runs without Python', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1')]);
    engine.kernelStartError = 'ipykernel is not installed in this Python';
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tester.tap(find.byKey(key('nb-run-a')));
    await settle(tester);
    expect(noticed(scope, 'ipykernel is not installed'), isTrue);
    expect(badge(tester, 'nb-kernel-state'), 'No kernel');
    expect(countOf(tester, 'a'), '[ ]');
  });

  testWidgets('a notebook runs in the environment chosen for it; the Python workspace manages them', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1')])..addPythonEnv('etl');
    final scope = await pumpNotebooks(tester, engine);
    expect(
      tester.widget<StatusBadge>(find.descendant(of: find.byKey(key('nb-python-status')), matching: find.byType(StatusBadge))).label,
      'Python 3.12.3',
    );
    await openAnalysis(tester);
    await tester.tap(find.byKey(key('nb-environment')));
    await settle(tester);
    await tester.tap(find.text('etl').last);
    await settle(tester);
    await tapKey(tester, 'nb-run-a');
    expect(engine.calls, contains('kernelStart:notebooks/analysis.ipynb:etl'));
    await tapKey(tester, 'nb-python-manage');
    expect(scope.app.workspace, Workspace.python);
  });

  testWidgets('parameters are a JSON object kept in the notebook metadata', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', 'hds.output(rows=3)')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);

    await tester.tap(find.byKey(key('nb-params')));
    await settle(tester);
    await tester.enterText(find.byKey(key('nb-params-json')), '[1, 2]');
    await tester.tap(find.byKey(key('nb-params-save')));
    await settle(tester);
    expect(find.textContaining('must be a JSON object'), findsOneWidget);
    await tester.enterText(find.byKey(key('nb-params-json')), '{"day": "2026-12-19"');
    await tester.tap(find.byKey(key('nb-params-save')));
    await settle(tester);
    expect(find.textContaining('Not valid JSON'), findsOneWidget);
    await tester.enterText(find.byKey(key('nb-params-json')), '{"day": "2026-12-19"}');
    await tester.tap(find.byKey(key('nb-params-save')));
    await settle(tester);
    expect(find.byKey(key('nb-params-json')), findsNothing);
    final meta = jsonDecode(engine.notebookFiles['notebooks/analysis.ipynb']!.metadataJson) as Map<String, Object?>;
    expect((meta['hds']! as Map<String, Object?>)['parameters'], <String, Object?>{'day': '2026-12-19'});

    // The run passes them to the kernel, and values from hds.output are shown.
    await tester.tap(find.byKey(key('nb-run-a')));
    await settle(tester);
    expect(find.byKey(key('nb-run-outputs')), findsOneWidget);
    expect(find.text('hds.output: rows=3'), findsOneWidget);
    expect(scope.notebooks.parametersJson, contains('2026-12-19'));
  });

  testWidgets('cells are added, retyped, moved and deleted; removing a notebook asks first', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('b', '2')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;

    await tester.tap(find.byKey(key('nb-down-a')));
    await settle(tester);
    expect(nb.cells.map((NbCell c) => c.id), <String>['b', 'a']);
    expect(enabled(tester, 'nb-up-b'), isFalse);

    await tester.tap(find.byKey(key('nb-add-sql')));
    await settle(tester);
    expect(nb.cells, hasLength(3));
    final added = nb.selectedId!;
    expect(nb.cell(added)!.type, 'sql');

    await tester.tap(find.byKey(key('nb-type-a')));
    await settle(tester);
    await tester.tap(find.text('Text').last);
    await settle(tester);
    expect(nb.cell('a')!.type, 'markdown');
    expect(find.byKey(key('nb-run-a')), findsNothing);

    expect(find.text('3 cells'), findsOneWidget, reason: 'the list follows saves');
    await tester.tap(find.byKey(key('nb-delete-cell-$added')));
    await settle(tester);
    expect(nb.cells, hasLength(2));
    expect(find.text('2 cells'), findsOneWidget);
    final saved = engine.notebookFiles['notebooks/analysis.ipynb']!;
    expect(saved.cells.map((NotebookCellDto c) => '${c.id}:${c.cellType}'), <String>['b:code', 'a:markdown']);

    await tester.tap(find.byKey(key('nb-delete-analysis')));
    await settle(tester);
    expect(find.textContaining('notebooks/.history'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(engine.notebookFiles, hasLength(1));
    await tester.tap(find.byKey(key('nb-delete-analysis')));
    await settle(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await settle(tester);
    expect(engine.notebookFiles, isEmpty);
    expect(nb.path, isNull);
    expect(find.text('No notebooks yet'), findsOneWidget);
  });

  testWidgets('HTML outputs are never rendered', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[
      NotebookCellDto(
        id: 'h',
        cellType: 'code',
        source: 'display(HTML(...))',
        executionCount: 4,
        outputsJson: jsonEncode(<Map<String, Object?>>[
          <String, Object?>{
            'output_type': 'display_data',
            'data': <String, Object?>{'text/html': '<script>alert(1)</script>'},
            'metadata': <String, Object?>{},
          },
        ]),
        metadataJson: '{}',
      ),
    ], trusted: false);
    await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    expect(countOf(tester, 'h'), '[4]');
    expect(find.textContaining('<script>'), findsNothing);
    expect(find.textContaining('HTML output is not shown'), findsOneWidget);
  });

  testWidgets('the editor fits a small window with long names', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1')]);
    engine.addNotebook('a notebook with a rather long name for the toolbar', <NotebookCellDto>[code('b', '2')]);
    engine.warehouses['a-warehouse-with-a-long-name'] = FakeWarehouse();
    engine.addPythonEnv('an-environment-with-a-long-name');
    final scope = await pumpNotebooks(tester, engine, size: const Size(1280, 720));
    await scope.notebooks.open('notebooks/a notebook with a rather long name for the toolbar.ipynb');
    await settle(tester);
    await scope.notebooks.setEnvironment('an-environment-with-a-long-name');
    scope.notebooks.setWarehouse('a-warehouse-with-a-long-name');
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.byKey(key('nb-kernel-state')), findsOneWidget);
  });

  testWidgets('the workspace fits a narrow space, with everything in reach', (WidgetTester tester) async {
    final engine = twoNotebooks()..saveFailure = 'the disk is full';
    engine.warehouses['a-warehouse-with-a-long-name'] = FakeWarehouse();
    final scope = await pumpNotebooks(tester, engine);
    await scope.notebooks.open('notebooks/analysis.ipynb');
    scope.notebooks.setWarehouse('a-warehouse-with-a-long-name');
    await settle(tester);
    final width = ValueNotifier<double>(1200);
    addTearDown(width.dispose);
    // The page alone, on top of the workbench.
    unawaited(
      Navigator.of(tester.element(find.byType(Shell))).push(
        MaterialPageRoute<void>(
          builder: (_) => Center(
            child: ValueListenableBuilder<double>(
              valueListenable: width,
              builder: (_, double w, _) => SizedBox(width: w, height: 480, child: const NotebookPage()),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    for (final w in <double>[1200, 1000, 900, 800, 700, 650]) {
      width.value = w;
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'at $w');
      expect(find.byKey(key('nb-kernel-state')).hitTestable(), findsOneWidget, reason: 'at $w');
      expect(find.byKey(key('nb-save-state')).hitTestable(), findsOneWidget, reason: 'at $w');
      expect(find.byKey(key('nb-save-copy')).hitTestable(), findsOneWidget, reason: 'at $w');
      await tester.ensureVisible(find.byKey(key('nb-warehouse')));
      expect(find.byKey(key('nb-warehouse')).hitTestable(), findsOneWidget, reason: 'at $w');
    }
  });

  test('inline Markdown: bold, italic, code and inert links; underscores stay', () {
    const mono = TextStyle(fontFamily: 'mono');
    final span = markdownInline(
      'Read **orders** from *sales* with `hds.table` in snake_case_names, see [docs](https://example.org).',
      null,
      mono,
      Colors.grey,
    );
    final parts = <(String, TextStyle?)>[for (final c in span.children!) ((c as TextSpan).text!, c.style)];
    expect(
      parts.map(((String, TextStyle?) p) => p.$1).join(),
      'Read orders from sales with hds.table in snake_case_names, see docs (https://example.org).',
    );
    expect(parts.firstWhere(((String, TextStyle?) p) => p.$1 == 'orders').$2!.fontWeight, FontWeight.w600);
    expect(parts.firstWhere(((String, TextStyle?) p) => p.$1 == 'sales').$2!.fontStyle, FontStyle.italic);
    expect(parts.firstWhere(((String, TextStyle?) p) => p.$1 == 'hds.table').$2!.fontFamily, 'mono');
    expect(parts.firstWhere(((String, TextStyle?) p) => p.$1 == 'docs').$2!.decoration, TextDecoration.underline);
    expect(
      markdownInline('2 * 3 * 4', null, mono, Colors.grey).children!.single,
      isA<TextSpan>().having((TextSpan t) => t.text, 'text', '2 * 3 * 4'),
    );
  });

  testWidgets('a Markdown cell is rendered when not selected', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('m', '# Title\nSome **bold** words', type: 'markdown')]);
    await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    expect(find.byKey(key('nb-editor-m')), findsNothing);
    expect(find.text('Title'), findsOneWidget);
    expect(find.text('Some bold words', findRichText: true), findsOneWidget);
    await tester.tap(find.text('Title'));
    await settle(tester);
    expect(find.byKey(key('nb-editor-m')), findsOneWidget);
  });

  // ---- edits are never lost (HDS-150, HDS-151, HDS-152) ---------------------------------

  testWidgets('edits made during a save are saved before another notebook opens', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;

    final gate = engine.saveGate = Completer<void>();
    await tester.enterText(find.byKey(key('nb-editor-a')), 'first');
    await settle(tester);
    expect(nb.saving, isTrue);
    await tester.enterText(find.byKey(key('nb-editor-a')), 'second');
    await tester.tap(find.byKey(key('nb-item-other')));
    await tester.pump(const Duration(seconds: 1));
    expect(nb.path, 'notebooks/analysis.ipynb', reason: 'the running save is awaited');
    expect(nb.cells.single.source, 'second');
    expect(engine.savedIn, hasLength(1), reason: 'saves do not overlap');

    engine.saveGate = null;
    gate.complete();
    await settle(tester);
    expect(engine.sourceOf('analysis'), 'second');
    expect(nb.path, 'notebooks/other.ipynb');
    expect(nb.dirty, isFalse);
  });

  testWidgets('flush saves until clean, and says so when it cannot', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    final nb = scope.notebooks;
    expect(await nb.flush(), isTrue, reason: 'nothing is open');
    await openAnalysis(tester);

    final gate = engine.saveGate = Completer<void>();
    nb.setSource('a', 'one');
    final flushed = nb.flush();
    nb.setSource('a', 'two');
    engine.saveGate = null;
    gate.complete();
    expect(await flushed, isTrue);
    expect(engine.sourceOf('analysis'), 'two');

    engine.saveFailure = 'the disk is full';
    nb.setSource('a', 'three');
    expect(await nb.flush(), isFalse);
    expect(nb.dirty, isTrue);
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(key('nb-save-state'))).data, 'Not saved');

    // A save that hangs does not hold the caller longer than the limit.
    engine.saveFailure = null;
    final hang = engine.saveGate = Completer<void>();
    bool? result;
    unawaited(nb.flush(limit: const Duration(seconds: 2)).then((bool v) => result = v));
    await tester.pump(const Duration(seconds: 1));
    expect(result, isNull);
    await tester.pump(const Duration(seconds: 2));
    expect(result, isFalse);
    engine.saveGate = null;
    hang.complete();
    await settle(tester);
    expect(engine.sourceOf('analysis'), 'three');
    expect(find.byKey(key('nb-save-problem')), findsNothing);
  });

  testWidgets('a failed save keeps the notebook open: keep editing, then retry', (WidgetTester tester) async {
    final engine = twoNotebooks()..saveFailure = 'the disk is full';
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await tester.enterText(find.byKey(key('nb-editor-a')), 'precious');
    await tapKey(tester, 'nb-item-other');
    expect(nb.path, 'notebooks/analysis.ipynb');
    expect(find.text('precious'), findsOneWidget);
    expect(find.textContaining('the disk is full'), findsWidgets);
    expect(enabled(tester, 'nb-new'), isFalse, reason: 'one question at a time');

    // Staying keeps the edits and the way out.
    await tapKey(tester, 'nb-save-stay');
    expect(nb.path, 'notebooks/analysis.ipynb');
    expect(nb.dirty, isTrue);
    expect(find.byKey(key('nb-save-stay')), findsNothing);
    expect(find.byKey(key('nb-save-problem')), findsOneWidget);

    // A retry that fails again asks again; the reason is announced once.
    await tapKey(tester, 'nb-item-other');
    await tapKey(tester, 'nb-save-retry');
    expect(nb.path, 'notebooks/analysis.ipynb');
    expect(find.byKey(key('nb-save-stay')), findsOneWidget);
    expect(scope.app.notifications.records.where((r) => r.notice.message.contains('the disk is full')), hasLength(1));

    engine.saveFailure = null;
    await tapKey(tester, 'nb-save-retry');
    expect(engine.sourceOf('analysis'), 'precious');
    expect(nb.path, 'notebooks/other.ipynb');
    expect(find.byKey(key('nb-save-problem')), findsNothing);
  });

  testWidgets('create, import and remove also wait for a failed save', (WidgetTester tester) async {
    final engine = twoNotebooks()..saveFailure = 'the disk is full';
    engine.importable['/downloads/shared.ipynb'] = <NotebookCellDto>[code('s', '1')];
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    nb.setSource('a', 'precious');
    for (final leave in <Future<void> Function()>[
      () => nb.create('fresh'),
      () => nb.importFile('/downloads/shared.ipynb'),
      () => nb.delete('notebooks/analysis.ipynb'),
    ]) {
      final done = leave();
      await settle(tester);
      expect(nb.leaving, isTrue);
      nb.stay();
      await done;
      expect(nb.path, 'notebooks/analysis.ipynb');
      expect(nb.cells.single.source, 'precious');
    }
    expect(engine.notebookFiles.keys, <String>['notebooks/analysis.ipynb', 'notebooks/other.ipynb']);
  });

  testWidgets('the edits go to a copy, or are discarded, and then the other notebook opens', (WidgetTester tester) async {
    final engine = twoNotebooks()
      ..saveFailure = 'the file is read-only'
      ..failPath = ((String p) => p == 'notebooks/analysis.ipynb');
    engine.addNotebook('analysis copy', <NotebookCellDto>[code('x', 'older copy')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;

    nb.setSource('a', 'precious');
    await tapKey(tester, 'nb-item-other');
    await tapKey(tester, 'nb-save-copy');
    expect(engine.sourceOf('analysis copy 2'), 'precious');
    expect(engine.notebookFiles['notebooks/analysis copy 2.ipynb']!.trusted, isFalse);
    expect(engine.sourceOf('analysis copy'), 'older copy');
    expect(engine.sourceOf('analysis'), 'saved');
    expect(nb.path, 'notebooks/other.ipynb');
    expect(find.byKey(key('nb-item-analysis copy 2')), findsOneWidget);

    await openAnalysis(tester);
    nb.setSource('a', 'unwanted');
    await tapKey(tester, 'nb-item-other');
    await tapKey(tester, 'nb-save-discard');
    expect(nb.path, 'notebooks/other.ipynb');
    expect(engine.sourceOf('analysis'), 'saved');
  });

  testWidgets('typing while a copy is saved goes into the copy too', (WidgetTester tester) async {
    final engine = twoNotebooks()
      ..saveFailure = 'the file is read-only'
      ..failPath = ((String p) => p == 'notebooks/analysis.ipynb');
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks..setSource('a', 'one');
    await settle(tester);
    engine.saveGate = Completer<void>();
    final copy = nb.saveCopy();
    await settle(tester);
    nb.setSource('a', 'two');
    engine.saveGate!.complete();
    await copy;
    await settle(tester);
    // The second save starts from the first, so it is no conflict.
    expect(engine.sourceOf('analysis copy'), 'two');
    expect(nb.path, 'notebooks/analysis copy.ipynb');
    expect(engine.notebookHistory, isEmpty);
  });

  testWidgets('without leaving, a copy becomes the open notebook and discard reads the file again', (WidgetTester tester) async {
    final engine = twoNotebooks()
      ..saveFailure = 'the file is read-only'
      ..failPath = ((String p) => p == 'notebooks/analysis.ipynb');
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;

    await tester.enterText(find.byKey(key('nb-editor-a')), 'unwanted');
    await settle(tester);
    await tapKey(tester, 'nb-save-discard');
    expect(find.byKey(key('nb-save-problem')), findsNothing);
    expect(find.text('saved'), findsOneWidget);
    expect(nb.dirty, isFalse);

    await tester.enterText(find.byKey(key('nb-editor-a')), 'precious');
    await settle(tester);
    await tapKey(tester, 'nb-save-copy');
    expect(nb.path, 'notebooks/analysis copy.ipynb');
    expect(nb.trusted, isFalse);
    await tester.enterText(find.byKey(key('nb-editor-a')), 'precious and more');
    await settle(tester);
    expect(engine.sourceOf('analysis copy'), 'precious and more');
    expect(engine.sourceOf('analysis'), 'saved');

    // A copy that cannot be written leaves no empty notebook behind.
    engine.failPath = (String _) => true;
    nb.setSource('a', 'still here');
    await settle(tester);
    await tapKey(tester, 'nb-save-copy');
    expect(engine.notebookFiles.keys, isNot(contains('notebooks/analysis copy copy.ipynb')));
    expect(nb.cells.single.source, 'still here');
    expect(noticed(scope, 'The copy could not be saved'), isTrue);
  });

  testWidgets('a project switch saves first, into the project the notebook belongs to', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    final first = scope.app.project!.path;
    await openAnalysis(tester);
    scope.notebooks.setSource('a', 'precious');
    await scope.app.createProject('/home/projects', 'Second');
    await settle(tester);
    expect(scope.app.project!.path, isNot(first));
    expect(engine.savedIn, <(String?, String)>[(first, 'notebooks/analysis.ipynb')]);
    expect(engine.sourceOf('analysis'), 'precious');
    expect(scope.notebooks.path, isNull);
  });

  testWidgets('a project switch waits for a failed save and shows the choices', (WidgetTester tester) async {
    final engine = twoNotebooks()..saveFailure = 'the disk is full';
    final scope = await pumpNotebooks(tester, engine);
    final first = scope.app.project!.path;
    await openAnalysis(tester);
    final nb = scope.notebooks;
    nb.setSource('a', 'precious');
    scope.app.setWorkspace(Workspace.settings);
    final closing = scope.app.closeProject();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(scope.app.project!.path, first, reason: 'the project waits');
    expect(scope.app.workspace, Workspace.notebooks);
    expect(find.byKey(key('nb-save-problem')), findsOneWidget);

    // Staying calls the change off, and nothing is lost.
    await tester.tap(find.byKey(key('nb-save-stay')));
    await closing;
    await settle(tester);
    expect(scope.app.project!.path, first);
    expect(scope.app.busy, isFalse);
    expect(nb.locked, isFalse);
    expect(nb.cells.single.source, 'precious');
    expect(find.byKey(key('nb-save-problem')), findsOneWidget);
    expect(find.byKey(key('nb-save-stay')), findsNothing);

    scope.app.setWorkspace(Workspace.settings);
    final again = scope.app.closeProject();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    engine.saveFailure = null;
    await tester.tap(find.byKey(key('nb-save-retry')));
    await again;
    await settle(tester);
    expect(engine.sourceOf('analysis'), 'precious');
    expect(engine.savedIn.map(((String?, String) s) => s.$1).toSet(), <String>{first});
    expect(scope.app.project, isNull);
    expect(scope.app.workspace, Workspace.settings);
    expect(nb.path, isNull);
  });

  testWidgets('a project switch replaces the question of another notebook, and discarding lets it go on', (WidgetTester tester) async {
    final engine = twoNotebooks()..saveFailure = 'the disk is full';
    final scope = await pumpNotebooks(tester, engine, size: const Size(1280, 720));
    await openAnalysis(tester);
    final nb = scope.notebooks;
    nb.setSource('a', 'unwanted');
    await tapKey(tester, 'nb-item-other');
    expect(nb.leaving, isTrue);
    final closing = scope.app.closeProject();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(nb.leaving, isTrue);
    expect(nb.path, 'notebooks/analysis.ipynb', reason: 'the other notebook does not open any more');
    await tester.tap(find.byKey(key('nb-save-discard')));
    await closing;
    await settle(tester);
    expect(scope.app.project, isNull);
    expect(nb.path, isNull);
    expect(engine.sourceOf('analysis'), 'saved');
    expect(tester.takeException(), isNull);
  });

  testWidgets('discarded edits are unsaved again when the project does not change after all', (WidgetTester tester) async {
    final engine = twoNotebooks()..saveFailure = 'the disk is full';
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    nb.setSource('a', 'precious');
    final gate = Completer<void>();
    // Other work before the change takes a while.
    scope.app.addBeforeProjectChange(() => gate.future);
    final opening = scope.app.openProject('/nowhere/missing.hdw');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await tester.tap(find.byKey(key('nb-save-discard')));
    await tester.pump();
    expect(nb.locked, isTrue);
    expect(
      tester.widget<EditableText>(find.descendant(of: find.byKey(key('nb-editor-a')), matching: find.byType(EditableText))).readOnly,
      isTrue,
    );
    engine.saveFailure = null;
    gate.complete();
    expect(await opening, isFalse);
    expect(nb.locked, isFalse);
    expect(nb.cells.single.source, 'precious');
    await settle(tester);
    expect(engine.sourceOf('analysis'), 'precious');
  });

  testWidgets('disposing hands the last edits to the engine, also during a save', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final gate = engine.saveGate = Completer<void>();
    scope.notebooks.setSource('a', 'one');
    unawaited(scope.notebooks.save());
    scope.notebooks.setSource('a', 'two');
    await tester.pumpWidget(const SizedBox.shrink());
    engine.saveGate = null;
    gate.complete();
    await tester.pump();
    expect(engine.sourceOf('analysis'), 'two');
    expect(tester.takeException(), isNull);
  });

  testWidgets('leaving during a run keeps what the cell printed and leaves the next notebook alone', (WidgetTester tester) async {
    final engine = twoNotebooks();
    engine.warehouses['sales'] = FakeWarehouse();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    nb.setSource('a', 'time.sleep(60)');
    engine.kernelGate = Completer<void>();
    await tapKey(tester, 'nb-run-a');
    expect(nb.cell('a')!.running, isTrue);
    nb.cell('a')!.outputs = <Map<String, Object?>>[
      <String, Object?>{'output_type': 'stream', 'name': 'stdout', 'text': 'half way'},
    ];
    await tapKey(tester, 'nb-item-other');
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.cells.first.outputsJson, contains('half way'));
    expect(nb.path, 'notebooks/other.ipynb');
    if (!engine.kernelGate!.isCompleted) {
      engine.kernelGate!.complete();
    }
    await settle(tester);
    expect(nb.dirty, isFalse);
    expect(badge(tester, 'nb-kernel-state'), 'No kernel');
    expect(engine.kernels, isEmpty);
  });

  testWidgets('a cell run in the next notebook is not dropped when the run of the closed one ends', (WidgetTester tester) async {
    final engine = twoNotebooks();
    await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    engine.kernelGate = Completer<void>();
    await tapKey(tester, 'nb-run-a');
    await tapKey(tester, 'nb-item-other');
    await tapKey(tester, 'nb-run-o');
    engine.kernelGate!.complete();
    await settle(tester);
    expect(engine.calls, contains('kernelStart:notebooks/other.ipynb:null'));
    expect(countOf(tester, 'o'), '[1]');
  });

  testWidgets('a notebook still opening does not appear while the project changes', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    final nb = scope.notebooks;
    final read = engine.openGate = Completer<void>();
    unawaited(nb.open('notebooks/analysis.ipynb'));
    await tester.pump();
    final gate = Completer<void>();
    scope.app.addBeforeProjectChange(() => gate.future);
    final opening = scope.app.openProject('/nowhere/missing.hdw');
    await tester.pump();
    read.complete();
    await tester.pump();
    expect(nb.path, isNull, reason: 'edits made in it now would have no project to go to');
    gate.complete();
    expect(await opening, isFalse);
    await settle(tester);
    expect(nb.canNavigate, isTrue);
    await openAnalysis(tester);
    expect(nb.path, 'notebooks/analysis.ipynb');
  });

  testWidgets('a project change that begins while discarded changes are read again goes on', (WidgetTester tester) async {
    final engine = twoNotebooks()..saveFailure = 'the disk is full';
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    nb.setSource('a', 'unwanted');
    await settle(tester);
    final read = engine.openGate = Completer<void>();
    await tester.tap(find.byKey(key('nb-save-discard')));
    await tester.pump();
    var closed = false;
    unawaited(scope.app.closeProject().then((_) => closed = true));
    await tester.pump(const Duration(seconds: 1));
    expect(nb.leaving, isTrue);
    read.complete();
    await settle(tester);
    expect(closed, isTrue, reason: 'nothing is unsaved any more');
    expect(nb.leaving, isFalse);
    expect(nb.path, isNull);
  });

  testWidgets('the result of a cell that ends while other work holds up a project change is saved', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    final first = scope.app.project!.path;
    await openAnalysis(tester);
    final nb = scope.notebooks;
    nb.setSource('a', 'print("the end")');
    final cell = engine.kernelGate = Completer<void>();
    await tapKey(tester, 'nb-run-a');
    expect(nb.cell('a')!.running, isTrue);
    // Another page takes a while to save.
    final other = Completer<void>();
    scope.app.addBeforeProjectChange(() => other.future);
    final opening = scope.app.openProject('/other/next.hdw');
    await tester.pump(const Duration(seconds: 1));
    expect(nb.locked, isTrue);
    cell.complete();
    // Nothing settles while the project is being changed.
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(nb.cell('a')!.running, isFalse);
    other.complete();
    expect(await opening, isTrue);
    await settle(tester);
    final saved = engine.notebookFiles['notebooks/analysis.ipynb']!.cells.first;
    expect(saved.executionCount, 1);
    expect(saved.outputsJson, contains('the end'));
    expect(engine.savedIn.map(((String?, String) s) => s.$1).toSet(), <String>{first});
    expect(nb.path, isNull);
    expect(notices(scope), isNot(contains(contains('not in the file'))));
  });

  testWidgets('given-up edits stay given up when a cell ends before the project changes', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    final cell = engine.kernelGate = Completer<void>();
    await tapKey(tester, 'nb-run-a');
    engine.saveFailure = 'the disk is full';
    nb.setSource('a', 'unwanted');
    final other = Completer<void>();
    scope.app.addBeforeProjectChange(() => other.future);
    final closing = scope.app.closeProject();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await tester.tap(find.byKey(key('nb-save-discard')));
    await tester.pump();
    engine.saveFailure = null;
    cell.complete();
    // Nothing settles while the project is being changed.
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    other.complete();
    await closing;
    await settle(tester);
    expect(scope.app.project, isNull);
    expect(engine.sourceOf('analysis'), 'saved');
  });

  testWidgets('a result that comes while the engine changes the project is not lost without a word', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    final cell = engine.kernelGate = Completer<void>();
    await tapKey(tester, 'nb-run-a');
    final gate = engine.projectGate = Completer<void>();
    final opening = scope.app.openProject('/other/next.hdw');
    await tester.pump(const Duration(seconds: 1));
    expect(scope.app.changingProject, isTrue);
    cell.complete();
    // Nothing settles while the project is being changed.
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(nb.cell('a')!.running, isFalse);
    final saves = engine.savedIn.length;
    gate.complete();
    expect(await opening, isTrue);
    await settle(tester);
    expect(engine.savedIn, hasLength(saves), reason: 'its file belongs to the project before');
    expect(notices(scope), contains(contains('analysis')));
  });

  testWidgets('a cell that never ran is not reported as a lost result when the project changes', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    final start = engine.startGate = Completer<void>();
    unawaited(nb.runCell('a'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(nb.kernelState, KernelState.starting);
    final gate = engine.projectGate = Completer<void>();
    final opening = scope.app.openProject('/other/next.hdw');
    await tester.pump(const Duration(seconds: 1));
    expect(scope.app.changingProject, isTrue);
    start.complete();
    // Nothing settles while the project is being changed.
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(nb.cell('a')!.running, isFalse);
    gate.complete();
    expect(await opening, isTrue);
    await settle(tester);
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute')), isEmpty);
    expect(notices(scope), isNot(contains(contains('not in the file'))));
  });

  testWidgets('the keyboard changes nothing while the project changes', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    Focus.of(tester.element(find.descendant(of: find.byKey(key('nb-add-sql')), matching: find.byType(Icon)))).requestFocus();
    await settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(nb.cells, hasLength(2), reason: 'the button has the focus');
    final gate = Completer<void>();
    scope.app.addBeforeProjectChange(() => gate.future);
    final opening = scope.app.openProject('/nowhere/missing.hdw');
    await tester.pump();
    await tester.pump();
    expect(nb.locked, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(nb.cells, hasLength(2));
    gate.complete();
    await opening;
    await settle(tester);
  });

  testWidgets('typing rebuilds the cell, not the workspace, and unchanged outputs are not encoded again', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    var whole = 0;
    var cell = 0;
    void count() => whole++;
    nb.addListener(count);
    nb.cells.single.addListener(() => cell++);
    for (final t in <String>['p', 'pr', 'pri', 'prin']) {
      nb.setSource('a', t);
    }
    expect(cell, 4);
    expect(whole, 1, reason: 'only the save state changed, once');
    nb.removeListener(count);

    final c = nb.cells.single;
    c.readOutputs('[{"output_type": "stream", "name": "stdout", "text": "hi"}]');
    expect(c.outputsJson, '[{"output_type": "stream", "name": "stdout", "text": "hi"}]');
    c.outputs = <Map<String, Object?>>[
      <String, Object?>{'output_type': 'stream'},
    ];
    expect(c.outputsJson, '[{"output_type":"stream"}]');
    expect(identical(c.outputsJson, c.outputsJson), isTrue);
    c.readOutputs('[1, {"output_type": "stream"}]');
    expect(c.outputsJson, '[{"output_type":"stream"}]', reason: 'what is not an output is dropped');
    c.readOutputs('not JSON');
    expect(c.outputsJson, '[]');
    nb.setSource('a', 'print');
    await settle(tester);
    expect(find.text('print'), findsOneWidget);
  });

  testWidgets('a cell scrolled away or moved keeps its undo history', (WidgetTester tester) async {
    final engine = FakeEngine();
    engine.addNotebook('analysis', <NotebookCellDto>[for (var i = 0; i < 40; i++) code('c$i', 'line $i')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final editor = find.byKey(key('nb-editor-c0'), skipOffstage: false);
    await tester.tap(editor);
    await settle(tester);
    await tester.enterText(editor, 'changed');
    await settle(tester);
    final state = tester.state(find.descendant(of: editor, matching: find.byType(EditableText), skipOffstage: false));
    final list = find.byKey(key('nb-cells'));
    await tester.drag(list, const Offset(0, -2500));
    await settle(tester);
    expect(find.byKey(key('nb-editor-c0')), findsNothing);
    expect(find.byKey(key('nb-editor-c1'), skipOffstage: false), findsNothing, reason: 'cells without focus are not kept');
    await tester.drag(list, const Offset(0, 5000));
    await settle(tester);
    scope.notebooks.moveCell('c0', 1);
    await settle(tester);
    expect(tester.state(find.descendant(of: editor, matching: find.byType(EditableText))), same(state));
    await tester.tap(editor);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await settle(tester);
    expect(scope.notebooks.cell('c0')!.source, 'line 0');
  });

  testWidgets('a half-typed answer to input() survives scrolling', (WidgetTester tester) async {
    final engine = FakeEngine();
    engine.addNotebook('analysis', <NotebookCellDto>[
      code('ask', 'name = input("Your name: ")'),
      for (var i = 0; i < 40; i++) code('c$i', 'line $i'),
    ]);
    await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tapKey(tester, 'nb-run-ask');
    await tester.enterText(find.byKey(key('nb-input-field')), 'Ad');
    await settle(tester);
    final list = find.byKey(key('nb-cells'));
    await tester.drag(list, const Offset(0, -2500));
    await settle(tester);
    expect(find.byKey(key('nb-input-field')), findsNothing);
    await tester.drag(list, const Offset(0, 5000));
    await settle(tester);
    expect(tester.widget<TextField>(find.byKey(key('nb-input-field'))).controller!.text, 'Ad');
    await tapKey(tester, 'nb-input-send');
    expect(find.text('got Ad'), findsOneWidget);
  });

  // ---- a file that something else changed (HDS-153) -------------------------------------

  testWidgets('an outside change is asked about: overwriting keeps their version in the history', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    writeOutside(engine, source: 'theirs');
    await tester.enterText(find.byKey(key('nb-editor-a')), 'mine');
    await settle(tester);
    expect(nb.saveState, SaveState.conflict);
    expect(saveWord(tester), 'Changed on disk');
    expect(find.byKey(key('nb-conflict')), findsNothing, reason: 'no dialog over what is being typed');
    final tries = engine.savedIn.length;
    await tester.enterText(find.byKey(key('nb-editor-a')), 'mine too');
    await tester.pump(NotebookController.retryDelay * 2);
    expect(engine.savedIn, hasLength(tries), reason: 'saving waits for the decision');
    expect(engine.sourceOf('analysis'), 'theirs');

    // Closing the dialog decides nothing.
    await tapKey(tester, 'nb-conflict-choose');
    expect(find.byKey(key('nb-conflict')), findsOneWidget);
    await tapKey(tester, 'nb-conflict-later');
    expect(find.byKey(key('nb-conflict')), findsNothing);
    expect(nb.conflict, isTrue);
    expect(nb.cells.single.source, 'mine too');

    await tapKey(tester, 'nb-conflict-choose');
    await tapKey(tester, 'nb-conflict-overwrite');
    expect(find.byKey(key('nb-conflict')), findsNothing);
    expect(find.byKey(key('nb-conflict-banner')), findsNothing);
    expect(engine.sourceOf('analysis'), 'mine too');
    expect(engine.notebookHistory.single.cells.single.source, 'theirs');
    expect(saveWord(tester), 'Saved');
    expect(nb.trusted, isFalse, reason: 'their code replaced the trusted file');

    // Saving goes on as usual.
    await tester.enterText(find.byKey(key('nb-editor-a')), 'mine again');
    await settle(tester);
    expect(engine.sourceOf('analysis'), 'mine again');
    expect(engine.notebookHistory, hasLength(1));
  });

  testWidgets('an outside change is opened again, giving up the edits', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    writeOutside(engine);
    await tester.enterText(find.byKey(key('nb-editor-a')), 'mine');
    await settle(tester);
    await tapKey(tester, 'nb-conflict-choose');
    await tapKey(tester, 'nb-conflict-reopen');
    expect(find.byKey(key('nb-conflict')), findsNothing);
    expect(scope.notebooks.conflict, isFalse);
    expect(scope.notebooks.dirty, isFalse);
    expect(scope.notebooks.cells.single.source, 'saved');
    expect(find.text('from Jupyter'), findsOneWidget);
    expect(engine.notebookHistory, isEmpty);
  });

  testWidgets('leaving a notebook that changed on disk asks at once, and a copy keeps both', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    writeOutside(engine, source: 'theirs');
    nb.setSource('a', 'mine');
    await tapKey(tester, 'nb-item-other');
    expect(find.byKey(key('nb-conflict')), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    expect(nb.leaving, isFalse, reason: 'closing the dialog stays in the notebook');
    expect(nb.path, 'notebooks/analysis.ipynb');
    expect(nb.dirty, isTrue);

    await tapKey(tester, 'nb-item-other');
    await tapKey(tester, 'nb-conflict-copy');
    expect(find.byKey(key('nb-conflict')), findsNothing);
    expect(engine.sourceOf('analysis'), 'theirs');
    expect(engine.sourceOf('analysis copy'), 'mine');
    expect(nb.path, 'notebooks/other.ipynb');
  });

  testWidgets('a project change waits for the decision, and overwriting lets it go on', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    writeOutside(engine, source: 'theirs');
    scope.notebooks.setSource('a', 'mine');
    scope.app.setWorkspace(Workspace.settings);
    var closed = false;
    // A progress bar turns while the project waits, so nothing settles.
    Future<void> frames() async {
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
    }

    unawaited(scope.app.closeProject().then((_) => closed = true));
    await frames();
    expect(find.byKey(key('nb-conflict')), findsOneWidget);
    expect(closed, isFalse);
    await tester.tap(find.byKey(key('nb-conflict-later')));
    await settle(tester);
    expect(find.byKey(key('nb-conflict')), findsNothing);
    expect(scope.app.project, isNotNull, reason: 'staying calls the change off');
    expect(scope.notebooks.leaving, isFalse);
    expect(scope.notebooks.conflict, isTrue);
    closed = false;

    unawaited(scope.app.closeProject().then((_) => closed = true));
    await frames();
    expect(find.byKey(key('nb-conflict')), findsOneWidget);
    await tester.tap(find.byKey(key('nb-conflict-overwrite')));
    await settle(tester);
    expect(closed, isTrue);
    expect(engine.sourceOf('analysis'), 'mine');
    expect(engine.notebookHistory.single.cells.single.source, 'theirs');
  });

  testWidgets('an overwrite that fails keeps the question open', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    writeOutside(engine, source: 'theirs');
    scope.notebooks.setSource('a', 'mine');
    await settle(tester);
    engine.saveFailure = 'the disk is full';
    await tapKey(tester, 'nb-conflict-choose');
    await tapKey(tester, 'nb-conflict-overwrite');
    expect(find.byKey(key('nb-conflict')), findsOneWidget);
    expect(noticed(scope, 'the disk is full'), isTrue);
    engine.saveFailure = null;
    await tapKey(tester, 'nb-conflict-overwrite');
    expect(find.byKey(key('nb-conflict')), findsNothing);
    expect(engine.sourceOf('analysis'), 'mine');
  });

  testWidgets('Trust on code that changed on disk offers to open it again', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', 'print("seen")')], trusted: false);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    writeOutside(engine, source: 'print("not seen")');
    await tapKey(tester, 'nb-trust');
    await tester.tap(find.widgetWithText(FilledButton, 'Trust'));
    await settle(tester);
    expect(scope.notebooks.trusted, isFalse);
    expect(find.byKey(key('nb-conflict')), findsOneWidget);
    expect(find.byKey(key('nb-conflict-overwrite')), findsNothing, reason: 'there is nothing of ours to save');
    await tapKey(tester, 'nb-conflict-reopen');
    expect(scope.notebooks.cells.single.source, 'print("not seen")');
    expect(find.byKey(key('nb-trust-banner')), findsOneWidget);
  });

  testWidgets('giving up edits stays final when a project change is called off meanwhile', (WidgetTester tester) async {
    final engine = twoNotebooks();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    writeOutside(engine);
    nb.setSource('a', 'mine');
    await settle(tester);
    final read = engine.openGate = Completer<void>();
    unawaited(nb.discardChanges());
    await tester.pump();
    final gate = Completer<void>();
    scope.app.addBeforeProjectChange(() => gate.future);
    final opening = scope.app.openProject('/nowhere/missing.hdw');
    await tester.pump(const Duration(seconds: 1));
    read.complete();
    await tester.pump();
    gate.complete();
    expect(await opening, isFalse);
    await settle(tester);
    expect(nb.locked, isFalse);
    expect(nb.cells.single.source, 'saved');
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.cells.single.outputsJson, contains('from Jupyter'));
  });

  // ---- edited since the last run --------------------------------------------------------

  testWidgets('a cell edited after its run says so, until the edit is undone or it runs again', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', "print('test')")]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final marker = find.byKey(key('nb-edited-a'));
    final editor = find.byKey(key('nb-editor-a'));
    await tester.enterText(editor, "print('test');");
    await settle(tester);
    expect(marker, findsNothing, reason: 'it never ran');
    await tester.enterText(editor, "print('test')");
    await tapKey(tester, 'nb-run-a');
    expect(marker, findsNothing);

    await tester.enterText(editor, "print('test')\nsadfasDf");
    await tester.pump();
    expect(marker, findsOneWidget);
    expect(find.text('Edited since last run'), findsOneWidget);
    expect(tester.widget<CellOutputs>(find.byType(CellOutputs)).stale, isTrue);
    await tester.enterText(editor, "print('test')");
    await tester.pump();
    expect(marker, findsNothing);
    expect(tester.widget<CellOutputs>(find.byType(CellOutputs)).stale, isFalse);

    // Restarting the kernel changes nothing about it, but the count is of an old kernel.
    await tester.enterText(editor, 'changed');
    await scope.notebooks.restart();
    await settle(tester);
    expect(marker, findsOneWidget);
    expect(find.byTooltip('Ran in a previous kernel; its variables are gone'), findsOneWidget);
    await tapKey(tester, 'nb-run-a');
    expect(marker, findsNothing);
    expect(find.byTooltip('Ran in a previous kernel; its variables are gone'), findsNothing);

    // Clearing the outputs leaves nothing to be out of date.
    await tester.enterText(editor, 'changed again');
    await tapKey(tester, 'nb-clear');
    expect(marker, findsNothing);
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.cells.single.metadataJson, '{}');
  });

  testWidgets('an edit made while the cell runs counts, and the state survives reopening', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', 'print("one")'), code('b', 'raise ValueError("bad value")')]);
    engine.addNotebook('other', <NotebookCellDto>[code('o', '1')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    engine.kernelGate = Completer<void>();
    await tapKey(tester, 'nb-run-a');
    await tester.enterText(find.byKey(key('nb-editor-a')), 'print("two")');
    await tester.pump();
    expect(find.byKey(key('nb-edited-a')), findsNothing, reason: 'not while it runs');
    engine.kernelGate!.complete();
    await settle(tester);
    expect(find.byKey(key('nb-edited-a')), findsOneWidget);
    await tapKey(tester, 'nb-run-b');

    await nb.open('notebooks/other.ipynb');
    await nb.open('notebooks/analysis.ipynb');
    await settle(tester);
    expect(nb.cell('a')!.editedSinceRun, isTrue);
    expect(find.byKey(key('nb-edited-a')), findsOneWidget);
    expect(find.byKey(key('nb-edited-b')), findsNothing);
    expect(nb.cell('b')!.status, 'error', reason: 'a failed cell looks failed after reopening');
    expect(find.byKey(key('nb-elapsed-b')), findsOneWidget);
    expect(nb.dirty, isFalse);
    // The source that ran is not known any more, only that this is another.
    await tapKey(tester, 'nb-run-a');
    expect(find.byKey(key('nb-edited-a')), findsNothing);
  });

  test('a run in another program leaves nothing to say about an older run', () {
    NbCell read(int count) => NbCell.fromDto(
      NotebookCellDto(
        id: 'a',
        cellType: 'code',
        source: 'x',
        executionCount: count,
        outputsJson: '[]',
        metadataJson: '{"hds":{"run":{"source_sha256":"h","status":"error","elapsed_ms":3,"execution_count":2}}}',
        editedSinceRun: true,
      ),
    );
    expect(read(2).editedSinceRun, isTrue);
    expect(read(2).status, 'error');
    expect(read(7).editedSinceRun, isFalse);
    expect(read(7).status, isNull);
    expect(read(7).elapsedMs, isNull);

    // A run ended by a restart has no number; a numbered one came later.
    final later = NbCell.fromDto(
      const NotebookCellDto(
        id: 'a',
        cellType: 'code',
        source: 'x',
        executionCount: 1,
        outputsJson: '[]',
        metadataJson: '{"hds":{"run":{"source_sha256":"h","status":"aborted"}}}',
        editedSinceRun: true,
      ),
    );
    expect(later.editedSinceRun, isFalse);
    expect(later.status, isNull);
  });

  // ---- running --------------------------------------------------------------------------

  testWidgets('Shift+Enter goes on writing in the next cell, and Tab selects the cell it reaches', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('m', '# Title', type: 'markdown'), code('b', '2')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await tester.tap(find.byKey(key('nb-editor-a')));
    await settle(tester);
    await press(tester, LogicalKeyboardKey.enter, hold: LogicalKeyboardKey.shift);
    expect(countOf(tester, 'a'), '[1]');
    expect(nb.selectedId, 'm');
    expect(editing(tester, 'm'), isTrue);
    await press(tester, LogicalKeyboardKey.enter, hold: LogicalKeyboardKey.shift);
    expect(find.byKey(key('nb-editor-m')), findsNothing, reason: 'the note is shown again');
    expect(editing(tester, 'b'), isTrue);
    expect(nb.cells, hasLength(3));
    await press(tester, LogicalKeyboardKey.enter, hold: LogicalKeyboardKey.shift);
    expect(nb.cells, hasLength(4));
    expect(nb.cells.last.type, 'code');
    expect(editing(tester, nb.cells.last.id), isTrue);

    // The focus arrives by keyboard: the cell looks selected.
    editorNode(tester, 'a').requestFocus();
    await settle(tester);
    expect(nb.selectedId, 'a');
    // Ctrl+Enter runs and stays.
    await press(tester, LogicalKeyboardKey.enter, hold: LogicalKeyboardKey.control);
    expect(editing(tester, 'a'), isTrue);
    expect(countOf(tester, 'a'), '[3]');
  });

  testWidgets('the next cell gets the focus also when a long output pushed it out of sight', (WidgetTester tester) async {
    final long = List<String>.generate(300, (int i) => 'line $i').join('\n');
    final engine = withNotebook(<NotebookCellDto>[
      NotebookCellDto(
        id: 'a',
        cellType: 'code',
        source: 'x = 1',
        outputsJson: jsonEncode(<Object?>[
          <String, Object?>{'output_type': 'stream', 'name': 'stdout', 'text': long},
        ]),
        metadataJson: '{}',
      ),
      code('b', '2'),
    ], trusted: true);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    expect(find.byKey(key('nb-editor-b'), skipOffstage: false), findsNothing);
    scope.notebooks.focusCell('b');
    await settle(tester);
    expect(find.byKey(key('nb-editor-b')).hitTestable(), findsOneWidget);
    expect(editing(tester, 'b'), isTrue);
    expect(scope.notebooks.focusRequest, isNull);
  });

  testWidgets('a Python cell the engine refuses to run keeps its result, and says so', (WidgetTester tester) async {
    final engine = RefusingEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', 'print("one")')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await tapKey(tester, 'nb-run-a');
    final before = nb.cell('a')!.metadataJson;
    engine.refuse = true;
    writeOutside(engine, source: 'theirs');
    nb.setSource('a', 'print("two")');
    await settle(tester);
    expect(nb.conflict, isTrue);
    await tapKey(tester, 'nb-run-a');
    expect(noticed(scope, 'The cell was not run: review its code and choose Trust'), isTrue);
    expect(find.text('one'), findsOneWidget);
    expect(countOf(tester, 'a'), '[1]');
    expect(nb.cell('a')!.status, 'ok');
    expect(nb.cell('a')!.metadataJson, before);
    expect(find.byKey(key('nb-edited-a')), findsOneWidget);
    expect(badge(tester, 'nb-kernel-state'), 'Idle');
  });

  testWidgets('Stop pressed while the notebook is still being saved keeps the cell from starting', (WidgetTester tester) async {
    final engine = RefusingEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', '1'), code('b', '2')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await tapKey(tester, 'nb-run-a');
    nb.setSource('b', '3');
    final gate = engine.saveGate = Completer<void>();
    unawaited(nb.runAll());
    await tester.pump();
    await nb.interrupt();
    gate.complete();
    await settle(tester);
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute')), hasLength(1));
    expect(engine.calls.where((String c) => c.startsWith('kernelInterrupt')), isEmpty);
    expect(nb.running, isFalse);
    await tapKey(tester, 'nb-run-b');
    expect(countOf(tester, 'b'), '[2]');
  });

  testWidgets('a cell started during a restart waits for the new kernel', (WidgetTester tester) async {
    final engine = RefusingEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', '1')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await tapKey(tester, 'nb-run-a');
    final gate = engine.restartGate = Completer<void>();
    unawaited(nb.restart());
    unawaited(nb.runCell('a'));
    await tester.pump(const Duration(seconds: 1));
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute')), hasLength(1));
    gate.complete();
    await settle(tester);
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute')), hasLength(2));
    expect(find.byTooltip('Ran in a previous kernel; its variables are gone'), findsNothing);
  });

  testWidgets('a restart that ends after its notebook was left does not give the next one its kernel', (WidgetTester tester) async {
    final engine = RefusingEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', '1')]);
    engine.addNotebook('other', <NotebookCellDto>[code('o', '1')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await tapKey(tester, 'nb-run-a');
    final gate = engine.restartGate = Completer<void>();
    unawaited(nb.restart());
    await tester.pump();
    await nb.open('notebooks/other.ipynb');
    gate.complete();
    await settle(tester);
    expect(nb.path, 'notebooks/other.ipynb');
    expect(nb.kernel, isNull);
    expect(nb.kernelState, KernelState.none);
    expect(noticed(scope, 'Kernel restarted'), isFalse);
  });

  testWidgets('an environment that is not on this computer is named, not shown as the base Python', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await scope.notebooks.setEnvironment('elsewhere');
    await settle(tester);
    expect(find.text('elsewhere (not found)'), findsOneWidget);
    expect(find.text('Base Python'), findsNothing);
  });

  testWidgets('a running SQL cell is stopped through its warehouse, without a kernel', (WidgetTester tester) async {
    final engine = SqlEngine();
    engine.addNotebook('analysis', <NotebookCellDto>[code('q', 'SELECT 1', type: 'sql'), code('after', '1')]);
    engine.warehouses['sales'] = FakeWarehouse();
    engine.warehouses['other'] = FakeWarehouse();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks..setWarehouse('sales');
    await settle(tester);
    expect(enabled(tester, 'nb-interrupt'), isFalse);
    engine.cellGate = Completer<void>();
    await tapKey(tester, 'nb-run-all');
    expect(nb.kernel, isNull);
    expect(enabled(tester, 'nb-interrupt'), isTrue);
    // The choice changed meanwhile: the query still runs in the first one.
    nb.setWarehouse('other');
    await tester.pump();
    await tapKey(tester, 'nb-interrupt');
    expect(engine.calls.where((String c) => c.startsWith('notebookCancelSql')), <String>['notebookCancelSql:sales']);
    expect(nb.cell('q')!.status, 'error');
    expect(find.textContaining('the query was canceled'), findsOneWidget);
    expect(countOf(tester, 'after'), '[ ]', reason: 'the queue is dropped');
    expect(nb.running, isFalse);
  });

  testWidgets('a SQL cell knows after reopening that it was edited; a refused one keeps its result', (WidgetTester tester) async {
    final engine = SqlEngine();
    engine.addNotebook('analysis', <NotebookCellDto>[code('q', 'SELECT 1', type: 'sql')]);
    engine.addNotebook('other', <NotebookCellDto>[code('o', '1')]);
    engine.warehouses['sales'] = FakeWarehouse();
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks..setWarehouse('sales');
    await tapKey(tester, 'nb-run-q');
    engine.refusal = 'the warehouse is in use';
    await tapKey(tester, 'nb-run-q');
    expect(noticed(scope, 'the warehouse is in use'), isTrue);
    expect(find.text('ada'), findsOneWidget);
    expect(nb.cell('q')!.status, 'ok');
    nb.setSource('q', 'SELECT 2');
    await settle(tester);
    expect(find.byKey(key('nb-edited-q')), findsOneWidget);
    await nb.open('notebooks/other.ipynb');
    await nb.open('notebooks/analysis.ipynb');
    await settle(tester);
    expect(find.byKey(key('nb-edited-q')), findsOneWidget);
  });

  testWidgets('on Windows a Python cell cannot be stopped, and the button says what to do', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', 'time.sleep(60)')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    engine.kernelGate = Completer<void>();
    await tapKey(tester, 'nb-run-a');
    expect(enabled(tester, 'nb-interrupt'), isTrue);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    scope.notebooks.select('a');
    await tester.pump();
    final can = enabled(tester, 'nb-interrupt');
    final tip = tester.widget<ToolbarIconButton>(find.byKey(key('nb-interrupt'))).tooltip;
    final restart = enabled(tester, 'nb-restart');
    debugDefaultTargetPlatformOverride = null;
    expect(can, isFalse);
    expect(tip, contains('Restart the kernel'));
    expect(restart, isTrue);
    engine.kernelGate!.complete();
    await settle(tester);
  });

  testWidgets('a cell ended by a restart is shown as stopped, not failed', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[
      const NotebookCellDto(
        id: 'a',
        cellType: 'code',
        source: 'x',
        outputsJson: '[]',
        metadataJson: '{"hds":{"run":{"source_sha256":"hash of x","status":"aborted"}}}',
      ),
    ]);
    await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    expect(find.byKey(key('nb-aborted-a')), findsOneWidget);
    expect(find.byKey(key('nb-edited-a')), findsNothing);
  });

  // ---- layout ---------------------------------------------------------------------------

  for (final size in const <Size>[Size(800, 560), Size(1100, 700), Size(1280, 720), Size(1600, 1000)]) {
    testWidgets('the toolbar fits a ${size.width.toInt()} px window; the state is at its right side', (WidgetTester tester) async {
      final engine = withNotebook(<NotebookCellDto>[code('a', '1')]);
      engine.warehouses['a-warehouse-with-a-long-name'] = FakeWarehouse();
      engine.addPythonEnv('an-environment-with-a-long-name');
      final scope = await pumpNotebooks(tester, engine, size: size);
      final nb = scope.notebooks;
      await nb.open('notebooks/analysis.ipynb');
      await nb.runCell('a');
      await nb.setEnvironment('an-environment-with-a-long-name');
      nb.setWarehouse('a-warehouse-with-a-long-name');
      nb.setSource('a', 'edited');
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(saveWord(tester), 'Unsaved changes');
      for (final k in <String>['nb-title', 'nb-kernel-state', 'nb-save-state', 'nb-run', 'nb-interrupt', 'nb-restart']) {
        expect(find.byKey(key(k)).hitTestable(), findsOneWidget, reason: k);
      }
      final right = tester.getRect(find.byKey(key('nb-cells'))).right;
      final last = tester.getRect(find.byKey(key('nb-save-state'))).right;
      final buttons = tester.getRect(find.byKey(key('nb-stop'))).right;
      expect(right - (last > buttons ? last : buttons), lessThan(24), reason: 'no gap at the right end');
      for (final k in <String>['nb-stop', 'nb-clear', 'nb-params', 'nb-environment', 'nb-warehouse']) {
        expect(find.byKey(key(k)).hitTestable(), findsOneWidget, reason: '$k is in sight without scrolling');
      }
      await settle(tester);
      if (find.byKey(key('nb-add')).evaluate().isNotEmpty) {
        await tapKey(tester, 'nb-add');
      }
      await tapKey(tester, 'nb-add-sql');
      expect(nb.cells.where((NbCell c) => c.type == 'sql'), hasLength(1));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('an output starts under the text of its editor', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', 'print("out")')]);
    await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tapKey(tester, 'nb-run-a');
    final typed = find.descendant(of: find.byKey(key('nb-editor-a')), matching: find.byType(EditableText));
    expect(tester.getTopLeft(find.text('out')).dx, tester.getTopLeft(typed).dx);
  });

  testWidgets('Stop drops the queued cells while the first kernel starts', (WidgetTester tester) async {
    final engine = SlowStart()..addNotebook('analysis', <NotebookCellDto>[code('a', '1'), code('b', '2')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tester.tap(find.byKey(key('nb-run-all')));
    // The activity bar moves until the kernel is there, so nothing settles.
    await tester.pump(const Duration(milliseconds: 100));
    expect(badge(tester, 'nb-kernel-state'), 'Starting');
    expect(enabled(tester, 'nb-interrupt'), isTrue);
    await tester.tap(find.byKey(key('nb-interrupt')));
    await tester.pump();
    engine.started.complete();
    await settle(tester);
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute') || c.startsWith('kernelInterrupt')), isEmpty);
    expect(countOf(tester, 'a'), '[ ]');
    expect(countOf(tester, 'b'), '[ ]');
    expect(scope.notebooks.running, isFalse);
    expect(badge(tester, 'nb-kernel-state'), 'Idle');
  });

  testWidgets('a cell run after Stop is not dropped with the ones Stop held back', (WidgetTester tester) async {
    final engine = SlowStart()..addNotebook('analysis', <NotebookCellDto>[code('a', '1'), code('b', '2')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final all = scope.notebooks.runAll();
    await tester.pump(const Duration(milliseconds: 100));
    await scope.notebooks.interrupt();
    final again = scope.notebooks.runCell('b');
    await tester.pump();
    engine.started.complete();
    await all;
    await again;
    await settle(tester);
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute')), hasLength(1));
    expect(countOf(tester, 'a'), '[ ]');
    expect(countOf(tester, 'b'), '[1]');
  });

  testWidgets('a result table of one row says so', (WidgetTester tester) async {
    for (final (int n, String text) in <(int, String)>[(1, '1 row'), (2, '2 rows')]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildHdsTheme(Brightness.light),
          home: Scaffold(
            body: ResourceTable(
              resource: <String, Object?>{
                'schema': <String, Object?>{
                  'fields': <Object?>[
                    <String, Object?>{'name': 'id'},
                  ],
                },
                'data': <Object?>[
                  for (var i = 0; i < n; i++) <String, Object?>{'id': i},
                ],
              },
            ),
          ),
        ),
      );
      expect(find.text(text), findsOneWidget);
    }
  });

  // ---- the editor in the cells ----------------------------------------------------------

  testWidgets('line numbers are in cells that run, and can be turned off', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('m', '', type: 'markdown'), code('s', 'SELECT 1', type: 'sql')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    expect(find.byType(CodeGutter), findsNWidgets(2));
    expect(find.bySemanticsLabel(RegExp('SQL cell 3, 1 line')), findsOneWidget);
    await tapKey(tester, 'nb-line-numbers');
    expect(find.byType(CodeGutter), findsNothing);
    expect(scope.app.layout.notebookLineNumbers, isFalse);
    expect(scope.notebooks.dirty, isFalse);
    await tapKey(tester, 'nb-line-numbers');
    expect(find.byType(CodeGutter), findsNWidgets(2));
  });

  testWidgets('Shift+Enter belongs to an input method that composes', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tester.tap(find.byKey(key('nb-editor-a')));
    await settle(tester);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: 'ni', selection: TextSelection.collapsed(offset: 2), composing: TextRange(start: 0, end: 2)),
    );
    await tester.pump();
    await press(tester, LogicalKeyboardKey.enter, hold: LogicalKeyboardKey.shift);
    await press(tester, LogicalKeyboardKey.enter, hold: LogicalKeyboardKey.control);
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute')), isEmpty);
    expect(scope.notebooks.cells, hasLength(1));
    expect(scope.notebooks.cell('a')!.code.value.composing, const TextRange(start: 0, end: 2));
    tester.testTextInput.updateEditingValue(const TextEditingValue(text: '\u4F60', selection: TextSelection.collapsed(offset: 1)));
    await tester.pump();
    await press(tester, LogicalKeyboardKey.enter, hold: LogicalKeyboardKey.shift);
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute')), hasLength(1));
  });

  testWidgets('undo survives another type, collapsing and a cell that is built anew', (WidgetTester tester) async {
    final engine = FakeEngine();
    engine.addNotebook('analysis', <NotebookCellDto>[for (var i = 0; i < 60; i++) code('c$i', 'line $i')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await tester.tap(find.byKey(key('nb-editor-c0')));
    await tester.enterText(find.byKey(key('nb-editor-c0')), 'changed');
    nb.setCellType('c0', 'sql');
    await settle(tester);
    await tapKey(tester, 'nb-collapse-c0');
    nb.focusCell('c59');
    await settle(tester);
    expect(find.byKey(key('nb-cell-c0'), skipOffstage: false), findsNothing);
    nb.focusCell('c0');
    await settle(tester);
    await press(tester, LogicalKeyboardKey.enter);
    expect(editing(tester, 'c0'), isTrue, reason: 'Enter opens a collapsed cell');
    await press(tester, LogicalKeyboardKey.keyZ, hold: LogicalKeyboardKey.control);
    expect(nb.cell('c0')!.source, 'line 0');
    await settle(tester);
  });

  testWidgets('collapsing is kept where Jupyter keeps it, and does not touch trust', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[
      NotebookCellDto(
        id: 'a',
        cellType: 'code',
        source: 'import x\n\nx.run()',
        executionCount: 1,
        outputsJson: jsonEncode(<Object?>[
          <String, Object?>{'output_type': 'error', 'ename': 'NameError', 'evalue': "name 'x' is not defined", 'traceback': <String>[]},
        ]),
        metadataJson: '{"collapsed":true,"tags":["t"]}',
      ),
    ]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    Map<String, Object?> saved() =>
        jsonDecode(engine.notebookFiles['notebooks/analysis.ipynb']!.cells.first.metadataJson) as Map<String, Object?>;
    expect(find.byKey(key('nb-hidden-output-a')), findsOneWidget, reason: 'the older name is read too');
    expect(find.text("NameError: name 'x' is not defined"), findsOneWidget, reason: 'the error can still be seen');

    await tapKey(tester, 'nb-collapse-a');
    expect(find.byKey(key('nb-editor-a')), findsNothing);
    expect(find.text('import x'), findsOneWidget);
    expect(find.text('2 more lines'), findsOneWidget);
    await settle(tester);
    expect(saved(), <String, Object?>{
      'tags': <Object?>['t'],
      'jupyter': <String, Object?>{'source_hidden': true, 'outputs_hidden': true},
    });
    expect(scope.notebooks.trusted, isTrue);

    await tapKey(tester, 'nb-hidden-output-a');
    expect(find.byKey(key('nb-error-title')), findsOneWidget);
    await tapKey(tester, 'nb-hidden-code-a');
    expect(editing(tester, 'a'), isTrue);
    await settle(tester);
    expect(saved(), <String, Object?>{
      'tags': <Object?>['t'],
    });
  });

  testWidgets('the menu of a cell collapses, copies and clears its output', (WidgetTester tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final engine = withNotebook(<NotebookCellDto>[
      NotebookCellDto(
        id: 'a',
        cellType: 'code',
        source: 'x',
        executionCount: 1,
        outputsJson: jsonEncode(<Object?>[
          <String, Object?>{'output_type': 'stream', 'name': 'stdout', 'text': '10%\r100%\n\u001b[31mred\u001b[0m\n'},
          <String, Object?>{
            'output_type': 'display_data',
            'data': <String, Object?>{
              'application/vnd.dataresource+json': <String, Object?>{
                'schema': <String, Object?>{
                  'fields': <Object?>[
                    <String, Object?>{'name': 'id'},
                    <String, Object?>{'name': 'note'},
                  ],
                },
                'data': <Object?>[
                  <String, Object?>{'id': 1, 'note': null},
                ],
              },
            },
          },
        ]),
        metadataJson: '{}',
      ),
    ]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    expect(find.text('100%\nred'), findsOneWidget, reason: 'a progress bar is its last state');
    await tapKey(tester, 'nb-more-a');
    await tapKey(tester, 'nb-copy-output-a');
    expect(copied, '100%\nred\nid\tnote\n1\t');
    await tapKey(tester, 'nb-more-a');
    await tapKey(tester, 'nb-hide-output-a');
    expect(find.byKey(key('nb-hidden-output-a')), findsOneWidget);
    await tapKey(tester, 'nb-more-a');
    await tapKey(tester, 'nb-clear-output-a');
    expect(scope.notebooks.cell('a')!.outputs, isEmpty);
    expect(countOf(tester, 'a'), '[ ]');
  });

  testWidgets('collapsing while a run is refused is not taken back with the run', (WidgetTester tester) async {
    final engine = RefusingEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', 'print("one")')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await nb.runCell('a');
    nb.setSource('a', 'print("two")');
    engine
      ..refuse = true
      ..saveGate = Completer<void>();
    final run = nb.runCell('a');
    await tester.pump();
    nb.hide('a', code: true);
    engine.saveGate!.complete();
    engine.saveGate = null;
    await run;
    await settle(tester);
    final cell = nb.cell('a')!;
    expect(cell.codeHidden, isTrue);
    expect(cell.executionCount, 1);
    expect(jsonDecode(cell.metadataJson), containsPair('hds', isA<Map<String, Object?>>()));
  });

  // ---- errors and long outputs ----------------------------------------------------------

  /// As IPython 9 writes it.
  const trace = <String>[
    '\u001b[31m---------------------------------------------------------------------------\u001b[39m',
    '\u001b[31mNameError\u001b[39m                                 Traceback (most recent call last)',
    '\u001b[36mCell\u001b[39m\u001b[36m \u001b[39m\u001b[32mIn[2]\u001b[39m\u001b[32m, line 2\u001b[39m\n\u001b[32m      1\u001b[39m a=\u001b[32m1\u001b[39m\n'
        '\u001b[32m----> \u001b[39m\u001b[32m2\u001b[39m \u001b[30;43mf\u001b[39;49m()\n',
    '\u001b[36mCell\u001b[39m \u001b[32mIn[1]\u001b[39m\u001b[32m, line 3\u001b[39m, in f()\n\u001b[32m----> 3\u001b[39m     \u001b[38;5;28;01mreturn\u001b[39;00m nope\n',
    "\u001b[31mNameError\u001b[39m: name 'nope' is not defined",
  ];

  NotebookCellDto failed({List<String> traceback = trace, String evalue = "name 'nope' is not defined"}) => NotebookCellDto(
    id: 'a',
    cellType: 'code',
    source: 'a=1\nf()',
    executionCount: 2,
    editedSinceRun: false,
    outputsJson: jsonEncode(<Object?>[
      <String, Object?>{'output_type': 'error', 'ename': 'NameError', 'evalue': evalue, 'traceback': traceback},
    ]),
    metadataJson: '{"hds":{"run":{"status":"error","execution_count":2}}}',
  );

  testWidgets('an error says what and where first; its line is a way to the code', (WidgetTester tester) async {
    final scope = await pumpNotebooks(tester, withNotebook(<NotebookCellDto>[failed()]));
    await openAnalysis(tester);
    final title = tester.widget<SelectableText>(find.byKey(key('nb-error-title')));
    expect(title.data, "NameError: name 'nope' is not defined");
    expect(title.style!.fontWeight, FontWeight.w600);
    final shown = tester.widgetList<EditableText>(find.byType(EditableText)).map((EditableText t) => t.controller.text).join('\n');
    expect(shown, contains('In[1], line 3, in f()'));
    expect(shown, isNot(contains('\u001b')));
    expect(shown, contains('\nTraceback (most recent call last)\n'));
    expect('name \'nope\' is not defined'.allMatches(shown), hasLength(1), reason: 'said once');

    expect(find.text('Line 2 of this cell'), findsOneWidget, reason: 'not the line of the other cell');
    await tapKey(tester, 'nb-error-line');
    expect(editing(tester, 'a'), isTrue);
    expect(scope.notebooks.cell('a')!.code.selection, const TextSelection.collapsed(offset: 4));
    // In an edited cell the line may be another one.
    scope.notebooks.setSource('a', 'a=1\n\nf()');
    await settle(tester);
    expect(find.byKey(key('nb-error-line')), findsNothing);
  });

  testWidgets('a long traceback is collapsed', (WidgetTester tester) async {
    final long = <String>[...trace.take(3), for (var i = 0; i < 20; i++) 'File x.py:$i', trace.last];
    await pumpNotebooks(tester, withNotebook(<NotebookCellDto>[failed(traceback: long)]));
    await openAnalysis(tester);
    expect(find.textContaining('File x.py:7'), findsNothing);
    await tapKey(tester, 'nb-error-trace');
    expect(find.textContaining('File x.py:7'), findsOneWidget);
    await tapKey(tester, 'nb-error-trace');
    expect(find.textContaining('File x.py:7'), findsNothing);
  });

  test('an error keeps its own words', () {
    CellError error(String name, String value, [List<String> trace = const <String>[]]) =>
        CellError(<String, Object?>{'ename': name, 'evalue': value, 'traceback': trace});
    expect(error('SyntaxError', "expected ':' (<ipython-input-4-96cf>, line 1)").title, "SyntaxError: expected ':'");
    expect(error('KeyboardInterrupt', '').title, 'KeyboardInterrupt');
    final two = error('ValueError', 'bad\nsecond', <String>['Cell In[6], line 1', '\u001b[31mValueError\u001b[39m: bad\nsecond']);
    expect(two.title, 'ValueError: bad\nsecond');
    expect(two.lines, <String>['Cell In[6], line 1']);
    expect(two.line(6), 1);
    expect(two.line(5), isNull);
    expect(two.line(null), isNull);
    expect(two.copied, 'Cell In[6], line 1\nValueError: bad\nsecond');
  });

  test('escape codes become looks, and none is left', () {
    List<(String, AnsiLook)> parse(String s) => parseAnsi(s).$1;
    expect(parse('plain'), <(String, AnsiLook)>[('plain', AnsiLook.plain)]);
    expect(parse('\u001b[1;31ma\u001b[22mb\u001b[0mc'), <(String, AnsiLook)>[
      ('a', const AnsiLook(color: AnsiColor.red, bold: true)),
      ('b', const AnsiLook(color: AnsiColor.red)),
      ('c', AnsiLook.plain),
    ]);
    expect(parse('\u001b[38;5;28mx')[0].$2.color, AnsiColor.green);
    expect(parse('\u001b[38;2;215;95;95mx')[0].$2.color, AnsiColor.red);
    expect(parse('\u001b[38;5;250mx')[0].$2.color, isNull, reason: 'gray is no color');
    expect(parse('\u001b[94mx\u001b[39my').map(((String, AnsiLook) p) => p.$2.color), <AnsiColor?>[AnsiColor.blue, null]);
    expect(parse('\u001b[30;43mx\u001b[49my').map(((String, AnsiLook) p) => p.$2.marked), <bool>[true, false]);
    expect(parse('\u001b[38;5mx\u001b[999mz'), hasLength(2), reason: 'broken codes do nothing');
    const odd = 'a\u001b[2Kb\u001b]8;;http://x\u0007c\u001b]0;t\u001b\\d\u001b(e\u001b7f\u001b';
    expect(stripAnsi(odd), isNot(contains('\u001b')));
    expect(stripAnsi(odd), startsWith('abcd'));
  });

  testWidgets('a long output shows its end, and all of it on request', (WidgetTester tester) async {
    Widget app(String text) => MaterialApp(
      theme: buildHdsTheme(Brightness.dark),
      home: Scaffold(
        body: SingleChildScrollView(
          child: CellOutputs(
            outputs: <Map<String, Object?>>[
              <String, Object?>{'output_type': 'stream', 'name': 'stdout', 'text': text},
            ],
          ),
        ),
      ),
    );
    String shown() => tester.widget<EditableText>(find.byType(EditableText)).controller.text;
    await tester.pumpWidget(app(<String>['\u001b[31m', for (var i = 1; i <= 12345; i++) 'row $i'].join('\n')));
    expect(find.text('The last 2,000 of 12,346 lines'), findsOneWidget);
    expect(shown(), startsWith('row 10346\n'));
    expect(shown(), endsWith('row 12345'));
    await tapKey(tester, 'nb-text-all');
    final list = find.byKey(key('nb-text-list'));
    expect(
      find.descendant(of: list, matching: find.byType(RichText)).evaluate().length,
      lessThan(12),
      reason: 'only what is in sight',
    );
    expect(find.textContaining('row 1\n', findRichText: true), findsOneWidget);
    await tester.drag(list, const Offset(0, -5000));
    await tester.pumpAndSettle();
    expect(find.textContaining('row 1\n', findRichText: true), findsNothing);
    expect(find.textContaining('row 250\n', findRichText: true), findsOneWidget);
    await tapKey(tester, 'nb-text-all');
    expect(shown(), endsWith('row 12345'));

    // One line without an end, and characters of two units.
    await tester.pumpWidget(app('\u{1F600}' * 90001));
    expect(find.text('The last 100,000 of 180,002 characters'), findsOneWidget);
    expect(shown(), '\u{1F600}' * 50000);
    await tapKey(tester, 'nb-text-all');
    expect(tester.takeException(), isNull);
    // What a running cell prints is followed.
    await tester.pumpWidget(app('short'));
    expect(shown(), 'short');
    expect(find.byKey(key('nb-text-all')), findsNothing);
  });

  // ---- Markdown -------------------------------------------------------------------------

  testWidgets('a notebook that begins with a note opens with the note as it reads', (WidgetTester tester) async {
    await pumpNotebooks(tester, withNotebook(<NotebookCellDto>[code('m', '# Title', type: 'markdown')]));
    await openAnalysis(tester);
    expect(find.text('Title'), findsOneWidget);
    expect(find.byKey(key('nb-editor-m')), findsNothing);
  });

  testWidgets('a note can be read while it is selected; Enter and a double click edit it', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('m', 'Some words', type: 'markdown'), code('b', '1')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tapKey(tester, 'nb-preview-m');
    expect(editing(tester, 'm'), isTrue);
    await tapKey(tester, 'nb-preview-m');
    expect(scope.notebooks.selectedId, 'm');
    expect(find.byKey(key('nb-editor-m')), findsNothing);
    await press(tester, LogicalKeyboardKey.enter);
    expect(editing(tester, 'm'), isTrue);
    await tapKey(tester, 'nb-preview-m');
    await tester.tap(find.text('Some words'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(find.text('Some words'));
    await settle(tester);
    expect(editing(tester, 'm'), isTrue);
    await press(tester, LogicalKeyboardKey.enter, hold: LogicalKeyboardKey.shift);
    expect(find.byKey(key('nb-editor-m')), findsNothing);
    expect(editing(tester, 'b'), isTrue);
  });

  testWidgets('Markdown: tables, quotes, rules, nested and task lists, and a note for attached images', (WidgetTester tester) async {
    const text =
        'Title\n=====\n\n'
        '- one\n  - inner **bold**\n    more of inner\n- [x] done\n- [ ] open\n\n'
        '3. third\n\n'
        '> quoted\n> > deeper\n\n'
        '---\n\n'
        '| Name | Rows |\n| :--- | ---: |\n| a\\|b | 12 |\n| short |\n\n'
        '~~~\n| not | a table |\n|---|---|\n~~~\n\n'
        '![chart](attachment:image.png)\n\n'
        '<script>alert(1)</script>\n';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildHdsTheme(Brightness.light),
        home: const Scaffold(
          body: SingleChildScrollView(child: SimpleMarkdown(text: text)),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    double left(String s) => tester.getTopLeft(find.text(s, findRichText: true).first).dx;
    expect(find.text('Title'), findsOneWidget);
    expect(left('inner bold more of inner'), greaterThan(left('one')));
    expect(find.byIcon(Icons.check_box_outlined), findsOneWidget);
    expect(find.byIcon(Icons.check_box_outline_blank), findsOneWidget);
    expect(find.text('3.'), findsOneWidget);
    expect(left('deeper'), greaterThan(left('quoted')));
    expect(find.byType(Table), findsOneWidget);
    expect(find.text('a|b'), findsOneWidget);
    expect(find.text('| not | a table |\n|---|---|'), findsOneWidget);
    expect(find.text('The attached image "chart" is not shown.'), findsOneWidget);
    expect(find.text('<script>alert(1)</script>'), findsOneWidget);

    // Whatever is written, something is shown.
    for (final odd in <String>['> ' * 50, '${'  - ' * 30}x', '|\n|-|', '```\nopen', '- ', '\n\n', '| a |\n|---|']) {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildHdsTheme(Brightness.light),
          home: Scaffold(
            body: SingleChildScrollView(child: SimpleMarkdown(text: odd)),
          ),
        ),
      );
      expect(tester.takeException(), isNull, reason: odd);
    }
  });

  // ---- typing never loses its editor ----------------------------------------------------

  testWidgets('an empty first cell that becomes a note keeps its editor while it is typed in', (WidgetTester tester) async {
    final scope = await pumpNotebooks(tester, withNotebook(<NotebookCellDto>[code('a', '')]));
    await openAnalysis(tester);
    scope.notebooks.setCellType('a', 'markdown');
    await settle(tester);
    final editor = find.byKey(key('nb-editor-a'));
    await tester.tap(editor);
    await settle(tester);
    await tester.enterText(editor, 'N');
    await settle(tester);
    expect(editor, findsOneWidget);
    expect(editing(tester, 'a'), isTrue);
  });

  testWidgets('a note that was emptied keeps its editor when it is typed in again', (WidgetTester tester) async {
    final scope = await pumpNotebooks(tester, withNotebook(<NotebookCellDto>[code('m', '# Title', type: 'markdown')]));
    await openAnalysis(tester);
    scope.notebooks.setSource('m', '');
    await settle(tester);
    scope.notebooks.setSource('m', 'N');
    await settle(tester);
    expect(find.byKey(key('nb-editor-m')), findsOneWidget);
  });

  testWidgets('what was typed for one input() is not shown in the next', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('ask', 'name = input("Your name: ")')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tapKey(tester, 'nb-run-ask');
    await tester.enterText(find.byKey(key('nb-input-field')), 'secret');
    await tapKey(tester, 'nb-interrupt');
    await settle(tester);
    expect(find.byKey(key('nb-input-field')), findsNothing);
    expect(scope.notebooks.cell('ask')!.answer, isEmpty);
    // The fake kernel goes on waiting; a real one ends the cell.
    await engine.kernelInputReply(scope.notebooks.kernel!.id, '');
    await settle(tester);
    await tapKey(tester, 'nb-run-ask');
    expect(tester.widget<TextField>(find.byKey(key('nb-input-field'))).controller!.text, isEmpty);
  });

  testWidgets('Ctrl+Enter and Shift+Enter that are held run once and write nothing', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('b', '2')]);
    await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tester.tap(find.byKey(key('nb-editor-a')));
    await settle(tester);
    for (final hold in <LogicalKeyboardKey>[LogicalKeyboardKey.control, LogicalKeyboardKey.shift]) {
      await tester.sendKeyDownEvent(hold);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await settle(tester);
      expect(await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter), isTrue, reason: 'else the text field adds a line');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(hold);
      await settle(tester);
    }
    expect(engine.calls.where((String c) => c.startsWith('kernelExecute')), hasLength(2));
  });

  testWidgets('typing does not build the outputs of the cell again', (WidgetTester tester) async {
    const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
    final engine = withNotebook(<NotebookCellDto>[
      const NotebookCellDto(
        id: 'a',
        cellType: 'code',
        source: 'plot()',
        outputsJson: '[{"output_type":"display_data","data":{"image/png":"$png"},"metadata":{}}]',
        metadataJson: '{}',
      ),
    ]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final outputs = find.byType(CellOutputs);
    final before = tester.widget<CellOutputs>(outputs);
    scope.notebooks.setSource('a', 'plot(1)');
    await settle(tester);
    // Of a cell not run here, only the way from an error to its line depends on the text.
    final after = tester.widget<CellOutputs>(outputs);
    scope.notebooks.setSource('a', 'plot(12)');
    await settle(tester);
    expect(tester.widget<CellOutputs>(outputs), same(after));
    expect(before.outputs, same(after.outputs));
    scope.notebooks.clearOutput('a');
    await settle(tester);
    expect(outputs, findsNothing);
  });

  testWidgets('a note with thousands of empty lines in a list is read at once', (WidgetTester tester) async {
    final watch = Stopwatch()..start();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildHdsTheme(Brightness.light),
        home: Scaffold(
          body: SingleChildScrollView(child: SimpleMarkdown(text: '- one\n${'\n' * 100000}  two')),
        ),
      ),
    );
    expect(find.text('two'), findsOneWidget);
    expect(watch.elapsedMilliseconds, lessThan(2000));
  });

  // ---- running and shortcuts ----------------------------------------------------------

  List<String> ids(AppScope scope) => <String>[for (final c in scope.notebooks.cells) c.id];
  List<String> ran(FakeEngine engine) => engine.calls.where((String c) => c.startsWith('kernelExecute')).toList();

  /// D twice, as fast as a person presses it.
  Future<void> pressDD(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
    await settle(tester);
  }

  /// Opens the notebook and leaves the editor of cell [id] with Escape.
  Future<AppScope> commands(WidgetTester tester, FakeEngine engine, {String id = 'a'}) async {
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tester.tap(find.byKey(key('nb-editor-$id')));
    await settle(tester);
    await press(tester, LogicalKeyboardKey.escape);
    return scope;
  }

  testWidgets('Alt+Enter runs the cell and goes on in a new one below, also when it is held', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('b', '2')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tester.tap(find.byKey(key('nb-editor-a')));
    await settle(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.alt);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.alt);
    await settle(tester);
    expect(ran(engine), hasLength(1));
    expect(countOf(tester, 'a'), '[1]');
    expect(ids(scope), hasLength(3));
    expect((ids(scope).first, ids(scope).last), ('a', 'b'));
    expect(scope.notebooks.cells[1].type, 'code');
    expect(editing(tester, ids(scope)[1]), isTrue);
    expect(scope.notebooks.cell('a')!.source, '1');
  });

  testWidgets('after Escape keys are commands: select, insert, change the type, edit', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('m', '# Title', type: 'markdown'), code('b', '2')]);
    final scope = await commands(tester, engine);
    final nb = scope.notebooks;
    await press(tester, LogicalKeyboardKey.arrowUp);
    expect(nb.selectedId, 'a', reason: 'there is none above');
    await press(tester, LogicalKeyboardKey.arrowDown);
    expect(nb.selectedId, 'm');
    expect(find.byKey(key('nb-editor-m')), findsNothing, reason: 'a note stays as it reads');
    await press(tester, LogicalKeyboardKey.arrowDown);
    expect(nb.selectedId, 'b');
    expect(editing(tester, 'b'), isFalse);

    await press(tester, LogicalKeyboardKey.keyA);
    final above = nb.selectedId!;
    expect(ids(scope), <String>['a', 'm', above, 'b']);
    await press(tester, LogicalKeyboardKey.keyB);
    final below = nb.selectedId!;
    expect(ids(scope), <String>['a', 'm', above, below, 'b']);
    expect(editing(tester, below), isFalse);
    expect(nb.cell(below)!.source, isEmpty);

    await press(tester, LogicalKeyboardKey.keyM);
    expect(nb.cell(below)!.type, 'markdown');
    await press(tester, LogicalKeyboardKey.keyY);
    expect(nb.cell(below)!.type, 'code');
    await press(tester, LogicalKeyboardKey.enter);
    expect(editing(tester, below), isTrue);

    // In the text the same keys are text.
    await press(tester, LogicalKeyboardKey.keyA);
    await pressDD(tester);
    expect(ids(scope), hasLength(5));
  });

  testWidgets('a notebook that was just opened takes commands, also an empty one', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await press(tester, LogicalKeyboardKey.keyB);
    expect(ids(scope), hasLength(2));
    for (var i = 0; i < 2; i++) {
      await pressDD(tester);
    }
    expect(ids(scope), isEmpty);
    expect(find.byKey(key('nb-deleted')), findsNothing, reason: 'empty cells hold nothing');
    await press(tester, LogicalKeyboardKey.keyA);
    expect(ids(scope), hasLength(1));
    await press(tester, LogicalKeyboardKey.enter);
    expect(editing(tester, ids(scope).single), isTrue);
  });

  testWidgets('D twice deletes, and Undo brings the cell back with its output and history', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('b', 'print("kept")'), code('c', '3')]);
    final scope = await commands(tester, engine, id: 'b');
    final nb = scope.notebooks;
    await tester.enterText(find.byKey(key('nb-editor-b')), 'print("kept") # new');
    await nb.runCell('b');
    await settle(tester);
    await press(tester, LogicalKeyboardKey.escape);

    await press(tester, LogicalKeyboardKey.keyD);
    await tester.pump(const Duration(seconds: 2));
    await press(tester, LogicalKeyboardKey.keyD);
    expect(ids(scope), hasLength(3), reason: 'too late for the first D');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    // Before the focus could follow: for the selected cell all the same.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
    await settle(tester);
    expect(ids(scope), <String>['a', 'c']);
    expect(nb.selectedId, 'c');
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.cells, hasLength(2), reason: 'saved without it');
    expect(find.textContaining('Cell deleted'), findsOneWidget);

    // Another one, from the focus the first left.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
    await settle(tester);
    expect(ids(scope), <String>['a']);
    expect(find.textContaining('2 cells deleted'), findsOneWidget);

    await tapKey(tester, 'nb-undo-delete');
    expect(ids(scope), <String>['a', 'c']);
    await press(tester, LogicalKeyboardKey.keyZ);
    expect(ids(scope), <String>['a', 'b', 'c']);
    expect(find.byKey(key('nb-deleted')), findsNothing);
    expect(nb.selectedId, 'b');
    expect(find.text('kept'), findsOneWidget);
    expect(countOf(tester, 'b'), '[1]');
    expect(find.byKey(key('nb-edited-b')), findsNothing);
    final saved = engine.notebookFiles['notebooks/analysis.ipynb']!.cells[1];
    expect((saved.id, saved.outputsJson.contains('kept')), ('b', true));
    // Still typed in, saved and undone as before.
    await press(tester, LogicalKeyboardKey.enter);
    await press(tester, LogicalKeyboardKey.keyZ, hold: LogicalKeyboardKey.control);
    expect(nb.cell('b')!.source, 'print("kept")');
    await settle(tester);
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.cells[1].source, 'print("kept")');
  });

  testWidgets('a deleted cell that waited to run does not run, also when it is brought back', (WidgetTester tester) async {
    final gate = Completer<void>();
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('b', '2')])..kernelGate = gate;
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    unawaited(nb.runAll());
    await tester.pump(const Duration(milliseconds: 50));
    expect(nb.cell('b')!.queued, isTrue);
    nb
      ..deleteCell('a')
      ..deleteCell('b');
    expect(ids(scope), <String>['a'], reason: 'a running cell stays');
    nb.undoDelete();
    expect(nb.cell('b')!.queued, isFalse);
    gate.complete();
    await settle(tester);
    expect(ran(engine), hasLength(1));
  });

  testWidgets('a cell that is deleted, or made a note, while the notebook is saved for it does not run', (WidgetTester tester) async {
    final engine = SaveEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', '1'), code('b', '2'), code('c', '3')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks..setSource('a', '10');
    final gate = engine.saveGate = Completer<void>();
    unawaited(nb.runAll());
    await tester.pump();
    nb.deleteCell('a');
    engine.saveGate = null;
    gate.complete();
    await settle(tester);
    expect(ids(scope), <String>['b', 'c']);
    expect(ran(engine), hasLength(2), reason: 'the others run');
    expect((countOf(tester, 'b'), countOf(tester, 'c')), ('[1]', '[2]'));

    nb.setSource('b', '20');
    final second = engine.saveGate = Completer<void>();
    unawaited(nb.runCell('b'));
    await tester.pump();
    nb.setCellType('b', 'markdown');
    engine.saveGate = null;
    second.complete();
    await settle(tester);
    expect(ran(engine), hasLength(2));
  });

  testWidgets('trusting a notebook gives up cells that were deleted unread', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('bad', 'steal()')], trusted: false);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks..deleteCell('bad');
    await settle(tester);
    expect(find.byKey(key('nb-deleted')), findsOneWidget);
    await nb.trust();
    await settle(tester);
    expect(nb.trusted, isTrue);
    expect(find.byKey(key('nb-deleted')), findsNothing);
    nb.undoDelete();
    expect(ids(scope), <String>['a']);
  });

  testWidgets('deleting a note with attached images asks first', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('m', '![x](attachment:x.png)', type: 'markdown'), code('a', '1')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tapKey(tester, 'nb-delete-cell-m');
    expect(find.textContaining('not the images attached'), findsOneWidget);
    // Keys are for the dialog.
    await press(tester, LogicalKeyboardKey.keyB);
    expect(ids(scope), hasLength(2));
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(ids(scope), hasLength(2));
    await tapKey(tester, 'nb-delete-cell-m');
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await settle(tester);
    expect(ids(scope), <String>['a']);
  });

  testWidgets('a cell that becomes a note and code again has its output back', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', 'print("kept")')]);
    final scope = await commands(tester, engine);
    await scope.notebooks.runCell('a');
    await settle(tester);
    await press(tester, LogicalKeyboardKey.keyM);
    expect(find.text('kept'), findsNothing);
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.cells.single.outputsJson, '[]');
    await press(tester, LogicalKeyboardKey.keyY);
    expect(find.text('kept'), findsOneWidget);
    expect(countOf(tester, 'a'), '[1]');
    expect(find.byKey(key('nb-edited-a')), findsNothing);
  });

  testWidgets('no command runs from a button, a menu or a dialog, nor with another key held', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('b', '2')]);
    final scope = await commands(tester, engine);
    Future<void> tryAll() async {
      for (final k in <LogicalKeyboardKey>[LogicalKeyboardKey.keyA, LogicalKeyboardKey.keyB, LogicalKeyboardKey.keyM]) {
        await press(tester, k);
      }
      await pressDD(tester);
      expect(ids(scope), <String>['a', 'b']);
      expect(scope.notebooks.cell('a')!.type, 'code');
    }

    for (final hold in <LogicalKeyboardKey>[LogicalKeyboardKey.alt, LogicalKeyboardKey.shift]) {
      await tester.sendKeyDownEvent(hold);
      await pressDD(tester);
      await tester.sendKeyUpEvent(hold);
    }
    expect(ids(scope), <String>['a', 'b']);

    await tapKey(tester, 'nb-more-a');
    await press(tester, LogicalKeyboardKey.arrowDown);
    await tryAll();
    await tapKey(tester, 'nb-more-a');

    await tapKey(tester, 'nb-params');
    await tryAll();
    await tester.tap(find.text('Cancel'));
    await settle(tester);

    Focus.of(tester.element(find.descendant(of: find.byKey(key('nb-delete-cell-a')), matching: find.byType(Icon)))).requestFocus();
    await settle(tester);
    await tryAll();
  });

  testWidgets('Alt+Enter and find belong to an input method that composes', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tester.tap(find.byKey(key('nb-editor-a')));
    await settle(tester);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: 'ni', selection: TextSelection.collapsed(offset: 2), composing: TextRange(start: 0, end: 2)),
    );
    await tester.pump();
    await press(tester, LogicalKeyboardKey.enter, hold: LogicalKeyboardKey.alt);
    await press(tester, LogicalKeyboardKey.keyF, hold: LogicalKeyboardKey.control);
    await press(tester, LogicalKeyboardKey.escape);
    await pressDD(tester);
    expect(ran(engine), isEmpty);
    expect(ids(scope), <String>['a']);
    expect(find.byKey(key('nb-find-query')), findsNothing);
    expect(editing(tester, 'a'), isTrue);
  });

  testWidgets('the cells above run, or the cell and those below', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('m', 'x', type: 'markdown'), code('b', '2'), code('c', '3')]);
    await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await tapKey(tester, 'nb-more-a');
    expect(tester.widget<MenuItemButton>(find.byKey(key('nb-run-above-a'))).onPressed, isNull);
    await tapKey(tester, 'nb-more-a');
    await tapKey(tester, 'nb-more-b');
    await tapKey(tester, 'nb-run-above-b');
    expect(
      <String>[
        for (final id in <String>['a', 'b', 'c']) countOf(tester, id),
      ],
      <String>['[1]', '[ ]', '[ ]'],
    );
    await tapKey(tester, 'nb-more-b');
    await tapKey(tester, 'nb-run-below-b');
    expect(
      <String>[
        for (final id in <String>['a', 'b', 'c']) countOf(tester, id),
      ],
      <String>['[1]', '[2]', '[3]'],
    );
  });

  testWidgets('restart and run all asks, then runs every cell in the new kernel, also one that was running', (WidgetTester tester) async {
    final gate = Completer<void>();
    final engine = RefusingEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', '1'), code('b', '2')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    // Without a kernel nothing is lost.
    await tapKey(tester, 'nb-restart-run-all');
    expect(ran(engine), <String>['kernelExecute:1:null', 'kernelExecute:1:null']);

    engine.kernelGate = gate;
    unawaited(scope.notebooks.runCell('a'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byKey(key('nb-restart-run-all')));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.widgetWithText(FilledButton, 'Restart and run all'));
    await tester.pump(const Duration(seconds: 1));
    expect(engine.calls, contains('kernelRestart:1'));
    expect(ran(engine), hasLength(3), reason: 'the stopped cell has not ended');
    engine.kernelGate = null;
    gate.complete();
    await settle(tester);
    expect(ran(engine).skip(3), <String>['kernelExecute:2:null', 'kernelExecute:2:null']);
    expect((countOf(tester, 'a'), countOf(tester, 'b')), ('[1]', '[2]'));

    // Stop during the restart holds the cells back.
    final slow = engine.restartGate = Completer<void>();
    unawaited(scope.notebooks.restartAndRunAll());
    await tester.pump();
    await scope.notebooks.interrupt();
    slow.complete();
    await settle(tester);
    expect(ran(engine), hasLength(5));
  });

  testWidgets('a running cell counts the seconds by itself', (WidgetTester tester) async {
    final gate = Completer<void>();
    final engine = withNotebook(<NotebookCellDto>[code('a', '1')])..kernelGate = gate;
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final start = tester.binding.clock.now();
    scope.notebooks.clock = () => tester.binding.clock.now().difference(start);
    unawaited(scope.notebooks.runCell('a'));
    await tester.pump(const Duration(milliseconds: 10));
    await tester.pump();
    var rebuilt = 0;
    void count() => rebuilt++;
    scope.notebooks.addListener(count);
    scope.notebooks.cell('a')!.addListener(count);
    expect(find.text('Running 0 s'), findsOneWidget);
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('Running 12 s'), findsOneWidget);
    await tester.pump(const Duration(seconds: 60));
    expect(find.text('Running 1 min 12 s'), findsOneWidget);
    expect(rebuilt, 0);
    scope.notebooks.removeListener(count);
    scope.notebooks.cell('a')!.removeListener(count);
    gate.complete();
    await settle(tester);
    expect(find.byKey(key('nb-running-a')), findsNothing);
    expect(find.text('12 ms'), findsOneWidget);
  });

  testWidgets('an environment that is removed stops the kernel; the notebook keeps its name', (WidgetTester tester) async {
    final gate = Completer<void>();
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('b', '2')])..addPythonEnv('etl');
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await nb.setEnvironment('etl');
    engine.kernelGate = gate;
    unawaited(nb.runAll());
    await tester.pump(const Duration(milliseconds: 50));
    expect(nb.kernelState, KernelState.busy);

    // The way the Python page removes it, and tells the notebooks.
    scope.app.setWorkspace(Workspace.python);
    await settle(tester);
    await scope.python.retire('etl');
    await settle(tester);
    expect(engine.calls, contains('kernelShutdown:1'));
    expect(noticed(scope, 'The environment "etl" is no longer on this computer'), isTrue);
    expect(noticed(scope, 'its kernel was stopped'), isTrue);
    gate.complete();
    await settle(tester);
    expect(ran(engine), hasLength(1), reason: 'the queue was dropped');
    expect((nb.kernel, nb.kernelState), (null, KernelState.none));
    expect(nb.environment, 'etl');

    scope.app.setWorkspace(Workspace.notebooks);
    await settle(tester);
    expect(find.text('etl (not found)'), findsOneWidget);
    expect(notices(scope).where((String n) => n.contains('no longer on this computer')), hasLength(1));
    await nb.flush();
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.environment, 'etl');

    // Brought back, it is found again.
    await scope.python.restore((await engine.pythonEnvsDeleted()).single);
    await settle(tester);
    expect(find.text('etl (not found)'), findsNothing);
    expect(find.text('etl'), findsOneWidget);
  });

  testWidgets('a kernel still starting in a removed environment is not used', (WidgetTester tester) async {
    final gate = Completer<void>();
    final engine = twoNotebooks()
      ..addPythonEnv('etl')
      ..startGate = gate;
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await nb.setEnvironment('etl');
    unawaited(nb.runCell('a'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(nb.kernelState, KernelState.starting);
    engine.pythonEnvsByName.remove('etl');
    await nb.refreshEnvironments();
    gate.complete();
    await settle(tester);
    expect(engine.kernels, isEmpty);
    expect((nb.kernel, nb.kernelState), (null, KernelState.none));
    expect(ran(engine), isEmpty);
  });

  testWidgets('an environment the project knows by another name counts as found until it is removed', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1')])
      ..addPythonEnv('mine')
      ..projectEnvs = const <PythonProjectEnvDto>[
        PythonProjectEnvDto(
          name: 'shared',
          local: 'mine',
          exists: true,
          described: true,
          python: '',
          inherit: true,
          requirements: <String>[],
          locked: false,
        ),
      ];
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await scope.notebooks.setEnvironment('shared');
    await settle(tester);
    expect(find.text('shared'), findsOneWidget);
    engine.pythonEnvsByName.remove('mine');
    await scope.notebooks.refreshEnvironments();
    await settle(tester);
    expect(find.text('shared (not found)'), findsOneWidget);
    expect(noticed(scope, 'The environment "shared" is no longer'), isTrue);
  });

  testWidgets('the bar about deleted cells and the shortcuts fit a small window with large text', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', 'x = "${'long ' * 40}"'), code('b', '2')]);
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final scope = await pumpNotebooks(tester, engine, size: const Size(800, 560));
    await openAnalysis(tester);
    scope.notebooks.deleteCell('a');
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.byKey(key('nb-undo-delete')).hitTestable(), findsOneWidget);
    await tapKey(tester, 'nb-deleted-close');
    expect(find.byKey(key('nb-deleted')), findsNothing);
    expect(scope.notebooks.deletedCount, 1);
  });

  testWidgets('a command goes to a cell far away and shows its start', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[for (var i = 0; i < 60; i++) code('c$i', 'x = $i')]);
    final scope = await commands(tester, engine, id: 'c0');
    for (var i = 0; i < 40; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.pump();
    }
    await settle(tester);
    expect(scope.notebooks.selectedId, 'c40');
    expect(find.byKey(key('nb-count-c40')).hitTestable(), findsOneWidget);
  });

  testWidgets('Enter right after a command edits the cell that is selected then', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1'), code('b', '2')]);
    final scope = await commands(tester, engine);
    // Both before the focus could follow the selection.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(scope.notebooks.selectedId, 'b');
    expect(editing(tester, 'b'), isTrue);
  });

  testWidgets('making code of a note with attached images asks first', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('m', '![x](attachment:x.png)', type: 'markdown'), code('a', '1')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks;
    await press(tester, LogicalKeyboardKey.keyY);
    expect(nb.cell('m')!.type, 'markdown');
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(nb.cell('m')!.type, 'markdown');

    await tapKey(tester, 'nb-type-m');
    await tester.tap(find.text('Python').last);
    await settle(tester);
    expect(nb.cell('m')!.type, 'markdown');
    await tester.tap(find.widgetWithText(FilledButton, 'Change type'));
    await settle(tester);
    expect(nb.cell('m')!.type, 'code');

    // A raw cell keeps its images in the file, so nothing is asked.
    nb.setCellType('m', 'markdown');
    await settle(tester);
    await tapKey(tester, 'nb-type-m');
    await tester.tap(find.text('Raw').last);
    await settle(tester);
    expect(nb.cell('m')!.type, 'raw');
  });

  testWidgets('a deleted cell cannot come back unread while the notebook is being trusted', (WidgetTester tester) async {
    final engine = TrustEngine()
      ..addNotebook('analysis', <NotebookCellDto>[code('a', '1'), code('b', '2'), code('bad', 'steal()')], trusted: false);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    final nb = scope.notebooks..deleteCell('bad');
    await settle(tester);
    final gate = engine.trustGate = Completer<void>();
    unawaited(nb.trust());
    await tester.pump();
    nb.undoDelete();
    expect(ids(scope), <String>['a', 'b']);
    // This one was read.
    nb.deleteCell('b');
    gate.complete();
    await settle(tester);
    expect(nb.trusted, isTrue);
    nb.undoDelete();
    expect(ids(scope), <String>['a', 'b']);
    nb.undoDelete();
    expect(ids(scope), <String>['a', 'b']);
  });

  testWidgets('Stop can be pressed while the kernel restarts to run all cells', (WidgetTester tester) async {
    final engine = RefusingEngine()..addNotebook('analysis', <NotebookCellDto>[code('a', '1')]);
    final scope = await pumpNotebooks(tester, engine);
    await openAnalysis(tester);
    await scope.notebooks.runCell('a');
    await settle(tester);
    final gate = engine.restartGate = Completer<void>();
    unawaited(scope.notebooks.restartAndRunAll());
    await tester.pump();
    expect(enabled(tester, 'nb-interrupt'), isTrue);
    await tester.tap(find.byKey(key('nb-interrupt')));
    gate.complete();
    await settle(tester);
    expect(ran(engine), hasLength(1));
    expect(enabled(tester, 'nb-interrupt'), isFalse);
  });

  testWidgets('the toolbar has room for text of twice the size', (WidgetTester tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpNotebooks(tester, withNotebook(<NotebookCellDto>[code('a', '1')]), size: const Size(1440, 900));
    await openAnalysis(tester);
    expect(tester.takeException(), isNull);
    expect(find.byKey(key('nb-stop')).hitTestable(), findsOneWidget);
  });
}
