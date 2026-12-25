import 'dart:ui' show SemanticsAction, Tristate;

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget child, {Brightness brightness = Brightness.light}) => MaterialApp(
  theme: buildHdsTheme(brightness),
  home: Scaffold(body: child),
);

void main() {
  testWidgets('StatusBadge truncates a long label instead of overflowing', (WidgetTester tester) async {
    await tester.pumpWidget(
      _host(
        const Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: 60, child: StatusBadge(label: 'A label far too long for its cell', dot: true)),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    final text = tester.widget<Text>(find.text('A label far too long for its cell'));
    expect(text.overflow, TextOverflow.ellipsis);
  });

  testWidgets('HdsViewTabs reports the chosen tab and shows counts', (WidgetTester tester) async {
    var selected = 0;
    await tester.pumpWidget(
      _host(
        StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) => HdsViewTabs(
            labels: const <String>['Saved', 'History'],
            counts: const <int?>[3, null],
            selected: selected,
            onChanged: (int i) => setState(() => selected = i),
          ),
        ),
      ),
    );
    expect(find.text('3'), findsOneWidget);
    await tester.tap(find.text('History'));
    await tester.pump();
    expect(selected, 1);
  });

  testWidgets('ToolbarButton without its label keeps the label as tooltip', (WidgetTester tester) async {
    var pressed = 0;
    await tester.pumpWidget(
      _host(
        Row(
          children: <Widget>[
            ToolbarButton(icon: Icons.play_arrow, label: 'Run', showLabel: false, onPressed: () => pressed++),
            ToolbarButton(icon: Icons.filter_alt_outlined, label: 'Filter', active: true, onPressed: () => pressed++),
          ],
        ),
      ),
    );
    expect(find.text('Run'), findsNothing);
    expect(find.byTooltip('Run'), findsOneWidget);
    expect(find.text('Filter'), findsOneWidget);
    await tester.tap(find.byTooltip('Run'));
    await tester.tap(find.text('Filter'));
    expect(pressed, 2);
    expect(tester.getSemantics(find.bySemanticsLabel('Filter')).flagsCollection.isToggled, Tristate.isTrue);
  });

  testWidgets('SettingRow toggles from anywhere on the row', (WidgetTester tester) async {
    var value = false;
    await tester.pumpWidget(
      _host(
        StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) => SettingRow(
            title: 'Offline mode',
            description: 'No network',
            onTap: () => setState(() => value = !value),
            control: HdsSwitch(value: value, onChanged: (bool v) => setState(() => value = v)),
          ),
        ),
        brightness: Brightness.dark,
      ),
    );
    await tester.tap(find.text('No network'));
    await tester.pump();
    expect(value, isTrue);
    expect(tester.widget<HdsSwitch>(find.byType(HdsSwitch)).value, isTrue);
  });

  test('bundled fonts are named for the design_system package', () {
    final theme = buildHdsTheme(Brightness.light);
    expect(theme.textTheme.bodyMedium?.fontFamily, contains(HdsFonts.sans));
  });

  testWidgets('HdsViewTabs is one stop of the Tab key and switches with the arrows', (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    var selected = 0;
    await tester.pumpWidget(
      _host(
        StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) => Column(
            children: <Widget>[
              HdsViewTabs(
                labels: const <String>['Data', 'Profile', 'Schema'],
                counts: const <int?>[7],
                selected: selected,
                onChanged: (int i) => setState(() => selected = i),
              ),
              TextButton(onPressed: () {}, child: const Text('after')),
            ],
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(selected, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pump();
    expect(selected, 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(selected, 0, reason: 'it goes round');
    expect(tester.getSemantics(find.text('Data')).flagsCollection.isSelected, Tristate.isTrue);
    expect(tester.getSemantics(find.text('Schema')).flagsCollection.isSelected, Tristate.isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(Focus.of(tester.element(find.text('after'))).hasFocus, isTrue);
    handle.dispose();
  });

  testWidgets('HdsViewTabs scrolls when its tabs do not fit', (WidgetTester tester) async {
    await tester.pumpWidget(
      _host(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 120,
            child: HdsViewTabs(labels: const <String>['Assets', 'Lineage', 'Quality'], selected: 0, onChanged: (_) {}),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('EmptyState scrolls in a pane that is too short and is centred otherwise', (WidgetTester tester) async {
    Widget pane(double height) => _host(
      Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 220,
          height: height,
          child: EmptyState(
            icon: Icons.info,
            title: 'Nothing here',
            message: 'Open a file to see what is in it.',
            actions: <Widget>[FilledButton(onPressed: () {}, child: const Text('Open'))],
          ),
        ),
      ),
    );
    await tester.pumpWidget(pane(90));
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Open').hitTestable(), findsOneWidget);
    await tester.pumpWidget(pane(600));
    final top = tester.getTopLeft(find.byIcon(Icons.info)).dy;
    final bottom = 600 - tester.getBottomLeft(find.byType(FilledButton)).dy;
    expect(top, closeTo(bottom, 16));
  });

  testWidgets('WorkspaceHeader puts its actions under the title when narrow', (WidgetTester tester) async {
    Widget header(double width) => _host(
      Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: width,
          child: WorkspaceHeader(
            title: 'Orders',
            subtitle: 'orders.parquet',
            icon: Icons.table_chart_outlined,
            actions: <Widget>[OutlinedButton(onPressed: () {}, child: const Text('Export'))],
          ),
        ),
      ),
    );
    await tester.pumpWidget(header(760));
    expect(tester.getTopLeft(find.text('Export')).dy, lessThan(tester.getBottomLeft(find.text('orders.parquet')).dy));
    await tester.pumpWidget(header(400));
    expect(tester.getTopLeft(find.text('Export')).dy, greaterThan(tester.getBottomLeft(find.text('orders.parquet')).dy));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a primary ToolbarButton can be pressed by a screen reader', (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    var pressed = 0;
    await tester.pumpWidget(_host(ToolbarButton(icon: Icons.play_arrow, label: 'Run', primary: true, onPressed: () => pressed++)));
    final node = tester.getSemantics(find.bySemanticsLabel('Run'));
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    tester.semantics.tap(find.semantics.byLabel('Run'));
    expect(pressed, 1);
    handle.dispose();
  });

  testWidgets('KeyHint and HdsDot', (WidgetTester tester) async {
    await tester.pumpWidget(
      _host(
        const Row(
          children: <Widget>[
            KeyHint('Ctrl K'),
            HdsDot(color: Colors.green, semanticsLabel: 'Connected'),
          ],
        ),
      ),
    );
    expect(tester.widget<Text>(find.text('Ctrl K')).style!.fontFamily, HdsFonts.monoFamily);
    expect(find.bySemanticsLabel('Connected'), findsOneWidget);
    expect(tester.getSize(find.byType(HdsDot)), const Size(8, 8));
  });

  testWidgets('a BusyButton can be pressed by a screen reader, but not while busy', (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    var pressed = 0;
    Widget button(bool busy) => _host(BusyButton(label: 'Test', busy: busy, onPressed: () => pressed++));
    await tester.pumpWidget(button(false));
    expect(tester.getSemantics(find.bySemanticsLabel('Test')).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    tester.semantics.tap(find.semantics.byLabel('Test'));
    expect(pressed, 1);
    await tester.pumpWidget(button(true));
    expect(tester.getSemantics(find.bySemanticsLabel('Test, in progress')).getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
    handle.dispose();
  });
  testWidgets('WorkspaceHeader wraps actions that do not fit beside the title', (WidgetTester tester) async {
    for (final (double width, double scale) in <(double, double)>[(700, 1), (1000, 2), (320, 2)]) {
      await tester.binding.setSurfaceSize(Size(width, 600));
      await tester.pumpWidget(
        _host(
          MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: WorkspaceHeader(
                  title: 'Orders',
                  subtitle: 'orders.parquet',
                  actions: <Widget>[
                    for (var i = 0; i < 5; i++) OutlinedButton(onPressed: () {}, child: Text('Export table $i')),
                    ToolbarButton(icon: Icons.add, label: 'An action with a long name for this width', onPressed: () {}),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull, reason: '$width px at $scale');
      expect(tester.getSize(find.text('Orders')).width, greaterThan(50), reason: 'the title keeps some room');
      expect(tester.getTopRight(find.text('Export table 4')).dx, lessThanOrEqualTo(width - HdsSpace.xxl));
    }
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('a chip has a tick the size of its label and keeps its height', (WidgetTester tester) async {
    Widget chips(bool selected) => _host(
      Row(
        children: <Widget>[
          FilterChip(label: const Text('PK'), selected: selected, onSelected: (_) {}),
          InputChip(label: const Text('region'), onDeleted: () {}),
        ],
      ),
    );
    await tester.pumpWidget(chips(false));
    final before = tester.getSize(find.byType(FilterChip));
    expect(before.height, 30);
    await tester.pumpWidget(chips(true));
    await tester.pumpAndSettle();
    final after = tester.getSize(find.byType(FilterChip));
    expect(after.height, before.height);
    expect(after.width - before.width, 16, reason: 'the room of the tick');
    // The button that removes a chip stays wide enough for the pointer.
    final chip = tester.getRect(find.byType(InputChip));
    expect(tester.getTopLeft(find.byIcon(Icons.clear)).dx, greaterThan(tester.getTopRight(find.text('region')).dx));
    expect(chip.right - tester.getTopRight(find.text('region')).dx, greaterThanOrEqualTo(24));
    expect(tester.takeException(), isNull);
  });
}
