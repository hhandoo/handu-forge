import 'package:design_system/design_system.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'code_history.dart';
import 'code_token.dart';
import 'line_index.dart';
import 'python_tokenizer.dart';

/// How bad a [CodeMark] is.
enum CodeMarkSeverity { error, warning }

/// A place in the text with a problem: a wavy line under it, and a mark
/// beside its line number that shows [message].
@immutable
class CodeMark {
  const CodeMark(this.range, this.message, {this.severity = CodeMarkSeverity.error});

  final TextRange range;
  final String message;
  final CodeMarkSeverity severity;

  Color color(HdsColors c) => severity == CodeMarkSeverity.error ? c.danger : c.warning;

  @override
  bool operator ==(Object other) => other is CodeMark && other.range == range && other.message == message && other.severity == severity;

  @override
  int get hashCode => Object.hash(range, message, severity);
}

/// The text of a code editor, painted with the colors of its language. What
/// find found and problems are painted too. Selection, input methods and
/// accessibility come from Flutter's text field; undo comes from [history].
class CodeController extends TextEditingController {
  CodeController({super.text, CodeLanguage language = CodeLanguage.python, CodeTokenizer? tokenizer})
    // Private fields cannot be named initializing formals.
    // ignore: prefer_initializing_formals
    : _language = language,
      _tokenizer = tokenizer ?? _defaultTokenizer(language);

  /// A longer text is shown without colors, because they are worked out again
  /// after each key.
  static const int maxHighlighted = 200000;

  static CodeTokenizer? _defaultTokenizer(CodeLanguage language) => language == CodeLanguage.python ? tokenizePython : null;

  CodeLanguage _language;
  CodeTokenizer? _tokenizer;
  LineIndex? _lines;
  List<CodeToken>? _tokens;
  List<TextRange> _matches = const <TextRange>[];
  int _currentMatch = -1;
  List<CodeMark> _marks = const <CodeMark>[];

  CodeLanguage get language => _language;

  /// What can be undone in this text.
  final CodeHistory history = CodeHistory();
  bool _replaying = false;

  /// Takes back the last change; false when there is none. [apply] puts the
  /// earlier text in place, if not this controller itself.
  bool undo([void Function(TextEditingValue value)? apply]) => _replay(history.undo(text), apply);

  /// Makes the change again that was undone last.
  bool redo([void Function(TextEditingValue value)? apply]) => _replay(history.redo(text), apply);

  bool _replay(TextEditingValue? next, void Function(TextEditingValue value)? apply) {
    if (next == null) {
      return false;
    }
    _replaying = true;
    try {
      apply == null ? value = next : apply(next);
    } finally {
      _replaying = false;
    }
    return true;
  }

  /// Puts new texts in place of ranges, which are in order and do not
  /// overlap. It is one step of undo; the cursor goes behind the last one.
  void replaceRanges(List<(TextRange, String)> edits) {
    if (edits.isEmpty) {
      return;
    }
    final out = StringBuffer();
    var from = 0;
    for (final (range, replacement) in edits) {
      out
        ..write(text.substring(from, range.start))
        ..write(replacement);
      from = range.end;
    }
    final cursor = out.length;
    out.write(text.substring(from));
    history.seal();
    value = TextEditingValue(
      text: out.toString(),
      selection: TextSelection.collapsed(offset: cursor),
    );
    history.seal();
  }

  /// Changes the language. Only Python has a [tokenizer] of its own; without
  /// one a text has no colors.
  void setLanguage(CodeLanguage language, {CodeTokenizer? tokenizer}) {
    final next = tokenizer ?? _defaultTokenizer(language);
    if (language == _language && next == _tokenizer) {
      return;
    }
    _language = language;
    _tokenizer = next;
    _tokens = null;
    notifyListeners();
  }

  /// The lines of the present text.
  LineIndex get lines {
    final known = _lines;
    return known != null && identical(known.text, text) ? known : _lines = LineIndex(text);
  }

  /// The tokens of the present text; none without a tokenizer or above
  /// [maxHighlighted].
  List<CodeToken> get tokens => _tokens ??= tokensOf(text);

  /// The tokens [text] would have here.
  List<CodeToken> tokensOf(String text) =>
      text.length > maxHighlighted ? const <CodeToken>[] : _tokenizer?.call(text) ?? const <CodeToken>[];

  /// What find found, in order and without overlaps.
  List<TextRange> get matches => _matches;

  /// The index in [matches] of the one find stands on, or -1.
  int get currentMatch => _currentMatch;

