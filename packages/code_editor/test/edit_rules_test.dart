import 'package:code_editor/code_editor.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'marked_text.dart';

const EditRules python = EditRules(CodeLanguage.python, tokenizePython);

/// The text after [change], or null where the rule does not apply.
String? after(String before, TextEditingValue? Function(TextEditingValue) change) {
  final next = change(marked(before));
  return next == null ? null : show(next);
}

/// Types into a text as the keyboard does, through the formatter.
class Typist {
  Typist(String s, [EditRules rules = python]) : value = marked(s), formatter = CodeInputFormatter(rules);

  final CodeInputFormatter formatter;
  TextEditingValue value;

  void type(String s) {
    for (final char in s.split('')) {
      final sel = value.selection;
      set(
        TextEditingValue(
          text: value.text.replaceRange(sel.start, sel.end, char),
          selection: TextSelection.collapsed(offset: sel.start + 1),
        ),
      );
    }
  }

  void backspace() {
    final at = value.selection.baseOffset;
    set(
      TextEditingValue(
        text: value.text.replaceRange(at - 1, at, ''),
        selection: TextSelection.collapsed(offset: at - 1),
      ),
    );
  }

  void set(TextEditingValue next) => value = formatter.formatEditUpdate(value, next);

  void moveTo(int offset) {
    value = value.copyWith(selection: TextSelection.collapsed(offset: offset));
    formatter.track(value);
  }

  String get shown => show(value);
}

String typed(String before, String s, [EditRules rules = python]) => (Typist(before, rules)..type(s)).shown;

