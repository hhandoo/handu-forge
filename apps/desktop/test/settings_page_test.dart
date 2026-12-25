// The Settings section index (ADR-0058) and the title bar choice (ADR-0061).
import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/shell/window_frame.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
import 'prep_test.dart' show QueueDialogs;
import 'prep_test.dart' as prep show settle;

ValueKey<String> key(String k) => ValueKey<String>(k);

Future<void> openSettings(WidgetTester tester, Size size) => openSettingsWith(tester, FakeEngine(), size);

/// [settle] false pumps frames without waiting for animations to end, for
/// sections still waiting on the engine (their spinner never settles).
Future<void> openSettingsWith(WidgetTester tester, FakeEngine engine, Size size, {bool settle = true, WindowFrame? window}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null, dialogs: QueueDialogs(), window: window),
  );
  if (!settle) {
    await tester.pump(const Duration(seconds: 1));
    AppScope.of(tester.element(find.byType(Shell))).app.setWorkspace(Workspace.settings);
    await tester.pump(const Duration(seconds: 1));
    return;
  }
  await tester.pumpAndSettle();
  AppScope.of(tester.element(find.byType(Shell))).app.setWorkspace(Workspace.settings);
  await prep.settle(tester);
}

bool selected(WidgetTester tester, String id) => tester.widget<HdsPressable>(find.byKey(key('settings-index-$id'))).selected;

/// A Linux window whose frame can be chosen; [saves] completes each save.
class ChoosableFrame extends NoWindowFrame {
  ChoosableFrame({this.buttons = WindowButtons.trailing, this.frameForcedByEnvironment = false, this.systemFrameNext = false});

  @override
  final WindowButtons buttons;
  @override
  final bool frameForcedByEnvironment;
  @override
  bool systemFrameNext;
  @override
  bool get canChooseFrame => true;

  final List<Completer<void>> saves = <Completer<void>>[];

  @override
  Future<void> setSystemFrameNext(bool value) async {
    final save = Completer<void>();
    saves.add(save);
    await save.future;
    systemFrameNext = value;
    notifyListeners();
  }
}

final Finder _titleBar = find.byKey(key('settings-title-bar'));

Finder _inTitleBar(String text) => find.descendant(of: _titleBar, matching: find.textContaining(text));

SegmentedButton<bool> _frameChoice(WidgetTester tester) =>
    tester.widget(find.descendant(of: _titleBar, matching: find.byType(SegmentedButton<bool>)));

