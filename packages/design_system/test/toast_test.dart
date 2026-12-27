import 'dart:async';
import 'dart:ui';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<StreamController<HdsToast>> _pump(WidgetTester tester) async {
  final toasts = StreamController<HdsToast>.broadcast();
  addTearDown(toasts.close);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildHdsTheme(Brightness.dark),
      home: Scaffold(
        body: HdsToastHost(toasts: toasts.stream, child: const SizedBox.expand()),
      ),
    ),
  );
  return toasts;
}

void main() {
  testWidgets('information goes after 4 s, an error after 15 s', (WidgetTester tester) async {
    final toasts = await _pump(tester);
    toasts
      ..add(const HdsToast(message: 'Saved'))
      ..add(const HdsToast(message: 'Failed', isError: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 3900));
    expect(find.text('Saved'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Saved'), findsNothing);
    await tester.pump(const Duration(milliseconds: 10800));
    expect(find.text('Failed'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Failed'), findsNothing);
  });

  testWidgets('it sits above the status bar at the right and is at most 420 wide', (WidgetTester tester) async {
    final toasts = await _pump(tester);
    toasts.add(HdsToast(message: 'A long message. ' * 20));
    await tester.pump();
    final card = tester.getRect(find.descendant(of: find.byType(HdsToastHost), matching: find.byType(DecoratedBox)).first);
    expect(card.right, 800 - 16);
    expect(card.bottom, 600 - 16 - HdsSize.statusBarHeight);
    expect(card.width, lessThanOrEqualTo(HdsSize.toastMaxWidth));
    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pump();
    expect(find.byTooltip('Dismiss'), findsNothing);
  });

  testWidgets('the time stops under the pointer and with the keyboard focus', (WidgetTester tester) async {
    final toasts = await _pump(tester);
    toasts.add(const HdsToast(message: 'Saved'));
    await tester.pump();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.text('Saved')));
    await tester.pump(const Duration(seconds: 30));
    expect(find.text('Saved'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab); // to Dismiss
    await mouse.moveTo(Offset.zero);
    await tester.pump(const Duration(seconds: 30));
    expect(find.text('Saved'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(find.text('Saved'), findsNothing);
  });

  testWidgets('at most three, and the same message is not stacked', (WidgetTester tester) async {
    final toasts = await _pump(tester);
    for (var i = 1; i <= 4; i++) {
      toasts.add(HdsToast(message: 'm$i'));
    }
    await tester.pump();
    expect(find.text('m1'), findsNothing);
    expect(find.byTooltip('Dismiss'), findsNWidgets(3));
    expect(tester.getCenter(find.text('m4')).dy, greaterThan(tester.getCenter(find.text('m3')).dy));
    await tester.pump(const Duration(seconds: 3));
    toasts.add(const HdsToast(message: 'm3'));
    await tester.pump();
    expect(find.byTooltip('Dismiss'), findsNWidgets(3));
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('m3'), findsOneWidget, reason: 'its time started again');
    expect(find.text('m4'), findsNothing);
  });

  testWidgets('the action runs once and closes the toast', (WidgetTester tester) async {
    final toasts = await _pump(tester);
    var ran = 0;
    toasts.add(HdsToast(message: 'Deleted', actionLabel: 'Undo', onAction: () => ran++));
    await tester.pump();
    await tester.tap(find.text('Undo'));
    await tester.pump();
    expect(ran, 1);
    expect(find.text('Deleted'), findsNothing);
  });

  testWidgets('no timer is left when the host goes away', (WidgetTester tester) async {
    final toasts = await _pump(tester);
    toasts.add(const HdsToast(message: 'Failed', isError: true));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    // The test framework fails on a pending timer.
    expect(toasts.hasListener, isFalse);
  });
}
