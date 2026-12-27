import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child) => MaterialApp(
  theme: buildHdsTheme(Brightness.light),
  home: Scaffold(body: child),
);

void main() {
  testWidgets('the label above is the accessible name of the control', (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      _host(
        HdsField(
          label: 'Location',
          required: true,
          helper: 'Where the project is created.',
          trailing: OutlinedButton(onPressed: () {}, child: const Text('Browse')),
          child: const TextField(),
        ),
      ),
    );
    final field = tester.getSemantics(find.byType(EditableText));
    expect(field.label, 'Location');
    expect(field.flagsCollection.isTextField, isTrue);
    expect(find.bySemanticsLabel('Location'), findsOneWidget, reason: 'the visible label is not read a second time');
    expect(tester.getSemantics(find.text('Browse')).label, 'Browse');
    expect(find.text('Where the project is created.'), findsOneWidget);
    expect(tester.getBottomLeft(find.text('Location *', findRichText: true)).dy, lessThan(tester.getTopLeft(find.byType(TextField)).dy));
    handle.dispose();
  });

  testWidgets('an error replaces the help, is announced, and marks the field', (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    Widget field(String? error) => _host(HdsField(label: 'Name', helper: 'Help', error: error, child: const TextField()));
    InputBorder? border() => tester.widget<InputDecorator>(find.byType(InputDecorator)).decoration.enabledBorder;
    await tester.pumpWidget(field(null));
    expect(border()!.borderSide.color, HdsColors.light.borderStrong);
    await tester.pumpWidget(field('Enter a name.'));
    await tester.pumpAndSettle();
    expect(find.text('Help'), findsNothing);
    expect(border()!.borderSide.color, HdsColors.light.danger);
    expect(tester.getSemantics(find.text('Enter a name.')).flagsCollection.isLiveRegion, isTrue);
    handle.dispose();
  });

  testWidgets('a section label keeps its case and is a heading', (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_host(const PanelHeader(title: 'Data models')));
    expect(find.text('Data models'), findsOneWidget);
    expect(tester.getSemantics(find.text('Data models')).flagsCollection.isHeader, isTrue);
    await tester.pumpWidget(_host(const HdsSectionLabel('Tables', count: 12, trailing: Icon(Icons.add))));
    expect(find.text('12'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('the error may come and go while someone types', (WidgetTester tester) async {
    Widget field(String? error) => _host(HdsField(label: 'Name', error: error, child: const TextField()));
    await tester.pumpWidget(field(null));
    await tester.enterText(find.byType(TextField), 'sales');
    for (final error in <String?>['Already in use.', null]) {
      await tester.pumpWidget(field(error));
      await tester.pump();
      expect(find.text('sales'), findsOneWidget, reason: 'error: $error');
      expect(tester.state<EditableTextState>(find.byType(EditableText)).widget.focusNode.hasFocus, isTrue, reason: 'error: $error');
    }
  });

  testWidgets('a text field and a dropdown are equally high, with larger text too', (WidgetTester tester) async {
    for (final scale in <double>[1, 1.3, 2]) {
      await tester.pumpWidget(
        _host(
          MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: Column(
              children: <Widget>[
                const HdsField(label: 'Name', child: TextField()),
                HdsField(
                  label: 'Engine',
                  child: DropdownButtonFormField<int>(
                    initialValue: 1,
                    items: const <DropdownMenuItem<int>>[DropdownMenuItem<int>(value: 1, child: Text('DuckDB'))],
                    onChanged: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      final text = tester.getSize(find.byType(TextField)).height;
      final choice = tester.getSize(find.byType(DropdownButtonFormField<int>)).height;
      expect(choice, closeTo(text, scale == 1 ? 0.001 : 0.5), reason: 'text at $scale');
      if (scale == 1) {
        expect(text, closeTo(HdsSize.controlHeight, 0.5));
      }
      expect(tester.takeException(), isNull);
    }
  });
}
