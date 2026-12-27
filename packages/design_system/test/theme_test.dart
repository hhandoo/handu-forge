import 'package:design_system/design_system.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.light}) => MaterialApp(
  theme: buildHdsTheme(brightness),
  home: Scaffold(body: Center(child: child)),
);

void main() {
  testWidgets('controls are 30 px high and share body text', (WidgetTester tester) async {
    await tester.pumpWidget(
      _host(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            FilledButton(onPressed: () {}, child: const Text('Create')),
            OutlinedButton(onPressed: () {}, child: const Text('Browse')),
            const TextField(),
            DropdownButton<int>(
              value: 1,
              onChanged: (_) {},
              items: const <DropdownMenuItem<int>>[DropdownMenuItem<int>(value: 1, child: Text('One'))],
            ),
          ],
        ),
      ),
    );
    expect(tester.getSize(find.byType(FilledButton)).height, HdsSize.controlHeight);
    expect(tester.getSize(find.byType(OutlinedButton)).height, HdsSize.controlHeight);
    expect(tester.getSize(find.byType(TextField)).height, inInclusiveRange(HdsSize.controlHeight, HdsSize.controlHeight + 2));
    // Neither Material's own sizes nor the weight of a title get into them.
    final typed = tester.widget<EditableText>(find.byType(EditableText)).style;
    expect((typed.fontSize, typed.fontWeight), (HdsType.body, FontWeight.w400));
    final value = tester.renderObject<RenderParagraph>(find.text('One')).text.style!;
    expect((value.fontSize, value.fontWeight), (HdsType.body, FontWeight.w400));
  });

  testWidgets('the main action is gold with ink, a quiet one is not gold', (WidgetTester tester) async {
    for (final b in Brightness.values) {
      final c = b == Brightness.dark ? HdsColors.dark : HdsColors.light;
      await tester.pumpWidget(
        _host(
          brightness: b,
          Row(
            children: <Widget>[
              FilledButton(onPressed: () {}, child: const Text('Create')),
              TextButton(onPressed: () {}, child: const Text('Cancel')),
              Builder(
                builder: (BuildContext context) =>
                    FilledButton(style: HdsButtons.destructive(context), onPressed: () {}, child: const Text('Delete')),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      Color ink(String label) => tester.renderObject<RenderParagraph>(find.text(label)).text.style!.color!;
      Color fill(String label) =>
          tester.widget<Material>(find.ancestor(of: find.text(label), matching: find.byType(Material)).first).color!;
      expect((fill('Create'), ink('Create')), (c.accentFill, c.onAccentFill));
      expect(ink('Cancel'), c.text);
      expect((fill('Delete'), ink('Delete')), (c.dangerFill, Colors.white));
      expect(tester.getSize(find.widgetWithText(FilledButton, 'Delete')).height, HdsSize.controlHeight);
    }
  });

  testWidgets('a focused button shows a 2 px ring and keeps its size', (WidgetTester tester) async {
    await tester.pumpWidget(_host(OutlinedButton(onPressed: () {}, child: const Text('Browse'))));
    BorderSide side() =>
        (tester.widget<Material>(find.descendant(of: find.byType(OutlinedButton), matching: find.byType(Material))).shape!
                as RoundedRectangleBorder)
            .side;
    final before = tester.getSize(find.byType(OutlinedButton));
    expect(side().color, HdsColors.light.borderInput);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(side().color, HdsColors.light.focusRing);
    expect(side().width, HdsSize.focusWidth);
    expect(tester.getSize(find.byType(OutlinedButton)), before);
  });

  testWidgets('a popup menu shows body text, quiet when an item is disabled', (WidgetTester tester) async {
    await tester.pumpWidget(
      _host(
        PopupMenuButton<int>(
          itemBuilder: (_) => const <PopupMenuEntry<int>>[
            PopupMenuItem<int>(value: 1, child: Text('Copy')),
            PopupMenuItem<int>(value: 2, enabled: false, child: Text('Paste')),
          ],
        ),
      ),
    );
    await tester.tap(find.byType(PopupMenuButton<int>));
    await tester.pumpAndSettle();
    TextStyle style(String label) => tester.renderObject<RenderParagraph>(find.text(label)).text.style!;
    expect((style('Copy').fontSize, style('Copy').fontWeight, style('Copy').color), (HdsType.body, FontWeight.w400, HdsColors.light.text));
    expect(style('Paste').color, isNot(HdsColors.light.text));
  });
}
