import 'dart:ui' show Tristate;

import 'package:design_system/design_system.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
  theme: buildHdsTheme(Brightness.light),
  home: Scaffold(body: Center(child: child)),
);

/// A focus ring that is being painted.
final Finder _ring = find.byWidgetPredicate((Widget w) => w is CustomPaint && '${w.foregroundPainter.runtimeType}' == '_RingPainter');

void main() {
  testWidgets('the ring shows on keyboard focus only and moves nothing', (WidgetTester tester) async {
    await tester.pumpWidget(_host(HdsPressable(onPressed: () {}, child: const SizedBox(width: 120, height: 30))));
    final before = tester.getRect(find.byType(HdsPressable));
    expect(_ring, findsNothing);
    await tester.tap(find.byType(HdsPressable), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(_ring, findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_ring, findsOneWidget);
    expect(tester.getRect(find.byType(HdsPressable)), before);
    // The ring is drawn 2 px wide in the token's colour.
    expect(
      find.byType(HdsFocusRing),
      paints..something((Symbol method, List<dynamic> args) {
        if (method != #drawRRect) {
          return false;
        }
        final p = args[1] as Paint;
        return p.color.toARGB32() == HdsColors.light.focusRing.toARGB32() && p.strokeWidth == HdsSize.focusWidth;
      }),
    );
  });

  testWidgets('the ring goes away when a finger takes over from the keyboard', (WidgetTester tester) async {
    await tester.pumpWidget(_host(HdsPressable(autofocus: true, onPressed: () {}, child: const SizedBox(width: 120, height: 30))));
    await tester.sendKeyEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(_ring, findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pump();
    expect(_ring, findsNothing);
  });

  testWidgets('Enter and Space press; a disabled one is skipped', (WidgetTester tester) async {
    final log = <String>[];
    await tester.pumpWidget(
      _host(
        Column(
          children: <Widget>[
            const HdsPressable(child: Text('off')),
            HdsPressable(onPressed: () => log.add('on'), child: const Text('on')),
          ],
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.tap(find.text('off'), warnIfMissed: false);
    expect(log, <String>['on', 'on']);
  });

  testWidgets('selection is neutral, has a gold marker, and is announced', (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      _host(
        HdsPressable(
          onPressed: () {},
          selected: true,
          marker: true,
          child: const SizedBox(width: 120, height: 30, child: Text('Home')),
        ),
      ),
    );
    final c = HdsColors.light;
    expect(find.byWidgetPredicate((Widget w) => w is Ink && (w.decoration as BoxDecoration?)?.color == c.selection), findsOneWidget);
    final bar = find.byWidgetPredicate((Widget w) => w is ColoredBox && w.color == c.accent);
    expect(tester.getSize(bar), const Size(2, 16));
    expect(tester.getTopLeft(bar).dx, tester.getTopLeft(find.byType(HdsPressable)).dx);
    final flags = tester.getSemantics(find.text('Home')).flagsCollection;
    expect(flags.isButton, isTrue);
    expect(flags.isSelected, Tristate.isTrue);
    handle.dispose();
  });

  testWidgets('a double tap and a right click are reported', (WidgetTester tester) async {
    final log = <String>[];
    await tester.pumpWidget(
      _host(
        HdsPressable(
          onPressed: () => log.add('tap'),
          onDoubleTap: () => log.add('double'),
          onSecondaryTapUp: (_) => log.add('menu'),
          child: const Text('row'),
        ),
      ),
    );
    await tester.tap(find.text('row'));
    await tester.pump(kDoubleTapMinTime);
    await tester.tap(find.text('row'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('row'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(log, <String>['double', 'menu']);
  });

  testWidgets('the focus stays when the tooltip comes or goes, as in a toolbar that hides its labels', (WidgetTester tester) async {
    Widget button(bool labels) => _host(ToolbarButton(icon: Icons.play_arrow, label: 'Run', showLabel: labels, onPressed: () {}));
    await tester.pumpWidget(button(true));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    for (final labels in <bool>[false, true]) {
      await tester.pumpWidget(button(labels));
      await tester.pump();
      expect(_ring, findsOneWidget);
      expect(Focus.of(tester.element(find.byIcon(Icons.play_arrow))).hasFocus, isTrue, reason: 'labels: $labels');
    }
  });
  testWidgets('a row shows no ring while a button inside it has the focus', (WidgetTester tester) async {
    final row = FocusNode();
    addTearDown(row.dispose);
    Widget host({FocusNode? node}) => _host(
      HdsPressable(
        focusNode: node,
        onPressed: () {},
        child: SizedBox(
          width: 200,
          height: 40,
          child: Row(
            children: <Widget>[
              const Text('row'),
              TextButton(onPressed: () {}, child: const Text('inner')),
            ],
          ),
        ),
      ),
    );
    for (final node in <FocusNode?>[null, row]) {
      await tester.pumpWidget(host(node: node));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(_ring, findsOneWidget, reason: 'the row itself');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(Focus.of(tester.element(find.text('inner'))).hasPrimaryFocus, isTrue);
      expect(_ring, findsNothing, reason: 'only the button inside');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(_ring, findsOneWidget, reason: 'back on the row');
      await tester.pumpWidget(const SizedBox());
    }
  });
}
