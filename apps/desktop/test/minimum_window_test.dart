// Every workspace fits the smallest window the app allows (800×560, set by
// the Linux runner and window_manager): a layout that overflows fails here.
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/catalog/catalog_controller.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/shell/window_frame.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
import 'golden_fonts.dart';
import 'prep_test.dart' show QueueDialogs, settle;
import 'window_frame_test.dart' show FakeWindowFrame;

void main() {
  for (final w in Workspace.values) {
    testWidgets('${w.name} fits an 800×560 window', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 560);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        HanduForgeApp(engine: FakeEngine(), checkUpdatesOnLaunch: false, healthCheckInterval: null, dialogs: QueueDialogs()),
      );
      await tester.pumpAndSettle();
      AppScope.of(tester.element(find.byType(Shell))).app.setWorkspace(w);
      await settle(tester);
    });

    // As the app runs on a desktop: its own window buttons take room in the
    // title bar, and a project with a long name is open.
    testWidgets('${w.name} fits it with window buttons and a project', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 560);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        HanduForgeApp(
          engine: FakeEngine(),
          checkUpdatesOnLaunch: false,
          healthCheckInterval: null,
          dialogs: QueueDialogs(),
          window: FakeWindowFrame(WindowButtons.trailing),
        ),
      );
      await tester.pumpAndSettle();
      final app = AppScope.of(tester.element(find.byType(Shell))).app;
      await app.createProject('/home/projects', 'Quarterly sales analysis for the northern region');
      app.setWorkspace(w);
      await settle(tester);
      expect(find.byKey(const ValueKey<String>('window-close')), findsOneWidget);
    });
  }

  // Last, because the fonts stay loaded: the test font is far wider than the
  // app's, so only the real one shows where larger text needs more room.
  testWidgets('the catalog toolbar has room for larger text', (WidgetTester tester) async {
    await tester.runAsync(() => loadGoldenFonts('../../packages/design_system/fonts'));
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    await tester.pumpWidget(
      HanduForgeApp(engine: FakeEngine(), checkUpdatesOnLaunch: false, healthCheckInterval: null, dialogs: QueueDialogs()),
    );
    await tester.pumpAndSettle();
    final scope = AppScope.of(tester.element(find.byType(Shell)));
    await scope.app.createProject('/home/projects', 'Demo');
    scope.app.setWorkspace(Workspace.catalog);
    scope.catalog.setView(CatalogView.glossary);
    await settle(tester);
    for (final scale in <double>[2, 1.3]) {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'text x $scale');
      expect(find.byKey(const ValueKey<String>('cat-new-term')).hitTestable(), findsOneWidget);
    }
  });
}
