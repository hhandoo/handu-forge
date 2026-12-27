import 'dart:ui' show PointerDeviceKind;

import 'package:code_editor/code_editor.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'marked_text.dart';

/// Records what the gutter paints: the y of each line of text.
class Numbers extends Fake implements Canvas {
  final List<Offset> texts = <Offset>[];
  final List<Rect> rects = <Rect>[];

  @override
  void drawParagraph(Object paragraph, Offset offset) => texts.add(offset);

  @override
  void drawRect(Rect rect, Paint paint) => rects.add(rect);
}

Widget app(Widget child, {double textScale = 1}) => MaterialApp(
  theme: buildHdsTheme(Brightness.dark),
  home: Builder(
    builder: (BuildContext context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
      child: Scaffold(body: child),
    ),
  ),
);

CodeController code(String text, {CodeLanguage language = CodeLanguage.python}) {
  final controller = CodeController(text: text, language: language);
  addTearDown(controller.dispose);
  return controller;
}

RenderEditable editable(WidgetTester tester) => tester.state<EditableTextState>(find.byType(EditableText)).renderEditable;

Finder get gutterPaint => find.descendant(of: find.byType(CodeGutter), matching: find.byType(CustomPaint));

/// The numbers the gutter paints now, painted once more to be looked at.
Numbers numbers(WidgetTester tester) {
  final canvas = Numbers();
  final paint = tester.widget<CustomPaint>(gutterPaint);
  paint.painter!.paint(canvas, tester.getSize(gutterPaint));
  return canvas;
}

/// How often the gutter asked to be painted again since [action] began.
Future<bool> repainted(WidgetTester tester, Future<void> Function() action) async {
  final painter = tester.widget<CustomPaint>(gutterPaint).painter!;
  var asked = false;
  void listen() => asked = true;
  painter.addListener(listen);
  await action();
  painter.removeListener(listen);
  return asked;
}

/// Sends what the keyboard makes of [value] as the platform does.
Future<void> input(WidgetTester tester, TextEditingValue value) async {
  tester.testTextInput.updateEditingValue(value);
  await tester.pump();
}

Future<void> chord(WidgetTester tester, LogicalKeyboardKey modifier, LogicalKeyboardKey key, {bool shift = false}) async {
  await tester.sendKeyDownEvent(modifier);
  if (shift) {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  }
  await tester.sendKeyEvent(key);
  if (shift) {
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  }
  await tester.sendKeyUpEvent(modifier);
  await tester.pump();
}

