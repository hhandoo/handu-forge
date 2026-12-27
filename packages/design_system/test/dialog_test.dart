import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Opens [dialog] and collects what it returned.
Future<List<String?>> _open(WidgetTester tester, Widget dialog, {Size size = const Size(1280, 800)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final results = <String?>[];
  await tester.pumpWidget(
    MaterialApp(
      theme: buildHdsTheme(Brightness.dark),
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => TextButton(
            onPressed: () async => results.add(await showDialog<String>(context: context, builder: (_) => dialog)),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return results;
}

void main() {
  testWidgets('the close button and Esc return null', (WidgetTester tester) async {
    final results = await _open(tester, const HdsDialog(title: 'New project', content: Text('body')));
    expect(tester.getSize(find.byType(Material).last).width, isNonZero);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(results, <String?>[null]);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(results, <String?>[null, null]);
    expect(find.text('body'), findsNothing);
  });

  testWidgets('a dialog that cannot be closed stays open', (WidgetTester tester) async {
    final results = await _open(tester, const HdsDialog(title: 'Moving files', closable: false, content: Text('body')));
    await tester.tap(find.byTooltip('Close'), warnIfMissed: false);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('body'), findsOneWidget);
    expect(results, isEmpty);
  });

  testWidgets('onClose replaces closing', (WidgetTester tester) async {
    var asked = 0;
    await _open(tester, HdsDialog(title: 'Edit', onClose: () => asked++, content: const Text('body')));
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(asked, 1);
    expect(find.text('body'), findsOneWidget);
  });

  testWidgets('long content scrolls in an 800×560 window and the actions stay visible', (WidgetTester tester) async {
    await _open(
      tester,
      size: const Size(800, 560),
      HdsDialog(
        title: 'Long',
        width: 2000,
        content: Column(children: <Widget>[for (var i = 0; i < 60; i++) Text('line $i')]),
        leadingActions: <Widget>[TextButton(onPressed: () {}, child: const Text('Test'))],
        actions: <Widget>[
          OutlinedButton(onPressed: () {}, child: const Text('Cancel')),
          FilledButton(onPressed: () {}, child: const Text('Save')),
        ],
      ),
    );
    expect(tester.takeException(), isNull);
    final card = tester.getRect(find.descendant(of: find.byType(Dialog), matching: find.byType(DecoratedBox)).first);
    expect(card, const Rect.fromLTRB(24, 24, 776, 536));
    expect(find.text('Save').hitTestable(), findsOneWidget);
    expect(find.text('Long').hitTestable(), findsOneWidget);
    expect(find.text('line 59').hitTestable(), findsNothing);
    // In reading order: leading at the left, the main action last.
    expect(tester.getCenter(find.text('Test')).dx, lessThan(tester.getCenter(find.text('Cancel')).dx));
    expect(tester.getCenter(find.text('Cancel')).dx, lessThan(tester.getCenter(find.text('Save')).dx));
    await tester.scrollUntilVisible(find.text('line 59'), 300, scrollable: find.byType(Scrollable).last);
    expect(find.text('line 59').hitTestable(), findsOneWidget);
    expect(find.text('Save').hitTestable(), findsOneWidget);
  });

  testWidgets('it takes its own width and names the route', (WidgetTester tester) async {
    final handle = tester.ensureSemantics();
    await _open(tester, const HdsDialog(title: 'About', width: HdsSize.dialogSm, content: Text('short')));
    expect(tester.getSize(find.descendant(of: find.byType(Dialog), matching: find.byType(DecoratedBox)).first).width, HdsSize.dialogSm);
    expect(find.bySemanticsLabel('About'), findsWidgets);
    handle.dispose();
  });
}
