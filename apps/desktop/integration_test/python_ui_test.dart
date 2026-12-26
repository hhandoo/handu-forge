// The Python page through the real engine, with a Python on this computer and
// two small wheels made here: nothing is downloaded.
// Run: HDS_TEST_PYTHON=/path/to/python xvfb-run -a flutter test integration_test/python_ui_test.dart -d linux
// Add --dart-define=HDS_SHOTS=<folder> to save pictures of the steps.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/app/shutdown.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/rust/frb_generated.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

import '../test/prep_test.dart' show QueueDialogs;

const String _shots = String.fromEnvironment('HDS_SHOTS');

/// Writes hdsdemo 1.0, which needs hdsdep, and hdsdep 1.2 into a folder.
const String _makeWheels = r"""
import base64, hashlib, sys, zipfile
def wheel(name, version, needs):
    info = f"{name}-{version}.dist-info"
    files = {
        f"{name}.py": f"VERSION = '{version}'\n",
        f"{info}/METADATA": f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n" + "".join(f"Requires-Dist: {n}\n" for n in needs),
        f"{info}/WHEEL": "Wheel-Version: 1.0\nGenerator: test\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
    }
    record = ""
    with zipfile.ZipFile(f"{sys.argv[1]}/{name}-{version}-py3-none-any.whl", "w") as z:
        for path, text in files.items():
            z.writestr(path, text)
            digest = base64.urlsafe_b64encode(hashlib.sha256(text.encode()).digest()).rstrip(b"=").decode()
            record += f"{path},sha256={digest},{len(text.encode())}\n"
        z.writestr(f"{info}/RECORD", record + f"{info}/RECORD,,\n")
wheel("hdsdemo", "1.0", ["hdsdep"])
wheel("hdsdep", "1.2", [])
""";

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the Python page: environments and packages through the real engine', (WidgetTester tester) async {
    final python = Platform.environment['HDS_TEST_PYTHON'];
    if (python == null || python.isEmpty) {
      markTestSkipped('HDS_TEST_PYTHON is not set: no Python to make environments with');
      return;
    }
    await RustLib.init();
    final tmp = await Directory.systemTemp.createTemp('hds-python-ui-');
    final wheels = (await Directory('${tmp.path}/wheels').create()).path;
    final made = await Process.run(python, <String>['-I', '-B', '-c', _makeWheels, wheels]);
    expect(made.exitCode, 0, reason: '${made.stderr}');

    tester.view
      ..physicalSize = const Size(1440, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dialogs = QueueDialogs();
    await tester.pumpWidget(
      HanduForgeApp(
        engine: const BridgeEngine(),
        dataDirOverride: '${tmp.path}/data',
        checkUpdatesOnLaunch: false,
        healthCheckInterval: null,
        dialogs: dialogs,
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    final scope = AppScope.of(tester.element(find.byType(Shell)));
    final page = scope.python;

    Finder key(String k) => find.byKey(ValueKey<String>(k));

    /// Until the engine has done what was asked for.
    Future<void> idle() async {
      var quiet = 0;
      for (var i = 0; i < 1200 && quiet < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        quiet = page.running || page.busy != null || page.loading ? 0 : quiet + 1;
      }
      expect(quiet, 5, reason: 'the engine is still at work');
      await tester.pumpAndSettle();
    }

    /// Taps a control of the page, or of the dialog on it, wherever the page is scrolled to.
    Future<void> tap(String k) async {
      final view = find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable));
      if (!tester.any(key(k)) && tester.any(view)) {
        final position = tester.state<ScrollableState>(view.first).position;
        for (var at = 0.0; !tester.any(key(k)) && at <= position.maxScrollExtent; at += 200) {
          position.jumpTo(at);
          await tester.pumpAndSettle();
        }
      }
      await tester.ensureVisible(key(k));
      await tester.pumpAndSettle();
      await tester.tap(key(k));
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> open(String k) async {
      await tap(k);
      await tester.pumpAndSettle();
    }

    Future<void> shot(String name) async {
      expect(tester.takeException(), isNull, reason: 'layout error on $name');
      if (_shots.isEmpty) {
        return;
      }
      final view = tester.binding.renderViews.first;
      final img = await (view.debugLayer! as OffsetLayer).toImage(Offset.zero & view.size);
      final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
      Directory(_shots).createSync(recursive: true);
      File('$_shots/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
    }

    List<String> packages() => <String>[
      for (final p in page.packages!)
        if (p.name.startsWith('hds')) '${p.name} ${p.version} ${p.requested ? 'requested' : 'needed'}',
    ];

    expect(await scope.app.createProject(tmp.path, 'Demo'), isTrue);
    scope.app.setWorkspace(Workspace.python);
    await idle();
    await shot('python-1-open');
    await page.setInterpreter(python);
    await idle();

    // Make an environment.
    await open('py-new');
    await tester.enterText(key('py-new-name'), 'etl');
    await tester.pump();
    await tap('py-new-create');
    await idle();
    expect(page.selection?.id, 'etl');
    expect(page.env('etl')?.state, 'ready', reason: page.operation?.failure);

    // Install from a wheel file, after a look at what it brings.
    page.pickWheels = () async => <String>['$wheels/hdsdemo-1.0-py3-none-any.whl'];
    await open('py-install-wheels');
    await open('py-add-file');
    await tap('py-install-review');
    await idle();
    expect(packages(), isEmpty, reason: 'a review changes nothing');
    await shot('python-2-review');
    await tap('py-apply');
    await idle();
    expect(packages(), <String>['hdsdemo 1.0 requested', 'hdsdep 1.2 needed']);
    await shot('python-3-installed');

    // Recreate needs the wheels. Without them the environment stays as it is.
    await open('py-env-recreate');
    await shot('python-4-recreate');
    await tap('py-recreate');
    await idle();
    expect(page.operation!.failure, isNotNull);
    expect(page.env('etl')!.state, 'ready');
    await shot('python-5-failed');
    dialogs.folders.addAll(<String>[wheels, wheels]);
    await open('py-env-recreate');
    await open('py-add-folder');
    await tap('py-recreate');
    await idle();
    expect(page.deleted, hasLength(1), reason: 'the one before stays under Deleted');
    expect(packages(), hasLength(2));

    // Duplicate it, describe the copy in the project, remove and restore it.
    await open('py-env-more');
    await open('py-env-duplicate');
    await open('py-add-folder');
    await tap('py-duplicate');
    await idle();
    expect(page.selection?.id, 'etl-2');
    await open('py-env-more');
    await tap('py-env-save');
    await idle();
    expect(page.projectNames.map((PythonProjectEnvDto p) => p.name), contains('etl-2'));
    expect(File('${scope.app.project!.path}/python/environments/etl-2.json').existsSync(), isTrue);
    await open('py-env-more');
    await open('py-env-remove');
    await tester.tap(find.text('Remove').last);
    await idle();
    expect(page.env('etl-2'), isNull);
    final gone = page.deleted.firstWhere((PythonDeletedEnvDto d) => d.name == 'etl-2');
    await open('py-row-deleted-${gone.id}');
    await shot('python-6-deleted');
    await tap('py-restore');
    await idle();
    expect(page.selection?.id, 'etl-2');

    // Uninstall.
    await tap('py-pkg-remove-hdsdemo');
    await idle();
    await shot('python-7-uninstall');
    await tap('py-apply');
    await idle();
    expect(packages(), isNot(contains('hdsdemo 1.0 requested')));

    // Cancel while an environment is being made: none is left.
    final making = page.create(const PythonNewEnvDto(name: 'never', inherit: true, note: '', copyRuntime: false));
    await tester.pump(const Duration(milliseconds: 100));
    await page.cancel();
    await making;
    await idle();
    expect(page.env('never'), isNull);

    // Looking for Pythons runs only when it is asked for.
    expect(page.candidates, isNull);
    await tap('py-find');
    await idle();
    expect(page.candidates, isNotNull);
    await shot('python-8-found');

    await prepareForExit(scope, timeout: const Duration(seconds: 30));
    await tester.pumpWidget(const SizedBox());
    await tmp.delete(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 15)));
}