void main() {
  group('line numbers', () {
    testWidgets('stand at the first row of each line, also where lines wrap', (WidgetTester tester) async {
      final controller = code('short = 1\n${'word + ' * 40}\nlast\n');
      await tester.pumpWidget(
        app(
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: 300, child: CodeEditor(controller: controller)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final text = editable(tester);
      final top = tester.getTopLeft(find.byType(CodeGutter)).dy;
      final painted = numbers(tester).texts;
      expect(painted.length, 4, reason: 'one for the empty last line, none for wrapped rows');
      for (final (i, offset) in painted.indexed) {
        final line = text.getLocalRectForCaret(TextPosition(offset: controller.lines.start(i)));
        final y = text.localToGlobal(line.topLeft).dy - top;
        expect(offset.dy, inInclusiveRange(y - 1, y + line.height), reason: 'line ${i + 1}');
      }
      expect(painted[2].dy - painted[1].dy, greaterThan(3 * (painted[1].dy - painted[0].dy)), reason: 'the second line wraps');
    });

    testWidgets('are painted again when the field gets another width', (WidgetTester tester) async {
      final controller = code('a = 1\n${'word + ' * 40}\nlast');
      Widget pane(double width) => app(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            height: 500,
            child: CodeEditor(controller: controller, expands: true),
          ),
        ),
      );
      await tester.pumpWidget(pane(700));
      await tester.pumpAndSettle();
      final wide = numbers(tester).texts;
      expect(await repainted(tester, () => tester.pumpAndSettle()), isFalse, reason: 'nothing changed');
      expect(
        await repainted(tester, () async {
          await tester.pumpWidget(pane(300));
          await tester.pumpAndSettle();
        }),
        isTrue,
      );
      expect(numbers(tester).texts.last.dy, greaterThan(wide.last.dy));
    });

    testWidgets('of a long cell in a list are painted only where they can be seen', (WidgetTester tester) async {
      final controller = code(List<String>.generate(5000, (int i) => 'x = $i').join('\n'));
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        app(
          ListView(
            controller: scroll,
            children: <Widget>[
              CodeEditor(controller: controller),
              const SizedBox(height: 2000),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final row = editable(tester).getLocalRectForCaret(TextPosition(offset: controller.lines.start(1))).top;
      final most = 2 * 600 / row + 3;
      expect(numbers(tester).texts.length, inInclusiveRange(600 / row, most));
      expect(await repainted(tester, () async => scroll.jumpTo(3000 * row)), isTrue);
      // The list moves the cell without painting it again, so the numbers have to ask for it.
      final gutter = tester.renderObject<RenderBox>(gutterPaint);
      late PaintPattern now;
      await tester.pump();
      now = paints
        ..something((Symbol method, List<dynamic> arguments) => method == #drawParagraph && (arguments[1] as Offset).dy > 2900 * row);
      expect(gutter, now);
      expect(await repainted(tester, () async => tester.pump()), isFalse, reason: 'the frame of the jump had the right ones');
      await tester.pumpAndSettle();
      final far = numbers(tester).texts;
      expect(far.length, lessThan(most + 600 / row));
      final gutterTop = tester.getTopLeft(find.byType(CodeGutter)).dy;
      expect(far.first.dy + gutterTop, lessThanOrEqualTo(0));
      expect(far.last.dy + gutterTop, greaterThanOrEqualTo(600 - row));
    });

    testWidgets('of a pane follow its scrolling', (WidgetTester tester) async {
      final controller = code(List<String>.generate(300, (int i) => 'x = $i').join('\n'));
      await tester.pumpWidget(app(SizedBox(height: 200, child: CodeEditor(controller: controller, expands: true))));
      await tester.pumpAndSettle();
      final before = numbers(tester).texts;
      expect(before.length, lessThan(20));
      final pointer = TestPointer(1, PointerDeviceKind.mouse)..hover(tester.getCenter(find.byType(EditableText)));
      expect(
        await repainted(tester, () async {
          await tester.sendEventToBinding(pointer.scroll(const Offset(0, 1500)));
          await tester.pumpAndSettle();
        }),
        isTrue,
      );
    });

    testWidgets('go on selecting while a drag is held below the pane', (WidgetTester tester) async {
      final controller = code(List<String>.generate(300, (int i) => 'x = $i').join('\n'));
      await tester.pumpWidget(
        app(
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(height: 200, child: CodeEditor(controller: controller, expands: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final gutter = tester.getRect(find.byType(CodeGutter));
      int last() => controller.lines.lineOf(controller.selection.extentOffset);
      final drag = await tester.startGesture(gutter.topCenter + const Offset(0, 12), kind: PointerDeviceKind.mouse);
      await drag.moveTo(gutter.bottomCenter + const Offset(0, 30));
      await tester.pump();
      final first = last();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(last(), greaterThan(first + 5));
      expect(tester.state<EditableTextState>(find.byType(EditableText)).widget.scrollController!.offset, greaterThan(100));
      expect(controller.selection.baseOffset, 0);
      await drag.up();
      final end = last();
      await tester.pump(const Duration(seconds: 1));
      expect(last(), end);
    });

    testWidgets('say where the text beside them starts', (WidgetTester tester) async {
      for (final on in <bool>[true, false]) {
        await tester.pumpWidget(app(CodeEditor(controller: code('a\nb'), lineNumbers: on)));
        final editor = tester.element(find.byType(CodeEditor));
        final text = tester.getTopLeft(find.byType(EditableText)).dx - tester.getTopLeft(find.byType(CodeEditor)).dx;
        expect(text, CodeEditor.textInset(editor, on ? 2 : null));
      }
    });

    testWidgets('leave room for more digits and larger text', (WidgetTester tester) async {
      final controller = code('a');
      await tester.pumpWidget(app(CodeEditor(controller: controller)));
      final narrow = tester.getSize(find.byType(CodeGutter)).width;
      controller.text = '\n' * 98;
      await tester.pump();
      expect(tester.getSize(find.byType(CodeGutter)).width, narrow);
      controller.text = '\n' * 99;
      await tester.pump();
      final wide = tester.getSize(find.byType(CodeGutter)).width;
      expect(wide, greaterThan(narrow));
      expect(tester.getTopLeft(find.byType(EditableText)).dx, greaterThanOrEqualTo(wide));
      await tester.pumpWidget(app(CodeEditor(controller: controller), textScale: 2));
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(CodeGutter)).width, greaterThan(wide));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(app(CodeEditor(controller: controller, lineNumbers: false)));
      expect(find.byType(CodeGutter), findsNothing);
    });

    testWidgets('a click selects the line and a drag several; what is copied has no numbers', (WidgetTester tester) async {
      final controller = code('one = 1\ntwo = 2\nthree = 3\nfour = 4');
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.pumpWidget(app(CodeEditor(controller: controller)));
      await tester.pumpAndSettle();
      Offset line(int i) {
        final rect = editable(tester).getLocalRectForCaret(TextPosition(offset: controller.lines.start(i)));
        return Offset(tester.getCenter(find.byType(CodeGutter)).dx, editable(tester).localToGlobal(rect.center).dy);
      }

      await tester.tapAt(line(1), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(controller.selection.textInside(controller.text), 'two = 2\n');
      expect(tester.state<EditableTextState>(find.byType(EditableText)).widget.focusNode.hasFocus, isTrue);
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyC);
      expect(copied, 'two = 2\n');

      final drag = await tester.startGesture(line(1), kind: PointerDeviceKind.mouse);
      await drag.moveTo(line(2));
      await drag.moveTo(line(3));
      await tester.pump();
      expect(controller.selection.textInside(controller.text), 'two = 2\nthree = 3\nfour = 4');
      await drag.moveTo(line(0));
      await drag.up();
      await tester.pumpAndSettle();
      expect(controller.selection.textInside(controller.text), 'one = 1\ntwo = 2\n');

      await tester.tapAt(line(0), kind: PointerDeviceKind.mouse);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(line(2), kind: PointerDeviceKind.mouse);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(controller.selection.textInside(controller.text), 'one = 1\ntwo = 2\nthree = 3\n');

      // Upwards, and then around the line it began on.
      Future<String> extendTo(int i) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.tapAt(line(i), kind: PointerDeviceKind.mouse);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        return controller.selection.textInside(controller.text);
      }

      await tester.tapAt(line(2), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(await extendTo(0), 'one = 1\ntwo = 2\nthree = 3\n');
      expect(await extendTo(1), 'two = 2\nthree = 3\n');
      expect(await extendTo(3), 'three = 3\nfour = 4');
      await tester.tapAt(line(2), kind: PointerDeviceKind.mouse);
      await extendTo(1);
      await tester.tapAt(line(3), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(controller.selection.textInside(controller.text), 'four = 4', reason: 'a click without Shift begins anew');
    });

    testWidgets('a line with a problem has a mark that names it', (WidgetTester tester) async {
      final controller = code('a = 1\nb = nam\nc = 2');
      await tester.pumpWidget(app(CodeEditor(controller: controller)));
      await tester.pumpAndSettle();
      expect(numbers(tester).rects, isEmpty);
      controller.marks = const <CodeMark>[CodeMark(TextRange(start: 10, end: 13), 'nam is not defined')];
      await tester.pumpAndSettle();
      final mark = numbers(tester).rects.single;
      final gutter = tester.getRect(find.byType(CodeGutter));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: gutter.topLeft + Offset(8, mark.top - 6));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(gutter.topLeft + Offset(9, mark.top - 6));
      await tester.pumpAndSettle();
      expect(find.byType(Tooltip), findsNothing, reason: 'the line above has none');
      await mouse.moveTo(gutter.topLeft + Offset(8, mark.center.dy));
      await tester.pump();
      await mouse.moveTo(gutter.topLeft + Offset(9, mark.center.dy));
      await tester.pumpAndSettle(const Duration(seconds: 1));
      expect(find.text('nam is not defined'), findsOneWidget);
    });
  });

  group('typing', () {
    testWidgets('goes through the rules, is reported, and undo brings back what was', (WidgetTester tester) async {
      final controller = code('');
      final changes = <String>[];
      await tester.pumpWidget(app(CodeEditor(controller: controller, onChanged: changes.add)));
      await tester.tap(find.byType(EditableText));
      await tester.pump(const Duration(seconds: 1));
      await input(tester, marked('(|'));
      expect(show(controller.value), '(|)');
      expect(changes, <String>['()']);
      await tester.pump(const Duration(seconds: 1));
      // Delete takes the bracket alone; undo must not pair it again.
      controller.selection = const TextSelection.collapsed(offset: 0);
      await tester.pump(const Duration(seconds: 1));
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.text, ')');
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.text, '()');
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ, shift: true);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.text, ')');
      expect(changes.last, ')');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('a character that is pasted stays alone', (WidgetTester tester) async {
      var clip = '(';
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
        return switch (call.method) {
          'Clipboard.getData' => <String, Object?>{'text': clip},
          'Clipboard.hasStrings' => <String, Object?>{'value': true},
          _ => null,
        };
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final controller = code('f');
      final changes = <String>[];
      await tester.pumpWidget(app(CodeEditor(controller: controller, onChanged: changes.add)));
      await tester.tap(find.byType(EditableText));
      controller.selection = const TextSelection.collapsed(offset: 1);
      await tester.pump(const Duration(seconds: 1));
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyV);
      await tester.pumpAndSettle();
      expect(show(controller.value), 'f(|');
      expect(changes, <String>['f(']);
      await tester.tapAt(tester.getCenter(find.byType(EditableText)), buttons: kSecondaryButton, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      controller.selection = const TextSelection.collapsed(offset: 2);
      await tester.tap(find.text('Paste'));
      await tester.pumpAndSettle();
      expect(controller.text, 'f((');
      clip = 'a\r\nb';
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyV);
      await tester.pumpAndSettle();
      expect(controller.text, 'f((a\nb');
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      expect(controller.text, 'f((', reason: 'a paste is one step of undo');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('undo goes on in an editor built anew', (WidgetTester tester) async {
      final controller = code('a');
      await tester.pumpWidget(app(CodeEditor(controller: controller)));
      await tester.tap(find.byType(EditableText));
      await tester.pump();
      await input(tester, marked('ab|'));
      await input(tester, marked('ab c|'));
      await tester.pumpWidget(app(const SizedBox()));
      final changes = <String>[];
      await tester.pumpWidget(app(CodeEditor(controller: controller, onChanged: changes.add)));
      await tester.tap(find.byType(EditableText));
      await tester.pump();
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      expect(changes, <String>['ab', 'a']);
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ, shift: true);
      expect(controller.text, 'ab');
      await tester.pumpWidget(app(CodeEditor(controller: controller, readOnly: true)));
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      expect(controller.text, 'ab', reason: 'it cannot be edited');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('undo of a typed space in the indentation takes only that space', (WidgetTester tester) async {
      final controller = code('   ');
      await tester.pumpWidget(app(CodeEditor(controller: controller)));
      await tester.tap(find.byType(EditableText));
      controller.selection = const TextSelection.collapsed(offset: 3);
      await tester.pump(const Duration(seconds: 1));
      await input(tester, marked('    |'));
      await tester.pump(const Duration(seconds: 1));
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.text, '   ');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Backspace of the keyboard takes a level of indentation', (WidgetTester tester) async {
      final controller = code('        x');
      await tester.pumpWidget(app(CodeEditor(controller: controller)));
      await tester.tap(find.byType(EditableText));
      controller.selection = const TextSelection.collapsed(offset: 8);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(show(controller.value), '    |x');
    });

    testWidgets('an input method composes undisturbed, and has its keys', (WidgetTester tester) async {
      final controller = code('');
      await tester.pumpWidget(app(CodeEditor(controller: controller)));
      await tester.tap(find.byType(EditableText));
      await tester.pump();
      const composing = TextEditingValue(
        text: "ni'",
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 0, end: 3),
      );
      await input(tester, composing);
      expect(controller.value, composing);
      for (final key in <LogicalKeyboardKey>[LogicalKeyboardKey.tab, LogicalKeyboardKey.escape]) {
        await tester.sendKeyEvent(key);
        await tester.pump();
      }
      expect(controller.value, composing);
      expect(tester.state<EditableTextState>(find.byType(EditableText)).widget.focusNode.hasFocus, isTrue);
      const done = TextEditingValue(text: '\u4F60', selection: TextSelection.collapsed(offset: 1));
      await input(tester, done);
      expect(controller.value, done);
      // One step takes back the whole word, and nothing half composed comes back.
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      expect(controller.text, '');
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ, shift: true);
      expect(controller.text, '\u4F60');
      await input(
        tester,
        const TextEditingValue(text: '\u4F60h', selection: TextSelection.collapsed(offset: 2), composing: TextRange(start: 1, end: 2)),
      );
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      expect(controller.text, '\u4F60h', reason: 'the input method has the keys');
    });
  });

  group('keys', () {
    Future<CodeController> open(WidgetTester tester, String text, {List<String>? changes, bool readOnly = false}) async {
      final value = marked(text);
      final controller = code(value.text);
      await tester.pumpWidget(
        app(
          Column(
            children: <Widget>[
              TextButton(onPressed: () {}, child: const Text('before')),
              CodeEditor(controller: controller, onChanged: changes?.add, readOnly: readOnly, semanticLabel: 'Python cell 3'),
              TextButton(onPressed: () {}, child: const Text('after')),
            ],
          ),
        ),
      );
      await tester.tap(find.byType(EditableText));
      controller.value = value;
      await tester.pump(const Duration(seconds: 1));
      return controller;
    }

    bool focused(WidgetTester tester, String label) => Focus.of(tester.element(find.text(label))).hasPrimaryFocus;

    testWidgets('indent, comment, move and repeat lines', (WidgetTester tester) async {
      final changes = <String>[];
      final controller = await open(tester, 'a|\nb', changes: changes);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(show(controller.value), 'a   |\nb');
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.slash);
      expect(show(controller.value), '# a   |\nb');
      await chord(tester, LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowDown);
      expect(show(controller.value), 'b\n# a   |');
      await chord(tester, LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowUp);
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyD, shift: true);
      expect(controller.text, '# a   \n# a   \nb');
      expect(changes.length, 5);
      expect(changes.last, controller.text);
      controller.value = marked('    x|');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(show(controller.value), 'x|');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('on macOS the Command key takes the place of Ctrl', (WidgetTester tester) async {
      final controller = await open(tester, 'a|');
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.slash);
      expect(controller.text, 'a');
      await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.slash);
      expect(show(controller.value), '# a|');
      await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyD, shift: true);
      expect(controller.text, '# a\n# a');
      await tester.pump(const Duration(seconds: 1));
      await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyZ);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.text, isNot('# a\n# a'));
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('a command is one step of undo', (WidgetTester tester) async {
      final controller = await open(tester, '|a\nb|');
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.slash);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.text, '# a\n# b');
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.text, 'a\nb');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Escape leaves the editor, then Tab and Shift+Tab move on and Enter goes back', (WidgetTester tester) async {
      final controller = await open(tester, 'a|');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(tester.state<EditableTextState>(find.byType(EditableText)).widget.focusNode.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(focused(tester, 'after'), isTrue);
      expect(controller.text, 'a');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(tester.state<EditableTextState>(find.byType(EditableText)).widget.focusNode.hasFocus, isTrue, reason: 'it can be reached');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(focused(tester, 'before'), isTrue);
    });

    testWidgets('a text that cannot be edited lets Tab pass', (WidgetTester tester) async {
      final controller = await open(tester, 'a|', readOnly: true);
      await chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.slash);
      expect(controller.text, 'a');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(focused(tester, 'after'), isTrue);
    });

    testWidgets('a screen reader hears what it is and how long, but no line numbers', (WidgetTester tester) async {
      final handle = tester.ensureSemantics();
      final controller = await open(tester, 'a\nb|');
      expect(find.bySemanticsLabel(RegExp('^Python cell 3, 2 lines')), findsOneWidget);
      controller.text = 'a';
      await tester.pump();
      expect(find.bySemanticsLabel(RegExp('^Python cell 3, 1 line\$')), findsOneWidget);
      expect(find.bySemanticsLabel('1'), findsNothing);
      handle.dispose();
    });
  });

  testWidgets('another controller takes over with its own text and rules', (WidgetTester tester) async {
    final first = code('f(');
    final second = code('note', language: CodeLanguage.plain);
    await tester.pumpWidget(app(CodeEditor(controller: first)));
    await tester.pumpWidget(app(CodeEditor(controller: second)));
    await tester.tap(find.byType(EditableText));
    await tester.pump();
    second.selection = const TextSelection.collapsed(offset: 4);
    await input(tester, marked('note(|'));
    expect(second.text, 'note(');
    first.text = 'a\nb\nc';
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