void main() {
  group('new line', () {
    for (final (name, before, expected) in <(String, String, String)>[
      ('keeps the indentation', '    x = 1|', '    x = 1\n    |'),
      ('goes one level in after a colon', 'if x:|', 'if x:\n    |'),
      ('also with a comment behind it', 'if x:  # why|', 'if x:  # why\n    |'),
      ('not after a colon in a string', "x = 'a:'|", "x = 'a:'\n|"),
      ('not after a colon in a comment', 'x = 1  # note:|', 'x = 1  # note:\n|'),
      ('opens a line of its own between brackets', '  f(|)', '  f(\n      |\n  )'),
      ('goes one level in after an open bracket', 'f(|', 'f(\n    |'),
      ('keeps the indentation in a triple-quoted string', '  """a:|\n"""', '  """a:\n  |\n"""'),
      ('goes one level out after return', 'def f():\n    return 1|', 'def f():\n    return 1\n|'),
      ('and after pass', '        pass|\n', '        pass\n    |\n'),
      ('not when return goes on', '    return (1,|', '    return (1,\n    |'),
      ('not when return goes on after a backslash', '    return 1 + \\|', '    return 1 + \\\n    |'),
      ('nor when there is code behind the cursor', '    return |1', '    return \n    |1'),
      ('not for a name that begins like one', '    passed = 1|', '    passed = 1\n    |'),
      ('replaces a selection', '  a|bc|', '  a\n  |'),
      ('uses tabs where the text does', '\tif x:|', '\tif x:\n\t\t|'),
      ('copies no more than what is before the cursor', '  |  x', '  \n  |  x'),
    ]) {
      test(name, () => expect(typed(before, '\n'), expected));
    }

    test('SQL keeps the indentation and opens brackets by two', () {
      List<CodeToken> brackets(String text) => <CodeToken>[
        for (var i = 0; i < text.length; i++)
          CodeToken('()'.contains(text[i]) ? CodeTokenKind.operator : CodeTokenKind.identifier, i, i + 1),
      ];
      final sql = EditRules(CodeLanguage.sql, brackets);
      expect(typed('  x:|', '\n', sql), '  x:\n  |');
      expect(typed('IN (|)', '\n', sql), 'IN (\n  |\n)');
    });
  });

  group('pairs', () {
    test('an opening bracket brings its closing one, unless a word follows', () {
      expect(typed('f|', '('), 'f(|)');
      expect(typed('f(|)', '['), 'f([|])');
      expect(typed('|name', '('), '(|name');
    });

    test('quotes come in pairs outside strings, comments and words', () {
      expect(typed('x = |', "'"), "x = '|'");
      expect(typed('f(|)', '"'), 'f("|")');
      expect(typed('don|', "'"), "don'|");
      expect(typed('|name', "'"), "'|name");
      expect(typed('"it|"', "'"), "\"it'|\"");
      expect(typed('# so |', "'"), "# so '|");
      expect(typed('x = f|', "'"), "x = f'|'");
      expect(typed('x = Rb|', '"'), 'x = Rb"|"');
      expect(typed('f"{|}"', "'"), "f\"{'|'}\"", reason: 'the braces hold code');
    });

    test('the text after a field of an f-string is still in the string', () {
      expect(typed('f"{x}|', '"'), 'f"{x}"|');
      expect(typed('f"{x}| b"', "'"), "f\"{x}'| b\"");
      expect(typed('    return f"""{x}|', '\n'), '    return f"""{x}\n    |', reason: 'the statement goes on');
      expect(typed('f"{x}"|', ' + "'), 'f"{x}" + "|"');
    });

    test('the third quote makes a triple-quoted string', () {
      expect(typed('|', '"""'), '"""|"""');
      expect(typed('x = f|', "'''"), "x = f'''|'''");
      expect(typed('|', '"""doc"""'), '"""doc"""|');
      expect(typed('|', "''"), "''|");
    });

    test('a closing character is typed over only when the editor added it', () {
      expect(typed('f|', '(x)'), 'f(x)|');
      expect(typed('f(x|)', ')'), 'f(x)|)');
      expect(typed('|', "'a'"), "'a'|");
      expect(typed("'a|'", "'"), "'a'|'");
      expect(typed('|', '([{x}])'), '([{x}])|');
    });

    test('it is forgotten when the cursor leaves the line or passes it', () {
      final t = Typist('a\nf|')..type('(');
      t.moveTo(0);
      t.moveTo(4);
      t.type(')');
      expect(t.shown, 'a\nf()|)');
      final u = Typist('f|')..type('(');
      u.moveTo(3);
      u.moveTo(2);
      u.type(')');
      expect(u.shown, 'f()|)');
    });

    test('a bracket or quote around a selection', () {
      expect(typed('a |b c| d', '('), 'a (|b c|) d');
      expect(typed('|name|', '"'), '"|name|"');
      final back = Typist('|')..value = const TextEditingValue(text: 'ab', selection: TextSelection(baseOffset: 2, extentOffset: 0));
      back.type('[');
      expect(back.value.text, '[ab]');
      expect(back.value.selection, const TextSelection(baseOffset: 3, extentOffset: 1));
      expect(typed('|ab|', 'x'), 'x|');
    });
  });

  test('Enter in front of a space does not indent what follows by it', () {
    expect(typed('if x:| y', '\n'), 'if x:\n    |y');
    expect(typed('a = 1;|  b = 2', '\n'), 'a = 1;\n|b = 2');
    expect(typed('  |  x', '\n'), '  \n  |  x', reason: 'in the indentation nothing is lost');
    expect(typed("'a| b'", '\n'), "'a\n| b'", reason: 'nor in a string');
  });

  group('Backspace', () {
    String erased(String before) => (Typist(before)..backspace()).shown;

    test('deletes an empty pair', () {
      expect(erased('f(|)'), 'f|');
      expect(erased("x = '|'"), 'x = |');
      expect(erased("f'|'"), 'f|');
      expect(erased('"""|"""'), '""|');
      expect(erased('(|]'), '|]');
      expect(erased("'a'|'b'"), "'a|'b'", reason: 'two strings, not an empty one');
    });

    test('deletes the indentation by levels', () {
      expect(erased('        |x'), '    |x');
      expect(erased('      |'), '    |');
      expect(erased('\t\t|x'), '\t|x');
      expect(erased('x    |'), 'x   |');
    });
  });

  group('what is not typed stays exact', () {
    test('a paste, and a deletion with Delete', () {
      final t = Typist('x = |');
      t.set(marked("x = ('a':|"));
      expect(t.shown, "x = ('a':|");
      final u = Typist('|(\n)');
      u.set(marked('|\n)'));
      expect(u.shown, '|\n)');
    });

    test('what an input method composes', () {
      final t = Typist('x = |');
      const composing = TextEditingValue(
        text: "x = '",
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 4, end: 5),
      );
      t.set(composing);
      expect(t.value, composing);
      t.set(composing.copyWith(composing: TextRange.empty));
      expect(t.shown, "x = '|", reason: 'nor what it hands over');
      t.type('(');
      expect(t.shown, "x = '(|)", reason: 'typing goes on as before');
    });

    test('undo and redo', () {
      final t = Typist('f|');
      t.formatter.unchanged(() => t.type('('));
      expect(t.shown, 'f(|');
    });

    test('text without a language', () {
      const plain = EditRules(CodeLanguage.plain, tokenizePython);
      expect(typed('  it|', "'(\n", plain), "  it'(\n|");
      expect((Typist('    |', plain)..backspace()).shown, '   |');
    });
  });

  group('lines', () {
    test('Tab goes to the next level, or indents the selected lines', () {
      expect(after('ab|', python.indent), 'ab  |');
      expect(after('|', python.indent), '    |');
      expect(after('\tx|', python.indent), '\tx\t|');
      expect(after('a\n|b\n\nc|\nd', python.indent), 'a\n|    b\n\n    c|\nd');
      expect(after('a|\nb\n|c', python.indent), '    a|\n    b\n|c', reason: 'the last line is only touched');
    });

    test('Shift+Tab takes one level', () {
      expect(after('      x|', python.unindent), '    x|');
      expect(after('  |  x', python.unindent), '|x');
      expect(after('|    a\n\tb\nc|', python.unindent), '|a\nb\nc|');
      expect(after('x|', python.unindent), isNull);
    });

    test('comments go in at the smallest indentation and out again', () {
      const before = '|  if x:\n\n      y()|';
      const commented = '|  # if x:\n\n  #     y()|';
      expect(after(before, python.toggleComment), commented);
      expect(after(commented, python.toggleComment), before);
      expect(after('x|', python.toggleComment), '# x|');
      expect(after('#x|', python.toggleComment), 'x|');
      expect(after('|', python.toggleComment), '# |');
      expect(after('|# a\nb|', python.toggleComment), '|# # a\n# b|', reason: 'not all were comments');
      const sql = EditRules(CodeLanguage.sql, tokenizePython);
      expect(after('SELECT 1|', sql.toggleComment), '-- SELECT 1|');
      expect(after('x|', const EditRules(CodeLanguage.plain, tokenizePython).toggleComment), isNull);
    });

    test('lines move past their neighbor, also at the end of the text', () {
      String? up(String s) => after(s, (TextEditingValue v) => python.moveLines(v, up: true));
      String? down(String s) => after(s, (TextEditingValue v) => python.moveLines(v, up: false));
      expect(up('a\nb\n|c'), 'a\n|c\nb');
      expect(down('|a\nb|\nc\n'), 'c\n|a\nb|\n');
      expect(down('a|\nb'), 'b\na|');
      expect(down('|a\n|b'), 'b\n|a|', reason: 'the text has no line break after it');
      expect(up('a|\nb'), isNull);
      expect(down('a\nb|'), isNull);
    });

    test('lines are repeated below', () {
      expect(after('a\nb|c', python.duplicateLines), 'a\nbc\nb|c');
      expect(after('|a\nb|\nc', python.duplicateLines), 'a\nb\n|a\nb|\nc');
      expect(after('|a\n|b', python.duplicateLines), 'a\n|a\n|b');
    });
  });
}
