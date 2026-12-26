import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/app/shutdown.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/python/python_controller.dart';
import 'package:handu_forge/src/python/python_dialogs.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
import 'prep_test.dart' show QueueDialogs;

ValueKey<String> key(String k) => ValueKey<String>(k);
Finder byKey(String k) => find.byKey(key(k));

/// Environments in states the plain fake engine does not make.
class _Engine extends FakeEngine {
  /// Changes an environment before it is listed.
  final Map<String, PythonEnvDto Function(PythonEnvDto)> as = <String, PythonEnvDto Function(PythonEnvDto)>{};
  final List<PythonPlanRequestDto> plans = <PythonPlanRequestDto>[];
  final List<PythonNewEnvDto> created = <PythonNewEnvDto>[];
  String? envsFailure;
  Completer<void>? projectGate;
  Completer<void>? envsGate;
  Object? noteError;

  @override
  Future<void> pythonEnvSetNote(String name, String note) async {
    if (noteError case final Object e) {
      throw e;
    }
    await super.pythonEnvSetNote(name, note);
  }

  @override
  Future<List<PythonEnvDto>> pythonEnvs() async {
    if (envsFailure case final String why) {
      throw Exception(why);
    }
    await envsGate?.future;
    return <PythonEnvDto>[for (final e in await super.pythonEnvs()) as[e.name]?.call(e) ?? e];
  }

  @override
  Stream<PythonOpEventDto> pythonPlan(int op, PythonPlanRequestDto r) {
    plans.add(r);
    return super.pythonPlan(op, r);
  }

  @override
  Stream<PythonOpEventDto> pythonEnvCreate(int op, PythonNewEnvDto spec) {
    created.add(spec);
    return super.pythonEnvCreate(op, spec);
  }

  @override
  Future<List<PythonProjectEnvDto>> pythonProjectEnvs() async {
    final found = await super.pythonProjectEnvs();
    await projectGate?.future;
    return found;
  }
}

PythonEnvDto Function(PythonEnvDto) state(String state, {String? problem, String? hint, bool inUse = false, String? basePath}) =>
    (PythonEnvDto e) => PythonEnvDto(
      name: e.name,
      path: e.path,
      note: e.note,
      version: e.version,
      ipykernel: e.ipykernel,
      state: state,
      problem: problem,
      hint: hint,
      baseKind: e.baseKind,
      basePath: basePath ?? e.basePath,
      baseVersion: e.baseVersion,
      inherit: e.inherit,
      inUse: inUse,
      requested: e.requested,
      createdAt: e.createdAt,
    );

PythonProjectEnvDto projectEnv(
  String name, {
  String? local,
  bool exists = false,
  List<String> requirements = const <String>[],
  String? problem,
}) => PythonProjectEnvDto(
  name: name,
  local: local ?? name,
  exists: exists,
  described: true,
  python: '>=3.12,<3.13',
  inherit: true,
  requirements: requirements,
  locked: requirements.isNotEmpty,
  problem: problem,
);

Future<AppScope> pumpPython(
  WidgetTester tester,
  FakeEngine engine, {
  Size size = const Size(1440, 900),
  double textScale = 1,
  QueueDialogs? dialogs,
  bool project = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null, dialogs: dialogs ?? QueueDialogs()),
  );
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  if (project) {
    await scope.app.createProject('/home/projects', 'Demo');
  }
  scope.app.setWorkspace(Workspace.python);
  await tester.pumpAndSettle();
  // Only now: this is about the Python page.
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  await tester.pumpAndSettle();
  return scope;
}

/// Scrolls the details until [what] is there: what is far from the view is
/// not built.
Future<void> reach(WidgetTester tester, Finder what) async {
  final view = tester.state<ScrollableState>(find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable)).first);
  for (var at = 0.0; !tester.any(what) && at <= view.position.maxScrollExtent; at += 150) {
    view.position.jumpTo(at);
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(what);
  await tester.pumpAndSettle();
}

/// Brings [k] into view and taps it.
Future<void> tap(WidgetTester tester, String k) async {
  await tester.ensureVisible(byKey(k));
  await tester.pumpAndSettle();
  await tester.tap(byKey(k));
  await tester.pumpAndSettle();
}

/// Enabled or not, whatever kind of button it is.
bool enabled(WidgetTester tester, String k) => tester.widget<ButtonStyleButton>(byKey(k)).enabled;

String operationText(WidgetTester tester) => tester.widget<Text>(byKey('py-operation-text')).data!;