  /// Shows [matches] of the present text. A change of the text removes them.
  void setMatches(List<TextRange> matches, {int current = -1}) {
    if (listEquals(matches, _matches) && current == _currentMatch) {
      return;
    }
    _matches = List<TextRange>.unmodifiable(matches);
    _currentMatch = current;
    notifyListeners();
  }

  /// Problems in the present text, by where they start.
  List<CodeMark> get marks => _marks;

  /// Shows problems of the present text. A change of the text removes them:
  /// after it their places may be wrong.
  set marks(List<CodeMark> marks) {
    final sorted = marks.toList()..sort((CodeMark a, CodeMark b) => a.range.start.compareTo(b.range.start));
    if (listEquals(sorted, _marks)) {
      return;
    }
    _marks = List<CodeMark>.unmodifiable(sorted);
    notifyListeners();
  }

  @override
  set value(TextEditingValue next) {
    if (!_replaying) {
      history.record(value, next);
    }
    if (next.text != text) {
      _lines = null;
      _tokens = null;
      _matches = const <TextRange>[];
      _currentMatch = -1;
      _marks = const <CodeMark>[];
    }
    super.value = next;
  }

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    final c = context.hds;
    final base = style ?? const TextStyle();
    final composing = withComposing && value.isComposingRangeValid && !value.composing.isCollapsed ? value.composing : TextRange.empty;
    final parts = tokens;
    if (parts.isEmpty && _matches.isEmpty && _marks.isEmpty && !composing.isValid) {
      return TextSpan(style: base, text: text);
    }

    // Where the look can change inside a token.
    final cuts = <int>{
      if (composing.isValid) ...<int>[composing.start, composing.end],
      for (final m in _matches) ...<int>[m.start, m.end],
      for (final m in _marks) ...<int>[m.range.start, m.range.end],
    }.toList()..sort();
    final spans = <TextSpan>[];
    var from = 0;
    TextStyle? look;
    void piece(int start, TextStyle? next) {
      if (start > from && next != look) {
        spans.add(TextSpan(text: text.substring(from, start), style: look));
        from = start;
      }
      look = next;
    }

    var cut = 0;
    var match = 0;
    TextStyle? overlay(TextStyle? of, int start) {
      while (match < _matches.length && _matches[match].end <= start) {
        match++;
      }
      var s = of;
      if (match < _matches.length && _matches[match].start <= start) {
        s = match == _currentMatch
            ? base.merge(s).copyWith(color: c.onAccentFill, backgroundColor: c.accentFill)
            : base.merge(s).copyWith(backgroundColor: c.accentSoft, decoration: TextDecoration.underline, decorationColor: c.accent);
      }
      CodeMark? worst;
      for (final m in _marks) {
        if (m.range.start > start) {
          break;
        }
        if (start < m.range.end && (worst == null || m.severity.index < worst.severity.index)) {
          worst = m;
        }
      }
      if (worst != null) {
        s = base
            .merge(s)
            .copyWith(decoration: TextDecoration.underline, decorationStyle: TextDecorationStyle.wavy, decorationColor: worst.color(c));
      }
      if (composing.isValid && composing.start <= start && start < composing.end) {
        s = base
            .merge(s)
            .copyWith(
              decoration: TextDecoration.underline,
              decorationStyle: TextDecorationStyle.solid,
              decorationColor: s?.color ?? base.color,
            );
      }
      return s;
    }

    void stretch(int start, int end, TextStyle? of) {
      var at = start;
      while (cut < cuts.length && cuts[cut] <= at) {
        cut++;
      }
      piece(at, overlay(of, at));
      while (cut < cuts.length && cuts[cut] < end) {
        at = cuts[cut++];
        piece(at, overlay(of, at));
      }
    }

    if (parts.isEmpty) {
      stretch(0, text.length, null);
    }
    for (final token in parts) {
      stretch(token.start, token.end, _style(token.kind, base, c));
    }
    if (from < text.length) {
      spans.add(TextSpan(text: text.substring(from), style: look));
    }
    return TextSpan(style: base, children: spans);
  }

  static TextStyle? _style(CodeTokenKind kind, TextStyle base, HdsColors c) => switch (kind) {
    CodeTokenKind.keyword => base.copyWith(color: c.sqlKeyword, fontWeight: FontWeight.w600),
    CodeTokenKind.string => base.copyWith(color: c.sqlString),
    CodeTokenKind.number => base.copyWith(color: c.sqlNumber),
    CodeTokenKind.comment => base.copyWith(color: c.sqlComment, fontStyle: FontStyle.italic),
    CodeTokenKind.function => base.copyWith(color: c.sqlFunction),
    _ => null,
  };
}
