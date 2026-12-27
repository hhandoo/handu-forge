import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/pipelines/pipeline_doc.dart' show PipelineDoc;

import 'fake_engine.dart';
import 'prep_test.dart' show QueueDialogs, settle;
import 'quality_test.dart' show rule;

Future<AppScope> pumpPipelines(WidgetTester tester, FakeEngine engine, {bool project = true, QueueDialogs? dialogs}) async {
  tester.view.physicalSize = const Size(1600, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null, dialogs: dialogs ?? QueueDialogs()),
  );
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  if (project) {
    await scope.app.createProject('/home/projects', 'Demo');
  }
  scope.app.setWorkspace(Workspace.pipelines);
  await tester.pumpAndSettle();
  return scope;
}

ValueKey<String> key(String k) => ValueKey<String>(k);

Future<void> addActivity(WidgetTester tester, String type) async {
  await tester.tap(find.byKey(key('add-activity')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(key('add-$type')));
  await settle(tester);
}

Future<void> enter(WidgetTester tester, String field, String text) async {
  final f = find.descendant(of: find.byKey(key(field)), matching: find.byType(TextField));
  await tester.enterText(f, text);
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await settle(tester);
}

Map<String, Object?> saved(FakeEngine engine, String id) => jsonDecode(engine.pipelineFiles[id]!) as Map<String, Object?>;

List<Map<String, Object?>> activities(FakeEngine engine, String id) =>
    (saved(engine, id)['activities']! as List<Object?>).cast<Map<String, Object?>>();

/// A pipeline with the given activities, opened.
Future<String> openPipeline(WidgetTester tester, AppScope scope, FakeEngine engine, List<Map<String, Object?>> acts) async {
  final json = jsonDecode(await engine.createPipeline('Nightly')) as Map<String, Object?>;
  json['activities'] = acts;
  final id = json['id']! as String;
  engine.pipelineFiles[id] = jsonEncode(json);
  await scope.pipelines.refresh();
  await scope.pipelines.open(id);
  await settle(tester);
  return id;
}

/// Refuses or holds saves, loads, reviews and deletions of pipelines on demand.
class _TroubledEngine extends FakeEngine {
  String? saveFailure;
  String? recipeFailure;
  bool refuseDelete = false;

  /// The saves that wait, in the order they came, when [hold] is set.
  bool hold = false;
  final List<Completer<void>> held = <Completer<void>>[];
  Completer<void>? loadGate;
  Completer<void>? reviewGate;
  Completer<void>? startGate;
  Completer<void>? closeGate;

  /// Held after the pipeline is made, before its text is returned.
  Completer<void>? createGate;
  Completer<void>? listGate;

  /// Held before another project opens; one called "missing" does not.
  Completer<void>? openGate;

  /// What the file held when it was deleted: the copy in the history.
  String? deleted;

  /// The text each run was started with.
  final List<String> started = <String>[];

  @override
  Future<void> savePipeline(String pipelineJson) async {
    if (saveFailure case final String why) {
      throw Exception(why);
    }
    if (hold) {
      final gate = Completer<void>();
      held.add(gate);
      await gate.future;
    }
    await super.savePipeline(pipelineJson);
  }

  @override
  Future<void> saveRecipe(String recipeJson) async {
    if (recipeFailure case final String why) {
      throw Exception(why);
    }
    await super.saveRecipe(recipeJson);
  }

  @override
  Future<String> loadPipeline(String id) async {
    await loadGate?.future;
    return super.loadPipeline(id);
  }

  @override
  Future<void> deletePipeline(String id) async {
    if (refuseDelete) {
      throw Exception('the folder is read-only');
    }
    deleted = pipelineFiles[id];
    await super.deletePipeline(id);
  }

  @override
  Future<List<RunReviewItemDto>> pipelineRunReview(String pipelineJson) async {
    await reviewGate?.future;
    return super.pipelineRunReview(pipelineJson);
  }

  @override
  Future<int> startPipelineRun(String pipelineJson, {int? resumeFrom}) async {
    started.add(pipelineJson);
    await startGate?.future;
    return super.startPipelineRun(pipelineJson, resumeFrom: resumeFrom);
  }

  @override
  Future<String> createPipeline(String name) async {
    final json = await super.createPipeline(name);
    await createGate?.future;
    return json;
  }

  @override
  Future<List<PipelineSummaryDto>> listPipelines() async {
    final list = await super.listPipelines();
    await listGate?.future;
    return list;
  }

  @override
  Future<void> closeProject() async {
    await closeGate?.future;
    await super.closeProject();
  }

  @override
  Future<ProjectSummary> openProject(String path) async {
    await openGate?.future;
    if (path.contains('missing')) {
      throw Exception('no project at $path');
    }
    return super.openProject(path);
  }
}

String savedName(FakeEngine engine, String id) => saved(engine, id)['name']! as String;

Iterable<String> notices(AppScope scope) => scope.app.notifications.records.map((r) => r.notice.message);

const Map<String, Object?> pause = <String, Object?>{'id': 'w', 'name': 'Pause', 'type': 'wait', 'seconds': 1};

/// Let a run finish and the monitor read it.
Future<void> finishRun(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 600));
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('pipelines need a project', (WidgetTester tester) async {
    await pumpPipelines(tester, FakeEngine(), project: false);
    expect(find.text('Pipelines are kept in a project'), findsOneWidget);
    expect(find.text('New project'), findsOneWidget);
  });

  testWidgets('a new pipeline takes activities, reports problems until they are fixed, saves and undoes', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    expect(find.text('No pipelines yet'), findsOneWidget);
    await tester.tap(find.byKey(key('new-pipeline')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(key('pipeline-name-field')), 'Nightly load');
    await tester.tap(find.text('Create'));
    await settle(tester);
    expect(engine.calls, contains('createPipeline:Nightly load'));
    expect(find.text('No activities yet'), findsOneWidget);
    // An empty pipeline cannot run.
    expect(tester.widget<FilledButton>(find.byKey(key('pipeline-run'))).onPressed, isNull);

    await addActivity(tester, 'sql');
    expect(find.byKey(key('node-sql_1')), findsOneWidget);
    expect(find.text('1 problem'), findsOneWidget);
    expect(find.text('the SQL is empty'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(key('pipeline-run'))).onPressed, isNull);

    await enter(tester, 'field-sql_1-sql', 'CREATE TABLE t AS SELECT 1 AS x');
    expect(find.byKey(key('pipeline-issues')), findsNothing);
    expect(tester.widget<FilledButton>(find.byKey(key('pipeline-run'))).onPressed, isNotNull);
    final id = scope.pipelines.pipeline!.id;
    expect(activities(engine, id).single['sql'], 'CREATE TABLE t AS SELECT 1 AS x');
    expect(find.text('Saved'), findsOneWidget);

    scope.pipelines.undo();
    await settle(tester);
    expect(activities(engine, id).single['sql'], '');
    expect(find.text('1 problem'), findsOneWidget);
    scope.pipelines.redo();
    await settle(tester);
    expect(activities(engine, id).single['sql'], 'CREATE TABLE t AS SELECT 1 AS x');

    // Back to the list, which shows the pipeline.
    await tester.tap(find.byTooltip('All pipelines'));
    await settle(tester);
    expect(find.text('Nightly load'), findsOneWidget);
    expect(find.textContaining('1 activity, '), findsOneWidget);
  });

  testWidgets('dependencies are added, given conditions and removed with the activity', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await addActivity(tester, 'sql');
    await enter(tester, 'field-sql_1-sql', 'SELECT 1');
    await addActivity(tester, 'wait');
    expect(scope.pipelines.selected, 'wait_1');
    expect(find.text('Nothing: it starts when the run starts.'), findsOneWidget);

    await tester.tap(find.byKey(key('add-dependency-wait_1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(key('depend-on-sql_1')));
    await settle(tester);
    expect(activities(engine, id)[1]['depends_on'], <Object?>[
      <String, Object?>{'activity': 'sql_1', 'condition': 'succeeded'},
    ]);

    await tester.tap(find.byKey(key('dep-condition-wait_1-sql_1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('on failure').last);
    await settle(tester);
    expect(activities(engine, id)[1]['depends_on'], <Object?>[
      <String, Object?>{'activity': 'sql_1', 'condition': 'failed'},
    ]);

    // Removing the first activity drops the dependency on it.
    scope.pipelines.select('sql_1');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(key('remove-activity')));
    await settle(tester);
    expect(activities(engine, id).map((Map<String, Object?> a) => a['id']), <Object?>['wait_1']);
    expect(activities(engine, id).single.containsKey('depends_on'), isFalse);
    expect(scope.pipelines.selected, isNull);
  });

  testWidgets('a data-quality activity checks the rules of a table and says when to fail', (WidgetTester tester) async {
    const orders = 'warehouse:sales/main/orders';
    const customers = 'connection:Prod/shop/public/customers';
    final engine = FakeEngine();
    engine.qualityRuleMap['email'] = rule('email', orders, 'Every order has an email', 'not_null', column: 'email');
    engine.qualityRuleMap['ids'] = rule('ids', orders, 'Order ids are unique', 'unique', severity: 'warning');
    engine.qualityRuleMap['names'] = rule('names', customers, 'Customers have names', 'not_null', column: 'name');
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await addActivity(tester, 'data_quality');
    expect(scope.pipelines.selected, 'data_quality_1');
    expect(engine.calls, contains('qualityRules:*'));
    // Nothing chosen: every rule of every table, failing on failures only.
    expect(activities(engine, id).single['type'], 'data_quality');
    for (final field in <String>['asset', 'rule_ids', 'fail_on']) {
      expect(activities(engine, id).single.containsKey(field), isFalse, reason: field);
    }
    expect(find.text('Check rules of every table'), findsWidgets);
    expect(find.text('None ticked: every rule that is turned on is checked.'), findsOneWidget);
    for (final r in <String>['email', 'ids', 'names']) {
      expect(find.byKey(key('field-data_quality_1-rule-$r')), findsOneWidget);
    }

    // A table narrows the rules offered; ticking one checks only it.
    await tester.tap(find.byKey(key('field-data_quality_1-asset')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('orders (warehouse sales, main)').last);
    await settle(tester);
    expect(find.byKey(key('field-data_quality_1-rule-names')), findsNothing);
    await tester.tap(find.byKey(key('field-data_quality_1-rule-ids')));
    await settle(tester);
    expect(activities(engine, id).single['asset'], orders);
    expect(activities(engine, id).single['rule_ids'], <Object?>['ids']);
    expect(find.text('Only the ticked rules are checked.'), findsOneWidget);

    await tester.tap(find.byKey(key('field-data_quality_1-fail-on')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Any rule does not hold, warnings included').last);
    await settle(tester);
    expect(activities(engine, id).single['fail_on'], 'warning');
    expect(find.text('Check 1 rule of orders; warnings fail'), findsWidgets);
    expect(find.byKey(key('pipeline-issues')), findsNothing);

    // Back to every table keeps the ticked rule; failures only clears the field.
    await tester.tap(find.byKey(key('field-data_quality_1-fail-on')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('A rule of severity failure does not hold').last);
    await settle(tester);
    expect(activities(engine, id).single.containsKey('fail_on'), isFalse);
  });

  testWidgets('a Load to warehouse activity loads a file into a table, merge keys included', (WidgetTester tester) async {
    final engine = FakeEngine();
    engine.warehouses['sales'] = FakeWarehouse();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await addActivity(tester, 'warehouse_load');
    expect(scope.pipelines.selected, 'warehouse_load_1');
    expect(activities(engine, id).single, containsPair('mode', 'replace'));
    expect(find.text('Load a file into a warehouse'), findsWidgets);
    for (final m in <String>['choose a warehouse', 'name the table to load', 'choose a file to load']) {
      expect(find.text(m), findsWidgets, reason: m);
    }

    await tester.tap(find.byKey(key('field-warehouse_load_1-warehouse')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('sales').last);
    await settle(tester);
    await enter(tester, 'field-warehouse_load_1-table', 'orders');
    await enter(tester, 'field-warehouse_load_1-source', ' /data/orders.csv ');
    expect(activities(engine, id).single['source'], '/data/orders.csv');
    expect(find.text('orders.csv → replace sales.orders'), findsWidgets);
    expect(find.byKey(key('pipeline-issues')), findsNothing);

    // A merge needs its keys; the delete option only shows for merges.
    expect(find.byKey(key('field-warehouse_load_1-keys')), findsNothing);
    await tester.ensureVisible(find.byKey(key('field-warehouse_load_1-mode')));
    await tester.tap(find.byKey(key('field-warehouse_load_1-mode')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Merge on key columns').last);
    await settle(tester);
    expect(find.text('a merge load needs its key columns'), findsWidgets);
    await enter(tester, 'field-warehouse_load_1-keys', 'id, region ,');
    expect(activities(engine, id).single['keys'], <Object?>['id', 'region']);
    await tester.tap(find.byKey(key('field-warehouse_load_1-delete_missing')));
    await settle(tester);
    expect(activities(engine, id).single['delete_missing'], isTrue);
    expect(find.text('orders.csv → merge into sales.orders'), findsWidgets);
    expect(find.byKey(key('pipeline-issues')), findsNothing);
  });

  testWidgets('a script runs in an environment chosen from a list, also one that is not here', (WidgetTester tester) async {
    final engine = FakeEngine()
      ..addPythonEnv('etl')
      ..projectEnvs = const <PythonProjectEnvDto>[
        PythonProjectEnvDto(
          name: 'monthly',
          local: 'etl',
          exists: true,
          described: false,
          python: '',
          inherit: true,
          requirements: <String>[],
          locked: false,
        ),
      ];
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'p', 'name': 'Load', 'type': 'python', 'script': '', 'environment': 'elsewhere'},
    ]);
    scope.pipelines.select('p');
    await settle(tester);
    final field = find.byKey(key('field-p-environment'));
    expect(find.textContaining('"elsewhere" is not on this computer'), findsOneWidget);
    expect(activities(engine, id).single['environment'], 'elsewhere', reason: 'it is kept');

    Future<void> choose(String label) async {
      await tester.ensureVisible(field);
      await tester.pumpAndSettle();
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await settle(tester);
    }

    await choose('monthly, uses etl');
    expect(activities(engine, id).single['environment'], 'monthly');
    expect(find.textContaining('is not on this computer'), findsNothing);
    await choose('The Python for notebooks');
    expect(activities(engine, id).single.containsKey('environment'), isFalse);
  });

  testWidgets('a Python script activity shows the script for review and trusts exactly what was shown', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    engine.scriptFiles['scripts/clean.py'] = ('import hds\nhds.output(ok=True)\n', false);
    engine.scriptFiles['scripts/jobs/load.py'] = ('print("load")\n', true);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await addActivity(tester, 'python');
    expect(scope.pipelines.selected, 'python_1');
    expect(find.text('Run a Python script'), findsWidgets);
    expect(find.text('choose a Python script of the project (scripts/….py)'), findsWidgets);

    await tester.tap(find.byKey(key('field-python_1-script')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('scripts/clean.py').last);
    await settle(tester);
    expect(activities(engine, id).single['script'], 'scripts/clean.py');
    expect(find.text('Run clean.py'), findsWidgets);
    expect(find.byKey(key('pipeline-issues')), findsNothing);
    // The code is shown before it can be trusted.
    expect(find.text('import hds\nhds.output(ok=True)\n'), findsOneWidget);
    expect(find.textContaining('Not trusted'), findsOneWidget);

    // A change on disk after it was shown is not trusted unseen.
    engine.scriptFiles['scripts/clean.py'] = ('import os\n', false);
    await tester.tap(find.byKey(key('field-python_1-script-trust')));
    await settle(tester);
    expect(find.textContaining('changed on disk'), findsOneWidget);
    expect(engine.scriptFiles['scripts/clean.py']!.$2, isFalse);
    expect(find.text('import os\n'), findsOneWidget);
    await tester.tap(find.byKey(key('field-python_1-script-trust')));
    await settle(tester);
    expect(engine.scriptFiles['scripts/clean.py']!.$2, isTrue);
    expect(find.text('Trusted on this computer'), findsOneWidget);
    expect(find.byKey(key('field-python_1-script-trust')), findsNothing);

    await enter(tester, 'field-python_1-parameters', '{"day": "2026-12-20"}');
    expect(activities(engine, id).single['parameters'], <String, Object?>{'day': '2026-12-20'});
    expect(find.text('Run clean.py with 1 parameter'), findsWidgets);
  });

  testWidgets('Spark scripts are shown as planned on Windows and macOS', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await tester.tap(find.byKey(key('add-activity')));
    await tester.pumpAndSettle();
    final item = tester.widget<PopupMenuItem<String>>(find.byKey(key('add-spark')));
    expect(item.enabled, isFalse);
    expect(find.text('Spark script (planned)'), findsOneWidget);
    expect(tester.widget<PopupMenuItem<String>>(find.byKey(key('add-python'))).enabled, isTrue);
  }, variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.windows, TargetPlatform.macOS}));

  testWidgets('a Spark script activity picks a script and Spark\'s threads', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    engine.scriptFiles['scripts/big.py'] = ('import hds\nhds.spark()\n', true);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await addActivity(tester, 'spark');
    expect(scope.pipelines.selected, 'spark_1');
    expect(find.text('Run a script with Spark'), findsWidgets);
    expect(find.text('choose a Python script of the project (scripts/….py)'), findsWidgets);
    expect(find.textContaining('local mode on this computer only'), findsOneWidget);

    await tester.tap(find.byKey(key('field-spark_1-script')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('scripts/big.py').last);
    await settle(tester);
    expect(activities(engine, id).single, containsPair('script', 'scripts/big.py'));
    expect(activities(engine, id).single.containsKey('cores'), isFalse);
    expect(find.text('Run big.py on Spark (all processors)'), findsWidgets);
    expect(find.text('Trusted on this computer'), findsOneWidget);

    await enter(tester, 'field-spark_1-cores', '4');
    expect(activities(engine, id).single['cores'], 4);
    expect(find.text('Run big.py on Spark (4 threads)'), findsWidgets);
    await enter(tester, 'field-spark_1-cores', '0');
    expect(activities(engine, id).single.containsKey('cores'), isFalse);
    expect(find.byKey(key('pipeline-issues')), findsNothing);
  });

  testWidgets('a notebook activity runs a project notebook with parameters', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    engine.addNotebook('daily', const <NotebookCellDto>[]);
    engine.addNotebook('weekly', const <NotebookCellDto>[]);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await addActivity(tester, 'notebook');
    expect(scope.pipelines.selected, 'notebook_1');
    expect(activities(engine, id).single, containsPair('notebook', ''));
    expect(find.text('Run a notebook'), findsWidgets);
    expect(find.text('choose a notebook of the project (notebooks/….ipynb)'), findsWidgets);

    await tester.tap(find.byKey(key('field-notebook_1-notebook')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('notebooks/weekly.ipynb').last);
    await settle(tester);
    expect(activities(engine, id).single['notebook'], 'notebooks/weekly.ipynb');
    expect(find.text('Run weekly'), findsWidgets);
    expect(find.byKey(key('pipeline-issues')), findsNothing);

    // Parameters must be a JSON object; anything else is refused and kept out.
    await enter(tester, 'field-notebook_1-parameters', '[1, 2]');
    expect(find.textContaining('Parameters need a JSON object'), findsOneWidget);
    expect(activities(engine, id).single.containsKey('parameters'), isFalse);
    await enter(tester, 'field-notebook_1-parameters', '{"day": "2026-12-20", "limit": 5}');
    expect(activities(engine, id).single['parameters'], <String, Object?>{'day': '2026-12-20', 'limit': 5});
    expect(find.text('Run weekly with 2 parameters'), findsWidgets);
    await enter(tester, 'field-notebook_1-parameters', '');
    expect(activities(engine, id).single.containsKey('parameters'), isFalse);

    // A notebook that left the project is pointed out.
    engine.notebookFiles.remove('notebooks/weekly.ipynb');
    scope.pipelines.select(null);
    await settle(tester);
    scope.pipelines.select('notebook_1');
    await settle(tester);
    expect(find.text('The notebook "notebooks/weekly.ipynb" is not in this project'), findsOneWidget);
  });

  testWidgets('an If activity tests a value and later activities run when it is true or false', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'load', 'name': 'load', 'type': 'sql', 'sql': 'SELECT 1'},
      <String, Object?>{'id': 'publish', 'name': 'publish', 'type': 'wait', 'seconds': 1},
    ]);
    await addActivity(tester, 'if');
    expect(scope.pipelines.selected, 'if_1');
    expect(activities(engine, id).last, containsPair('op', 'eq'));
    expect(find.text('If …'), findsWidgets);

    await enter(tester, 'field-if_1-reference', ' activities.load.output.rows ');
    await enter(tester, 'field-if_1-value', '100');
    await tester.tap(find.byKey(key('field-if_1-op')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('is at least').last);
    await settle(tester);
    var a = activities(engine, id).last;
    expect(a['reference'], 'activities.load.output.rows');
    expect(a['op'], 'ge');
    expect(a['value'], 100);
    expect(find.text('If activities.load.output.rows is at least 100'), findsWidgets);

    // A plain word is kept as text; "is empty" takes no value.
    await enter(tester, 'field-if_1-value', 'full');
    expect(activities(engine, id).last['value'], 'full');
    await tester.tap(find.byKey(key('field-if_1-op')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('is empty').last);
    await settle(tester);
    a = activities(engine, id).last;
    expect(a['op'], 'empty');
    expect(a.containsKey('value'), isFalse);
    expect(find.byKey(key('field-if_1-value')), findsNothing);

    // "when true" is offered only on a dependency to an If activity.
    scope.pipelines.select('publish');
    await settle(tester);
    await tester.tap(find.byKey(key('add-dependency-publish')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(key('depend-on-load')));
    await settle(tester);
    await tester.tap(find.byKey(key('dep-condition-publish-load')));
    await tester.pumpAndSettle();
    expect(find.text('when true'), findsNothing);
    await tester.tap(find.text('on success').last);
    await settle(tester);
    await tester.tap(find.byKey(key('add-dependency-publish')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(key('depend-on-if_1')));
    await settle(tester);
    await tester.tap(find.byKey(key('dep-condition-publish-if_1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('when true').last);
    await settle(tester);
    final deps = (activities(engine, id)[1]['depends_on']! as List<Object?>).cast<Map<String, Object?>>();
    expect(deps.last, <String, Object?>{'activity': 'if_1', 'condition': 'true'});
  });

  testWidgets('a Run pipeline activity runs another pipeline of the project with variables', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final load = jsonDecode(await engine.createPipeline('Load sales')) as Map<String, Object?>;
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await addActivity(tester, 'execute_pipeline');
    expect(scope.pipelines.selected, 'execute_pipeline_1');
    expect(find.text('Run a pipeline'), findsWidgets);
    expect(find.text('choose a pipeline to run'), findsWidgets);

    // The pipeline being edited is not offered.
    await tester.tap(find.byKey(key('field-execute_pipeline_1-pipeline')));
    await tester.pumpAndSettle();
    expect(find.text('Nightly'), findsWidgets);
    expect(find.descendant(of: find.byType(DropdownMenuItem<String>), matching: find.text('Nightly')), findsNothing);
    await tester.tap(find.text('Load sales').last);
    await settle(tester);
    expect(activities(engine, id).single['pipeline_id'], load['id']);
    expect(find.text('Run Load sales'), findsWidgets);
    expect(find.byKey(key('pipeline-issues')), findsNothing);

    await enter(tester, 'field-execute_pipeline_1-parameters', 'day');
    expect(find.textContaining('Variables need a JSON object'), findsOneWidget);
    expect(activities(engine, id).single.containsKey('parameters'), isFalse);
    await enter(tester, 'field-execute_pipeline_1-parameters', '{"day": "2026-12-20"}');
    expect(activities(engine, id).single['parameters'], <String, Object?>{'day': '2026-12-20'});
    expect(find.text('Run Load sales with 1 parameter'), findsWidgets);
  });

  testWidgets('For each and Until activities run another pipeline over a list and until a test holds', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final copy = jsonDecode(await engine.createPipeline('Copy table')) as Map<String, Object?>;
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await addActivity(tester, 'for_each');
    expect(scope.pipelines.selected, 'for_each_1');
    expect(find.text('For each item, run a pipeline'), findsWidgets);
    expect(find.text('choose the list to go through'), findsWidgets);
    expect(find.text('choose the variable that holds each item'), findsWidgets);

    await enter(tester, 'field-for_each_1-items', 'variables.tables');
    await tester.tap(find.byKey(key('field-for_each_1-pipeline')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy table').last);
    await settle(tester);
    await enter(tester, 'field-for_each_1-item_variable', 'table');
    expect(find.byKey(key('pipeline-issues')), findsNothing);
    await tester.scrollUntilVisible(find.byKey(key('field-for_each_1-parallel')), 100, scrollable: find.byType(Scrollable).last);
    await enter(tester, 'field-for_each_1-parallel', '3');
    final each = activities(engine, id).single;
    expect(each['items'], 'variables.tables');
    expect(each['pipeline_id'], copy['id']);
    expect(each['item_variable'], 'table');
    expect(each['parallel'], 3);
    expect(find.text('For each of variables.tables, run Copy table, 3 at once'), findsWidgets);

    await addActivity(tester, 'until');
    expect(scope.pipelines.selected, 'until_1');
    expect(find.text('Run a pipeline until …'), findsWidgets);
    await tester.tap(find.byKey(key('field-until_1-pipeline')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy table').last);
    await settle(tester);
    await enter(tester, 'field-until_1-reference', 'variables.done');
    await enter(tester, 'field-until_1-value', 'true');
    final until = activities(engine, id).last;
    expect(until['type'], 'until');
    expect(until['reference'], 'variables.done');
    expect(until['value'], true);
    expect(until['max_iterations'], 10);
    expect(find.text('Run Copy table until variables.done equals true (at most 10)'), findsWidgets);
  });

  testWidgets('rules a data-quality activity chose that no longer exist are pointed out and unticked', (WidgetTester tester) async {
    final engine = FakeEngine();
    engine.qualityRuleMap['email'] = rule('email', 'warehouse:sales/main/orders', 'Every order has an email', 'not_null', column: 'email');
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{
        'id': 'dq',
        'name': 'Check',
        'type': 'data_quality',
        'rule_ids': <Object?>['email', 'gone'],
        'x': 40,
        'y': 40,
      },
    ]);
    scope.pipelines.select('dq');
    await settle(tester);
    expect(find.text('1 chosen rule no longer exists; the run will fail until they are unticked.'), findsOneWidget);
    await tester.tap(find.byKey(key('field-dq-forget-rules')));
    await settle(tester);
    expect(activities(engine, id).single['rule_ids'], <Object?>['email']);
    expect(find.byKey(key('field-dq-forget-rules')), findsNothing);
  });

  testWidgets('dragging a box moves it as one undo step', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'w', 'name': 'Pause', 'type': 'wait', 'seconds': 1},
    ]);
    final before = scope.pipelines.pipeline!.positionOf('w');
    await tester.drag(find.byKey(key('node-w')), const Offset(120, 60));
    await settle(tester);
    final after = scope.pipelines.pipeline!.positionOf('w');
    expect(after.dx, greaterThan(before.dx + 60));
    expect(after.dy, greaterThan(before.dy + 20));
    expect((saved(engine, id)['layout']! as Map<String, Object?>)['w'], isNotNull);
    scope.pipelines.undo();
    await settle(tester);
    expect(scope.pipelines.pipeline!.positionOf('w'), before);
    expect(scope.pipelines.canUndo, isFalse);
  });

  testWidgets('a box can be selected and opened from the keyboard', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'w', 'name': 'Pause', 'type': 'wait', 'seconds': 1},
    ]);
    final node = tester.element(find.descendant(of: find.byKey(key('node-w')), matching: find.text('Pause')));
    Focus.of(node).requestFocus();
    await tester.pump();
    expect(scope.pipelines.selected, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(scope.pipelines.selected, 'w');
    expect(find.byKey(key('field-w-seconds')), findsOneWidget);
    // The shortcuts of the canvas work from the box too.
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await settle(tester);
    expect(scope.pipelines.pipeline!.activities, isEmpty);
  });

  testWidgets('Delete on a box reached with Tab removes that box, not the selected one', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'a', 'name': 'First', 'type': 'wait', 'seconds': 1},
      <String, Object?>{'id': 'b', 'name': 'Second', 'type': 'wait', 'seconds': 1},
    ]);
    scope.pipelines.select('a');
    await settle(tester);
    Focus.of(tester.element(find.descendant(of: find.byKey(key('node-b')), matching: find.text('Second')))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await settle(tester);
    expect(scope.pipelines.pipeline!.activities.map((Map<String, Object?> a) => a['id']), <String>['a']);
  });

  testWidgets('typing goes on in a field while the problems above it change', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 's', 'name': 'Script', 'type': 'sql', 'connection_id': '', 'database': '', 'sql': ''},
    ]);
    scope.pipelines.select('s');
    await settle(tester);
    expect(scope.pipelines.issuesOf('s'), isNotEmpty);
    final database = find.descendant(of: find.byKey(key('field-s-database')), matching: find.byType(TextField));
    await tester.enterText(database, 'sal');
    scope.pipelines.setField('s', 'sql', 'SELECT 1');
    await settle(tester);
    expect(scope.pipelines.issuesOf('s'), isEmpty);
    expect(tester.widget<TextField>(database).controller!.text, 'sal');
    expect(tester.widget<TextField>(database).focusNode!.hasFocus, isTrue);
  });

  testWidgets('the canvas zooms, pans, fits the boxes and shows a minimap', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'a', 'name': 'First', 'type': 'wait', 'seconds': 1},
      <String, Object?>{'id': 'b', 'name': 'Second', 'type': 'wait', 'seconds': 1},
    ]);
    expect(find.byKey(key('pipe-minimap')), findsOneWidget);
    final node = find.byKey(key('node-a'));
    final width = tester.getSize(node).width;
    double shown() => tester.getRect(node).width;
    expect(shown(), closeTo(width, 0.01));

    await tester.tap(find.byKey(key('pipe-zoom-in')));
    await settle(tester);
    expect(shown(), closeTo(width * 1.25, 0.5));
    await tester.tap(find.byKey(key('pipe-zoom-out')));
    await tester.tap(find.byKey(key('pipe-zoom-out')));
    await settle(tester);
    expect(shown(), closeTo(width / 1.25, 0.5));
    await tester.tap(find.byKey(key('pipe-zoom-out')));
    await settle(tester);
    expect(shown(), closeTo(width / 1.25 / 1.25, 0.5));
    await tester.tap(find.byKey(key('pipe-zoom-in')));
    await settle(tester);

    // A drag on empty canvas pans the view and leaves the boxes where they are.
    final before = scope.pipelines.pipeline!.positionOf('a');
    final onScreen = tester.getTopLeft(node);
    final canvas = tester.getRect(find.byKey(key('pipe-canvas')));
    await tester.dragFrom(canvas.bottomRight - const Offset(150, 150), const Offset(-200, -100));
    await settle(tester);
    expect(tester.getTopLeft(node).dx, lessThan(onScreen.dx - 100));
    expect(scope.pipelines.pipeline!.positionOf('a'), before);

    // A box far away is brought back into view by Fit.
    scope.pipelines.moveTo('b', before + const Offset(1800, 900));
    await settle(tester);
    await tester.tap(find.byKey(key('pipe-fit')));
    await settle(tester);
    for (final id in <String>['a', 'b']) {
      final r = tester.getRect(find.byKey(key('node-$id')));
      expect(canvas.contains(r.topLeft) && canvas.contains(r.bottomRight), isTrue, reason: '$id is in view after Fit');
      expect(r.overlaps(tester.getRect(find.byKey(key('pipe-minimap')))), isFalse, reason: 'the overview does not cover $id');
    }
  });

  testWidgets('an export replaces an existing file only when the person agrees', (WidgetTester tester) async {
    final dir = Directory.systemTemp.createTempSync('hds-export');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/nightly.hdp.json')..writeAsStringSync('mine');
    final other = '${dir.path}/new.hdp.json';
    final engine = FakeEngine()..existingFiles.add(file.path);
    final scope = await pumpPipelines(tester, engine, dialogs: QueueDialogs()..saves.addAll(<String>[file.path, file.path, other]));
    await scope.pipelines.create('Nightly');
    await tester.pumpAndSettle();
    Iterable<String> exports() => engine.calls.where((String c) => c.startsWith('exportPipelineFile'));
    Future<void> export() async {
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export pipeline file…'));
      await tester.pumpAndSettle();
    }

    for (final answer in <String>['Cancel', 'Replace']) {
      await export();
      expect(find.text('Replace existing file?'), findsOneWidget);
      expect(exports(), isEmpty);
      await tester.tap(find.text(answer));
      await tester.pumpAndSettle();
    }
    expect(exports(), <String>['exportPipelineFile:${file.path}:replace']);
    await export();
    expect(exports().last, 'exportPipelineFile:$other', reason: 'nobody was asked about a new file');
  });

  testWidgets('two fingers on a trackpad move the view, also above a box and its handle', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'a', 'name': 'First', 'type': 'wait', 'seconds': 1},
      <String, Object?>{'id': 'b', 'name': 'Second', 'type': 'wait', 'seconds': 1},
    ]);
    final before = scope.pipelines.pipeline!.positionOf('a');
    for (final (name, over) in <(String, String)>[('a', 'node-a'), ('b', 'node-link-b')]) {
      scope.pipelines.select(null);
      await settle(tester);
      final shown = tester.getTopLeft(find.byKey(key('node-$name')));
      final at = tester.getCenter(find.byKey(key(over)));
      final fingers = await tester.createGesture(kind: PointerDeviceKind.trackpad);
      await fingers.panZoomStart(at);
      await fingers.panZoomUpdate(at, pan: const Offset(-40, -40));
      await fingers.panZoomUpdate(at, pan: const Offset(-80, -80));
      await fingers.panZoomEnd();
      await settle(tester);
      expect(tester.getTopLeft(find.byKey(key('node-$name'))).dx, lessThan(shown.dx - 20), reason: over);
      expect(scope.pipelines.canUndo, isFalse, reason: over);
      expect(scope.pipelines.selected, isNull, reason: over);
      expect(scope.pipelines.pipeline!.positionOf('a'), before);
    }
  });

  testWidgets('dragging from a box\'s handle onto another box links them, and loops are refused', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'a', 'name': 'First', 'type': 'wait', 'seconds': 1},
      <String, Object?>{'id': 'b', 'name': 'Second', 'type': 'wait', 'seconds': 1},
    ]);
    scope.pipelines.moveTo('b', scope.pipelines.pipeline!.positionOf('a') + const Offset(320, 0));
    await settle(tester);
    Offset centre(String node) => tester.getCenter(find.byKey(key('node-$node')));

    Future<void> link(String from, String to) async {
      final start = tester.getCenter(find.byKey(key('node-link-$from')));
      final gesture = await tester.startGesture(start);
      await gesture.moveBy(const Offset(20, 0));
      await tester.pump();
      await gesture.moveTo(centre(to));
      await tester.pump();
      await gesture.up();
      await settle(tester);
    }

    // First → Second: Second waits for First, as one undo step.
    await link('a', 'b');
    expect(PipelineDoc.dependencies(activities(engine, id)[1]), <Map<String, Object?>>[
      <String, Object?>{'activity': 'a', 'condition': 'succeeded'},
    ]);
    expect(scope.pipelines.selected, 'b');
    expect(scope.pipelines.pipeline!.positionOf('a'), isNot(scope.pipelines.pipeline!.positionOf('b')));

    // The same link again, and the way back, are refused with a reason.
    String lastNotice() => scope.app.notifications.records.first.notice.message;
    await link('a', 'b');
    expect(lastNotice(), 'Second already depends on First');
    await link('b', 'a');
    expect(lastNotice(), 'That link would make a loop: Second already waits for First');
    expect(scope.app.notifications.records.first.notice.isError, isTrue);
    expect(PipelineDoc.dependencies(activities(engine, id)[0]), isEmpty);

    // Let go on empty canvas: nothing changes.
    final start = tester.getCenter(find.byKey(key('node-link-b')));
    await tester.dragFrom(start, const Offset(0, 200));
    await settle(tester);
    expect(PipelineDoc.dependencies(activities(engine, id)[0]), isEmpty);

    scope.pipelines.undo();
    await settle(tester);
    expect(PipelineDoc.dependencies(scope.pipelines.pipeline!.activity('b')!), isEmpty);
  });

  testWidgets('a run is followed to its end, failures show on the boxes, and a failed run resumes', (WidgetTester tester) async {
    final engine = FakeEngine()..pipelineFailures['copy'] = 'the file exists';
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'load', 'name': 'Load', 'type': 'sql', 'connection_id': '', 'database': '', 'sql': 'SELECT 1'},
      <String, Object?>{
        'id': 'copy',
        'name': 'Copy out',
        'type': 'copy',
        'connection_id': '',
        'database': '',
        'sql': 'SELECT 1',
        'dest': '/out/a.csv',
        'format': 'csv',
        'overwrite': false,
        'depends_on': <Object?>[
          <String, Object?>{'activity': 'load'},
        ],
      },
      <String, Object?>{
        'id': 'after',
        'name': 'After',
        'type': 'wait',
        'seconds': 1,
        'depends_on': <Object?>[
          <String, Object?>{'activity': 'copy'},
        ],
      },
    ]);
    expect(find.text('No runs yet'), findsOneWidget);
    await tester.tap(find.byKey(key('pipeline-run')));
    await finishRun(tester);
    expect(engine.calls, contains('startPipelineRun:$id'));
    expect(find.byKey(key('run-1')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(key('node-status-load'))).data, 'Succeeded');
    expect(tester.widget<Text>(find.byKey(key('node-status-copy'))).data, 'Failed');
    expect(tester.widget<Text>(find.byKey(key('node-status-after'))).data, 'Skipped');
    expect(tester.widget<Text>(find.byKey(key('run-message'))).data, 'copy: the file exists');
    expect(find.byKey(key('attempt-copy-1')), findsOneWidget);

    engine.pipelineFailures.clear();
    await tester.tap(find.byKey(key('pipeline-resume')));
    await finishRun(tester);
    expect(engine.calls, contains('startPipelineRun:$id:resume 1'));
    expect(find.byKey(key('run-2')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(key('node-status-after'))).data, 'Succeeded');
    expect(find.byKey(key('pipeline-resume')), findsNothing);

    // The earlier run can still be shown.
    await tester.tap(find.byKey(key('run-1')));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.byKey(key('node-status-copy'))).data, 'Failed');
  });

  testWidgets('a running pipeline can be stopped', (WidgetTester tester) async {
    final engine = FakeEngine()..pipelineGate = Completer<void>();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 'w', 'name': 'Pause', 'type': 'wait', 'seconds': 600},
    ]);
    await tester.tap(find.byKey(key('pipeline-run')));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(key('pipeline-stop')), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(key('pipeline-run'))).onPressed, isNull);
    await tester.tap(find.byKey(key('pipeline-stop')));
    await tester.pump();
    expect(engine.calls, contains('cancelPipelineRun:1'));
    engine.pipelineGate!.complete();
    await finishRun(tester);
    expect(find.byKey(key('pipeline-stop')), findsNothing);
    expect(find.descendant(of: find.byKey(key('run-status')), matching: find.text('Canceled')), findsOneWidget);
    expect(find.byKey(key('pipeline-resume')), findsOneWidget);
  });

  testWidgets('a run waits for problems to be fixed, and edits are saved first', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 's', 'name': 'Script', 'type': 'sql', 'connection_id': '', 'database': '', 'sql': ''},
    ]);
    await scope.pipelines.startRun();
    await tester.pumpAndSettle();
    expect(engine.calls.where((String c) => c.startsWith('startPipelineRun')), isEmpty);
    expect(scope.app.notifications.records.map((r) => r.notice.message), contains('Fix the problems listed before running the pipeline.'));

    scope.pipelines.setField('s', 'sql', 'SELECT 2');
    engine.calls.clear();
    await scope.pipelines.startRun();
    await finishRun(tester);
    expect(engine.calls.indexOf('savePipeline'), lessThan(engine.calls.indexOf('startPipelineRun:$id')));
  });

  testWidgets('activities that need approval run only once approved, and approval is asked once', (WidgetTester tester) async {
    // Security scan F37 / C3: a pulled pipeline's data changes or Local
    // DuckDB SQL run only after the person approved them.
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 's', 'name': 'Tidy', 'type': 'sql', 'connection_id': '', 'database': '', 'sql': 'DROP TABLE users'},
    ]);
    final fp = 'f' * 64;
    engine.pipelineReviewItems[id] = <RunReviewItemDto>[
      RunReviewItemDto(
        pipelineId: id,
        activityId: 's',
        activityName: 'Tidy',
        target: 'Local DuckDB',
        message: 'runs SQL on Local DuckDB, which can read and write your files',
        fingerprint: fp,
      ),
    ];
    // While the dialog is open the run button shows progress, so pump
    // rather than settle.
    Future<void> pumpDialog() async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    unawaited(scope.pipelines.startRun());
    await pumpDialog();
    expect(find.text('Run these activities?'), findsOneWidget);
    expect(find.textContaining('Tidy ($id, Local DuckDB): runs SQL on Local DuckDB'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(engine.calls.where((String c) => c.startsWith('startPipelineRun')), isEmpty);
    expect(engine.approvedActivities, isEmpty);

    unawaited(scope.pipelines.startRun());
    await pumpDialog();
    await tester.tap(find.widgetWithText(FilledButton, 'Approve and run'));
    await finishRun(tester);
    expect(engine.approvedActivities, <String>{fp});
    expect(engine.calls.indexOf('approvePipelineActivities:$fp'), lessThan(engine.calls.indexOf('startPipelineRun:$id')));

    engine.calls.clear();
    await scope.pipelines.startRun();
    await finishRun(tester);
    expect(find.text('Run these activities?'), findsNothing);
    expect(engine.calls, contains('startPipelineRun:$id'));
  });

  testWidgets('a pipeline that cannot be saved stays open with its edits until they are saved or given up', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final dialogs = QueueDialogs();
    final scope = await pumpPipelines(tester, engine, dialogs: dialogs);
    tester.view.physicalSize = const Size(800, 560);
    final other = PipelineDoc.fromJson(await engine.createPipeline('Other')).id;
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final ctl = scope.pipelines;
    final files = engine.pipelineFiles.keys.toList();
    engine.saveFailure = 'the disk is full';
    ctl.rename('Renamed');
    await settle(tester);
    expect(find.byKey(key('pipeline-save-problem')), findsOneWidget);
    expect(find.textContaining('the disk is full'), findsWidgets);
    expect(tester.takeException(), isNull);

    // Nothing that would replace, close or delete it goes on.
    await tester.tap(find.byTooltip('All pipelines'));
    await tester.pumpAndSettle();
    expect(ctl.pipeline?.name, 'Renamed');
    expect(await ctl.open(other), isFalse);
    expect(await ctl.create('New'), isFalse);
    expect(await ctl.importFile('/shared/nightly.hdp.json'), isFalse);
    expect(await ctl.delete(id), isFalse, reason: 'the copy in the history would lack the edits');
    expect(engine.pipelineFiles.keys, files, reason: 'nothing was created that is not shown');
    expect(ctl.pipeline?.name, 'Renamed');

    // The project stays open too, and the pipeline is brought to the front.
    scope.app.setWorkspace(Workspace.home);
    await scope.app.closeProject();
    await tester.pumpAndSettle();
    expect(scope.app.project, isNotNull);
    expect(scope.app.workspace, Workspace.pipelines);
    expect(ctl.pipeline?.name, 'Renamed');

    // The edits can be written somewhere else.
    dialogs.saves.add('/elsewhere/nightly.hdp.json');
    await tester.tap(find.byKey(key('pipeline-save-export')));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('exportPipelineFile:/elsewhere/nightly.hdp.json'));

    // Saving works again.
    engine.saveFailure = null;
    await tester.tap(find.byKey(key('pipeline-save-retry')));
    await tester.pumpAndSettle();
    expect(savedName(engine, id), 'Renamed');
    expect(find.byKey(key('pipeline-save-problem')), findsNothing);

    // Giving up the edits asks first, and then lets go.
    engine.saveFailure = 'the disk is full';
    ctl.rename('Again');
    await settle(tester);
    await tester.tap(find.byKey(key('pipeline-save-discard')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(ctl.pipeline?.name, 'Again');
    await tester.tap(find.byKey(key('pipeline-save-discard')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Discard'));
    await tester.pumpAndSettle();
    expect(ctl.pipeline, isNull);
    expect(savedName(engine, id), 'Renamed');
    await scope.app.closeProject();
    await tester.pumpAndSettle();
    expect(scope.app.project, isNull);
  });

  testWidgets('saves of a pipeline never overlap, and closing waits for the last edit', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final ctl = scope.pipelines;
    engine.hold = true;
    ctl.rename('First');
    final first = ctl.flush();
    ctl.rename('Second');
    final closing = ctl.close();
    await tester.pump();
    expect(engine.held, hasLength(1), reason: 'an older save must not be able to finish last');
    engine.held[0].complete();
    await tester.pump();
    expect(engine.held, hasLength(2));
    expect(ctl.pipeline?.name, 'Second');
    engine.held[1].complete();
    await first;
    await closing;
    await tester.pumpAndSettle();
    expect(ctl.pipeline, isNull);
    expect(savedName(engine, id), 'Second');
  });

  testWidgets('undoing during a save of a pipeline still leaves the undone state in the file', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final ctl = scope.pipelines;
    engine.hold = true;
    ctl.rename('Changed');
    final saving = ctl.flush();
    ctl.undo();
    final closing = ctl.close();
    await tester.pump();
    engine.hold = false;
    engine.held.single.complete();
    await saving;
    await closing;
    await tester.pumpAndSettle();
    expect(savedName(engine, id), 'Nightly');
  });

  testWidgets('what is edited while another pipeline is read is saved first', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final other = PipelineDoc.fromJson(await engine.createPipeline('Other')).id;
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final ctl = scope.pipelines;
    final gate = engine.loadGate = Completer<void>();
    final opening = ctl.open(other);
    await tester.pump();
    ctl.rename('Edited late');
    gate.complete();
    expect(await opening, isTrue);
    await settle(tester);
    expect(ctl.pipeline?.id, other);
    expect(savedName(engine, id), 'Edited late');
  });

  testWidgets('a deletion keeps the last edits in the history, and one that fails keeps the pipeline open', (WidgetTester tester) async {
    final engine = _TroubledEngine()..refuseDelete = true;
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final ctl = scope.pipelines;
    ctl.rename('Renamed');
    expect(await ctl.delete(id), isFalse);
    expect(ctl.pipeline?.name, 'Renamed');
    await settle(tester);
    expect(savedName(engine, id), 'Renamed');

    // One during a save does not bring the file back.
    engine
      ..refuseDelete = false
      ..hold = true;
    ctl.rename('Late');
    final saving = ctl.flush();
    final deleting = ctl.delete(id);
    await tester.pump();
    engine.hold = false;
    engine.held.single.complete();
    await saving;
    expect(await deleting, isTrue);
    await settle(tester);
    expect(engine.pipelineFiles, isEmpty);
    expect(PipelineDoc.fromJson(engine.deleted!).name, 'Late');
    expect(ctl.pipeline, isNull);
  });

  testWidgets('a pipeline cannot be edited while the project closes, and what was saved stays as it is', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final ctl = scope.pipelines;
    ctl
      ..rename('First')
      ..rename('Second')
      ..undo();
    final gate = engine.closeGate = Completer<void>();
    final closing = scope.app.closeProject();
    await tester.pump();
    expect(scope.app.changingProject, isTrue);
    final before = ctl.pipeline!.toJson();
    ctl
      ..rename('Too late')
      ..removeActivity('w')
      ..undo();
    expect(ctl.pipeline!.toJson(), before);
    ctl.redo();
    expect(ctl.pipeline!.toJson(), before);
    ctl
      ..beginMove()
      ..moveTo('w', const Offset(500, 500))
      ..endMove();
    expect(ctl.pipeline!.toJson(), before);
    await tester.tap(find.byTooltip('Undo'), warnIfMissed: false);
    await tester.pump();
    expect(ctl.pipeline!.toJson(), before);
    expect(
      tester
          .widgetList<ExcludeFocus>(find.ancestor(of: find.byTooltip('Undo'), matching: find.byType(ExcludeFocus)))
          .any((ExcludeFocus w) => w.excluding),
      isTrue,
      reason: 'the keyboard must not reach the editor either',
    );
    gate.complete();
    await closing;
    await tester.pumpAndSettle();
    expect(ctl.pipeline, isNull);
    expect(savedName(engine, id), 'First');
    expect(notices(scope), isNot(contains(contains('lost'))));
  });

  testWidgets('a box being dragged when the project change begins is saved where it is, as one step', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final ctl = scope.pipelines;
    final from = ctl.pipeline!.positionOf('w');
    ctl
      ..beginMove()
      ..moveTo('w', const Offset(320, 240));
    engine.openGate = Completer<void>();
    final opening = scope.app.openProject('/nowhere/missing.hdw');
    await tester.pump();
    ctl.moveTo('w', const Offset(900, 900));
    engine.openGate!.complete();
    expect(await opening, isFalse);
    ctl.endMove();
    await settle(tester);
    expect(ctl.pipeline!.positionOf('w'), const Offset(320, 240));
    expect(PipelineDoc.fromJson(engine.pipelineFiles[id]!).positionOf('w'), const Offset(320, 240));
    ctl.undo();
    expect(ctl.pipeline!.positionOf('w'), from);
    expect(ctl.canUndo, isFalse);
    await settle(tester);
  });

  for (final (String how, Future<bool> Function(AppScope scope, String id) start) in <(String, Future<bool> Function(AppScope, String))>[
    ('read', (AppScope scope, String id) => scope.pipelines.open(id)),
    ('created', (AppScope scope, _) => scope.pipelines.create('New')),
    ('imported', (AppScope scope, _) => scope.pipelines.importFile('/data/other.hdp.json')),
  ]) {
    testWidgets('a pipeline still being $how does not open in the next project', (WidgetTester tester) async {
      final engine = _TroubledEngine();
      final scope = await pumpPipelines(tester, engine);
      final id = PipelineDoc.fromJson(await engine.createPipeline('Nightly')).id;
      final gate = engine.loadGate = engine.createGate = Completer<void>();
      final opening = start(scope, id);
      await tester.pump();
      expect(await scope.app.openProject('/other/next.hdw'), isTrue);
      gate.complete();
      expect(await opening, isFalse);
      await settle(tester);
      expect(scope.pipelines.pipeline, isNull, reason: 'its edits would be written into the wrong project');
      expect(notices(scope), contains(contains('project changed')));
    });
  }

  testWidgets('a pipeline made while the project changes opens when the project stays after all', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final made = engine.createGate = Completer<void>();
    final creating = scope.pipelines.create('New');
    await tester.pump();
    final change = engine.openGate = Completer<void>();
    final opening = scope.app.openProject('/nowhere/missing.hdw');
    await tester.pump();
    made.complete();
    await tester.pump();
    expect(scope.pipelines.pipeline, isNull);
    change.complete();
    expect(await opening, isFalse);
    expect(await creating, isTrue);
    await settle(tester);
    expect(scope.pipelines.pipeline?.name, 'New');
    expect(scope.pipelines.pipelines.map((PipelineSummaryDto p) => p.name), <String>['New']);
  });

  testWidgets('a pipeline deletion asked for in one project does not happen in the next', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final other = PipelineDoc.fromJson(await engine.createPipeline('Other')).id;
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final ctl = scope.pipelines;
    engine.openGate = Completer<void>();
    final opening = scope.app.openProject('/other/copy.hdw');
    await tester.pump();
    final deleting = <Future<bool>>[ctl.delete(id), ctl.delete(other)];
    await tester.pump();
    engine.openGate!.complete();
    await opening;
    expect(await Future.wait(deleting), <bool>[false, false]);
    await settle(tester);
    expect(engine.pipelineFiles.keys, unorderedEquals(<String>[id, other]));

    // Confirmed only after the project changed: a copy has the same pipelines.
    await tester.tap(find.byTooltip('Delete pipeline').first);
    await tester.pumpAndSettle();
    await scope.app.openProject('/other/third.hdw');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await settle(tester);
    expect(engine.pipelineFiles, hasLength(2));
    expect(notices(scope), contains(contains('project changed')));
  });

  testWidgets('a new pipeline asked for in one project is not made in the next', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    await tester.tap(find.byKey(key('new-pipeline')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(key('pipeline-name-field')), 'Late');
    await scope.app.openProject('/other/next.hdw');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create'));
    await settle(tester);
    expect(engine.pipelineFiles, isEmpty);
    expect(scope.pipelines.pipeline, isNull);
  });

  testWidgets('a run asked for in one project does not start in a copy of it', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final gate = engine.reviewGate = Completer<void>();
    final running = scope.pipelines.startRun();
    await tester.pump();
    await scope.app.openProject('/other/copy.hdw');
    expect(await scope.pipelines.open(id), isTrue);
    gate.complete();
    await running;
    await settle(tester);
    expect(engine.started, isEmpty);
    expect(notices(scope), contains(contains('was not run')));
  });

  testWidgets('the project changes only after the engine has started a run of the pipeline', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final first = scope.app.project!.path;
    final gate = engine.startGate = Completer<void>();
    final running = scope.pipelines.startRun();
    await tester.pump();
    expect(engine.started, hasLength(1));
    final opening = scope.app.openProject('/other/copy.hdw');
    await tester.pump(const Duration(seconds: 1));
    expect(engine.project!.path, first, reason: 'the engine reads the recipes of the run from the project that is open');
    gate.complete();
    await running;
    expect(await opening, isTrue);
    await settle(tester);
    expect(engine.project!.path, '/other/copy.hdw');
  });

  testWidgets('a slow list of one project is not shown in the next', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    await engine.createPipeline('Nightly');
    final gate = engine.listGate = Completer<void>();
    final listing = scope.pipelines.refresh();
    await tester.pump();
    engine
      ..listGate = null
      ..pipelineFiles.clear();
    await scope.app.openProject('/other/next.hdw');
    await settle(tester);
    gate.complete();
    await listing;
    await settle(tester);
    expect(scope.pipelines.pipelines, isEmpty);
    expect(find.text('No pipelines yet'), findsOneWidget);
  });

  testWidgets('an edit made a moment before the app goes away is saved', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    scope.pipelines.rename('Last');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(savedName(engine, id), 'Last');
  });

  testWidgets('text typed in an activity is kept when a shortcut leaves the page', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      <String, Object?>{'id': 's', 'name': 'Script', 'type': 'sql', 'connection_id': '', 'database': '', 'sql': 'SELECT 1'},
    ]);
    scope.pipelines.select('s');
    await settle(tester);
    await tester.enterText(find.descendant(of: find.byKey(key('field-s-sql')), matching: find.byType(TextField)), 'SELECT 2');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(scope.app.workspace, isNot(Workspace.pipelines));
    expect(activities(engine, id).single['sql'], 'SELECT 2');

    // The shortcuts go on working.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit6);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(scope.app.workspace, Workspace.pipelines);
  });

  testWidgets('a pipeline that cannot be saved is not run, and says so', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    engine.saveFailure = 'the disk is full';
    scope.pipelines.setField('w', 'seconds', 2);
    await scope.pipelines.startRun();
    await finishRun(tester);
    expect(engine.started, isEmpty);
    expect(notices(scope), contains('"Nightly" was not run, because it is not saved.'));
    engine.saveFailure = null;
    await scope.pipelines.startRun();
    await finishRun(tester);
    expect(engine.started, hasLength(1));
  });

  testWidgets('a pipeline that changes while its run is checked is not run as it was', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    final ctl = scope.pipelines;
    for (final change in <VoidCallback>[() => ctl.setField('w', 'seconds', 2), ctl.undo]) {
      final gate = engine.reviewGate = Completer<void>();
      scope.app.notifications.clear();
      final run = ctl.startRun();
      await tester.pump();
      change();
      gate.complete();
      await run;
      await finishRun(tester);
      expect(engine.started, isEmpty);
      expect(notices(scope), contains('"Nightly" changed while it was being checked, so it was not run. Run it again.'));
    }
  });

  testWidgets('two quick clicks start one run', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    await Future.wait(<Future<void>>[scope.pipelines.startRun(), scope.pipelines.startRun()]);
    await finishRun(tester);
    expect(engine.started, hasLength(1));
  });

  testWidgets('a run saves the open recipe first, and says when it cannot', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    expect(await scope.prep.create('Orders', await engine.newRecipeSource('/data/orders.csv')), isTrue);
    scope.prep.rename('Newer');
    await scope.pipelines.startRun();
    await finishRun(tester);
    expect(
      engine.calls.indexOf('saveRecipe'),
      inInclusiveRange(0, engine.calls.indexWhere((String c) => c.startsWith('startPipelineRun'))),
    );
    expect(notices(scope).where((String n) => n.contains('saved last')), isEmpty);

    engine.recipeFailure = 'the disk is full';
    scope.prep.rename('Newest');
    await scope.pipelines.startRun();
    await finishRun(tester);
    expect(notices(scope), contains('The recipe "Newest" is not saved. The run uses what was saved last.'));
  });

  testWidgets('a schedule takes the pipeline as it is on screen, or says why not', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[pause]);
    Future<String?> schedule() => scope.scheduler.save(
      name: 'Every night',
      definitionJson: jsonEncode(<String, Object?>{
        'schedule': <String, Object?>{'type': 'app_start'},
      }),
      enabled: true,
      pipelineId: id,
      maxConcurrent: 1,
    );
    scope.pipelines.setField('w', 'seconds', 2);
    expect(await schedule(), isNull);
    expect(engine.triggerRows.values.single['pipelineJson'], contains('"seconds":2'));

    engine.saveFailure = 'the disk is full';
    scope.pipelines.setField('w', 'seconds', 3);
    expect(await schedule(), contains('"Nightly" is not saved'));
    expect(engine.triggerRows, hasLength(1));
    engine.saveFailure = null;
    await scope.scheduler.stop();
    await settle(tester);
  });

  testWidgets('no box covers the condition on a link', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    Map<String, Object?> wait(String id, List<String> after) => <String, Object?>{
      ...pause,
      'id': id,
      if (after.isNotEmpty)
        'depends_on': <Object?>[
          for (final a in after) <String, Object?>{'activity': a, 'condition': 'failed'},
        ],
    };
    await openPipeline(tester, scope, engine, <Map<String, Object?>>[
      wait('a', const <String>[]),
      wait('b', const <String>['a']),
      wait('c', const <String>['a', 'b']),
    ]);
    // Where new activities are placed: side by side, 32 pixels apart.
    const at = <String, Offset>{'a': Offset(40, 40), 'b': Offset(280, 40), 'c': Offset(520, 40)};
    scope.pipelines.edit((PipelineDoc p) => at.forEach(p.setPosition));
    await settle(tester);
    final painter = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((CustomPaint p) => p.foregroundPainter)
        .singleWhere((CustomPainter? p) => '${p.runtimeType}' == '_EdgePainter')!;
    final canvas = TestRecordingCanvas();
    painter.paint(canvas, const Size(2400, 1600));
    final labels = <Rect>[
      for (final i in canvas.invocations)
        if (i.invocation.memberName == #drawRRect) (i.invocation.positionalArguments.first as RRect).outerRect,
    ];
    expect(labels, hasLength(3));
    for (final (i, label) in labels.indexed) {
      expect(label.top, greaterThanOrEqualTo(0));
      for (final box in at.values) {
        expect(label.overlaps(box & const Size(208, 72)), isFalse, reason: '$label under the box at $box');
      }
      for (final other in labels.skip(i + 1)) {
        expect(label.overlaps(other), isFalse, reason: '$label and $other');
      }
    }
  });

  testWidgets('a pipeline is deleted after confirmation', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    final id = await openPipeline(tester, scope, engine, <Map<String, Object?>>[]);
    await scope.pipelines.close();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Delete pipeline'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.pipelineFiles.containsKey(id), isTrue);
    await tester.tap(find.byTooltip('Delete pipeline'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await settle(tester);
    expect(engine.calls, contains('deletePipeline:$id'));
    expect(find.text('No pipelines yet'), findsOneWidget);
  });

  testWidgets('Go to Pipelines is a command with a shortcut', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpPipelines(tester, engine);
    scope.app.setWorkspace(Workspace.home);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit6);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(scope.app.workspace, Workspace.pipelines);
  });
}
