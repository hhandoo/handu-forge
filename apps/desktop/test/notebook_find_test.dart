import 'dart:async';

import 'package:code_editor/code_editor.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/notebooks/notebook_controller.dart';
import 'package:handu_forge/src/notebooks/notebook_find.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';
import 'notebook_test.dart' show code, editing, enabled, key, noticed, openAnalysis, press, pumpNotebooks, tapKey, withNotebook;
import 'prep_test.dart' show settle;

const LogicalKeyboardKey ctrl = LogicalKeyboardKey.control;
const LogicalKeyboardKey shift = LogicalKeyboardKey.shift;

String countShown(WidgetTester tester) => tester.widget<Text>(find.byKey(key('nb-find-count'))).data!;

Future<void> look(WidgetTester tester, String text) async {
  await tester.enterText(find.byKey(key('nb-find-field')), text);
  await settle(tester);
}

/// Lets a search with a regular expression, which is in an isolate, end.
Future<void> searched(WidgetTester tester) async {
  for (var i = 0; i < 200 && countShown(tester) == 'Searching…'; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  await settle(tester);
}

Future<AppScope> opened(WidgetTester tester, FakeEngine engine, {Size size = const Size(1600, 1000)}) async {
  final scope = await pumpNotebooks(tester, engine, size: size);
  await openAnalysis(tester);
  return scope;
}

/// The text find stands on, and the cell it is in.
(String, String)? standing(AppScope scope) {
  for (final c in scope.notebooks.cells) {
    if (c.code.currentMatch >= 0) {
      return (c.id, c.code.matches[c.code.currentMatch].textInside(c.source));
    }
  }
  return null;
}

void main() {
  group('a pattern', () {
    List<String> found(String text, FindPattern p) => <String>[for (final r in findIn(text, p.compile()).ranges) r.textInside(text)];

    test('is text, a whole word or a regular expression, in any case or its own', () {
      const text = 'Sum(sum_a) + sum; caf\u00E9 caf (a+b)';
      expect(found(text, const FindPattern('sum')), <String>['Sum', 'sum', 'sum']);
      expect(found(text, const FindPattern('sum', matchCase: true)), <String>['sum', 'sum']);
      expect(found(text, const FindPattern('sum', wholeWord: true)), <String>['Sum', 'sum']);
      expect(found(text, const FindPattern('caf', wholeWord: true)), hasLength(1), reason: 'a letter with an accent is a letter');
      expect(found(text, const FindPattern('a+b)')), <String>['a+b)']);
      expect(found(text, const FindPattern(r'\(.*?\)', regex: true)), <String>['(sum_a)', '(a+b)']);
      expect(found(text, const FindPattern('x*', regex: true)), isEmpty, reason: 'nothing is not a match');
      expect(found('a-b', const FindPattern(r'a\-b', regex: true)), <String>['a-b'], reason: 'an escape that is not needed');
      expect(found('a\nb', const FindPattern(r'^b$', regex: true)), <String>['b']);
      expect(() => const FindPattern('(', regex: true).compile(), throwsFormatException);
    });

    test('puts groups into a replacement', () {
      List<String> by(String template) =>
          findIn('key=1 x=', const FindPattern(r'(\w+)=(\d)?', regex: true).compile(), template: template).replacements;
      expect(by(r'$2:$1'), <String>['1:key', ':x']);
      expect(by(r'[$&] $$1 $12 $3 $'), <String>[r'[key=1] $1 key2 $3 $', r'[x=] $1 x2 $3 $']);
    });

    test('that takes too long is given up', () async {
      final watch = Stopwatch()..start();
      final slow = RegexSearch(<String>['${'a' * 60}!'], const FindPattern(r'^(a+)+$', regex: true));
      expect(await slow.result, isNull);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      final quick = await RegexSearch(<String>['a1', 'b'], const FindPattern(r'\d', regex: true)).result;
      expect(quick!.map((FoundIn f) => f.ranges.length), <int>[1, 0]);
    });
  });

  testWidgets('Ctrl+F finds in every cell but not in outputs; Escape goes on at the match', (WidgetTester tester) async {
    final scope = await opened(
      tester,
      withNotebook(<NotebookCellDto>[
        const NotebookCellDto(
          id: 'a',
          cellType: 'code',
          source: 'total = 1\nprint(total)',
          outputsJson: '[{"output_type":"stream","name":"stdout","text":"total"}]',
          metadataJson: '{}',
        ),
        code('m', '# The TOTAL', type: 'markdown'),
        code('s', 'SELECT total', type: 'sql'),
      ]),
    );
    // Right after opening, without a click into the notebook.
    await press(tester, LogicalKeyboardKey.keyF, hold: ctrl);
    expect(tester.widget<TextField>(find.byKey(key('nb-find-field'))).focusNode!.hasFocus, isTrue);
    await look(tester, 'total');
    expect(countShown(tester), '1 of 4');
    expect(standing(scope), ('a', 'total'));

    await press(tester, LogicalKeyboardKey.enter);
    await press(tester, LogicalKeyboardKey.f3);
    expect(countShown(tester), '3 of 4');
    expect(standing(scope), ('m', 'TOTAL'));
    expect(find.byKey(key('nb-editor-m')), findsOneWidget, reason: 'a note opens for its match');
    await press(tester, LogicalKeyboardKey.f3);
    await press(tester, LogicalKeyboardKey.f3);
    expect(countShown(tester), '1 of 4', reason: 'it goes round');
    expect(find.byKey(key('nb-editor-m')), findsNothing);
    await press(tester, LogicalKeyboardKey.enter, hold: shift);
    expect(standing(scope), ('s', 'total'));

    await tapKey(tester, 'nb-find-case');
    expect(countShown(tester), '3 of 3');
    await look(tester, 'nowhere');
    expect(countShown(tester), 'No results');
    expect(enabled(tester, 'nb-find-next'), isFalse);
    await look(tester, 'total');
    await press(tester, LogicalKeyboardKey.escape);
    expect(find.byKey(key('nb-find-bar')), findsNothing);
    expect(editing(tester, 's'), isTrue);
    final sql = scope.notebooks.cell('s')!.code;
    expect(sql.selection.textInside(sql.text), 'total');
    expect(scope.notebooks.cells.expand((NbCell c) => c.code.matches), isEmpty);

    // The selection is what is looked for next.
    sql.selection = const TextSelection(baseOffset: 0, extentOffset: 6);
    await press(tester, LogicalKeyboardKey.keyF, hold: ctrl);
    expect(find.descendant(of: find.byKey(key('nb-find-field')), matching: find.text('SELECT')), findsOneWidget);
    expect(countShown(tester), '1 of 1');
    expect(scope.notebooks.dirty, isFalse, reason: 'looking changes nothing');
  });

  testWidgets('the bar fits a small window with larger text', (WidgetTester tester) async {
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await opened(tester, withNotebook(<NotebookCellDto>[code('a', 'x')]), size: const Size(800, 560));
    await press(tester, LogicalKeyboardKey.keyH, hold: ctrl);
    await look(tester, 'x');
    for (final scale in <double>[1, 1.3]) {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'text $scale');
      expect(tester.getSize(find.byKey(key('nb-find-field'))).width, greaterThan(150));
      for (final k in <String>['nb-find-case', 'nb-find-count', 'nb-find-next', 'nb-find-close', 'nb-replace-field', 'nb-replace-all']) {
        expect(find.byKey(key(k)).hitTestable(), findsOneWidget, reason: k);
      }
    }
  });

  testWidgets('what is found follows the text', (WidgetTester tester) async {
    final scope = await opened(tester, withNotebook(<NotebookCellDto>[code('a', 'x x'), code('b', 'x')]));
    await press(tester, LogicalKeyboardKey.keyF, hold: ctrl);
    await look(tester, 'x');
    await press(tester, LogicalKeyboardKey.f3);
    await press(tester, LogicalKeyboardKey.f3);
    expect(countShown(tester), '3 of 3');
    scope.notebooks.setSource('a', 'x x x');
    await settle(tester);
    expect(countShown(tester), '4 of 4');
    scope.notebooks.deleteCell('b');
    await settle(tester);
    expect(countShown(tester), '1 of 3');
    expect(scope.notebooks.cell('a')!.code.matches, hasLength(3));
  });

  testWidgets('a collapsed cell opens for its match and stays open when find closes there', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[
      code('a', 'x = 1'),
      const NotebookCellDto(
        id: 'b',
        cellType: 'code',
        source: 'first\nneedle',
        outputsJson: '[]',
        metadataJson: '{"jupyter":{"source_hidden":true}}',
      ),
    ]);
    final scope = await opened(tester, engine);
    expect(find.byKey(key('nb-editor-b')), findsNothing);
    await press(tester, LogicalKeyboardKey.keyF, hold: ctrl);
    await look(tester, 'needle');
    expect(find.byKey(key('nb-editor-b')), findsOneWidget);
    expect(scope.notebooks.cell('b')!.codeHidden, isTrue);
    await look(tester, 'x');
    expect(find.byKey(key('nb-editor-b')), findsNothing);
    await look(tester, 'needle');
    await tapKey(tester, 'nb-find-close');
    expect(scope.notebooks.cell('b')!.codeHidden, isFalse);
    expect(editing(tester, 'b'), isTrue);
  });

  testWidgets('typing over a match keeps the editor of a collapsed cell and of a note', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[
      code('m', 'a needle', type: 'markdown'),
      const NotebookCellDto(
        id: 'b',
        cellType: 'code',
        source: 'first\nneedle',
        outputsJson: '[]',
        metadataJson: '{"jupyter":{"source_hidden":true}}',
      ),
      code('c', 'needle'),
    ]);
    final scope = await opened(tester, engine);
    await press(tester, LogicalKeyboardKey.keyF, hold: ctrl);
    await look(tester, 'needle');
    for (final id in <String>['m', 'b']) {
      expect(standing(scope)?.$1, id);
      final editor = find.byKey(key('nb-editor-$id'));
      await tester.tap(editor);
      await settle(tester);
      await tester.enterText(editor, 'other');
      await settle(tester);
      expect(standing(scope)?.$1, isNot(id));
      expect(editor, findsOneWidget);
      expect(editing(tester, id), isTrue);
    }
  });

  testWidgets('a regular expression is looked for apart, and what is wrong with it is said', (WidgetTester tester) async {
    final scope = await opened(tester, withNotebook(<NotebookCellDto>[code('a', 'a1 b22\n${'c' * 60}!'), code('b', 'd333')]));
    await press(tester, LogicalKeyboardKey.keyF, hold: ctrl);
    await tapKey(tester, 'nb-find-regex');
    await look(tester, r'[a-z]\d+');
    await searched(tester);
    expect(countShown(tester), '1 of 3');
    await look(tester, '[');
    expect(countShown(tester), startsWith('Not a valid pattern'));
    expect(scope.notebooks.cells.expand((NbCell c) => c.code.matches), isEmpty);
    await look(tester, r'^(c+)+$');
    expect(countShown(tester), 'Searching…');
    await searched(tester);
    expect(countShown(tester), 'This pattern takes too long');
    await look(tester, r'd\d');
    await searched(tester);
    expect(countShown(tester), '1 of 1');

    await press(tester, LogicalKeyboardKey.keyH, hold: ctrl);
    await look(tester, r'([a-z])(\d+)');
    await searched(tester);
    await tester.enterText(find.byKey(key('nb-replace-field')), r'$2$1');
    await settle(tester);
    await tester.tap(find.byKey(key('nb-replace-all')));
    for (var i = 0; i < 100 && scope.notebooks.cell('b')!.source == 'd333'; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await searched(tester);
    expect(scope.notebooks.cell('a')!.source, startsWith('1a 22b\n'));
    expect(scope.notebooks.cell('b')!.source, '333d');
  });

  testWidgets('a cell can be deleted, and find closed, while a search is under way', (WidgetTester tester) async {
    final scope = await opened(tester, withNotebook(<NotebookCellDto>[code('a', 'x1'), code('b', 'x2')]));
    await press(tester, LogicalKeyboardKey.keyF, hold: ctrl);
    await tapKey(tester, 'nb-find-regex');
    await look(tester, r'x\d');
    await searched(tester);
    expect(countShown(tester), '1 of 2');
    scope.notebooks
      ..deleteCell('a')
      ..setSource('b', 'x3');
    await tester.pump();
    expect(countShown(tester), 'Searching…');
    await tester.pump();
    await press(tester, LogicalKeyboardKey.escape);
    expect(tester.takeException(), isNull);
    expect(find.byKey(key('nb-find-bar')), findsNothing);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await settle(tester);
    expect(scope.notebooks.cell('b')!.code.matches, isEmpty);
  });

  testWidgets('replacing: one, then all, one step of undo in each cell', (WidgetTester tester) async {
    final engine = withNotebook(<NotebookCellDto>[
      code('a', 'old old old'),
      for (var i = 0; i < 60; i++) code('c$i', 'line $i'),
      code('z', 'old\nold'),
    ]);
    final scope = await opened(tester, engine);
    final nb = scope.notebooks;
    await press(tester, LogicalKeyboardKey.keyH, hold: ctrl);
    await look(tester, 'old');
    await tester.enterText(find.byKey(key('nb-replace-field')), r'older $1');
    await settle(tester);
    await tapKey(tester, 'nb-replace-one');
    expect(nb.cell('a')!.source, r'older $1 old old', reason: 'the text as it is');
    expect(countShown(tester), '2 of 5', reason: 'the next one, not what was put in');
    await tapKey(tester, 'nb-replace-all');
    expect(nb.cell('a')!.source, r'older $1er $1 older $1 older $1');
    expect(nb.cell('z')!.source, 'older \$1\nolder \$1');
    expect(noticed(scope, 'Replaced 5 matches in 2 cells'), isTrue);

    // The last cell was never built; its text can be undone all the same.
    nb.focusCell('z');
    await settle(tester);
    expect(editing(tester, 'z'), isTrue);
    await press(tester, LogicalKeyboardKey.keyZ, hold: ctrl);
    expect(nb.cell('z')!.source, 'old\nold');
    await settle(tester);
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.cells.last.source, 'old\nold', reason: 'and is saved');
    expect(engine.notebookFiles['notebooks/analysis.ipynb']!.trusted, isTrue);
  });

  testWidgets('nothing is replaced while a cell runs or the code is not trusted', (WidgetTester tester) async {
    bool can(WidgetTester tester) => tester.widget<OutlinedButton>(find.byKey(key('nb-replace-all'))).onPressed != null;
    final engine = withNotebook(<NotebookCellDto>[code('a', 'name = input("x")')], trusted: false);
    final scope = await opened(tester, engine);
    await press(tester, LogicalKeyboardKey.keyH, hold: ctrl);
    await look(tester, 'name');
    expect(countShown(tester), '1 of 1');
    expect(can(tester), isFalse);
    expect(find.byTooltip('Trust this notebook before you replace text in it.'), findsWidgets);
    await scope.notebooks.trust();
    await settle(tester);
    expect(can(tester), isTrue);
    unawaited(scope.notebooks.runCell('a'));
    await settle(tester);
    expect(scope.notebooks.running, isTrue);
    expect(can(tester), isFalse);
    await scope.notebooks.replyInput('y');
    await settle(tester);
    expect(can(tester), isTrue);
  });

  group('a notebook of 2,000 cells', () {
    FakeEngine large() => withNotebook(<NotebookCellDto>[
      for (var i = 0; i < 2000; i++) code('c$i', i % 7 == 0 ? 'def f$i():\n    return $i\n\nf$i()' : 'line_$i = $i'),
    ]);
    int built() => find.byType(CodeEditor, skipOffstage: false).evaluate().length;

    testWidgets('goes to a far match without building the cells before it', (WidgetTester tester) async {
      final scope = await opened(tester, large());
      final few = built();
      expect(few, lessThan(40));
      await press(tester, LogicalKeyboardKey.keyF, hold: ctrl);
      var most = 0;
      await tester.enterText(find.byKey(key('nb-find-field')), 'line_1500 ');
      for (var i = 0; i < 12; i++) {
        await tester.pump();
        most = most > built() ? most : built();
      }
      expect(most, lessThan(80));
      expect(standing(scope)!.$1, 'c1500');
      expect(find.byKey(key('nb-editor-c1500')).hitTestable(), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));

      // Upwards and downwards from there the list goes on.
      final list = find.byKey(key('nb-cells'));
      await tester.drag(list, const Offset(0, 300));
      await settle(tester);
      expect(find.byKey(key('nb-editor-c1497')), findsOneWidget);
      await tester.drag(list, const Offset(0, -900));
      await settle(tester);
      expect(find.byKey(key('nb-editor-c1510')), findsOneWidget);
    });

    testWidgets('ends at its last cell, and goes back to the first', (WidgetTester tester) async {
      final scope = await opened(tester, large());
      final list = tester.getRect(find.byKey(key('nb-cells')));
      scope.notebooks.focusCell('c1999');
      await settle(tester);
      expect(editing(tester, 'c1999'), isTrue);
      final last = tester.getRect(find.byKey(key('nb-cell-c1999')));
      expect(last.bottom, moreOrLessEquals(list.bottom - 12, epsilon: 13), reason: 'no empty space below');
      await tester.drag(find.byKey(key('nb-cells')), const Offset(0, -400));
      await settle(tester);
      expect(tester.getRect(find.byKey(key('nb-cell-c1999'))).bottom, moreOrLessEquals(last.bottom, epsilon: 1));

      // Moved, deleted and added around the place where the list starts.
      for (final step in <VoidCallback>[
        () => scope.notebooks.moveCell('c1999', -1),
        () => scope.notebooks.deleteCell('c1995'),
        () => scope.notebooks.addCell('code', after: 'c1996'),
      ]) {
        step();
        await settle(tester);
        expect(tester.takeException(), isNull);
      }
      scope.notebooks.focusCell('c0');
      await settle(tester);
      expect(editing(tester, 'c0'), isTrue);
      expect(tester.getRect(find.byKey(key('nb-cell-c0'))).top, moreOrLessEquals(list.top + 12, epsilon: 1));
    });

    testWidgets('typing in it rebuilds only the cell', (WidgetTester tester) async {
      final scope = await opened(tester, large());
      await tester.tap(find.byKey(key('nb-editor-c0')));
      await settle(tester);
      scope.notebooks.setSource('c1', 'dirty already');
      await tester.pump();
      final before = tester.widget<CodeEditor>(find.descendant(of: find.byKey(key('nb-editor-c1')), matching: find.byType(CodeEditor)));
      final own = tester.widget<CodeEditor>(find.descendant(of: find.byKey(key('nb-editor-c0')), matching: find.byType(CodeEditor)));
      await tester.enterText(find.byKey(key('nb-editor-c0')), 'typed text');
      await tester.pump();
      expect(
        tester.widget<CodeEditor>(find.descendant(of: find.byKey(key('nb-editor-c1')), matching: find.byType(CodeEditor))),
        same(before),
      );
      expect(
        tester.widget<CodeEditor>(find.descendant(of: find.byKey(key('nb-editor-c0')), matching: find.byType(CodeEditor))),
        isNot(same(own)),
      );
      await settle(tester);
    });
  });
}
