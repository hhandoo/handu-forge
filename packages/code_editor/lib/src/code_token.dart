/// What a piece of code is, for its color and for the editing rules.
enum CodeTokenKind {
  keyword,
  string,
  number,
  comment,

  /// A name shown as a function: a built-in, the name after `def` or
  /// `class`, a decorator, a notebook magic.
  function,
  identifier,
  operator,
  whitespace,

  /// Text that is not read as code, such as a shell command in a cell.
  other,
}

/// One piece of a text. The tokens of a text follow each other without gaps.
class CodeToken {
  const CodeToken(this.kind, this.start, this.end, {this.closed = true});

  final CodeTokenKind kind;
  final int start;
  final int end;

  /// False for a string or comment that the end of its line or of the text
  /// cut off.
  final bool closed;

  @override
  String toString() => '${kind.name}[$start,$end)${closed ? '' : ' open'}';
}

/// Splits a text into tokens that cover all of it. It must not throw.
typedef CodeTokenizer = List<CodeToken> Function(String text);

/// The language of an editor: how it indents and what starts a comment.
enum CodeLanguage {
  python(indent: '    ', comment: '#'),

  /// Two spaces, as the SQL formatter writes.
  sql(indent: '  ', comment: '--'),

  /// Text without editing rules, such as Markdown.
  plain(indent: '  ');

  const CodeLanguage({required this.indent, this.comment});

  final String indent;

  /// What makes the rest of a line a comment, or null.
  final String? comment;
}
