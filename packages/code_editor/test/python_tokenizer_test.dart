import 'dart:math';

import 'package:code_editor/code_editor.dart';
import 'package:flutter_test/flutter_test.dart';

/// The pieces of [text] that are of [kind].
List<String> of(CodeTokenKind kind, String text) => <String>[
  for (final t in tokenizePython(text))
    if (t.kind == kind) text.substring(t.start, t.end),
];

List<String> keywords(String text) => of(CodeTokenKind.keyword, text);
List<String> strings(String text) => of(CodeTokenKind.string, text);
List<String> functions(String text) => of(CodeTokenKind.function, text);

void expectWhole(String text) {
  var at = 0;
  for (final t in tokenizePython(text)) {
    expect(t.start, at, reason: text);
    expect(t.end, greaterThan(t.start), reason: text);
    at = t.end;
  }
  expect(at, text.length, reason: text);
}

void main() {
  test('keywords, names, numbers and comments', () {
    const text = 'def area(r):  # circle\n    return 3.14 * r ** 2 if r is not None else 0x1F\n';
    expect(keywords(text), <String>['def', 'return', 'if', 'is', 'not', 'None', 'else']);
    expect(functions(text), <String>['area']);
    expect(of(CodeTokenKind.number, text), <String>['3.14', '2', '0x1F']);
    expect(of(CodeTokenKind.comment, text), <String>['# circle']);
    expect(of(CodeTokenKind.number, '1_000 1e-3 .5 5. 2j 0b10 0o7 1E+5'), <String>[
      '1_000',
      '1e-3',
      '.5',
      '5.',
      '2j',
      '0b10',
      '0o7',
      '1E+5',
    ]);
  });

  test('built-ins, but not attributes or argument names of the same name', () {
    expect(functions('print(len(x))'), <String>['print', 'len']);
    expect(functions('df.filter(id=1, type = 2)\nf(id==1)'), <String>['id']);
    expect(functions('class Load(Exception): pass'), <String>['Load', 'Exception']);
  });

  test('strings with prefixes, escapes and three quotes', () {
    expect(strings(r'''a = 'it\'s' + rb"\" + "x"'''), <String>[r"'it\'s'", r'''rb"\" + "''', '"'], reason: r'\" does not end a raw string');
    expect(strings('x = """a\n"b" \n""" + y'), <String>['"""a\n"b" \n"""']);
    expect(strings('bar"x"'), <String>['"x"'], reason: 'a name is not a prefix');
    expect(strings("'' + u''"), <String>["''", "u''"]);
  });

  test('a string without its end stops at its line, a triple-quoted one at the end of the text', () {
    final one = tokenizePython("x = 'abc\ny = 1");
    expect(strings("x = 'abc\ny = 1"), <String>["'abc"]);
    expect(one.firstWhere((CodeToken t) => t.kind == CodeTokenKind.string).closed, isFalse);
    expect(strings("x = '''abc\ny = 1"), <String>["'''abc\ny = 1"]);
    expect(strings("x = 'a\\\nb'"), <String>["'a\\\nb'"], reason: 'a backslash carries it on');
  });

  test('the braces of an f-string hold code', () {
    const text = 'f"a {{b}} {len(x)!r:>{w}.2f} c"';
    expect(strings(text), <String>['f"a {{b}} ', ':>', '.2f', ' c"']);
    expect(functions(text), <String>['len']);
    expect(strings('''f"{d["k"]}"'''), <String>['f"', '"k"', '"']);
    expect(strings('"{len}"'), <String>['"{len}"'], reason: 'a plain string has no fields');
    // While it is typed, it ends with its line.
    const open = 'f"{x\ny = 1';
    expect(of(CodeTokenKind.number, open), <String>['1']);
  });

  test('match, case and type are keywords only where they are used as such', () {
    expect(keywords('match x:\n  case [1, y] if y:\n    pass\n  case _: pass'), <String>['match', 'case', 'if', 'pass', 'case', 'pass']);
    expect(keywords('type Row = dict'), <String>['type']);
    expect(keywords('type Row[T] = dict'), <String>['type']);
    expect(keywords('match = 1\ncase(2)\nmatch.group(1)\nx.match(y)\ntype(x)\nmatch: int = 3\nmatch in y'), <String>['in']);
  });

  test('decorators', () {
    expect(functions('@app.route("/")\ndef f(): pass'), <String>['@app.route', 'f']);
    expect(functions('a @ b\n(c\n@d)'), isEmpty, reason: 'the matrix product');
  });

  test('magics and shell commands of a notebook', () {
    expect(functions('%matplotlib inline\nx = %timeit len(y)\n!ls -l *.csv\nfiles = !ls'), <String>[
      '%matplotlib',
      '%timeit',
      'len',
      '!',
      '!',
    ]);
    expect(of(CodeTokenKind.other, "%cd it's\nx = 1"), <String>[" it's"]);
    expect(functions('a = b % c\n(a\n%b)\na != b'), isEmpty, reason: 'operators');
    // A cell magic: the rest of the cell is another language, or Python.
    expect(of(CodeTokenKind.other, "\n%%bash\necho 'x"), <String>["\necho 'x"]);
    expect(keywords('%%time\nimport os'), <String>['import']);
    expect(functions('x = 1\n%%bash'), isEmpty, reason: 'only first in a cell');
  });

  test('code after a bracket that is never closed is read again', () {
    expect(functions('x = foo(1,\n\n@cache\ndef f():\n  pass\n%time y'), containsAll(<String>['@cache', 'f', '%time']));
    expect(functions('if a:\n    foo(b,\n        %c)\n    bar(\n    @dec'), <String>['@dec']);
    expect(of(CodeTokenKind.other, 'foo(\n!ls (x\n'), <String>['ls (x']);
    expect(functions('foo(\n  %b'), isEmpty, reason: 'deeper than the bracket: still inside');
    expect(functions('foo(\n%b)\n@c'), <String>['@c'], reason: 'a closed one holds its lines');
  });

  test('the tokens cover any text without gaps, and it never throws', () {
    for (final text in <String>[
      '',
      '\n',
      r'\',
      "f'{",
      "f'{x:",
      "f'''{x:{",
      '"',
      '%%',
      '@',
      "'\\",
      '#',
      'é = "\u{1F600}"',
      '\r\nif x:\r\n\ty',
      r'$ ? `',
      ')]}{',
    ]) {
      expectWhole(text);
    }
    expectWhole("f'{" * 20000);
    const alphabet = <String>[
      'f"',
      "'",
      '"""',
      '{',
      '}',
      '(',
      ')',
      '\n',
      '\\',
      ' ',
      'x',
      'match ',
      ':',
      '=',
      '%',
      '!',
      '#',
      '1',
      'rb',
      '@',
      '\u{1F600}',
    ];
    final random = Random(7);
    for (var i = 0; i < 3000; i++) {
      expectWhole(List<String>.generate(random.nextInt(24), (_) => alphabet[random.nextInt(alphabet.length)]).join());
    }
  });

  test('many open brackets are not looked through again for each line', () {
    final text = '${'[' * 50000}${'\n x' * 20000}';
    final watch = Stopwatch()..start();
    expect(tokenizePython(text).last.end, text.length);
    expect(watch.elapsedMilliseconds, lessThan(2000));
  });
}
