import 'package:code_editor/code_editor.dart';

import 'tokenizer.dart';

/// The tokens of [text] for a [CodeController], read with [dialect]'s rules.
/// Pass it as the tokenizer of an editor whose language is SQL.
List<CodeToken> sqlCodeTokens(String text, {SqlDialect dialect = SqlDialect.generic}) => <CodeToken>[
  for (final t in tokenizeSql(text, dialect: dialect)) CodeToken(_kind(t.kind), t.start, t.end, closed: t.closed),
];

CodeTokenKind _kind(SqlTokenKind kind) => switch (kind) {
  SqlTokenKind.keyword => CodeTokenKind.keyword,
  SqlTokenKind.string => CodeTokenKind.string,
  SqlTokenKind.number => CodeTokenKind.number,
  SqlTokenKind.comment => CodeTokenKind.comment,
  SqlTokenKind.function => CodeTokenKind.function,
  SqlTokenKind.identifier || SqlTokenKind.quotedIdentifier => CodeTokenKind.identifier,
  SqlTokenKind.operator => CodeTokenKind.operator,
  SqlTokenKind.whitespace => CodeTokenKind.whitespace,
  SqlTokenKind.other => CodeTokenKind.other,
};

/// The text of a SQL editor, painted with the colors of its dialect.
class SqlEditingController extends CodeController {
  SqlEditingController({super.text, SqlDialect dialect = SqlDialect.generic})
    // A private field cannot be a named initializing formal.
    // ignore: prefer_initializing_formals
    : _dialect = dialect,
      super(language: CodeLanguage.sql, tokenizer: _tokenizer(dialect));

  static CodeTokenizer _tokenizer(SqlDialect dialect) =>
      (String text) => sqlCodeTokens(text, dialect: dialect);

  SqlDialect _dialect;

  /// The dialect whose rules the highlighting follows, so that text the
  /// database runs is never painted as a comment or a string.
  SqlDialect get dialect => _dialect;
  set dialect(SqlDialect d) {
    if (d != _dialect) {
      _dialect = d;
      setLanguage(CodeLanguage.sql, tokenizer: _tokenizer(d));
    }
  }

  /// The selected text, or the whole text when nothing is selected.
  String get selectionOrAll {
    final sel = selection;
    if (sel.isValid && !sel.isCollapsed) {
      return sel.textInside(text);
    }
    return text;
  }
}