void main() {
  testWidgets('a wide window shows the section index; choosing a section scrolls to it and marks it', (WidgetTester tester) async {
    await openSettings(tester, const Size(1440, 900));
    expect(find.byKey(key('settings-index')), findsOneWidget);
    for (final label in <String>[
      'Appearance',
      'Privacy & network',
      'Background runtime',
      'Updates',
      'Audit log',
      'About & data locations',
    ]) {
      expect(find.descendant(of: find.byKey(key('settings-index')), matching: find.text(label)), findsOneWidget);
    }
    expect(selected(tester, 'appearance'), isTrue);

    await tester.tap(find.byKey(key('settings-index-about')));
    await prep.settle(tester);
    expect(selected(tester, 'about'), isTrue);
    expect(selected(tester, 'appearance'), isFalse);
    final list = tester.getRect(find.byKey(key('settings-sections')));
    final about = tester.getRect(find.text('About & data locations').last);
    expect(list.contains(about.center), isTrue, reason: 'the About section is scrolled into view');

    // Scrolling back to the top marks the first section again.
    await tester.drag(find.byKey(key('settings-sections')), const Offset(0, 20000));
    await prep.settle(tester);
    expect(selected(tester, 'appearance'), isTrue);
  });

  testWidgets('a chosen section stays marked although a tall window cannot scroll it to the top', (WidgetTester tester) async {
    for (final height in <double>[1300, 1600, 2000]) {
      await openSettings(tester, Size(1440, height));
      for (final id in <String>['network', 'runtime', 'updates', 'audit', 'about']) {
        await tester.tap(find.byKey(key('settings-index-$id')));
        await prep.settle(tester);
        expect(selected(tester, id), isTrue, reason: '$id at a height of $height');
      }
    }
  });

  testWidgets('a narrow window shows the sections without the index', (WidgetTester tester) async {
    await openSettings(tester, const Size(800, 600));
    expect(find.byKey(key('settings-index')), findsNothing);
    expect(find.byKey(key('settings-sections')), findsOneWidget);
    expect(find.text('Appearance'), findsWidgets);
  });

  testWidgets('beside the index the page does not repeat the title of the first section', (WidgetTester tester) async {
    await openSettings(tester, const Size(1440, 900));
    expect(find.text('Appearance'), findsOneWidget);
    await openSettings(tester, const Size(800, 560));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byKey(key('settings-sections')), matching: find.text('Appearance')), findsOneWidget);
  });

  testWidgets('the index is used with the keyboard', (WidgetTester tester) async {
    await openSettings(tester, const Size(1440, 900));
    final updates = find.byKey(key('settings-index-updates'));
    Focus.of(tester.element(find.descendant(of: updates, matching: find.text('Updates')))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await prep.settle(tester);
    expect(selected(tester, 'updates'), isTrue);
  });

  testWidgets('the network section names every kind of traffic', (WidgetTester tester) async {
    await openSettings(tester, const Size(1440, 900));
    expect(find.textContaining('Git sync that you start'), findsOneWidget);
    expect(find.textContaining('no Git sync'), findsOneWidget);
  });

  testWidgets('the last update check is shown in local time', (WidgetTester tester) async {
    const at = '2026-03-04T05:06:07Z';
    final engine = FakeEngine()
      ..prefs = const UpdatePreferencesDto(
        checkOnStartup: true,
        prereleaseChannel: false,
        frequencyHours: 24,
        skippedVersions: <String>['9.1.0', '9.2.0'],
        lastCheckAt: at,
      );
    await openSettingsWith(tester, engine, const Size(1440, 900));
    expect(find.text(describeTime(at)), findsOneWidget);
    expect(find.text('9.1.0, 9.2.0'), findsOneWidget);
  });

  group('title bar', () {
    testWidgets('is not offered where the frame cannot be chosen', (WidgetTester tester) async {
      await openSettings(tester, const Size(1440, 900));
      expect(_titleBar, findsNothing);
    });

    testWidgets('a choice is saved once and asks for a restart until it is undone', (WidgetTester tester) async {
      final window = ChoosableFrame();
      await openSettingsWith(tester, FakeEngine(), const Size(1440, 900), window: window);
      expect(_frameChoice(tester).selected, <bool>{false});
      expect(_inTitleBar('Applies the next time the app starts.'), findsOneWidget);

      await tester.tap(_inTitleBar('System').last);
      await tester.pump();
      expect(window.saves, hasLength(1));
      expect(_frameChoice(tester).selected, <bool>{true}, reason: 'shown while it is saved');
      expect(_frameChoice(tester).onSelectionChanged, isNull, reason: 'one save at a time');
      expect(_inTitleBar('Restart'), findsNothing, reason: 'nothing is saved yet');

      window.saves.last.complete();
      await prep.settle(tester);
      expect(_frameChoice(tester).selected, <bool>{true});
      expect(_inTitleBar('Restart handuFORGE to apply.'), findsOneWidget);

      await tester.tap(_inTitleBar('handuFORGE').last);
      await tester.pump();
      window.saves.last.complete();
      await prep.settle(tester);
      expect(_frameChoice(tester).selected, <bool>{false});
      expect(_inTitleBar('Restart'), findsNothing);
    });

    testWidgets('a failed save is reported and the old choice comes back', (WidgetTester tester) async {
      final window = ChoosableFrame();
      await openSettingsWith(tester, FakeEngine(), const Size(1440, 900), window: window);
      await tester.tap(_inTitleBar('System').last);
      await tester.pump();
      window.saves.single.completeError(Exception('the disk is full'));
      await prep.settle(tester);
      expect(_frameChoice(tester).selected, <bool>{false});
      expect(_frameChoice(tester).onSelectionChanged, isNotNull);
      final notice = AppScope.of(tester.element(find.byType(Shell))).app.notifications.records.last.notice;
      expect(notice.isError, isTrue);
      expect(notice.message, contains('the disk is full'));
    });

    testWidgets('HDS_SYSTEM_FRAME disables the choice and shows the frame in use', (WidgetTester tester) async {
      // The variable asked for the system's frame, whatever was saved.
      final window = ChoosableFrame(buttons: WindowButtons.none, frameForcedByEnvironment: true);
      await openSettingsWith(tester, FakeEngine(), const Size(1440, 900), window: window);
      expect(_inTitleBar('Set by HDS_SYSTEM_FRAME'), findsOneWidget);
      expect(_frameChoice(tester).onSelectionChanged, isNull);
      expect(_frameChoice(tester).selected, <bool>{true});
    });

    testWidgets('fits the smallest window', (WidgetTester tester) async {
      await openSettingsWith(tester, FakeEngine(), const Size(800, 560), window: ChoosableFrame());
      expect(_titleBar, findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
