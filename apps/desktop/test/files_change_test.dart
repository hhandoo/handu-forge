import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/app/shutdown.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/modeler/model_doc.dart';

import 'fake_engine.dart';
import 'prep_test.dart' show pumpPrep, settle;

/// An engine whose Git operations change files, as the real one does.
class _GitEngine extends FakeEngine {
  void Function()? onFiles;
  Completer<void>? gate;
  Completer<void>? loadGate;
  bool failSaves = false;

  /// The recipe files at the time of the backup.
  Map<String, String>? backedUp;

  Future<void> _files() async {
    await gate?.future;
    onFiles?.call();
  }

  @override
  Future<void> gitStashApply(int index, {required bool pop}) async {
    calls.add('gitStashApply');
    await _files();
  }

  @override
  Future<GitMergeDto> gitPull(String remote) async {
    calls.add('gitPull');
    await _files();
    return const GitMergeDto(outcome: 'fast_forward', conflicts: <String>[]);
  }

  @override
  Future<void> gitDiscard(List<String> paths) async {
    calls.add('gitDiscard');
    await _files();
    throw Exception('discard failed half way');
  }

  @override
  Future<String> loadRecipe(String id) async {
    final text = await super.loadRecipe(id);
    await loadGate?.future;
    return _spelled(text);
  }

  @override
  Future<String> loadPipeline(String id) async => _spelled(await super.loadPipeline(id));

  @override
  Future<String> loadModel(String id) async => _spelled(await super.loadModel(id));

  /// The real engine writes a document in its own way: another order of the
  /// fields, and defaults that the app leaves out.
  String _spelled(String json) {
    final doc = jsonDecode(json) as Map<String, Object?>;
    return jsonEncode(<String, Object?>{for (final k in doc.keys.toList().reversed) k: doc[k]});
  }

  @override
  Future<void> saveRecipe(String recipeJson) async {
    if (failSaves) {
      throw Exception('disk full');
    }
    await super.saveRecipe(recipeJson);
  }

  @override
  Future<String> backupProject() async {
    backedUp = Map<String, String>.of(recipeFiles);
    return '/backups/p.hdw';
  }
}

String _renamed(String json, String name) => jsonEncode((jsonDecode(json) as Map<String, Object?>)..['name'] = name);
String _name(String? json) => (jsonDecode(json!) as Map<String, Object?>)['name']! as String;

Future<(AppScope, String)> _withRecipe(WidgetTester tester, _GitEngine engine) async {
  final scope = await pumpPrep(tester, engine);
  engine.gitRepo = true;
  await scope.prep.create('Orders', await engine.newRecipeSource('/data/orders.csv'));
  await settle(tester);
  return (scope, scope.prep.recipe!.id);
}

