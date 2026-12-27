import 'package:code_editor/code_editor.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// What [controller] paints, as text and style.
Future<List<(String, TextStyle?)>> painted(WidgetTester tester, CodeController controller) async {
  late BuildContext context;
  await tester.pumpWidget(
    MaterialApp(
      theme: buildHdsTheme(Brightness.dark),
      home: Builder(
        builder: (BuildContext c) {
          context = c;
          return const SizedBox();
        },
      ),
    ),
  );
  final span = controller.buildTextSpan(context: context, style: const TextStyle(), withComposing: true);
  expect(span.toPlainText(), controller.text, reason: 'the spans are the text');
  return <(String, TextStyle?)>[
    if (span.text != null) (span.text!, null),
    for (final s in span.children ?? const <InlineSpan>[]) ((s as TextSpan).text!, s.style),
  ];
}

void main() {
  const c = HdsColors.dark;

  testWidgets('code has the colors of its language', (WidgetTester tester) async {
    final controller = CodeController(text: "x = print('a', 1)  # done\nreturn x");
    addTearDown(controller.dispose);
    final parts = await painted(tester, controller);
    Color? color(String s) => parts.singleWhere(((String, TextStyle?) p) => p.$1 == s).$2?.color;
    expect(color('print'), c.sqlFunction);
    expect(color("'a'"), c.sqlString);
    expect(color('1'), c.sqlNumber);
    expect(color('# done'), c.sqlComment);
    expect(color('return'), c.sqlKeyword);
    controller.setLanguage(CodeLanguage.plain);
    expect((await painted(tester, controller)).length, 1, reason: 'no colors without a tokenizer');
  });

  testWidgets('composing text keeps the colors and is underlined', (WidgetTester tester) async {
    final controller = CodeController()
      ..value = const TextEditingValue(
        text: 'return nihao',
        selection: TextSelection.collapsed(offset: 12),
        composing: TextRange(start: 7, end: 12),
      );
    addTearDown(controller.dispose);
    final parts = await painted(tester, controller);
    expect(parts.first.$1, 'return');
    expect(parts.first.$2!.color, c.sqlKeyword);
    expect(parts.last.$1, 'nihao');
    expect(parts.last.$2!.decoration, TextDecoration.underline);
    expect(parts.last.$2!.decorationStyle, TextDecorationStyle.solid);
  });

  testWidgets('matches and problems are painted, also across tokens, until the text changes', (WidgetTester tester) async {
    final controller = CodeController(text: 'if name == name2:');
    addTearDown(controller.dispose);
    var changes = 0;
    controller.addListener(() => changes++);
    controller.setMatches(const <TextRange>[TextRange(start: 3, end: 7), TextRange(start: 11, end: 15)], current: 1);
    controller.marks = const <CodeMark>[
      CodeMark(TextRange(start: 11, end: 16), 'unused', severity: CodeMarkSeverity.warning),
      CodeMark(TextRange(start: 0, end: 5), 'not defined'),
    ];
    expect(changes, 2);
    final parts = await painted(tester, controller);
    TextStyle? style(String s) => parts.singleWhere(((String, TextStyle?) p) => p.$1 == s).$2;
    expect(style('if')!.color, c.sqlKeyword);
    expect(style('if')!.decorationColor, c.danger);
    expect(style('na')!.backgroundColor, c.accentSoft);
    expect(style('na')!.decorationStyle, TextDecorationStyle.wavy);
    expect(style('me')!.decorationColor, c.accent);
    expect(style('name')!.backgroundColor, c.accentFill);
    expect(style('name')!.color, c.onAccentFill);
    expect(style('2')!.decorationColor, c.warning);
    expect(controller.marks.first.message, 'not defined', reason: 'by place');

    controller.selection = const TextSelection.collapsed(offset: 1);
    expect(controller.matches, isNotEmpty, reason: 'the cursor changes nothing');
    controller.text = 'if name:';
    expect(controller.matches, isEmpty);
    expect(controller.currentMatch, -1);
    expect(controller.marks, isEmpty);
  });

  testWidgets('a very long text has no colors', (WidgetTester tester) async {
    final controller = CodeController(text: 'pass\n' * 40001);
    addTearDown(controller.dispose);
    expect(controller.tokens, isEmpty);
    expect((await painted(tester, controller)).length, 1);
  });

  test('lines and tokens follow the text', () {
    final controller = CodeController(text: 'a');
    addTearDown(controller.dispose);
    expect((controller.lines.count, controller.tokens.length), (1, 1));
    expect(identical(controller.lines, controller.lines), isTrue);
    controller.text = 'a\nb';
    expect((controller.lines.count, controller.tokens.length), (2, 3));
  });
}
