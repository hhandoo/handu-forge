import 'package:code_editor/code_editor.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'marked_text.dart';

void main() {
  /// A controller that went through [states], written as [marked] takes them.
  CodeController through(List<String> states) {
    final c = CodeController(text: marked(states.first).text)..selection = marked(states.first).selection;
    addTearDown(c.dispose);
    for (final s in states.skip(1)) {
      c.value = marked(s);
    }
    return c;
  }

  /// The states that undo goes through, up to the first.
  List<String> undone(CodeController c) {
    final states = <String>[];
    while (c.undo()) {
      states.add(show(c.value));
    }
    return states;
  }

  test('typing is undone by words, a line break by itself', () {
    final c = through(<String>['|', 'a|', 'ab|', 'ab |', 'ab c|', 'ab cd|', 'ab cd\n|', 'ab cd\ne|']);
    expect(undone(c), <String>['ab cd\n|', 'ab cd|', 'ab|', '|']);
    while (c.redo()) {}
    expect(show(c.value), 'ab cd\ne|');
    expect(c.history.canRedo, isFalse);
  });

  test('deletions go together, but not with typing', () {
    final c = through(<String>['abcd|', 'abc|', 'ab|', 'abx|', 'a|bx', 'a|x', 'a|']);
    expect(undone(c), <String>['a|bx', 'ab|', 'abcd|']);
  });

  test('moving the cursor begins a new step', () {
    final c = through(<String>['|', 'a|', '|a', 'a|', 'ab|']);
    expect(undone(c), <String>['a|', '|']);
  });

  test('among equal characters the one at the cursor changed', () {
    final c = through(<String>['a|aa', 'aa|aa', 'aaa|aa']);
    expect(undone(c), <String>['a|aa']);
    c.redo();
    expect(show(c.value), 'aaa|aa');
  });

  test('a new edit ends what could be made again', () {
    final c = through(<String>['|', 'a|', 'a b|'])..undo();
    expect(c.history.canRedo, isTrue);
    c.value = marked('ax|');
    expect(c.redo(), isFalse);
    expect(undone(c), <String>['a|', '|']);
  });

  test('what an input method composes is one step', () {
    final c = through(<String>['x|']);
    TextEditingValue composing(String text) => TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
      composing: TextRange(start: 1, end: text.length),
    );
    for (final s in <String>['xn', 'xni', 'xnih']) {
      c.value = composing(s);
    }
    expect(c.history.canUndo, isFalse);
    c.value = marked('x\u4F60\u597D|');
    expect(undone(c), <String>['x|']);
    // Given up: there is nothing to undo.
    c
      ..value = composing('xa')
      ..value = marked('x|');
    expect(c.history.canUndo, isFalse);
    // The text stays, only the composing ends.
    c
      ..value = composing('xab')
      ..value = marked('xab|');
    expect(undone(c), <String>['x|']);
  });

  test('replacing ranges is one step, and a text set by the program can be undone', () {
    final c = through(<String>['a b a|']);
    c.replaceRanges(const <(TextRange, String)>[(TextRange(start: 0, end: 1), 'xx'), (TextRange(start: 4, end: 5), '')]);
    expect(show(c.value), 'xx b |');
    c.text = 'other';
    expect(undone(c), <String>['xx b |', 'a b a|']);
    c
      ..redo()
      ..redo();
    expect(show(c.value), 'other|');
  });

  test('a surrogate pair is not cut', () {
    final c = through(<String>['|', '\u{1F600}|', '\u{1F600}\u{1F601}|']);
    expect(undone(c), <String>['|']);
    final d = through(<String>['\u{1F600}|', '\u{1F601}|']);
    expect(undone(d), <String>['\u{1F600}|']);
  });

  test('it does not grow without end', () {
    final c = through(<String>['|']);
    for (var i = 0; i < CodeHistory.maxSteps + 50; i++) {
      c.value = marked('${'x\n' * i}|');
    }
    expect(undone(c).length, CodeHistory.maxSteps);
    final big = through(<String>['|']);
    for (var i = 0; i < 6; i++) {
      big.value = marked('${'$i' * 1000000}|');
    }
    expect(undone(big).length, lessThan(4));
  });
}
