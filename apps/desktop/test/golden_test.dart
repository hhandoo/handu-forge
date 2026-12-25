// Golden images of whole workspaces in the light and dark themes, rendered
// against the fake engine so they need no files, databases or network.
//
// Text rendering differs between operating systems, so the reference images
// are generated and compared on Linux only. Regenerate them after an
// intended visual change with:
//   flutter test --update-goldens test/golden_test.dart

import 'dart:async';
import 'dart:io';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/app/startup_failure.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/shell/about_dialog.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/shell/window_frame.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
import 'golden_fonts.dart';
import 'window_frame_test.dart' show FakeWindowFrame;

Future<AppScope> _pump(WidgetTester tester, String theme) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final engine = FakeEngine()..theme = theme;
  await tester.pumpWidget(
    HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null, window: FakeWindowFrame(WindowButtons.trailing)),
  );
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  await scope.app.createProject('/home/projects', 'Demo');
  await tester.pumpAndSettle();
  // Let the "Created project" toast time out.
  await tester.pump(const Duration(seconds: 10));
  await tester.pumpAndSettle();
  await _decodeImages(tester);
  await tester.pumpAndSettle();
  return scope;
}

/// Decodes the logos on screen for real, so they are in the picture.
Future<void> _decodeImages(WidgetTester tester) => tester.runAsync(() async {
  for (final e in find.byType(Image).evaluate()) {
    await precacheImage((e.widget as Image).image, e);
  }
});

void main() {
  final linux = Platform.isLinux;

  setUpAll(() async {
    if (linux) {
      await loadGoldenFonts('../../packages/design_system/fonts');
    }
  });

  testWidgets('splash screen while the engine starts', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final engine = _StartingEngine();
    await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null));
    await tester.pump(const Duration(seconds: 1));
    await _decodeImages(tester);
    // Pause the spinner on one frame for a stable picture.
    await tester.pump(const Duration(milliseconds: 1));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/splash.png'));
    engine.started.complete();
    await tester.pumpAndSettle();
  }, skip: !linux);

  testWidgets('the failure screen when the engine cannot start', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      HanduForgeApp(engine: _FailingEngine(), checkUpdatesOnLaunch: false, window: FakeWindowFrame(WindowButtons.trailing)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(StartupFailure), findsOneWidget);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/startup_failure.png'));
  }, skip: !linux);

  testWidgets('settings (light)', (WidgetTester tester) async {
    final scope = await _pump(tester, 'light');
    scope.app.setWorkspace(Workspace.settings);
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/settings_light.png'));
  }, skip: !linux);

  testWidgets('about box (dark)', (WidgetTester tester) async {
    final scope = await _pump(tester, 'dark');
    unawaited(
      showAboutHanduForge(tester.element(find.byType(Shell)), info: FakeEngine.info, source: scope.updates.source, openUrl: (_) {}),
    );
    await tester.pumpAndSettle();
    await _decodeImages(tester);
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/about_dark.png'));
  }, skip: !linux);

  testWidgets('new project (dark)', (WidgetTester tester) async {
    await _pump(tester, 'dark');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byType(HdsDialog), findsOneWidget);
    // A still picture: the text cursor blinks.
    EditableText.debugDeterministicCursor = true;
    addTearDown(() => EditableText.debugDeterministicCursor = false);
    await tester.enterText(find.descendant(of: find.byType(HdsDialog), matching: find.byType(TextField)).first, 'Sales');
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/new_project_dark.png'));
  }, skip: !linux);

  for (final theme in <String>['light', 'dark']) {
    testWidgets('home overview ($theme)', (WidgetTester tester) async {
      await _pump(tester, theme);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/home_$theme.png'));
    }, skip: !linux);

    testWidgets('SQL Studio with a result ($theme)', (WidgetTester tester) async {
      final scope = await _pump(tester, theme);
      scope.app.setWorkspace(Workspace.sqlStudio);
      await tester.pumpAndSettle();
      scope.sqlStudio.newTab();
      await tester.pumpAndSettle();
      const sql = 'SELECT 42 AS answer;';
      scope.sqlStudio.active!.editor.value = const TextEditingValue(text: sql, selection: TextSelection.collapsed(offset: 0));
      await scope.sqlStudio.active!.run();
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/sql_studio_$theme.png'));
    }, skip: !linux);
  }
}

/// An engine whose start waits for the test, to show the splash screen.
class _StartingEngine extends FakeEngine {
  final Completer<void> started = Completer<void>();

  @override
  Future<EngineStatus> init({String? dataDirOverride}) async {
    await started.future;
    return super.init(dataDirOverride: dataDirOverride);
  }
}

/// An engine that cannot start, to show the failure screen.
class _FailingEngine extends FakeEngine {
  @override
  Future<EngineStatus> init({String? dataDirOverride}) async => throw StateError('the data folder is read-only');
}
