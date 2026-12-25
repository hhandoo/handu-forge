import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/updates/update_controller.dart';
import 'package:handu_forge/src/updates/update_dialog.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';

const UpdateStatus _available = UpdateStatus(
  state: UpdateState.available,
  currentVersion: '0.1.0',
  latestVersion: '0.2.0',
  releaseNotes: 'Faster grids.',
  releaseUrl: 'https://github.com/owner/repo/releases/tag/v0.2.0',
  artifactName: 'handu-forge-0.2.0-linux-x64.AppImage',
  artifactSize: 1024,
  prerelease: false,
  message: 'Version 0.2.0 is available.',
  shouldNotify: true,
);

/// A download the test drives, and a build that may lack the key.
class _Engine extends FakeEngine {
  _Engine({this.verifies = true}) : super(update: _available);

  final bool verifies;
  final StreamController<DownloadProgress> downloads = StreamController<DownloadProgress>();

  @override
  UpdateSourceInfo updateSourceInfo() => UpdateSourceInfo(
    configured: true,
    owner: 'owner',
    repository: 'repo',
    releasesPage: 'https://github.com/owner/repo/releases',
    canVerifyDownloads: verifies,
  );

  @override
  Stream<DownloadProgress> downloadUpdate() => downloads.stream;
}

Future<UpdateController> _open(WidgetTester tester, FakeEngine engine) async {
  tester.view.physicalSize = const Size(800, 560);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null));
  await tester.pumpAndSettle();
  final context = tester.element(find.byType(Shell));
  final updates = AppScope.of(context).updates;
  await updates.checkNow();
  unawaited(showUpdateDialog(tester.element(find.byType(Shell))));
  await tester.pumpAndSettle();
  return updates;
}

FilledButton _button(WidgetTester tester, String label) => tester.widget<FilledButton>(find.widgetWithText(FilledButton, label));

void main() {
  testWidgets('a running download cannot be closed by accident, and a failure is shown', (WidgetTester tester) async {
    final engine = _Engine();
    await _open(tester, engine);
    // The shell's own prompt and the check asked for it; one is shown.
    expect(find.byType(HdsDialog), findsOneWidget);
    expect(find.text('Faster grids.'), findsOneWidget);
    expect(find.text('handu-forge-0.2.0-linux-x64.AppImage (1.0 KB)'), findsOneWidget);
    await tester.tap(find.text('Download update'));
    // The bar for an unknown size never settles.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(_button(tester, 'Download update').onPressed, isNull);
    expect(tester.widget<HdsDialog>(find.byType(HdsDialog)).closable, isFalse);

    engine.downloads.addError(Exception('The connection was lost'));
    await tester.pumpAndSettle();
    expect(find.text('The connection was lost'), findsOneWidget);
    expect(_button(tester, 'Download update').onPressed, isNotNull);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(HdsDialog), findsNothing);
    expect(engine.calls.where((String c) => c.startsWith('skip') || c.startsWith('remind')), isEmpty);
  });

  testWidgets('a build that cannot verify a download says so and offers none', (WidgetTester tester) async {
    await _open(tester, _Engine(verifies: false));
    expect(find.textContaining('no verification key'), findsOneWidget);
    expect(_button(tester, 'Download update').onPressed, isNull);
  });

  test('a check that ends after the controller was disposed is ignored', () async {
    final updates = UpdateController(FakeEngine());
    final check = updates.checkNow();
    updates.dispose();
    await expectLater(check, completes);
  });
}