void main() {
  testWidgets('a stash that is popped is not written over by the open recipe', (WidgetTester tester) async {
    final engine = _GitEngine();
    final (scope, id) = await _withRecipe(tester, engine);
    engine.onFiles = () => engine.recipeFiles[id] = _renamed(engine.recipeFiles[id]!, 'From the stash');
    await scope.sourceControl.stashApply(0, pop: true);
    await settle(tester);
    expect(scope.prep.recipe?.name, 'From the stash');
    scope.prep.addStep('distinct');
    await settle(tester);
    expect(_name(engine.recipeFiles[id]), 'From the stash');
  });

  testWidgets('edits are saved before a pull, and the pipeline and the model are read again after it', (WidgetTester tester) async {
    final engine = _GitEngine();
    final (scope, id) = await _withRecipe(tester, engine);
    await scope.pipelines.create('Nightly');
    await scope.modeler.create('Sales', 'sqlite');
    await settle(tester);
    final pipeline = scope.pipelines.pipeline!.id;
    final model = scope.modeler.model!.id;
    scope.prep.edit((r) => r.name = 'Edited');
    String? before;
    engine.onFiles = () {
      before = _name(engine.recipeFiles[id]);
      engine.pipelineFiles[pipeline] = _renamed(engine.pipelineFiles[pipeline]!, 'Pulled pipeline');
      engine.modelFiles[model] = _renamed(engine.modelFiles[model]!, 'Pulled model');
    };
    await scope.sourceControl.pull('origin');
    await settle(tester);
    expect(before, 'Edited');
    // The recipe's own file is the same, so its undo stays.
    expect(scope.prep.canUndo, isTrue);
    expect(scope.pipelines.pipeline?.name, 'Pulled pipeline');
    expect(scope.modeler.model?.name, 'Pulled model');
    scope.pipelines.addActivity('wait');
    scope.modeler.edit((ModelDoc m) => m.name = '${m.name}!');
    await settle(tester);
    expect(_name(engine.pipelineFiles[pipeline]), 'Pulled pipeline');
    expect(_name(engine.modelFiles[model]), 'Pulled model!');
  });

  testWidgets('what Git left alone stays as it is, without a word', (WidgetTester tester) async {
    final engine = _GitEngine();
    final (scope, _) = await _withRecipe(tester, engine);
    await scope.pipelines.create('Nightly');
    await scope.modeler.create('Sales', 'sqlite');
    await settle(tester);
    scope.prep.addStep('distinct');
    scope.pipelines.addActivity('wait');
    scope.modeler.edit((ModelDoc m) => m.name = 'Sales 2');
    await scope.sourceControl.pull('origin');
    await settle(tester);
    expect(scope.app.notifications.records.map((n) => n.notice.message), isNot(contains(contains('changed on disk'))));
    expect(scope.prep.canUndo, isTrue);
    expect(scope.pipelines.canUndo, isTrue);
    expect(scope.modeler.canUndo, isTrue);
  });

  testWidgets('nothing can be edited while Git works, also after a failure the file is read again', (WidgetTester tester) async {
    final engine = _GitEngine();
    final (scope, id) = await _withRecipe(tester, engine);
    engine
      ..gate = Completer<void>()
      ..onFiles = () => engine.recipeFiles[id] = _renamed(engine.recipeFiles[id]!, 'Discarded to this');
    final op = scope.sourceControl.discard(<String>['recipes/orders.json']);
    await tester.pump();
    expect(engine.calls, contains('gitDiscard'));
    expect(scope.prep.locked, isTrue);
    scope.prep.addStep('distinct');
    expect(scope.prep.recipe!.steps, isEmpty);
    // The app can still be closed: nothing is unsaved.
    expect(await saveOpenWork(scope), isEmpty);
    engine.gate!.complete();
    await op;
    await settle(tester);
    expect(scope.prep.locked, isFalse);
    expect(scope.prep.recipe?.name, 'Discarded to this');
  });

  testWidgets('Git does nothing while a recipe cannot be saved', (WidgetTester tester) async {
    final engine = _GitEngine();
    final (scope, _) = await _withRecipe(tester, engine);
    engine.failSaves = true;
    scope.prep.addStep('distinct');
    await scope.sourceControl.stashApply(0, pop: true);
    await settle(tester);
    expect(engine.calls, isNot(contains('gitStashApply')));
    expect(scope.prep.recipe!.steps, hasLength(1));
    expect(
      scope.app.notifications.records.map((n) => n.notice.message),
      contains(contains('Nothing was done: the recipe "Orders" is not saved')),
    );
  });

  testWidgets('a recipe whose file is gone is closed', (WidgetTester tester) async {
    final engine = _GitEngine();
    final (scope, id) = await _withRecipe(tester, engine);
    engine.onFiles = () => engine.recipeFiles.remove(id);
    await scope.sourceControl.pull('origin');
    await settle(tester);
    expect(scope.prep.recipe, isNull);
    expect(engine.recipeFiles, isEmpty);
  });

  testWidgets('a recipe that is being opened during a pull shows the pulled text', (WidgetTester tester) async {
    final engine = _GitEngine();
    final (scope, id) = await _withRecipe(tester, engine);
    await scope.prep.close();
    engine.loadGate = Completer<void>();
    final opening = scope.prep.open(id);
    await tester.pump();
    engine.onFiles = () => engine.recipeFiles[id] = _renamed(engine.recipeFiles[id]!, 'Pulled');
    await scope.sourceControl.pull('origin');
    engine.loadGate!.complete();
    await opening;
    await settle(tester);
    expect(scope.prep.recipe?.name, 'Pulled');
  });

  testWidgets('the Python page waits for Git and then reads the project again', (WidgetTester tester) async {
    final engine = _GitEngine()..addPythonEnv('etl');
    final (scope, _) = await _withRecipe(tester, engine);
    final python = scope.python;
    await python.refresh();
    expect(python.projectNames.map((p) => p.name), isNot(contains('reports')));
    engine
      ..gate = Completer<void>()
      ..onFiles = () => engine.projectEnvs = const <PythonProjectEnvDto>[
        PythonProjectEnvDto(
          name: 'reports',
          local: 'reports',
          exists: false,
          described: true,
          python: '',
          inherit: true,
          requirements: <String>[],
          locked: false,
        ),
      ];
    final op = scope.sourceControl.pull('origin');
    await tester.pump();
    expect(await python.bind('reports', 'etl', project: scope.app.project!.path), isFalse);
    expect(engine.calls.where((String c) => c.startsWith('pythonEnvBind')), isEmpty);
    final said = scope.app.notifications.records.map((n) => n.notice.message).toList();
    expect(said, contains(contains('files of the project are being changed')));
    expect(said, isNot(contains(contains('another project'))));
    engine.gate!.complete();
    await op;
    await settle(tester);
    expect(python.projectNames.map((p) => p.name), contains('reports'));
  });

  testWidgets('a backup holds the latest edits, or names what it lacks', (WidgetTester tester) async {
    final engine = _GitEngine();
    final (scope, id) = await _withRecipe(tester, engine);
    scope.prep.edit((r) => r.name = 'Just typed');
    await scope.app.backupProject();
    expect(_name(engine.backedUp![id]), 'Just typed');
    engine.failSaves = true;
    scope.prep.edit((r) => r.name = 'Not saved');
    await scope.app.backupProject();
    await settle(tester);
    expect(_name(engine.backedUp![id]), 'Just typed');
    expect(
      scope.app.notifications.records.map((n) => n.notice.message),
      contains(contains('without the latest changes to the recipe "Not saved"')),
    );
  });
}
