import 'dart:math' as math;

import 'package:flutter/services.dart';

import 'code_token.dart';
import 'line_index.dart';
import 'python_tokenizer.dart';

const Map<String, String> _closerOf = <String, String>{'(': ')', '[': ']', '{': '}'};
const Set<String> _dedentAfter = <String>{'return', 'raise', 'pass', 'break', 'continue'};

bool _isQuote(String c) => c == '"' || c == "'";
bool _isCloser(String c) => c == ')' || c == ']' || c == '}';
bool _isBlank(String c) => c == ' ' || c == '\t';
final RegExp _wordPart = RegExp(r'[\w\u0080-\uFFFF]');
bool _isWord(String c) => c.isNotEmpty && _wordPart.hasMatch(c);

/// What an edit replaces: the text from [start] to [end] becomes [insert].
typedef _Edit = ({int start, int end, String insert});

/// The result of a typed character: the new text, and the closing characters
/// that were added, which may be typed over.
typedef TypedEdit = ({TextEditingValue value, List<int> closers});

/// How a code editor answers typing and its line commands. Each rule takes a
/// text with its selection and returns the next one, or null where it does
/// not apply.
class EditRules {
  const EditRules(this.language, this.tokenize);

  final CodeLanguage language;

  /// The tokens of a text, to leave strings and comments alone. An empty list
  /// means that nothing is known, and all is read as code.
  final CodeTokenizer tokenize;

  /// One level of indentation: a tab where [text] already indents with tabs.
  String indentOf(String text) => RegExp(r'^\t', multiLine: true).hasMatch(text) ? '\t' : language.indent;

