// Every workspace fits the smallest window the app allows (800×560, set by
// the Linux runner and window_manager): a layout that overflows fails here.
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/shell/window_frame.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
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
}
