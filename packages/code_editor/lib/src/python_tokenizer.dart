import 'code_token.dart';

const Set<String> _keywords = <String>{
  'False', 'None', 'True', 'and', 'as', 'assert', 'async', 'await', 'break', 'class', 'continue', 'def', 'del', //
  'elif', 'else', 'except', 'finally', 'for', 'from', 'global', 'if', 'import', 'in', 'is', 'lambda', 'nonlocal',
  'not', 'or', 'pass', 'raise', 'return', 'try', 'while', 'with', 'yield',
};

const Set<String> _builtins = <String>{
  'abs', 'aiter', 'all', 'anext', 'any', 'ascii', 'bin', 'bool', 'breakpoint', 'bytearray', 'bytes', 'callable', //
  'chr', 'classmethod', 'compile', 'complex', 'delattr', 'dict', 'dir', 'divmod', 'enumerate', 'eval', 'exec',
  'filter', 'float', 'format', 'frozenset', 'getattr', 'globals', 'hasattr', 'hash', 'help', 'hex', 'id', 'input',
  'int', 'isinstance', 'issubclass', 'iter', 'len', 'list', 'locals', 'map', 'max', 'memoryview', 'min', 'next',
  'object', 'oct', 'open', 'ord', 'pow', 'print', 'property', 'range', 'repr', 'reversed', 'round', 'set', 'setattr',
  'slice', 'sorted', 'staticmethod', 'str', 'sum', 'super', 'tuple', 'type', 'vars', 'zip', '__import__',
  'ArithmeticError', 'AssertionError', 'AttributeError', 'BaseException', 'BaseExceptionGroup', 'BufferError',
  'ConnectionError', 'EOFError', 'Exception', 'ExceptionGroup', 'FileExistsError', 'FileNotFoundError',
  'FloatingPointError', 'GeneratorExit', 'ImportError', 'IndentationError', 'IndexError', 'InterruptedError',
  'IsADirectoryError', 'KeyError', 'KeyboardInterrupt', 'LookupError', 'MemoryError', 'ModuleNotFoundError',
  'NameError', 'NotADirectoryError', 'NotImplemented', 'NotImplementedError', 'OSError', 'OverflowError',
  'PermissionError', 'ProcessLookupError', 'RecursionError', 'ReferenceError', 'RuntimeError', 'RuntimeWarning',
  'StopAsyncIteration', 'StopIteration', 'SyntaxError', 'SystemError', 'SystemExit', 'TabError', 'TimeoutError',
  'TypeError', 'UnboundLocalError', 'UnicodeDecodeError', 'UnicodeEncodeError', 'UnicodeError', 'UserWarning',
  'ValueError', 'Warning', 'DeprecationWarning', 'FutureWarning', 'ZeroDivisionError',
};

const Set<String> _prefixes = <String>{'r', 'u', 'b', 'f', 't', 'br', 'rb', 'fr', 'rf', 'tr', 'rt'};

/// Magics whose arguments are Python. The arguments of the others are not
/// read as code.
const Set<String> _pythonMagics = <String>{'time', 'timeit', 'capture', 'prun', 'python', 'python3'};

/// f-strings in the braces of f-strings, and so on, are followed this far.
const int _maxNesting = 16;

