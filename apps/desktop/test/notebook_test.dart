import 'dart:async';
import 'dart:convert';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/notebooks/notebook_controller.dart';
import 'package:handu_forge/src/notebooks/notebook_page.dart' show NotebookPage, networkLabel;
import 'package:handu_forge/src/notebooks/notebook_outputs.dart';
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

  String sourceOf(String name) => notebookFiles['notebooks/$name.ipynb']!.cells.first.source;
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

ValueKey<String> key(String k) => ValueKey<String>(k);

bool noticed(AppScope scope, String part) => scope.app.notifications.records.any((r) => r.notice.message.contains(part));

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
    expect(tester.widget<Text>(find.byKey(key('nb-save-state'))).data, 'Unsaved');
    await tester.tap(find.byKey(key('nb-run-first-cell')));
    await settle(tester);
    expect(find.text('hello'), findsOneWidget);
    expect(countOf(tester, 'first-cell'), '[1]');
    expect(badge(tester, 'nb-kernel-state'), 'Idle');
    expect(engine.calls.where((String c) => c.startsWith('kernelStart')), hasLength(1));

    // Shift+Enter in the editor runs the cell and adds focus to the next one.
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
    expect(saved.cells.map((NotebookCellDto c) => c.executionCount), <int?>[1, 2]);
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

  testWidgets('the Python interpreter is chosen by file, and cleared', (WidgetTester tester) async {
    final engine = FakeEngine();
    final dialogs = NbDialogs()..opens.addAll(<String>['/home/me/notes.txt', '/opt/py311/bin/python3']);
    final scope = await pumpNotebooks(tester, engine, dialogs: dialogs);

    await tester.tap(find.byKey(key('nb-python-choose')));
    await settle(tester);
    await tester.tap(find.byKey(key('nb-python-pick')));
    await settle(tester);
    expect(noticed(scope, 'is not a Python interpreter'), isTrue);

    await tester.tap(find.byKey(key('nb-python-choose')));
    await settle(tester);
    await tester.tap(find.byKey(key('nb-python-pick')));
    await settle(tester);
    expect(find.text('/opt/py311/bin/python3'), findsOneWidget);
    expect(find.text('chosen in this app'), findsOneWidget);

    await tester.tap(find.byKey(key('nb-python-choose')));
    await settle(tester);
    await tester.tap(find.text('Clear Choice'));
    await settle(tester);
    expect(find.text('Not ready'), findsOneWidget);
    expect(find.textContaining('No Python is set up'), findsOneWidget);
    expect(enabled(tester, 'nb-env-new'), isFalse);
    expect(engine.calls, contains('pythonSetInterpreter:null'));
  });

  testWidgets('network access for Python is blocked and allowed, and offline mode keeps it blocked', (WidgetTester tester) async {
    final engine = FakeEngine();
    await pumpNotebooks(tester, engine);
    expect(find.text('Network: kernels may reach the network'), findsOneWidget);

    await tester.tap(find.byKey(key('nb-python-network')));
    await settle(tester);
    expect(engine.calls, contains('pythonSetBlockNetwork:true'));
    expect(find.text('Network: blocked for kernels and the programs they start'), findsOneWidget);

    // Offline mode blocks it whatever the switch says.
    engine.pythonOffline = true;
    await tester.tap(find.byKey(key('nb-python-network')));
    await settle(tester);
    expect(engine.calls, contains('pythonSetBlockNetwork:false'));
    expect(find.text('Network: blocked for kernels and the programs they start (offline mode)'), findsOneWidget);
  });

  test('the network label says when the block cannot be enforced', () {
    const py = PythonStatusDto(
      source: 'configured',
      limitsEnforced: true,
      networkBlocked: true,
      networkBlockSetting: false,
      networkBlockAvailable: false,
    );
    expect(
      networkLabel(py),
      'Network: must be blocked (offline mode), which this operating system cannot enforce yet, so kernels will not start',
    );
  });

  testWidgets('kernel memory and processor time limits are set, checked and cleared', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpNotebooks(tester, engine);
    expect(find.text('Kernels have no memory or processor time limit'), findsOneWidget);

    Future<void> setLimits(String memory, String cpu) async {
      await tester.tap(find.byKey(key('nb-python-limits')));
      await settle(tester);
      await tester.enterText(find.byKey(key('nb-limit-memory')), memory);
      await tester.enterText(find.byKey(key('nb-limit-cpu')), cpu);
      await tester.tap(find.byKey(key('nb-limit-save')));
      await settle(tester);
    }

    await setLimits('2048', '600');
    expect(engine.calls, contains('pythonSetLimits:2048:600'));
    expect(find.text('Kernel limits: memory 2048 MiB · processor time 600 s'), findsOneWidget);

    await setLimits('lots', '');
    expect(noticed(scope, 'Limits need whole numbers'), isTrue);
    await setLimits('100', '');
    expect(noticed(scope, 'between 512 MiB and 4 TiB'), isTrue);
    expect(find.text('Kernel limits: memory 2048 MiB · processor time 600 s'), findsOneWidget);

    await setLimits('', '');
    expect(engine.calls, contains('pythonSetLimits:null:null'));
    expect(find.text('Kernels have no memory or processor time limit'), findsOneWidget);
  });

  testWidgets('environments are created, get offline packages, export and are moved aside', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[code('a', '1')]);
    final dialogs = NbDialogs();
    final scope = await pumpNotebooks(tester, engine, dialogs: dialogs);

    await tester.tap(find.byKey(key('nb-env-new')));
    await settle(tester);
    await tester.enterText(find.byKey(key('field-Name')), 'etl');
    await tester.tap(find.byKey(key('fields-confirm')));
    await settle(tester);
    expect(find.byKey(key('nb-env-etl')), findsOneWidget);
    expect(engine.calls, contains('pythonEnvCreate:etl:true'));

    // Packages: a wheel, then a requirements file with a folder of wheels.
    await tester.tap(find.byKey(key('nb-env-packages-etl')));
    await settle(tester);
    expect(find.text('7.4.0 · from the base Python'), findsOneWidget);
    expect(find.byKey(key('nb-pkg-remove-pip')), findsNothing);
    dialogs.opens.add('/wheels/polars-1.20.0-py3-none-any.whl');
    await tester.tap(find.byKey(key('nb-pkg-wheel')));
    await settle(tester);
    expect(find.byKey(key('nb-pkg-polars')), findsOneWidget);
    dialogs.opens.add('/wheels/requirements.txt');
    dialogs.folders.add('/wheels');
    await tester.tap(find.byKey(key('nb-pkg-requirements')));
    await settle(tester);
    expect(engine.calls, contains('pythonEnvInstall:etl::/wheels/requirements.txt:/wheels'));
    dialogs.saves.add('/exports/requirements.txt');
    await tester.tap(find.byKey(key('nb-pkg-export')));
    await settle(tester);
    expect(engine.calls, contains('pythonEnvExport:etl:/exports/requirements.txt'));

    await tester.tap(find.byKey(key('nb-pkg-remove-polars')));
    await settle(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await settle(tester);
    expect(find.byKey(key('nb-pkg-polars')), findsNothing);
    await tester.tap(find.text('Close'));
    await settle(tester);

    // The notebook uses the environment; its kernel starts in it.
    await openAnalysis(tester);
    await tester.tap(find.byKey(key('nb-environment')));
    await settle(tester);
    await tester.tap(find.text('etl').last);
    await settle(tester);
    await tester.tap(find.byKey(key('nb-run-a')));
    await settle(tester);
    expect(engine.calls, contains('kernelStart:notebooks/analysis.ipynb:etl'));

    // Removing it confirms, stops the kernel and returns the notebook to the base Python.
    await tester.tap(find.byKey(key('nb-env-remove-etl')));
    await settle(tester);
    expect(find.textContaining('Nothing is erased'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await settle(tester);
    expect(engine.pythonEnvsByName, isEmpty);
    expect(scope.notebooks.environment, isNull);
    expect(engine.kernels, isEmpty);
    expect(noticed(scope, 'python-envs/.deleted/etl'), isTrue);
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
    await engine.pythonEnvCreate('an-environment-with-a-long-name', inherit: true);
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
    expect(find.byKey(key('nb-save-stay')), findsNothing, reason: 'the change has begun and only waits');

    engine.saveFailure = null;
    await tester.tap(find.byKey(key('nb-save-retry')));
    await closing;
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
    expect(nb.canStay, isTrue);
    final closing = scope.app.closeProject();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(nb.leaving, isTrue);
    expect(nb.canStay, isFalse);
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
    expect(tester.widget<TextField>(find.byKey(key('nb-editor-a'))).readOnly, isTrue);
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
}