void main() {
  group('names of environments', () {
    test('are checked as the engine does', () {
      for (final good in <String>['etl', 'a', '3d', 'my-env_2.0', 'console', 'com10', 'a' * 64]) {
        expect(environmentNameProblem(good, const <String>[]), isNull, reason: good);
      }
      for (final bad in <String>['', '-a', '.a', '_a', 'a b', 'é', 'a/b', 'a.', 'CON', 'nul.txt', 'com1', 'lpt9.x', 'a' * 65]) {
        expect(environmentNameProblem(bad, const <String>[]), isNotNull, reason: bad);
      }
      expect(environmentNameProblem('ETL', const <String>['etl']), 'There is an environment of this name');
    });
  });

  group('why an operation failed', () {
    // pip 25's own words, from runs of `pip install --dry-run --no-index`.
    test('is said in one sentence', () {
      expect(
        explainFailure(
          'pip could not install them offline: Looking in links: /w\n'
          'ERROR: Could not find a version that satisfies the requirement polarsx>=1 (from hdse) (from versions: none)\n'
          'ERROR: No matching distribution found for polarsx>=1 (from hdse)',
        ),
        'No wheel file of polarsx>=1 for this Python was found. Add the folder that has it.',
      );
      expect(
        explainFailure('pip could not install them offline: ERROR: hdsd-1-cp39-cp39-win32.whl is not a supported wheel on this platform.'),
        'hdsd-1-cp39-cp39-win32.whl is not for this Python or this kind of computer.',
      );
      expect(
        explainFailure(
          'The conflict is caused by:\n  hdsa 1 depends on hdsb==1\nERROR: ResolutionImpossible: for help visit https://pip.pypa.io',
        ),
        'The packages need versions of each other that do not fit together.',
      );
      expect(explainFailure('/data: No space left on device (os error 28)'), 'There is not enough free space on the disk.');
      expect(explainFailure('"etl" is in use\nmore'), '"etl" is in use');
      expect(explainFailure(' \n'), 'It failed without a reason.');
    });
  });

  group('the list', () {
    testWidgets('shows Pythons, environments and deleted ones, without a project', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..addPythonEnv('reports', inherit: false);
      engine.pythonDeleted.add(('old-1', 'old', <PythonPackageDto>[]));
      await pumpPython(tester, engine);
      expect(byKey('py-row-runtime-chosen'), findsOneWidget);
      expect(byKey('py-row-deleted-old-1'), findsOneWidget);
      expect(find.text('This project'), findsNothing);
      // The first environment is selected, and its state is in words.
      expect(find.text('Ready'), findsOneWidget);
      await tap(tester, 'py-row-environment-reports');
      expect(find.text('No ipykernel'), findsOneWidget);
      expect(engine.calls, isNot(contains('pythonDiscover')), reason: 'the computer is searched only when asked');
    });

    testWidgets('a failure to read is shown, and tried again', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..envsFailure = 'the folder cannot be read';
      await pumpPython(tester, engine);
      expect(find.text('the folder cannot be read'), findsOneWidget);
      expect(byKey('py-new'), findsNothing);
      engine.envsFailure = null;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(byKey('py-row-environment-etl'), findsOneWidget);
    });

    testWidgets('without a Python, it offers to find one', (WidgetTester tester) async {
      final engine = _Engine();
      await engine.pythonSetInterpreter(null);
      engine.pythonCandidates = const <PythonCandidateDto>[
        PythonCandidateDto(path: '/usr/bin/python3', origin: 'system', version: '3.13.2', ipykernel: '7.4.0'),
        PythonCandidateDto(path: '/usr/bin/python3.9', origin: 'system', problem: 'Python 3.9 is too old'),
      ];
      await pumpPython(tester, engine);
      expect(find.text('No Python is set up'), findsOneWidget);
      await tap(tester, 'py-find');
      expect(byKey('py-row-runtime-/usr/bin/python3'), findsOneWidget);
      await tap(tester, 'py-row-runtime-/usr/bin/python3.9');
      expect(find.text('Not usable: Python 3.9 is too old'), findsOneWidget);
      expect(byKey('py-use'), findsNothing);
      await tap(tester, 'py-row-runtime-/usr/bin/python3');
      await tap(tester, 'py-use');
      expect(engine.calls, contains('pythonSetInterpreter:/usr/bin/python3'));
      expect(find.text('Used for notebooks'), findsOneWidget);
    });
  });

  group('the bundled Python', () {
    _Engine bundled() => _Engine()
      ..python = const PythonStatusDto(
        source: 'bundled',
        executable: '/app/python/bin/python3',
        version: '3.12.16',
        ipykernel: '7.4.0',
        limitsEnforced: true,
        networkBlocked: false,
        networkBlockSetting: false,
        networkBlockAvailable: true,
      )
      ..integrity = const PythonIntegrityDto(
        state: 'changed',
        missing: <String>[],
        changed: <String>['lib/python3.12/os.py'],
        added: <String>[],
        checkedFull: true,
        missingTotal: 0,
        changedTotal: 1,
        addedTotal: 0,
        blocksKernels: true,
      );

    testWidgets('is protected, says what differs and has no way to install', (WidgetTester tester) async {
      final engine = bundled();
      await pumpPython(tester, engine);
      expect(find.text('Protected'), findsOneWidget);
      expect(find.textContaining('1 file changed'), findsOneWidget);
      expect(find.text('lib/python3.12/os.py'), findsOneWidget);
      expect(find.textContaining('Install from'), findsNothing);
      await tap(tester, 'py-check');
      expect(engine.calls, contains('pythonIntegrity:true'));
    });

    testWidgets('a copy that is not used can be deleted after a question', (WidgetTester tester) async {
      final engine = bundled()
        ..runtimeCopies = const <PythonRuntimeCopyDto>[
          PythonRuntimeCopyDto(id: 'a', path: '/data/runtimes/a', bytes: 5000000, usedBy: <String>['etl']),
          PythonRuntimeCopyDto(id: 'b', path: '/data/runtimes/b', bytes: 5000000, usedBy: <String>[]),
        ];
      await pumpPython(tester, engine);
      await tap(tester, 'py-copy-a');
      expect(find.byType(Dialog), findsNothing);
      await tap(tester, 'py-copy-b');
      expect(find.textContaining('cannot be undone'), findsOneWidget);
      expect(engine.calls.where((String c) => c.startsWith('pythonRuntimeCopyRemove')), isEmpty);
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(engine.calls, contains('pythonRuntimeCopyRemove:b'));
      expect(byKey('py-copy-b'), findsNothing);
    });

    testWidgets('limits and the network block of kernels', (WidgetTester tester) async {
      final engine = bundled();
      await pumpPython(tester, engine);
      await tap(tester, 'py-limits');
      await tester.enterText(byKey('py-limit-memory'), '100');
      await tester.pump();
      expect(enabled(tester, 'py-limit-save'), isFalse);
      await tester.enterText(byKey('py-limit-memory'), '2048');
      await tester.pump();
      await tap(tester, 'py-limit-save');
      expect(engine.calls, contains('pythonSetLimits:2048:null'));
      expect(find.text('Memory 2048 MiB'), findsOneWidget);
      await tap(tester, 'py-network');
      expect(engine.calls, contains('pythonSetBlockNetwork:true'));
    });
  });

  group('making environments', () {
    testWidgets('a new one is made from the chosen Python and selected', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final dialogs = QueueDialogs()..opens.add('/opt/other/python3');
      final scope = await pumpPython(tester, engine, dialogs: dialogs);
      await tap(tester, 'py-new');
      expect(enabled(tester, 'py-new-create'), isFalse);
      await tester.enterText(byKey('py-new-name'), 'ETL');
      await tester.pump();
      expect(find.text('There is an environment of this name'), findsWidgets);
      await tester.enterText(byKey('py-new-name'), 'reports');
      await tester.enterText(byKey('py-new-note'), 'Monthly');
      await tap(tester, 'py-pick-base');
      expect(find.text('/opt/other/python3'), findsOneWidget);
      await tap(tester, 'py-new-create');
      final spec = engine.created.single;
      expect((spec.name, spec.base, spec.inherit, spec.note, spec.copyRuntime), ('reports', '/opt/other/python3', true, 'Monthly', false));
      expect(scope.python.selection, (group: PythonGroup.environment, id: 'reports'));
      expect(byKey('py-operation'), findsNothing, reason: 'nothing needs attention');
      // The Notebooks page has its own list.
      expect(scope.notebooks.envs.map((PythonEnvDto e) => e.name), contains('reports'));
    });

    testWidgets('a copy of the app\'s Python is asked for first', (WidgetTester tester) async {
      final engine = _Engine()..pythonCopyNeeded = 'environments need a copy of the bundled Python (90 MB)';
      await pumpPython(tester, engine);
      Future<void> start() async {
        await tap(tester, 'py-new');
        await tester.enterText(byKey('py-new-name'), 'etl');
        await tester.pump();
        await tap(tester, 'py-new-create');
        expect(find.textContaining('(90 MB)'), findsOneWidget);
      }

      await start();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(engine.pythonEnvsByName, isEmpty);
      await start();
      await tester.tap(find.text('Copy and go on'));
      await tester.pumpAndSettle();
      expect(engine.created.last.copyRuntime, isTrue);
      expect(engine.pythonEnvsByName.keys, <String>['etl']);
    });

    testWidgets('recreate and duplicate', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      await pumpPython(tester, engine, dialogs: QueueDialogs()..folders.add('/wheels'));
      await tap(tester, 'py-env-recreate');
      await tap(tester, 'py-recreate-same');
      await tap(tester, 'py-add-folder');
      expect(find.text('/wheels'), findsOneWidget);
      await tap(tester, 'py-recreate');
      expect(engine.calls, contains('pythonEnvRecreate:etl:null:true:false'));
      expect(byKey('py-row-deleted-etl-1'), findsOneWidget, reason: 'the old one can be restored');

      await tap(tester, 'py-env-more');
      await tap(tester, 'py-env-duplicate');
      expect(find.text('etl-2'), findsOneWidget);
      await tap(tester, 'py-duplicate');
      expect(engine.calls, contains('pythonEnvDuplicate:etl:etl-2'));
    });

    for (final size in const <Size>[Size(800, 560), Size(1440, 900)]) {
      testWidgets('what is shown stays until a new or restored one is listed, at ${size.width.toInt()}', (WidgetTester tester) async {
        final engine = _Engine()..addPythonEnv('etl');
        engine.pythonDeleted.add(('old-1', 'old', <PythonPackageDto>[]));
        final scope = await pumpPython(tester, engine, size: size);
        final ctl = scope.python;
        for (final (name, work) in <(String, Future<void> Function())>[
          ('reports', () => ctl.create(const PythonNewEnvDto(name: 'reports', inherit: true, note: '', copyRuntime: false))),
          ('old', () => ctl.restore(ctl.deleted.single)),
        ]) {
          final gate = engine.envsGate = Completer<void>();
          unawaited(work());
          for (var i = 0; i < 5; i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(find.text('No Python is set up'), findsNothing, reason: name);
          expect(tester.takeException(), isNull, reason: name);
          gate.complete();
          engine.envsGate = null;
          await tester.pumpAndSettle();
          expect(ctl.selection, (group: PythonGroup.environment, id: name));
        }
      });
    }

    testWidgets('recreating keeps the Python it was made from, unless that is gone', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..as['etl'] = state('ready', basePath: '/opt/other/python3');
      final scope = await pumpPython(tester, engine);
      await tap(tester, 'py-env-recreate');
      expect(find.textContaining('/opt/other/python3'), findsOneWidget);
      await tap(tester, 'py-recreate');
      expect(engine.calls, contains('pythonEnvRecreate:etl:/opt/other/python3:true:true'));
      engine.as['etl'] = state('base_missing', basePath: '/opt/other/python3');
      await scope.python.refresh();
      await tester.pumpAndSettle();
      await tap(tester, 'py-env-recreate');
      await tap(tester, 'py-recreate');
      expect(engine.calls, contains('pythonEnvRecreate:etl:null:true:true'));
    });

    testWidgets('a file that a search found unusable can still be picked', (WidgetTester tester) async {
      final engine = _Engine()
        ..pythonCandidates = const <PythonCandidateDto>[
          PythonCandidateDto(path: '/usr/bin/python3.9', origin: 'system', problem: 'Python 3.9 is too old'),
        ];
      await pumpPython(tester, engine, dialogs: QueueDialogs()..opens.add('/usr/bin/python3.9'));
      await tap(tester, 'py-find');
      await tap(tester, 'py-new');
      await tap(tester, 'py-pick-base');
      expect(tester.takeException(), isNull);
      expect(find.descendant(of: find.byType(Dialog), matching: find.text('/usr/bin/python3.9')), findsOneWidget);
    });

    testWidgets('without a Python for notebooks, one has to be chosen, and the kernel settings stay in reach', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      await engine.pythonSetInterpreter(null);
      await pumpPython(tester, engine, dialogs: QueueDialogs()..opens.addAll(<String>['/opt/other/python3', '/opt/other/python3']));
      await tap(tester, 'py-new');
      await tester.enterText(byKey('py-new-name'), 'reports');
      await tester.pump();
      expect(enabled(tester, 'py-new-create'), isFalse);
      expect(find.byTooltip('Choose a Python'), findsOneWidget);
      await tap(tester, 'py-pick-base');
      expect(enabled(tester, 'py-new-create'), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tap(tester, 'py-row-runtime-none');
      expect(find.text('Used for notebooks'), findsNothing);
      await tap(tester, 'py-network');
      expect(engine.calls, contains('pythonSetBlockNetwork:true'));
      await tap(tester, 'py-choose');
      expect(engine.calls, contains('pythonSetInterpreter:/opt/other/python3'));
    });

    testWidgets('a copy that cannot be answered for is said, not dropped', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine);
      engine.pythonOpEvents = Stream<PythonOpEventDto>.value(FakeEngine.pythonEvent('copy_needed', text: 'it needs a copy'));
      await scope.python.duplicate('etl', 'etl-2');
      await tester.pumpAndSettle();
      expect(scope.python.operation!.failure, 'it needs a copy');
      expect(byKey('py-operation'), findsOneWidget);
    });

    testWidgets('an answer about one project does nothing in the next', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..pythonCopyNeeded = 'it needs a copy';
      final scope = await pumpPython(tester, engine, project: true);
      final ctl = scope.python;
      final first = scope.app.project!.path;
      scope.app.setWorkspace(Workspace.home);
      await tester.pumpAndSettle();
      const spec = PythonNewEnvDto(name: 'reports', inherit: true, note: '', copyRuntime: false, projectName: 'reports');
      unawaited(ctl.create(spec, project: first));
      await tester.pumpAndSettle();
      final asked = ctl.question!;
      await scope.app.createProject('/home/projects', 'Other');
      await tester.pumpAndSettle();
      await ctl.answer(asked, yes: true);
      await ctl.create(spec, project: first);
      expect(await ctl.bind('reports', 'etl', project: first), isFalse);
      expect(await ctl.saveToProject('etl', replace: true, project: first), isNull);
      await tester.pumpAndSettle();
      expect(engine.created, hasLength(1), reason: 'only the first try, in its own project');
      expect(engine.pythonEnvsByName.keys, <String>['etl']);
      expect(engine.calls.where((String c) => c.startsWith('pythonEnvBind') || c.startsWith('pythonEnvSaveToProject')), isEmpty);
    });
  });

  group('packages', () {
    testWidgets('say where they are from, and can be filtered', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      engine.pythonEnvsByName['etl']!.addAll(<PythonPackageDto>[
        FakeEngine.package('polars', '1.35.2'),
        FakeEngine.package('numpy', '2.4.0', requested: false, requiredBy: const <String>['polars']),
      ]);
      await pumpPython(tester, engine);
      expect(find.text('added by you'), findsWidgets);
      expect(find.text('needed by polars'), findsOneWidget);
      expect(find.text('its Python'), findsOneWidget);
      expect(byKey('py-pkg-remove-ipykernel'), findsNothing, reason: 'it belongs to the base Python');
      expect(byKey('py-pkg-remove-pip'), findsNothing);
      await tester.enterText(byKey('py-filter'), 'num');
      await tester.pumpAndSettle();
      expect(byKey('py-pkg-numpy'), findsOneWidget);
      expect(byKey('py-pkg-polars'), findsNothing);
      await tester.enterText(byKey('py-filter'), 'zzz');
      await tester.pumpAndSettle();
      expect(find.text('No installed package matches "zzz".'), findsOneWidget);
    });

    testWidgets('are installed from wheel files only after a review', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..pythonPlanWarnings = const <String>['other 1.0 needs polars<1'];
      final dialogs = QueueDialogs()..folders.add('/w/more');
      final scope = await pumpPython(tester, engine, dialogs: dialogs);
      const polars = '/w/polars-1.35.2-py3-none-any.whl';
      const orjson = '/w/orjson-3.11.4-py3-none-any.whl';
      final picks = <List<String>>[
        const <String>[],
        const <String>[polars, orjson],
        const <String>[orjson],
      ];
      scope.python.pickWheels = () async => picks.removeAt(0);
      await tap(tester, 'py-install-wheels');
      expect(enabled(tester, 'py-install-review'), isFalse);
      await tap(tester, 'py-add-file');
      expect(enabled(tester, 'py-install-review'), isFalse, reason: 'the dialog was closed');
      await tap(tester, 'py-add-file');
      await tap(tester, 'py-add-file');
      await tap(tester, 'py-add-folder');
      await tap(tester, 'py-install-review');
      final plan = engine.plans.single;
      expect(plan.wheels, <String>[polars, orjson], reason: 'several at once, and none twice');
      expect(plan.findLinks.single, '/w/more');
      expect(byKey('py-plan-polars'), findsOneWidget);
      expect(find.text('other 1.0 needs polars<1'), findsOneWidget);
      expect(find.textContaining('size is not known'), findsOneWidget);
      expect(engine.calls.where((String c) => c.startsWith('pythonApply')), isEmpty);
      expect(find.text('Install 2 packages'), findsOneWidget);
      await tap(tester, 'py-apply');
      expect(byKey('py-pkg-polars'), findsOneWidget);
    });

    testWidgets('a review that is refused changes nothing', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      engine.pythonEnvsByName['etl']!.add(FakeEngine.package('polars', '1.35.2'));
      final scope = await pumpPython(tester, engine);
      await tap(tester, 'py-pkg-remove-polars');
      expect(find.text('Remove 1 package'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(engine.calls.where((String c) => c.startsWith('pythonApply')), isEmpty);
      expect(scope.python.occupied, isFalse);
      await tap(tester, 'py-pkg-remove-polars');
      await tap(tester, 'py-apply');
      expect(byKey('py-pkg-polars'), findsNothing);
    });

    testWidgets('from a requirements file', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final dialogs = QueueDialogs()
        ..opens.add('/w/requirements.txt')
        ..folders.add('/w');
      await pumpPython(tester, engine, dialogs: dialogs);
      await tap(tester, 'py-install-requirements');
      await tap(tester, 'py-add-file');
      await tap(tester, 'py-add-folder');
      await tap(tester, 'py-install-upgrade');
      await tap(tester, 'py-install-review');
      final plan = engine.plans.single;
      expect((plan.requirementsFile, plan.upgrade), ('/w/requirements.txt', true));
      expect(plan.wheels, isEmpty);
      expect(plan.findLinks, <String>['/w']);
    });

    testWidgets('a review waits while another page is shown', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine);
      final events = StreamController<PythonOpEventDto>();
      engine.pythonOpEvents = events.stream;
      unawaited(scope.python.uninstall('etl', <String>['x']));
      await tester.pump();
      scope.app.setWorkspace(Workspace.home);
      await tester.pumpAndSettle();
      events.add(
        FakeEngine.pythonEvent(
          'plan',
          plan: const PythonPlanDto(id: 'p', env: 'etl', items: <PythonPlanItemDto>[], warnings: <String>['look']),
        ),
      );
      await tester.runAsync(events.close);
      await tester.pumpAndSettle();
      expect(find.byType(ReviewDialog), findsNothing);
      scope.app.setWorkspace(Workspace.python);
      await tester.pumpAndSettle();
      expect(find.byType(ReviewDialog), findsOneWidget);
    });
  });

  group('an operation', () {
    testWidgets('shows its progress, and can be cancelled until it installs', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine);
      final events = StreamController<PythonOpEventDto>();
      engine.pythonOpEvents = events.stream;
      final running = scope.python.uninstall('etl', <String>['x']);
      events.add(FakeEngine.pythonEvent('phase', phase: 'downloading'));
      events.add(const PythonOpEventDto(kind: 'item', name: 'polars.whl', done: 1048576, total: 4194304, notes: <String>[]));
      await tester.pump(const Duration(milliseconds: 10));
      await tester.pump(const Duration(milliseconds: 150));
      expect(operationText(tester), 'Reading the wheel files: polars.whl, 1.0 MB of 4.0 MB');
      expect(enabled(tester, 'py-cancel'), isTrue);
      expect(enabled(tester, 'py-new'), isFalse, reason: 'one operation at a time');

      events.add(FakeEngine.pythonEvent('phase', phase: 'installing'));
      await tester.pump(const Duration(milliseconds: 10));
      await tester.pump();
      expect(operationText(tester), 'Installing; this cannot be stopped');
      expect(enabled(tester, 'py-cancel'), isFalse);
      events.add(FakeEngine.pythonEvent('phase', phase: 'checking'));
      await tester.pump(const Duration(milliseconds: 10));
      await tester.pump();
      expect(enabled(tester, 'py-cancel'), isFalse, reason: 'the files are changed already');

      events.add(FakeEngine.pythonEvent('done', name: 'etl', notes: <String>['a 1 requires b, which is not installed']));
      await tester.runAsync(events.close);
      await running;
      await tester.pumpAndSettle();
      expect(operationText(tester), 'a 1 requires b, which is not installed');
      await tap(tester, 'py-dismiss');
      expect(byKey('py-operation'), findsNothing);
    });

    testWidgets('cancel reaches the engine once and says what stays', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine);
      final events = StreamController<PythonOpEventDto>();
      engine.pythonOpEvents = events.stream;
      unawaited(scope.python.duplicate('etl', 'b'));
      await tester.pump();
      await tester.tap(byKey('py-cancel'));
      await tester.pump();
      expect(operationText(tester), 'Stopping…');
      expect(enabled(tester, 'py-cancel'), isFalse);
      expect(engine.calls, contains('pythonOpCancel:${scope.python.operation!.op}'));
      // The copy of the app's Python was complete by then.
      engine.runtimeCopies = const <PythonRuntimeCopyDto>[
        PythonRuntimeCopyDto(id: 'new', path: '/data/copy', bytes: 1024, usedBy: <String>[]),
      ];
      events.add(FakeEngine.pythonEvent('cancelled'));
      await tester.runAsync(events.close);
      await tester.pumpAndSettle();
      expect(byKey('py-operation'), findsNothing);
      final said = <String>[for (final r in scope.app.notifications.records) r.notice.message];
      expect(said, contains(contains('No environment was changed')));
      expect(said, contains(contains('The copy of Python that was made for it stays')));
    });

    testWidgets('a failure is one sentence, with the output beside it', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine);
      engine.pythonOpEvents = Stream<PythonOpEventDto>.fromIterable(<PythonOpEventDto>[
        FakeEngine.pythonEvent('log', text: 'Looking in links: /w'),
        FakeEngine.pythonEvent('failed', text: 'pip could not:\nERROR: No matching distribution found for polars'),
      ]);
      await scope.python.uninstall('etl', <String>['x']);
      await tester.pumpAndSettle();
      expect(operationText(tester), 'No wheel file of polars for this Python was found. Add the folder that has it.');
      await tap(tester, 'py-output');
      expect(find.textContaining('Looking in links: /w\npip could not:'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Activity'));
      await tester.pumpAndSettle();
      expect(byKey('py-log'), findsOneWidget);
    });

    test('that breaks or ends without a result has failed', () async {
      final engine = _Engine();
      final app = AppController(engine);
      final python = PythonController(engine, app);
      engine.pythonOpEvents = Stream<PythonOpEventDto>.error(Exception('the engine is gone'));
      await python.uninstall('etl', <String>['x']);
      expect(python.operation!.failure, 'the engine is gone');
      expect(app.notifications.records.single.notice.message, contains('the engine is gone'));
      engine.pythonOpEvents = const Stream<PythonOpEventDto>.empty();
      await python.uninstall('etl', <String>['x']);
      expect(python.operation!.failure, 'It ended without a result.');
      expect(python.occupied, isFalse);
      python.dispose();
      app.dispose();
    });

    test('keeps the last lines of its output', () async {
      final engine = _Engine();
      final app = AppController(engine);
      final python = PythonController(engine, app);
      engine.pythonOpEvents = Stream<PythonOpEventDto>.fromIterable(<PythonOpEventDto>[
        for (var i = 0; i < 2500; i++) FakeEngine.pythonEvent('log', text: 'line $i'),
        FakeEngine.pythonEvent('failed', text: 'end'),
      ]);
      await python.uninstall('etl', <String>['x']);
      expect(python.operation!.log.length, PythonOperation.maxLines);
      expect(python.operation!.log.last, 'end');
      python.dispose();
      app.dispose();
    });

    test('nothing is told after dispose', () async {
      final engine = _Engine();
      final app = AppController(engine);
      final python = PythonController(engine, app);
      final events = StreamController<PythonOpEventDto>();
      engine.pythonOpEvents = events.stream;
      final running = python.uninstall('etl', <String>['x']);
      python.dispose();
      events.add(FakeEngine.pythonEvent('log', text: 'late'));
      events.add(FakeEngine.pythonEvent('cancelled'));
      await events.close();
      await running;
      expect(app.notifications.records, isEmpty);
      app.dispose();
    });
  });

  group('states', () {
    testWidgets('an unfinished change is repaired after its deletions were shown', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..as['etl'] = state('interrupted', problem: 'its last change did not finish; repair or recreate the environment')
        ..pythonPlanWarnings = const <String>['These unfinished files of the interrupted change are removed: polars, polars.libs'];
      await pumpPython(tester, engine);
      expect(byKey('py-interrupted'), findsOneWidget);
      await tap(tester, 'py-repair');
      await tap(tester, 'py-repair-review');
      expect(engine.plans.single.action, 'repair');
      expect(find.textContaining('polars, polars.libs'), findsOneWidget);
      expect(engine.calls.where((String c) => c.startsWith('pythonApply')), isEmpty);
      engine.as.clear();
      await tap(tester, 'py-apply');
      expect(engine.calls.where((String c) => c.startsWith('pythonApply')), hasLength(1));
      expect(find.text('Ready'), findsOneWidget);
    });

    testWidgets('a repair with nothing to do still has to be confirmed and made', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..as['etl'] = state('interrupted');
      await pumpPython(tester, engine);
      await tap(tester, 'py-repair');
      await tap(tester, 'py-repair-review');
      expect(find.textContaining('All packages are as they were'), findsOneWidget);
      await tap(tester, 'py-apply');
      expect(engine.calls.where((String c) => c.startsWith('pythonApply')), hasLength(1));
    });

    testWidgets('each state says what is wrong and what can be done', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine);
      for (final (name, word, text, readable) in <(String, String, String, bool)>[
        ('base_missing', 'Python missing', 'its Python at /x is no longer there', false),
        ('too_old', 'Python too old', 'python 3.10 is too old', false),
        ('unusable', 'Not usable', 'it is a link', false),
        ('changing', 'Being changed', 'it is being changed', false),
        ('base_changed', 'Python updated', 'the Python it was made from was updated', true),
      ]) {
        engine.as['etl'] = state(name, problem: text);
        await scope.python.refresh();
        await tester.pumpAndSettle();
        expect(find.text(word), findsOneWidget, reason: name);
        expect(find.text(name == 'changing' ? 'It is being changed.' : '$word: $text'), findsOneWidget, reason: name);
        expect(find.textContaining('cannot be listed'), readable ? findsNothing : findsOneWidget, reason: name);
      }
      await tap(tester, 'py-accept');
      expect(engine.calls, contains('pythonEnvAcceptBase:etl'));
      engine.as['etl'] = state('ready', inUse: true);
      await scope.python.refresh();
      await tester.pumpAndSettle();
      expect(byKey('py-in-use'), findsOneWidget);
    });

    testWidgets('remove, restore and delete for good', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      await pumpPython(tester, engine);
      await tap(tester, 'py-env-more');
      await tap(tester, 'py-env-remove');
      expect(find.textContaining('You can restore it.'), findsOneWidget);
      await tester.tap(find.text('Remove'));
      await tester.pumpAndSettle();
      expect(engine.pythonEnvsByName, isEmpty);
      await tap(tester, 'py-row-deleted-etl-1');
      await tap(tester, 'py-restore');
      expect(engine.pythonEnvsByName.keys, <String>['etl']);

      await engine.pythonEnvRetire('etl');
      await tap(tester, 'py-refresh');
      await tap(tester, 'py-row-deleted-etl-1');
      await tap(tester, 'py-delete');
      expect(enabled(tester, 'py-erase'), isFalse);
      await tester.enterText(byKey('py-erase-name'), 'ETL');
      await tester.pump();
      expect(enabled(tester, 'py-erase'), isFalse, reason: 'the name exactly');
      await tester.enterText(byKey('py-erase-name'), 'etl');
      await tester.pump();
      await tap(tester, 'py-erase');
      expect(engine.calls, contains('pythonEnvErase:etl-1:etl'));
      expect(engine.pythonDeleted, isEmpty);
    });

    testWidgets('the note is saved and what is typed survives a refresh', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine);
      await tester.tap(find.text('Details'));
      await tester.pumpAndSettle();
      await tester.enterText(byKey('py-note'), 'For orders');
      await scope.python.refresh();
      await tester.pumpAndSettle();
      expect(find.text('For orders'), findsOneWidget);
      await tap(tester, 'py-note-save');
      expect(engine.pythonEnvNotes['etl'], 'For orders');
      expect(enabled(tester, 'py-note-save'), isFalse);
    });

    testWidgets('a note that is not saved stays while other environments and pages are shown', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..addPythonEnv('web');
      final scope = await pumpPython(tester, engine);
      String shown() => tester.widget<TextField>(byKey('py-note')).controller!.text;
      Future<void> details(String env) async {
        scope.python.selectEnv(env);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Details'));
        await tester.pumpAndSettle();
      }

      await details('etl');
      await tester.enterText(byKey('py-note'), 'For orders');
      await details('web');
      expect(shown(), '');
      scope.app.setWorkspace(Workspace.home);
      await tester.pumpAndSettle();
      scope.app.setWorkspace(Workspace.python);
      await tester.pumpAndSettle();
      await details('etl');
      expect(shown(), 'For orders');
      expect(engine.pythonEnvNotes['etl'] ?? '', '', reason: 'nobody saved it');
      await tap(tester, 'py-note-save');
      expect(engine.pythonEnvNotes['etl'], 'For orders');
      await details('web');
      await details('etl');
      expect(shown(), 'For orders');
      expect(enabled(tester, 'py-note-save'), isFalse);
    });

    testWidgets('a typed note goes with an environment that is removed, and not to a new one of its name', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine);
      await tester.tap(find.text('Details'));
      await tester.pumpAndSettle();
      await tester.enterText(byKey('py-note'), 'For orders');
      expect(await scope.python.retire('etl'), isTrue);
      await tester.pumpAndSettle();
      expect(engine.pythonEnvNotes['etl'], 'For orders');
      engine.pythonEnvNotes.remove('etl');
      engine.addPythonEnv('etl');
      await scope.python.refresh();
      await tester.pumpAndSettle();
      expect(scope.python.noteOf(scope.python.env('etl')!), '');
    });

    testWidgets('a note that cannot be saved does not keep a broken environment from being removed', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine);
      await tester.tap(find.text('Details'));
      await tester.pumpAndSettle();
      await tester.enterText(byKey('py-note'), 'For orders');
      engine.noteError = Exception('its folder is a link');
      expect(await scope.python.retire('etl'), isTrue);
      await tester.pumpAndSettle();
      expect(engine.calls, contains('pythonEnvRetire:etl'));
      expect(
        scope.app.notifications.records.map((r) => r.notice.message),
        contains(allOf(contains('deleted environments'), contains('For orders'), contains('its folder is a link'))),
        reason: 'the text can still be copied from the message',
      );
      expect(await tester.runAsync(() => saveOpenWork(scope)), isEmpty);
    });

    testWidgets('closing the app saves a note, and asks when that fails', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..addPythonEnv('web');
      final scope = await pumpPython(tester, engine);
      scope.python.selectEnv('etl');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Details'));
      await tester.pumpAndSettle();
      await tester.enterText(byKey('py-note'), 'For orders');
      scope.python.selectEnv('web');
      await tester.pumpAndSettle();

      engine.noteError = Exception('the disk is full');
      final unsaved = await tester.runAsync(() => saveOpenWork(scope));
      expect(unsaved!.map((UnsavedWork w) => (w.what, w.workspace, w.error)), <Object>[
        ('The note of the environment "etl"', Workspace.python, 'the disk is full'),
      ]);
      engine.noteError = null;
      expect(await tester.runAsync(() => saveOpenWork(scope)), isEmpty);
      expect(engine.pythonEnvNotes['etl'], 'For orders');
      final saves = engine.calls.where((String c) => c.startsWith('pythonEnvSetNote')).length;
      expect(await tester.runAsync(() => saveOpenWork(scope)), isEmpty);
      expect(engine.calls.where((String c) => c.startsWith('pythonEnvSetNote')).length, saves, reason: 'there is nothing left to save');
      await tester.pumpAndSettle();
    });
  });

  testWidgets('requirements replace an existing file only when the person agrees', (WidgetTester tester) async {
    final dir = Directory.systemTemp.createTempSync('hds-export');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/requirements.txt')..writeAsStringSync('mine');
    final engine = _Engine()
      ..addPythonEnv('etl')
      ..existingFiles.add(file.path);
    final dialogs = QueueDialogs()..saves.addAll(<String>[file.path, file.path]);
    await pumpPython(tester, engine, dialogs: dialogs);
    Iterable<String> exports() => engine.calls.where((String c) => c.startsWith('pythonEnvExport'));
    for (final answer in <String>['Cancel', 'Replace']) {
      await tap(tester, 'py-env-more');
      await tap(tester, 'py-env-export');
      expect(find.text('Replace existing file?'), findsOneWidget);
      expect(exports(), isEmpty);
      await tester.tap(find.text(answer));
      await tester.pumpAndSettle();
    }
    expect(exports(), <String>['pythonEnvExport:etl:${file.path}:replace']);
  });

  group('the open project', () {
    testWidgets('names that only notebooks and pipelines use are listed, and no notebook is opened for that', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      final scope = await pumpPython(tester, engine, project: true);
      for (final name in <String>['a', 'b']) {
        await engine.notebookCreate(name);
      }
      await scope.notebooks.refresh();
      await scope.notebooks.open('notebooks/a.ipynb');
      await scope.notebooks.setEnvironment('etl');
      await scope.notebooks.flush();
      await scope.notebooks.open('notebooks/b.ipynb');
      await scope.notebooks.setEnvironment('gone');
      await scope.notebooks.flush();
      final pipeline = jsonDecode(await engine.createPipeline('Nightly')) as Map<String, Object?>;
      pipeline['activities'] = <Map<String, Object?>>[
        <String, Object?>{'id': 'p', 'type': 'python', 'environment': 'etl'},
      ];
      engine.pipelineFiles[pipeline['id']! as String] = jsonEncode(pipeline);
      engine.calls.clear();
      await scope.python.refresh();
      await tester.pumpAndSettle();
      expect(
        engine.calls.where((String c) => c.startsWith('notebookOpen')),
        isEmpty,
        reason: 'it would count as the editor having read it',
      );
      expect(scope.python.usedBy('etl'), <String>['notebooks/a.ipynb', 'Pipeline "Nightly"']);
      await tap(tester, 'py-row-project-gone');
      expect(find.text('notebooks/b.ipynb'), findsOneWidget);
      expect(find.text('Not on this computer'), findsWidgets);

      // An environment that is used is named before it is removed.
      await tap(tester, 'py-row-environment-etl');
      await tap(tester, 'py-env-more');
      await tap(tester, 'py-env-remove');
      expect(find.textContaining('notebooks/a.ipynb'), findsWidgets);
    });

    testWidgets('a described environment is made here, with its packages after a review', (WidgetTester tester) async {
      final engine = _Engine()
        ..projectEnvs = <PythonProjectEnvDto>[
          projectEnv('etl', requirements: <String>['polars==1.35.2']),
        ];
      await pumpPython(tester, engine, project: true, dialogs: QueueDialogs()..folders.add('/w'));
      await tap(tester, 'py-row-project-etl');
      await tap(tester, 'py-project-create');
      expect(find.text('polars==1.35.2'), findsWidgets);
      await tap(tester, 'py-add-folder');
      await tap(tester, 'py-new-create');
      expect(engine.created.single.projectName, 'etl');
      expect(engine.plans.single.requirements, <String>['polars==1.35.2']);
      expect(engine.plans.single.findLinks, <String>['/w']);
      expect(byKey('py-plan-polars'), findsOneWidget);
    });

    testWidgets('another environment can be used for a name, and the choice taken back', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('reports')
        ..projectEnvs = <PythonProjectEnvDto>[projectEnv('etl')];
      final scope = await pumpPython(tester, engine, project: true);
      await tap(tester, 'py-row-project-etl');
      await tap(tester, 'py-project-bind');
      await tap(tester, 'py-bind-env');
      await tester.tap(find.textContaining('reports, Python').last);
      await tester.pumpAndSettle();
      engine.projectEnvs = <PythonProjectEnvDto>[projectEnv('etl', local: 'reports', exists: true)];
      await tap(tester, 'py-bind');
      expect(engine.calls, contains('pythonEnvBind:etl:reports'));
      expect(scope.python.projectNameOf('reports'), 'reports');
      expect(scope.python.projectNameOf('etl'), isNull, reason: 'the project means reports by it');
      await tap(tester, 'py-project-unbind');
      expect(engine.calls, contains('pythonEnvBind:etl:null'));
    });

    testWidgets('a description there is replaced only after a question', (WidgetTester tester) async {
      final engine = _Engine()..addPythonEnv('etl');
      await pumpPython(tester, engine, project: true);
      Future<void> save() async {
        await tap(tester, 'py-env-more');
        await tap(tester, 'py-env-save');
      }

      await save();
      expect(find.byType(Dialog), findsNothing);
      await save();
      expect(find.textContaining('already describes'), findsOneWidget);
      expect(engine.calls, isNot(contains('pythonEnvSaveToProject:etl:true')));
      await tester.tap(find.text('Replace'));
      await tester.pumpAndSettle();
      expect(engine.calls, contains('pythonEnvSaveToProject:etl:true'));
    });

    testWidgets('what is read for a project that was closed meanwhile is dropped', (WidgetTester tester) async {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..projectEnvs = <PythonProjectEnvDto>[projectEnv('secret')];
      final scope = await pumpPython(tester, engine, project: true);
      expect(byKey('py-row-project-secret'), findsOneWidget);
      final gate = engine.projectGate = Completer<void>();
      final reading = scope.python.refreshProject();
      await scope.app.closeProject();
      gate.complete();
      await reading;
      await tester.pumpAndSettle();
      expect(scope.python.projectNames, isEmpty);
      expect(byKey('py-row-project-secret'), findsNothing);
    });
  });

  group('small windows, large text and the keyboard', () {
    _Engine full() {
      final engine = _Engine()
        ..addPythonEnv('etl')
        ..as['etl'] = state('interrupted', inUse: true)
        ..projectEnvs = <PythonProjectEnvDto>[
          projectEnv('reports', requirements: <String>['polars==1.35.2']),
        ];
      engine.pythonEnvsByName['etl']!.addAll(<PythonPackageDto>[
        for (var i = 0; i < 60; i++) FakeEngine.package('a-package-with-a-long-name-$i', '1.35.2.post$i'),
      ]);
      engine.pythonDeleted.add(('old-1', 'old', <PythonPackageDto>[]));
      return engine;
    }

    for (final (size, scale) in <(Size, double)>[(const Size(800, 560), 1), (const Size(800, 560), 2), (const Size(1440, 900), 2)]) {
      testWidgets('nothing overflows at ${size.width.toInt()}x${size.height.toInt()}, text $scale', (WidgetTester tester) async {
        final engine = full();
        final scope = await pumpPython(tester, engine, size: size, textScale: scale, project: true);
        expect(byKey('py-picker'), size.width < 900 ? findsOneWidget : findsNothing);
        for (final s in <PythonSelection>[
          (group: PythonGroup.environment, id: 'etl'),
          (group: PythonGroup.runtime, id: 'chosen'),
          (group: PythonGroup.project, id: 'reports'),
          (group: PythonGroup.deleted, id: 'old-1'),
        ]) {
          scope.python.select(s.group, s.id);
          await tester.pumpAndSettle();
        }
        scope.python.selectEnv('etl');
        await tester.pumpAndSettle();
        for (final tab in <String>['Details', 'Activity']) {
          await reach(tester, find.text(tab));
          await tester.tap(find.text(tab));
          await tester.pumpAndSettle();
        }
        for (final open in <String>['py-new', 'py-env-recreate', 'py-repair']) {
          open == 'py-new' ? await tester.ensureVisible(byKey(open)) : await reach(tester, byKey(open));
          await tap(tester, open);
          expect(find.byType(Dialog), findsOneWidget, reason: open);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
        }
        final events = StreamController<PythonOpEventDto>();
        engine.pythonOpEvents = events.stream;
        unawaited(scope.python.uninstall('etl', <String>['x']));
        await tester.pump(const Duration(milliseconds: 50));
        expect(byKey('py-cancel'), findsOneWidget);
        events.add(FakeEngine.pythonEvent('failed', text: 'a long reason ' * 40));
        await tester.runAsync(events.close);
        await tester.pumpAndSettle();
        expect(byKey('py-operation'), findsOneWidget);
      });
    }

    testWidgets('the picker selects in a small window', (WidgetTester tester) async {
      final scope = await pumpPython(tester, full(), size: const Size(800, 560), project: true);
      await tap(tester, 'py-picker');
      await tester.tap(find.textContaining('Deleted: old').last);
      await tester.pumpAndSettle();
      expect(scope.python.selection, (group: PythonGroup.deleted, id: 'old-1'));
      expect(byKey('py-restore'), findsOneWidget);
    });

    testWidgets('an environment is made with the keyboard alone', (WidgetTester tester) async {
      final engine = _Engine();
      await pumpPython(tester, engine);
      final button = tester.element(find.text('New environment'));
      for (var i = 0; i < 80 && !Focus.of(button).hasPrimaryFocus; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      expect(Focus.of(button).hasPrimaryFocus, isTrue, reason: 'Tab reaches the button');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      tester.testTextInput.enterText('etl');
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(engine.created.single.name, 'etl');
    });
  });
}