final RegExp _number = RegExp(
  r'0[xX][0-9a-fA-F_]+|0[oO][0-7_]+|0[bB][01_]+|(?:[0-9][0-9_]*(?:\.[0-9_]*)?|\.[0-9][0-9_]*)(?:[eE][+-]?[0-9][0-9_]*)?[jJ]?',
);
final RegExp _decorator = RegExp(r'@[ \t]*[A-Za-z_\u0080-\uFFFF][\w\u0080-\uFFFF]*(?:\.[A-Za-z_\u0080-\uFFFF][\w\u0080-\uFFFF]*)*');
final RegExp _magic = RegExp(r'%[A-Za-z_]\w*');
final RegExp _cellMagic = RegExp(r'%%[A-Za-z_]\w*');

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
bool _isNameStart(int c) => (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c > 0x7F;
bool _isNamePart(int c) => _isNameStart(c) || _isDigit(c);
bool _isBlank(int c) => c == 0x20 || c == 0x09 || c == 0x0C || c == 0x0D;

/// Whether [word] may stand before the quote of a Python string.
bool isPythonStringPrefix(String word) => word.length <= 2 && _prefixes.contains(word.toLowerCase());

/// Splits a notebook cell or a Python file into tokens for highlighting.
///
/// It knows the magics of a notebook (`%x`, `%%x` in the first line, `!cmd`),
/// the code in the braces of an f-string, and `match`, `case` and `type`
/// where they are keywords. A string without its end stops at the end of its
/// line, a triple-quoted one at the end of the text. After a bracket that is
/// never closed, the next line that is not deeper than its own is read as a
/// new statement. It never throws.
List<CodeToken> tokenizePython(String text) {
  final first = _Python(text);
  final tokens = first.run();
  final open = first.brackets.toSet();
  return open.isEmpty ? tokens : _Python(text, neverClosed: open).run();
}

class _Python {
  _Python(this.s, {this.neverClosed = const <int>{}}) : n = s.length;

  /// Where the brackets are that nothing closes.
  final Set<int> neverClosed;

  /// Where the open brackets outside of strings are.
  final List<int> brackets = <int>[];

  final String s;
  final int n;
  final List<CodeToken> out = <CodeToken>[];
  int i = 0;

  /// Brackets open at [i]; a line inside brackets does not start a statement.
  int depth = 0;
  bool statementStart = true;

  /// The last token that is neither space nor comment, in this statement.
  CodeToken? last;

  /// `match`, `case` or `type` at the start of the statement, as an index in
  /// [out], until the statement shows whether it is a keyword.
  int soft = -1;

  void add(CodeTokenKind kind, int start, {bool closed = true}) {
    if (i <= start) {
      return;
    }
    final token = CodeToken(kind, start, i, closed: closed);
    out.add(token);
    if (kind != CodeTokenKind.whitespace && kind != CodeTokenKind.comment) {
      last = token;
    }
  }

  int at(int index) => index < n ? s.codeUnitAt(index) : -1;

  void toLineEnd() {
    final end = s.indexOf('\n', i);
    i = end < 0 ? n : end;
  }

  List<CodeToken> run() {
    cellMagic();
    while (i < n) {
      code(nesting: 0);
    }
    return out;
  }

  /// `%%name` in the first line that is not blank.
  void cellMagic() {
    while (i < n && (_isBlank(at(i)) || at(i) == 0x0A)) {
      i++;
    }
    final m = _cellMagic.matchAsPrefix(s, i);
    if (m == null) {
      i = 0;
      return;
    }
    add(CodeTokenKind.whitespace, 0);
    final start = i;
    i = m.end;
    add(CodeTokenKind.function, start);
    if (!_pythonMagics.contains(s.substring(start + 2, i))) {
      final rest = i;
      i = n;
      add(CodeTokenKind.other, rest);
    } else {
      // Its options, such as `-n 10`, are not code either way.
      statementStart = false;
    }
  }

  /// Reads one token.
  void code({required int nesting}) {
    final start = i;
    final c = at(i);
    if (c == 0x0A || _isBlank(c)) {
      var newline = false;
      while (i < n && (at(i) == 0x0A || _isBlank(at(i)))) {
        newline = newline || at(i) == 0x0A;
        i++;
      }
      add(CodeTokenKind.whitespace, start);
      if (newline && nesting == 0) {
        if (depth > 0 && leavesBracket()) {
          depth = 0;
          brackets.clear();
        }
        if (depth == 0) {
          newStatement();
        }
      }
      return;
    }
    if (c == 0x23) {
      toLineEnd();
      add(CodeTokenKind.comment, start);
      return;
    }
    if (c == 0x5C && (at(i + 1) == 0x0A || (at(i + 1) == 0x0D && at(i + 2) == 0x0A))) {
      // A line that goes on in the next one.
      i += at(i + 1) == 0x0A ? 2 : 3;
      add(CodeTokenKind.whitespace, start);
      return;
    }
    if (nesting == 0 && command(c, start)) {
      statementStart = false;
      return;
    }
    if (_isNameStart(c)) {
      name(start, nesting);
    } else if (_isDigit(c) || (c == 0x2E && _isDigit(at(i + 1)))) {
      i = _number.matchAsPrefix(s, i)!.end;
      add(CodeTokenKind.number, start);
    } else if (c == 0x22 || c == 0x27) {
      string(start, raw: false, format: false, nesting: nesting);
    } else if ('+-*/%<>=!|&^~:,;.()[]{}@'.contains(String.fromCharCode(c))) {
      i++;
      if (c == 0x28 || c == 0x5B || c == 0x7B) {
        depth++;
        if (nesting == 0) {
          brackets.add(start);
        }
      } else if ((c == 0x29 || c == 0x5D || c == 0x7D) && depth > 0) {
        depth--;
        if (nesting == 0) {
          brackets.removeLast();
        }
      }
      add(CodeTokenKind.operator, start);
      if (nesting == 0 && depth == 0) {
        if (c == 0x3B) {
          newStatement();
          return;
        }
        softKeyword(c);
      }
    } else {
      i++;
      add(CodeTokenKind.other, start);
    }
    statementStart = false;
  }

  /// Whether the line that begins at [i] is outside a bracket that is never
  /// closed: it is not deeper than the line of that bracket.
  bool leavesBracket() {
    if (neverClosed.isEmpty || i >= n) {
      return false;
    }
    final open = brackets.where(neverClosed.contains).firstOrNull;
    if (open == null) {
      return false;
    }
    int column(int offset) {
      final start = offset == 0 ? 0 : s.lastIndexOf('\n', offset - 1) + 1;
      var j = start;
      while (_isBlank(at(j))) {
        j++;
      }
      return j - start;
    }

    return column(i) <= column(open);
  }

  void newStatement() {
    statementStart = true;
    last = null;
    soft = -1;
  }

  /// A decorator, a magic or a shell command, at the start of a statement or
  /// (the last two) after `=`.
  bool command(int c, int start) {
    if (depth > 0) {
      return false;
    }
    if (statementStart && c == 0x40) {
      final m = _decorator.matchAsPrefix(s, i);
      if (m != null) {
        i = m.end;
        add(CodeTokenKind.function, start);
        return true;
      }
    }
    final before = last;
    final assigned = before != null && before.kind == CodeTokenKind.operator && s.substring(before.start, before.end) == '=';
    if (!statementStart && !assigned) {
      return false;
    }
    if (c == 0x21 && at(i + 1) != 0x3D) {
      i++;
      add(CodeTokenKind.function, start);
      final rest = i;
      toLineEnd();
      add(CodeTokenKind.other, rest);
      return true;
    }
    final m = c == 0x25 ? _magic.matchAsPrefix(s, i) : null;
    if (m == null) {
      return false;
    }
    i = m.end;
    add(CodeTokenKind.function, start);
    if (!_pythonMagics.contains(s.substring(start + 1, i))) {
      final rest = i;
      toLineEnd();
      add(CodeTokenKind.other, rest);
    }
    return true;
  }

  void name(int start, int nesting) {
    while (i < n && _isNamePart(at(i))) {
      i++;
    }
    final word = s.substring(start, i);
    final next = at(i);
    if ((next == 0x22 || next == 0x27) && isPythonStringPrefix(word)) {
      final p = word.toLowerCase();
      string(start, raw: p.contains('r'), format: p.contains('f') || p.contains('t'), nesting: nesting);
      return;
    }
    final before = last == null ? '' : s.substring(last!.start, last!.end);
    if (before == '.') {
      add(CodeTokenKind.identifier, start); // an attribute, whatever its name
    } else if (_keywords.contains(word)) {
      add(CodeTokenKind.keyword, start);
    } else if ((before == 'def' || before == 'class') && last!.kind == CodeTokenKind.keyword) {
      add(CodeTokenKind.function, start);
    } else if (nesting == 0 && statementStart && depth == 0 && (word == 'match' || word == 'case' || word == 'type')) {
      soft = startsOperand(word) ? out.length : -1;
      add(word == 'type' && soft < 0 ? CodeTokenKind.function : CodeTokenKind.identifier, start);
    } else {
      add(_builtins.contains(word) && !isArgumentName() ? CodeTokenKind.function : CodeTokenKind.identifier, start);
    }
  }

  /// In a call, `id=1` names an argument, not the built-in.
  bool isArgumentName() {
    if (depth == 0) {
      return false;
    }
    var j = i;
    while (_isBlank(at(j))) {
      j++;
    }
    return at(j) == 0x3D && at(j + 1) != 0x3D;
  }

  /// Whether what follows [i] on the line can be what `match` and `case`
  /// compare, or the name `type` declares.
  bool startsOperand(String word) {
    var j = i;
    while (_isBlank(at(j))) {
      j++;
    }
    final c = at(j);
    if (c < 0 || c == 0x0A) {
      return false;
    }
    if (_isNameStart(c)) {
      return j > i && !s.startsWith(RegExp(r'(?:in|is|and|or|not|if|else)\b'), j);
    }
    return word != 'type' && (_isDigit(c) || '"\'([{-*'.contains(String.fromCharCode(c)));
  }

  /// [c] outside brackets decides about a word that may be a keyword: a colon
  /// for `match` and `case`, an equals sign for `type`.
  void softKeyword(int c) {
    if (soft < 0) {
      return;
    }
    final token = out[soft];
    if (c == (s.startsWith('type', token.start) ? 0x3D : 0x3A)) {
      out[soft] = CodeToken(CodeTokenKind.keyword, token.start, token.end);
      soft = -1;
    }
  }

  /// Reads a string whose prefix begins at [start] and whose quote is at [i].
  void string(int start, {required bool raw, required bool format, required int nesting}) {
    final quote = s[i];
    final triple = s.startsWith(quote * 3, i);
    final end = triple ? quote * 3 : quote;
    i += end.length;
    var from = start;
    while (i < n) {
      final c = at(i);
      if (s.startsWith(end, i)) {
        i += end.length;
        add(CodeTokenKind.string, from);
        return;
      }
      if (c == 0x0A && !triple) {
        break;
      }
      if (c == 0x5C) {
        // Also in a raw string a backslash keeps the quote after it.
        i += at(i + 1) == 0x0D && at(i + 2) == 0x0A ? 3 : 2;
        if (i > n) {
          i = n;
        }
      } else if (format && c == 0x7B && at(i + 1) == 0x7B) {
        i += 2;
      } else if (format && c == 0x7B && nesting < _maxNesting) {
        add(CodeTokenKind.string, from);
        field(triple: triple, nesting: nesting + 1);
        from = i;
      } else {
        i++;
      }
    }
    add(CodeTokenKind.string, from, closed: false);
  }

  /// Reads `{expression!r:format}` in an f-string, from its brace on. In a
  /// string of one line it also ends with the line.
  void field({required bool triple, required int nesting}) {
    final outer = depth;
    final start = i;
    i++;
    add(CodeTokenKind.operator, start);
    depth = 0;
    while (i < n) {
      final c = at(i);
      if (c == 0x0A && !triple) {
        break;
      }
      if (depth == 0 && c == 0x7D) {
        close();
        break;
      }
      if (depth == 0 && c == 0x3A) {
        formatSpec(triple: triple, nesting: nesting);
        break;
      }
      if (_isBlank(c)) {
        // Not further than the line, which may end the string.
        final blank = i;
        while (_isBlank(at(i))) {
          i++;
        }
        add(CodeTokenKind.whitespace, blank);
      } else {
        code(nesting: nesting);
      }
    }
    depth = outer;
  }

  void close() {
    final start = i;
    i++;
    add(CodeTokenKind.operator, start);
  }

  /// Reads `:>10.2f}`, which may hold fields itself.
  void formatSpec({required bool triple, required int nesting}) {
    var from = i;
    while (i < n) {
      final c = at(i);
      if (c == 0x0A && !triple) {
        break;
      }
      if (c == 0x7D) {
        add(CodeTokenKind.string, from);
        close();
        return;
      }
      if (c == 0x7B && nesting < _maxNesting) {
        add(CodeTokenKind.string, from);
        field(triple: triple, nesting: nesting + 1);
        from = i;
      } else {
        i++;
      }
    }
    add(CodeTokenKind.string, from, closed: false);
  }
}