  /// [char] typed into [value]; [closers] are the offsets of closing
  /// characters this editor added. Null: it is inserted as it is.
  TypedEdit? type(TextEditingValue value, String char, {Set<int> closers = const <int>{}}) {
    if (language == CodeLanguage.plain) {
      return null;
    }
    if (char == '\n') {
      final next = newline(value);
      return (value: next, closers: const <int>[]);
    }
    final closer = _closerOf[char];
    final quote = _isQuote(char);
    final sel = value.selection;
    final text = value.text;
    if (!sel.isCollapsed) {
      if (closer == null && !quote) {
        return null;
      }
      return (
        value: _apply(value, <_Edit>[
          (start: sel.start, end: sel.start, insert: char),
          (start: sel.end, end: sel.end, insert: closer ?? char),
        ], select: TextSelection(baseOffset: sel.baseOffset + 1, extentOffset: sel.extentOffset + 1)),
        closers: const <int>[],
      );
    }
    final at = sel.baseOffset;
    final next = at < text.length ? text[at] : '';
    if (next == char && closers.contains(at) && (quote || _isCloser(char))) {
      return (
        value: TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: at + 1),
        ),
        closers: const <int>[],
      );
    }
    if (closer == null && !quote) {
      return null;
    }
    // The end of the text counts as space.
    final free = next.trim().isEmpty || _isCloser(next);
    if (closer != null) {
      return free ? _pair(text, at, char, closer) : null;
    }
    if (free && _emptyQuotesBefore(text, at, char)) {
      return _pair(text, at, char, char * 3);
    }
    if ((!free && !',:;.'.contains(next)) || _inText(text, at)) {
      return null;
    }
    var word = at;
    while (word > 0 && _isWord(text[word - 1])) {
      word--;
    }
    if (word < at && !_isPrefix(text.substring(word, at))) {
      return null;
    }
    return _pair(text, at, char, char);
  }

  /// [open] typed at [at], with [close] behind the cursor.
  TypedEdit _pair(String text, int at, String open, String close) => (
    value: TextEditingValue(
      text: text.replaceRange(at, at, '$open$close'),
      selection: TextSelection.collapsed(offset: at + 1),
    ),
    closers: <int>[for (var i = 1; i <= close.length; i++) at + i],
  );

  bool _isPrefix(String word) => switch (language) {
    CodeLanguage.python => isPythonStringPrefix(word),
    CodeLanguage.sql => const <String>{'e', 'b', 'x', 'n'}.contains(word.toLowerCase()),
    CodeLanguage.plain => false,
  };

  /// Whether the two characters before [at] are an empty Python string, so
  /// that a third quote begins a triple-quoted one.
  bool _emptyQuotesBefore(String text, int at, String quote) {
    if (language != CodeLanguage.python || at < 2 || !text.startsWith(quote * 2, at - 2)) {
      return false;
    }
    final token = _tokenBefore(tokenize(text), at);
    if (token == null) {
      return !text.startsWith(quote, math.max(0, at - 3));
    }
    final body = token.end - token.start - 2;
    return token.kind == CodeTokenKind.string &&
        token.end == at &&
        token.closed &&
        (body == 0 || isPythonStringPrefix(text.substring(token.start, token.start + body)));
  }

  /// The token that ends at [at] or holds the character before it.
  static CodeToken? _tokenBefore(List<CodeToken> tokens, int at) {
    var lo = 0;
    var hi = tokens.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (tokens[mid].end < at) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo < tokens.length && tokens[lo].start < at ? tokens[lo] : null;
  }

  /// Whether [at] is inside a string or a comment.
  bool _inText(String text, int at) => _kindAt(text, at) != null;

  /// [CodeTokenKind.string] or [CodeTokenKind.comment] when [at] is inside
  /// one, else null. It asks what a letter typed there would be, because the
  /// token before it does not tell: after a field of an f-string that is a
  /// brace, and the string goes on.
  CodeTokenKind? _kindAt(String text, int at) {
    final tokens = tokenize('${text.substring(0, at)}x');
    final kind = tokens.isEmpty ? null : tokens.last.kind;
    return kind == CodeTokenKind.string || kind == CodeTokenKind.comment ? kind : null;
  }

  /// A new line that begins where this one does; one level deeper after `:`
  /// or an open bracket, one less after `return` and the like. Between
  /// brackets it opens a line of its own.
  TextEditingValue newline(TextEditingValue value) {
    final sel = value.selection;
    // The text without the selection, which the new line replaces.
    var text = sel.textBefore(value.text) + sel.textAfter(value.text);
    final at = sel.start;
    final lineStart = at == 0 ? 0 : text.lastIndexOf('\n', at - 1) + 1;
    var i = lineStart;
    while (i < at && _isBlank(text[i])) {
      i++;
    }
    final indent = text.substring(lineStart, i);
    TextEditingValue insert(String before, [String after = '']) => TextEditingValue(
      text: text.replaceRange(at, at, '\n$before$after'),
      selection: TextSelection.collapsed(offset: at + 1 + before.length),
    );
    if (_kindAt(text, at) == CodeTokenKind.string) {
      return insert(indent);
    }
    if (i < at) {
      // Spaces between two pieces of code do not indent the second one.
      var rest = at;
      while (rest < text.length && _isBlank(text[rest])) {
        rest++;
      }
      text = text.replaceRange(at, rest, '');
    }
    final code = <CodeToken>[
      for (final t in tokenize(text))
        if (t.end > lineStart && t.start < at && t.kind != CodeTokenKind.whitespace && t.kind != CodeTokenKind.comment) t,
    ];
    final last = code.isEmpty ? '' : text.substring(code.last.start, code.last.end);
    final unit = indentOf(text);
    if (_closerOf.containsKey(last) && code.last.end <= at) {
      final between = code.last.end == at && at < text.length && text[at] == _closerOf[last];
      return between ? insert('$indent$unit', '\n$indent') : insert('$indent$unit');
    }
    if (language != CodeLanguage.python || code.isEmpty) {
      return insert(indent);
    }
    if (last == ':') {
      return insert('$indent$unit');
    }
    if (indent.isNotEmpty &&
        code.first.kind == CodeTokenKind.keyword &&
        _dedentAfter.contains(text.substring(code.first.start, code.first.end)) &&
        !text.substring(lineStart, at).trimRight().endsWith(r'\') &&
        _isComplete(code, text) &&
        _restOfLine(text, at).trim().isEmpty) {
      return insert(indent.substring(0, indent.length - _levelAtEnd(indent)));
    }
    return insert(indent);
  }

  static String _restOfLine(String text, int at) {
    final end = text.indexOf('\n', at);
    return text.substring(at, end < 0 ? text.length : end);
  }

  /// Whether every bracket and string of a line is closed on it.
  static bool _isComplete(List<CodeToken> code, String text) {
    var depth = 0;
    for (final t in code) {
      if (t.kind == CodeTokenKind.operator) {
        final c = text[t.start];
        depth += _closerOf.containsKey(c)
            ? 1
            : _isCloser(c)
            ? -1
            : 0;
      }
    }
    return depth == 0 && code.last.closed;
  }

  /// How many characters of the white space [indent] are its last level.
  int _levelAtEnd(String indent) {
    if (indent.endsWith('\t')) {
      return 1;
    }
    var spaces = 0;
    while (spaces < indent.length && indent[indent.length - 1 - spaces] == ' ') {
      spaces++;
    }
    final unit = language.indent.length;
    return spaces == 0 ? 0 : (spaces - 1) % unit + 1;
  }

  /// Backspace in an empty pair, or in the spaces a line begins with.
  TextEditingValue? backspace(TextEditingValue value) {
    final sel = value.selection;
    final at = sel.baseOffset;
    if (language == CodeLanguage.plain || !sel.isCollapsed || at < 1) {
      return null;
    }
    final text = value.text;
    TextEditingValue cut(int start, int end) => TextEditingValue(
      text: text.replaceRange(start, end, ''),
      selection: TextSelection.collapsed(offset: start),
    );
    final before = text[at - 1];
    final next = at < text.length ? text[at] : '';
    if (_closerOf[before] == next && next.isNotEmpty) {
      return cut(at - 1, at + 1);
    }
    if (_isQuote(before) && before == next) {
      final n = _emptyStringAround(text, at, before);
      if (n > 0) {
        return cut(at - 1, at + n);
      }
    }
    if (before != ' ') {
      return null;
    }
    final lineStart = text.lastIndexOf('\n', at - 1) + 1;
    final indent = text.substring(lineStart, at);
    return indent.trim().isEmpty ? cut(at - _levelAtEnd(indent), at) : null;
  }

  /// How many quotes close the empty string around [at]: one or three, or
  /// none when there is no empty string there.
  int _emptyStringAround(String text, int at, String quote) {
    final tokens = tokenize(text);
    final token = _tokenBefore(tokens, at);
    if (token == null) {
      return tokens.isEmpty ? 1 : 0;
    }
    if (token.kind != CodeTokenKind.string || !token.closed) {
      return 0;
    }
    final triple = quote * 3;
    if (language == CodeLanguage.python && token.end == at + 3 && at >= 3 && text.startsWith('$triple$triple', at - 3)) {
      return 3;
    }
    return token.end == at + 1 && (token.start == at - 1 || _isPrefix(text.substring(token.start, at - 1))) ? 1 : 0;
  }

  /// Tab: spaces up to the next level, or the selected lines one level in.
  TextEditingValue indent(TextEditingValue value) {
    final sel = value.selection;
    final lines = LineIndex(value.text);
    final unit = indentOf(value.text);
    if (sel.isCollapsed) {
      final at = sel.baseOffset;
      final column = at - lines.start(lines.lineOf(at));
      return _apply(value, <_Edit>[(start: at, end: at, insert: unit == '\t' ? unit : ' ' * (unit.length - column % unit.length))]);
    }
    final (first, last) = _selectedLines(lines, sel);
    return _apply(value, <_Edit>[
      for (var l = first; l <= last; l++)
        if (lines.lineText(l).trim().isNotEmpty) (start: lines.start(l), end: lines.start(l), insert: unit),
    ]);
  }

  /// Shift+Tab: the selected lines one level out. Null when none is indented.
  TextEditingValue? unindent(TextEditingValue value) {
    final lines = LineIndex(value.text);
    final (first, last) = _selectedLines(lines, value.selection);
    final edits = <_Edit>[];
    for (var l = first; l <= last; l++) {
      final text = lines.lineText(l);
      final indent = text.substring(0, text.length - text.trimLeft().length);
      final level = _levelAtEnd(indent);
      if (level > 0) {
        final end = lines.start(l) + indent.length;
        edits.add((start: end - level, end: end, insert: ''));
      }
    }
    return edits.isEmpty ? null : _apply(value, edits);
  }

  /// Makes comments of the selected lines, or code again when all are
  /// comments. Null in a language without them.
  TextEditingValue? toggleComment(TextEditingValue value) {
    final mark = language.comment;
    if (mark == null) {
      return null;
    }
    final lines = LineIndex(value.text);
    final (first, last) = _selectedLines(lines, value.selection);
    int blanks(int line) {
      final text = lines.lineText(line);
      return text.length - text.trimLeft().length;
    }

    final filled = <int>[
      for (var l = first; l <= last; l++)
        if (lines.lineText(l).trim().isNotEmpty) l,
    ];
    if (filled.isEmpty) {
      final at = lines.end(first);
      return _apply(value, <_Edit>[(start: at, end: at, insert: '$mark ')]);
    }
    if (filled.every((int l) => lines.lineText(l).startsWith(mark, blanks(l)))) {
      return _apply(value, <_Edit>[
        for (final l in filled)
          (
            start: lines.start(l) + blanks(l),
            end: lines.start(l) + blanks(l) + mark.length + (lines.lineText(l).startsWith('$mark ', blanks(l)) ? 1 : 0),
            insert: '',
          ),
      ]);
    }
    final column = filled.map(blanks).reduce(math.min);
    return _apply(value, <_Edit>[for (final l in filled) (start: lines.start(l) + column, end: lines.start(l) + column, insert: '$mark ')]);
  }

  /// Moves the selected lines above the one before them, or below the one
  /// after. Null at the edge of the text.
  TextEditingValue? moveLines(TextEditingValue value, {required bool up}) {
    final text = value.text;
    final lines = LineIndex(text);
    final (first, last) = _selectedLines(lines, value.selection);
    if (up ? first == 0 : last == lines.count - 1) {
      return null;
    }
    final other = up ? first - 1 : last + 1;
    final moved = text.substring(lines.start(first), lines.end(last));
    final passed = lines.lineText(other);
    final start = lines.start(math.min(first, other));
    final end = lines.end(math.max(last, other));
    final shift = up ? -(passed.length + 1) : passed.length + 1;
    final result = text.replaceRange(start, end, up ? '$moved\n$passed' : '$passed\n$moved');
    int at(int offset) => (offset + shift).clamp(0, result.length);
    return TextEditingValue(
      text: result,
      selection: value.selection.copyWith(baseOffset: at(value.selection.baseOffset), extentOffset: at(value.selection.extentOffset)),
    );
  }

  /// Repeats the selected lines below themselves; the selection goes along.
  TextEditingValue duplicateLines(TextEditingValue value) {
    final lines = LineIndex(value.text);
    final (first, last) = _selectedLines(lines, value.selection);
    final copy = '\n${value.text.substring(lines.start(first), lines.end(last))}';
    final result = value.text.replaceRange(lines.end(last), lines.end(last), copy);
    int at(int offset) => (offset + copy.length).clamp(0, result.length);
    return TextEditingValue(
      text: result,
      selection: value.selection.copyWith(baseOffset: at(value.selection.baseOffset), extentOffset: at(value.selection.extentOffset)),
    );
  }

  /// First and last line of a selection. A line it only touches with its end
  /// is not one of them.
  static (int, int) _selectedLines(LineIndex lines, TextSelection sel) {
    final first = lines.lineOf(sel.start);
    final last = lines.lineOf(sel.end);
    return (first, last > first && lines.start(last) == sel.end ? last - 1 : last);
  }

  /// Makes [edits], which are in order and do not overlap, and takes the
  /// selection along. An insertion at the beginning of a selection becomes
  /// part of it; a cursor goes behind it.
  static TextEditingValue _apply(TextEditingValue value, List<_Edit> edits, {TextSelection? select}) {
    final out = StringBuffer();
    var from = 0;
    for (final e in edits) {
      out
        ..write(value.text.substring(from, e.start))
        ..write(e.insert);
      from = e.end;
    }
    out.write(value.text.substring(from));
    final sel = value.selection;
    int moved(int offset) {
      var shift = 0;
      for (final e in edits) {
        if (e.start > offset || (e.start == offset && !sel.isCollapsed && offset == sel.start)) {
          break;
        }
        shift += e.insert.length - (math.min(e.end, offset) - e.start);
      }
      return offset + shift;
    }

    return TextEditingValue(
      text: out.toString(),
      selection: select ?? sel.copyWith(baseOffset: moved(sel.baseOffset), extentOffset: moved(sel.extentOffset)),
    );
  }
}

