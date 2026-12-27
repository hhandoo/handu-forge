import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sql_editor/sql_editor.dart';

void main() {
  const c = HdsColors.dark;

  Future<Map<String, TextStyle?>> painted(WidgetTester tester, SqlEditingController controller) async {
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
    expect(span.toPlainText(), controller.text);
    return <String, TextStyle?>{for (final s in span.children!.cast<TextSpan>()) s.text!: s.style};
  }

  testWidgets('SQL keeps its colors while an input method composes', (WidgetTester tester) async {
    final controller = SqlEditingController()
      ..value = const TextEditingValue(
        text: "SELECT 'x' nihao",
        selection: TextSelection.collapsed(offset: 16),
        composing: TextRange(start: 11, end: 16),
      );
    addTearDown(controller.dispose);
    final parts = await painted(tester, controller);
    expect(parts['SELECT']!.color, c.sqlKeyword);
    expect(parts["'x'"]!.color, c.sqlString);
    expect(parts['nihao']!.decoration, TextDecoration.underline);
  });

  testWidgets('the colors follow the dialect', (WidgetTester tester) async {
    final controller = SqlEditingController(text: '1 # 2', dialect: SqlDialect.mysql);
    addTearDown(controller.dispose);
    expect((await painted(tester, controller))['# 2']!.color, c.sqlComment);
    var changes = 0;
    controller.addListener(() => changes++);
    controller.dialect = SqlDialect.postgres;
    controller.dialect = SqlDialect.postgres;
    expect(changes, 1);
    expect((await painted(tester, controller))['2']!.color, c.sqlNumber);
  });
}