/// Applies [EditRules] to what is typed, whatever keyboard layout, dead key
/// or input method it comes from. It leaves alone what an input method is
/// still composing, and every change that is not one typed character or one
/// Backspace, so that pasted text stays as it is.
class CodeInputFormatter extends TextInputFormatter {
  CodeInputFormatter(this.rules);

  EditRules rules;

  int _paused = 0;

  /// Closing characters this editor added, by offset in [_seen].
  Set<int> _closers = <int>{};
  TextEditingValue _seen = TextEditingValue.empty;

  /// Runs [action] with the rules off: undo, redo, and edits that are ready.
  T unchanged<T>(T Function() action) {
    _paused++;
    try {
      return action();
    } finally {
      _paused--;
    }
  }

  /// Drops what is known of a text that is no longer the one on screen.
  void forget() {
    _closers = <int>{};
    _seen = TextEditingValue.empty;
  }

  /// Follows a change of the text or of the cursor, wherever it comes from,
  /// so that only a closing character that is still the added one is typed
  /// over. It is forgotten when the cursor leaves for another line or goes
  /// past it.
  void track(TextEditingValue value) {
    final old = _seen;
    _seen = value;
    if (_closers.isEmpty || value == old) {
      return;
    }
    final a = old.text;
    final b = value.text;
    var head = 0;
    var tail = 0;
    if (a != b) {
      final shorter = math.min(a.length, b.length);
      while (head < shorter && a.codeUnitAt(head) == b.codeUnitAt(head)) {
        head++;
      }
      while (tail < shorter - head && a.codeUnitAt(a.length - 1 - tail) == b.codeUnitAt(b.length - 1 - tail)) {
        tail++;
      }
    }
    final caret = value.selection.isValid && value.selection.isCollapsed ? value.selection.baseOffset : -1;
    _closers = <int>{
      for (final c in _closers)
        if (a == b || c < head) c else if (c >= a.length - tail) c + b.length - a.length,
    }.where((int c) => caret >= 0 && caret <= c && !b.substring(caret, c).contains('\n')).toSet();
  }

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    track(oldValue);
    final result = _format(oldValue, newValue);
    if (result == null) {
      track(newValue);
      return newValue;
    }
    track(result.value);
    _closers.addAll(result.closers);
    return result.value;
  }

  TypedEdit? _format(TextEditingValue oldValue, TextEditingValue newValue) {
    final sel = oldValue.selection;
    if (_paused > 0 || _composing(oldValue) || _composing(newValue) || !sel.isValid || !newValue.selection.isCollapsed) {
      return null;
    }
    final a = oldValue.text;
    final b = newValue.text;
    final at = newValue.selection.baseOffset;
    if (at == sel.start + 1 && b.length == a.length - (sel.end - sel.start) + 1) {
      final char = b[sel.start];
      return b == a.replaceRange(sel.start, sel.end, char) ? rules.type(oldValue, char, closers: _closers) : null;
    }
    if (sel.isCollapsed && at == sel.start - 1 && b.length == a.length - 1 && b == a.replaceRange(at, at + 1, '')) {
      final next = rules.backspace(oldValue);
      return next == null ? null : (value: next, closers: const <int>[]);
    }
    return null;
  }

  static bool _composing(TextEditingValue value) => value.composing.isValid && !value.composing.isCollapsed;
}
