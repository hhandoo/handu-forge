import 'dart:async';
import 'dart:isolate';
import 'dart:math';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'notebook_controller.dart';
import 'notebook_text.dart' show grouped;

/// What to look for.
@immutable
class FindPattern {
  const FindPattern(this.text, {this.matchCase = false, this.wholeWord = false, this.regex = false});

  final String text;
  final bool matchCase;
  final bool wholeWord;

  /// [text] is a regular expression and not the text itself.
  final bool regex;

  /// Throws a [FormatException] when [text] is not a regular expression.
  RegExp compile() {
    final source = regex ? '(?:$text)' : RegExp.escape(text);
    RegExp make({required bool unicode}) {
      final letter = unicode ? r'[\p{L}\p{N}_]' : r'\w';
      return RegExp(wholeWord ? '(?<!$letter)$source(?!$letter)' : source, caseSensitive: matchCase, multiLine: true, unicode: unicode);
    }

    if (regex) {
      // Alone, so that an error names what was typed.
      RegExp(text, multiLine: true);
    }
    try {
      return make(unicode: true);
    } on FormatException {
      // Unicode mode refuses escapes that are not needed, such as "\-".
      return make(unicode: false);
    }
  }

  @override
  bool operator ==(Object other) =>
      other is FindPattern && other.text == text && other.matchCase == matchCase && other.wholeWord == wholeWord && other.regex == regex;

  @override
  int get hashCode => Object.hash(text, matchCase, wholeWord, regex);
}

/// Matches in one text, in order; [replacements] when they were asked for.
/// Matches of nothing, as of `x*`, are left out.
typedef FoundIn = ({List<TextRange> ranges, List<String> replacements});

/// Looks for [pattern] in [text]. In [template], `$1` to `$99` stand for the
/// groups, `$&` for the match and `$$` for a dollar sign.
FoundIn findIn(String text, RegExp pattern, {String? template}) {
  final ranges = <TextRange>[];
  final replacements = <String>[];
  for (final m in pattern.allMatches(text)) {
    if (m.end > m.start) {
      ranges.add(TextRange(start: m.start, end: m.end));
      if (template != null) {
        replacements.add(_expand(template, m));
      }
    }
  }
  return (ranges: ranges, replacements: replacements);
}

final RegExp _references = RegExp(r'\$(?:(\$)|(&)|(\d{1,2}))');

String _expand(String template, Match m) => template.replaceAllMapped(_references, (Match r) {
  if (r.group(1) != null) {
    return r'$';
  }
  if (r.group(2) != null) {
    return m.group(0)!;
  }
  final digits = r.group(3)!;
  final n = int.parse(digits);
  if (n >= 1 && n <= m.groupCount) {
    return m.group(n) ?? '';
  }
  // "$12" with one group is that group and a 2.
  final first = int.parse(digits[0]);
  return digits.length == 2 && first >= 1 && first <= m.groupCount ? '${m.group(first) ?? ''}${digits[1]}' : r.group(0)!;
});

/// A search with a regular expression the person wrote. Such a search can
/// take forever and cannot be stopped from inside, so it runs in an isolate
/// of its own that is killed after [limit].
class RegexSearch {
  RegexSearch(this.texts, this.pattern, {this.template, this.limit = const Duration(seconds: 1)}) {
    unawaited(_run());
  }

  final List<String> texts;
  final FindPattern pattern;
  final String? template;
  final Duration limit;

  final Completer<List<FoundIn>?> _result = Completer<List<FoundIn>?>();
  final ReceivePort _port = ReceivePort();
  Isolate? _isolate;
  Timer? _timer;

  /// What was found in each text; null when it took too long or was stopped.
  Future<List<FoundIn>?> get result => _result.future;

  Future<void> _run() async {
    _port.listen((Object? message) => _end(message is List<FoundIn> ? message : null));
    try {
      final isolate = await Isolate.spawn(_work, (_port.sendPort, texts, pattern, template), onExit: _port.sendPort);
      _isolate = isolate;
      if (_result.isCompleted) {
        isolate.kill(priority: Isolate.immediate);
      } else {
        _timer = Timer(limit, stop);
      }
    } catch (_) {
      _end(null);
    }
  }

  static void _work((SendPort, List<String>, FindPattern, String?) job) {
    final (SendPort port, List<String> texts, FindPattern pattern, String? template) = job;
    final regex = pattern.compile();
    Isolate.exit(port, <FoundIn>[for (final t in texts) findIn(t, regex, template: template)]);
  }

  void stop() => _end(null);

  void _end(List<FoundIn>? found) {
    if (!_result.isCompleted) {
      _timer?.cancel();
      _isolate?.kill(priority: Isolate.immediate);
      _port.close();
      _result.complete(found);
    }
  }
}

/// A place find found.
typedef FindMatch = ({NbCell cell, TextRange range});

/// Find and replace in the text of the notebook's cells, never in outputs.
class NotebookFind extends ChangeNotifier {
  NotebookFind(this.notebook) {
    query.addListener(_onQuery);
    notebook.textRevision.addListener(_onText);
  }

  final NotebookController notebook;
  final TextEditingController query = TextEditingController();
  final TextEditingController replacement = TextEditingController();
  final FocusNode queryFocus = FocusNode(debugLabel: 'find');

  /// The view of the cells: brings a match into sight.
  void Function(FindMatch match)? onReveal;

  /// Matches painted in one cell; the rest are found but not marked.
  static const int maxPainted = 2000;

  bool _open = false;
  bool _replacing = false;
  bool _matchCase = false;
  bool _wholeWord = false;
  bool _regex = false;
  FindPattern _pattern = const FindPattern('');

  /// What was found in each cell, in which text.
  final Map<NbCell, (String, List<TextRange>)> _found = <NbCell, (String, List<TextRange>)>{};
  List<FindMatch> _matches = const <FindMatch>[];
  int _current = -1;

  /// Where the search goes on from: a cell and a place in it.
  (String, int)? _at;
  RegexSearch? _search;
  bool _scheduled = false;
  bool _busy = false;
  bool _disposed = false;
  String? _problem;
  NbCell? _shown;

  bool get open => _open;
  bool get replacing => _replacing;
  bool get matchCase => _matchCase;
  bool get wholeWord => _wholeWord;
  bool get regex => _regex;
  bool get searching => _search != null;

  /// Why nothing can be found.
  String? get problem => _problem;
  List<FindMatch> get matches => _matches;
  FindMatch? get current => _current < 0 ? null : _matches[_current];

  /// Whether [c] holds the match find stands on, which has to be seen.
  bool stands(NbCell c) => _open && identical(current?.cell, c);

  /// "3 of 12", or why there is no number.
  String get count => query.text.isEmpty
      ? ''
      : _problem != null
      ? _problem!
      : searching
      ? 'Searching…'
      : _matches.isEmpty
      ? 'No results'
      : '${grouped(_current + 1)} of ${grouped(_matches.length)}';

  /// Why nothing may be replaced now; null when it may.
  String? get replaceRefusal => !notebook.trusted
      ? 'Trust this notebook before you replace text in it.'
      : notebook.running
      ? 'A cell is running. Replace when it has ended.'
      : notebook.locked
      ? 'The project is changing.'
      : null;

  bool get canReplace => replaceRefusal == null && !searching && !_busy && _problem == null && _matches.isNotEmpty;

  /// Opens the bar. A selection inside one line is looked for.
  void show({bool replace = false}) {
    final cell = notebook.cell(notebook.selectedId ?? '');
    final selection = cell?.code.selection;
    final fresh = !_open;
    _open = true;
    _replacing = replace || (_replacing && !fresh);
    if (cell != null && selection != null && selection.isValid && !(queryFocus.hasFocus)) {
      _at = (cell.id, selection.start);
      final selected = selection.textInside(cell.source);
      if (selected.isNotEmpty && !selected.contains('\n') && selected.length <= 500 && selected != query.text) {
        query.text = selected; // searches
      }
    } else if (fresh) {
      _at = cell == null ? null : (cell.id, 0);
    }
    query.selection = TextSelection(baseOffset: 0, extentOffset: query.text.length);
    queryFocus.requestFocus();
    if (fresh) {
      _look();
    }
    notifyListeners();
  }

  /// Closes the bar and goes on in the cell it stands on.
  void close() {
    if (!_open) {
      return;
    }
    final match = current;
    final id = match?.cell.id ?? notebook.selectedId;
    _open = false;
    _stop();
    _found.clear();
    _put(const <FindMatch>[], -1);
    for (final c in notebook.cells) {
      c.code.setMatches(const <TextRange>[]);
    }
    if (match != null) {
      notebook.hide(match.cell.id, code: false);
      match.cell.code.selection = TextSelection(baseOffset: match.range.start, extentOffset: match.range.end);
    }
    if (id != null) {
      notebook.focusCell(id);
    }
    notifyListeners();
  }

  void toggleReplace() {
    _replacing = !_replacing;
    notifyListeners();
  }

  void setOptions({bool? matchCase, bool? wholeWord, bool? regex}) {
    _matchCase = matchCase ?? _matchCase;
    _wholeWord = wholeWord ?? _wholeWord;
    _regex = regex ?? _regex;
    _look();
    notifyListeners();
  }

  void next() => _step(1);
  void previous() => _step(-1);

  void _step(int by) {
    if (_matches.isEmpty || searching) {
      return;
    }
    _put(_matches, (_current + by) % _matches.length);
    final m = current!;
    _at = (m.cell.id, m.range.start);
    _reveal();
    notifyListeners();
  }

  void _reveal() {
    if (current case final FindMatch m) {
      if (notebook.selectedId != m.cell.id) {
        notebook.select(m.cell.id);
      }
      onReveal?.call(m);
    }
  }

  void _onQuery() {
    if (_open && query.text != _pattern.text) {
      _look();
      notifyListeners();
    }
  }

  /// Texts changed. Looked at after the change: it may be one of many.
  void _onText() {
    if (_open && !_scheduled) {
      _scheduled = true;
      scheduleMicrotask(() {
        _scheduled = false;
        if (_open && !_disposed && !_busy) {
          _look(reveal: false);
          notifyListeners();
        }
      });
    }
  }

  void _stop() {
    _search?.stop();
    _search = null;
  }

  /// Searches the cells whose text is not known yet.
  void _look({bool reveal = true}) {
    _stop();
    final pattern = FindPattern(query.text, matchCase: _matchCase, wholeWord: _wholeWord, regex: _regex);
    if (pattern != _pattern) {
      _found.clear();
      _pattern = pattern;
      _problem = null;
    }
    if (pattern.text.isEmpty) {
      _put(const <FindMatch>[], -1);
      return;
    }
    final RegExp compiled;
    try {
      compiled = pattern.compile();
    } on FormatException catch (e) {
      _problem = 'Not a valid pattern: ${e.message}';
      _put(const <FindMatch>[], -1);
      return;
    }
    final open = <NbCell>[
      for (final c in notebook.cells)
        if (_found[c]?.$1 != c.source) c,
    ];
    if (!pattern.regex) {
      for (final c in open) {
        _found[c] = (c.source, findIn(c.source, compiled).ranges);
      }
      _collect(reveal: reveal);
      return;
    }
    if (open.isEmpty) {
      _collect(reveal: reveal);
      return;
    }
    // Until the search ends, only what is still true of cells that are still here.
    final on = current;
    final known = _known();
    _put(known, on == null ? -1 : known.indexWhere((FindMatch m) => identical(m.cell, on.cell) && m.range == on.range));
    unawaited(_lookApart(open, pattern, reveal: reveal));
  }

  Future<void> _lookApart(List<NbCell> cells, FindPattern pattern, {required bool reveal}) async {
    final texts = <String>[for (final c in cells) c.source];
    final search = _search = RegexSearch(texts, pattern);
    final found = await search.result;
    if (_disposed || !identical(search, _search)) {
      return;
    }
    _search = null;
    if (found == null) {
      _problem = 'This pattern takes too long';
      _put(const <FindMatch>[], -1);
    } else {
      _problem = null;
      for (var i = 0; i < cells.length; i++) {
        _found[cells[i]] = (texts[i], found[i].ranges);
      }
      _collect(reveal: reveal);
    }
    notifyListeners();
  }

  /// What was found in the cells as they are now, in order.
  List<FindMatch> _known() {
    final here = notebook.cells.toSet();
    _found.removeWhere((NbCell c, _) => !here.contains(c));
    return <FindMatch>[
      for (final c in notebook.cells)
        if (_found[c] case (final String text, final List<TextRange> ranges) when text == c.source)
          for (final r in ranges) (cell: c, range: r),
    ];
  }

  /// Puts together what was found, and finds the place to stand on.
  void _collect({required bool reveal}) {
    final cells = notebook.cells;
    final list = _known();
    var at = -1;
    if (list.isNotEmpty) {
      final order = <NbCell, int>{for (var i = 0; i < cells.length; i++) cells[i]: i};
      final (String id, int offset) = _at ?? ('', 0);
      final from = max(0, cells.indexWhere((NbCell c) => c.id == id));
      at = list.indexWhere((FindMatch m) {
        final i = order[m.cell]!;
        return i > from || (i == from && m.range.start >= offset);
      });
      at = max(0, at);
    }
    _put(list, at);
    if (reveal) {
      _reveal();
    }
  }

  void _put(List<FindMatch> matches, int current) {
    _matches = matches;
    _current = current;
    final on = this.current;
    final by = <NbCell, List<TextRange>>{};
    var index = -1;
    for (final m in matches) {
      final ranges = by.putIfAbsent(m.cell, () => <TextRange>[]);
      if (identical(m.cell, on?.cell) && m.range == on!.range) {
        index = ranges.length;
      }
      ranges.add(m.range);
    }
    if (_open) {
      for (final c in notebook.cells) {
        var ranges = by[c] ?? const <TextRange>[];
        var i = identical(c, on?.cell) ? index : -1;
        if (ranges.length > maxPainted) {
          final from = (i - maxPainted ~/ 2).clamp(0, ranges.length - maxPainted);
          ranges = ranges.sublist(from, from + maxPainted);
          i = i < 0 ? i : i - from;
        }
        c.code.setMatches(ranges, current: i);
      }
    }
    if (!identical(_shown, on?.cell)) {
      // A cell that is collapsed or read as Markdown opens for its match.
      final before = _shown;
      _shown = on?.cell;
      before?.touch();
      _shown?.touch();
    }
  }

  /// What to put in place of the matches in [cells], or null when that cannot
  /// be said (any more).
  Future<List<FoundIn>?> _replacements(List<NbCell> cells) async {
    final pattern = _pattern;
    final by = replacement.text;
    if (!pattern.regex) {
      return <FoundIn>[for (final c in cells) (ranges: _found[c]!.$2, replacements: List<String>.filled(_found[c]!.$2.length, by))];
    }
    final texts = <String>[for (final c in cells) c.source];
    _busy = true;
    notifyListeners();
    final found = await RegexSearch(texts, pattern, template: by).result;
    if (_disposed) {
      return null;
    }
    _busy = false;
    notifyListeners();
    final same =
        _open &&
        pattern == _pattern &&
        replaceRefusal == null &&
        Iterable<int>.generate(cells.length)
            .every((int i) => cells[i].source == texts[i] && identical(notebook.cell(cells[i].id), cells[i]));
    if (found == null) {
      _problem = 'This pattern takes too long';
      notifyListeners();
      return null;
    }
    if (!same) {
      // Something changed meanwhile, which was not looked at yet.
      _onText();
      return null;
    }
    return found;
  }

  /// Replaces the match it stands on and goes to the next.
  Future<void> replace() async {
    final m = current;
    if (!canReplace || m == null) {
      return;
    }
    final found = (await _replacements(<NbCell>[m.cell]))?.single;
    final i = found?.ranges.indexOf(m.range) ?? -1;
    if (i < 0) {
      return;
    }
    final by = found!.replacements[i];
    _at = (m.cell.id, m.range.start + by.length);
    m.cell.code.replaceRanges(<(TextRange, String)>[(m.range, by)]);
    _look();
    notifyListeners();
  }

  /// Replaces every match; one step of undo in each cell.
  Future<void> replaceAll() async {
    if (!canReplace) {
      return;
    }
    final cells = <NbCell>{for (final m in _matches) m.cell}.toList();
    final found = await _replacements(cells);
    if (found == null) {
      return;
    }
    var n = 0;
    for (var i = 0; i < cells.length; i++) {
      final f = found[i];
      n += f.ranges.length;
      cells[i].code.replaceRanges(<(TextRange, String)>[for (var j = 0; j < f.ranges.length; j++) (f.ranges[j], f.replacements[j])]);
    }
    notebook.app.notify(
      'Replaced ${grouped(n)} ${n == 1 ? 'match' : 'matches'} in ${grouped(cells.length)} ${cells.length == 1 ? 'cell' : 'cells'}',
    );
    _look(reveal: false);
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _stop();
    notebook.textRevision.removeListener(_onText);
    query.dispose();
    replacement.dispose();
    queryFocus.dispose();
    super.dispose();
  }
}

/// The bar under the toolbars.
class NotebookFindBar extends StatelessWidget {
  const NotebookFindBar({super.key, required this.find});

  final NotebookFind find;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge(<Listenable>[find, find.notebook]),
    builder: (BuildContext context, _) => find.open
        ? LayoutBuilder(builder: (BuildContext context, BoxConstraints box) => _bar(context, box.maxWidth))
        : const SizedBox.shrink(),
  );

  Widget _bar(BuildContext context, double width) {
    final c = context.hds;
    final some = find.matches.isNotEmpty && !find.searching;
    final refusal = find.replaceRefusal;
    Widget option(String key, String label, String tooltip, {required bool on, required VoidCallback flip}) => HdsPressable(
      key: ValueKey<String>(key),
      onPressed: flip,
      toggled: on,
      selected: on,
      tooltip: tooltip,
      semanticsLabel: tooltip,
      child: SizedBox.square(
        dimension: HdsSize.iconButton,
        child: Center(
          child: Text(
            label,
            style: context.mono.copyWith(fontSize: HdsType.small, color: on ? c.accent : c.textMuted),
          ),
        ),
      ),
    );
    final options = <Widget>[
      option(
        'nb-find-case',
        'Aa',
        'Match case',
        on: find.matchCase,
        flip: () => find.setOptions(matchCase: !find.matchCase),
      ),
      option(
        'nb-find-word',
        'ab',
        'Whole word',
        on: find.wholeWord,
        flip: () => find.setOptions(wholeWord: !find.wholeWord),
      ),
      option(
        'nb-find-regex',
        '.*',
        'Regular expression',
        on: find.regex,
        flip: () => find.setOptions(regex: !find.regex),
      ),
    ];
    final wrong = find.query.text.isNotEmpty && !find.searching && find.matches.isEmpty;
    final count = Text(
      find.count,
      key: const ValueKey<String>('nb-find-count'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: context.text.bodySmall?.copyWith(color: find.problem != null || wrong ? c.danger : c.textMuted),
    );
    // In a small window the options go below, so that the field keeps its room.
    final narrow = width < MediaQuery.textScalerOf(context).scale(520);
    final said = Semantics(
      liveRegion: true,
      child: Tooltip(message: find.problem ?? '', child: count),
    );
    const gap = SizedBox(width: HdsSpace.xs);
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{const SingleActivator(LogicalKeyboardKey.escape): find.close},
      child: Container(
        key: const ValueKey<String>('nb-find-bar'),
        padding: const EdgeInsets.fromLTRB(HdsSpace.sm, HdsSpace.xs, HdsSpace.sm, HdsSpace.xs),
        decoration: BoxDecoration(
          color: c.panel,
          border: Border(bottom: BorderSide(color: c.border)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                ToolbarIconButton(
                  key: const ValueKey<String>('nb-find-replacing'),
                  icon: find.replacing ? Icons.expand_more : Icons.chevron_right,
                  tooltip: find.replacing ? 'Hide replace' : 'Show replace',
                  onPressed: find.toggleReplace,
                ),
                gap,
                Expanded(
                  child: CallbackShortcuts(
                    bindings: <ShortcutActivator, VoidCallback>{
                      const SingleActivator(LogicalKeyboardKey.enter): find.next,
                      const SingleActivator(LogicalKeyboardKey.numpadEnter): find.next,
                      const SingleActivator(LogicalKeyboardKey.enter, shift: true): find.previous,
                    },
                    child: TextField(
                      key: const ValueKey<String>('nb-find-field'),
                      controller: find.query,
                      focusNode: find.queryFocus,
                      style: context.mono,
                      decoration: const InputDecoration(hintText: 'Find in all cells'),
                    ),
                  ),
                ),
                gap,
                if (!narrow) ...<Widget>[
                  ...options,
                  const SizedBox(width: HdsSpace.md),
                  ConstrainedBox(
                    constraints: BoxConstraints(minWidth: 56, maxWidth: width * 0.3),
                    child: said,
                  ),
                ],
                ToolbarIconButton(
                  key: const ValueKey<String>('nb-find-previous'),
                  icon: Icons.arrow_upward,
                  tooltip: 'Previous match (Shift+F3)',
                  onPressed: some ? find.previous : null,
                ),
                ToolbarIconButton(
                  key: const ValueKey<String>('nb-find-next'),
                  icon: Icons.arrow_downward,
                  tooltip: 'Next match (F3)',
                  onPressed: some ? find.next : null,
                ),
                ToolbarIconButton(
                  key: const ValueKey<String>('nb-find-close'),
                  icon: Icons.close,
                  tooltip: 'Close (Escape)',
                  onPressed: find.close,
                ),
              ],
            ),
            if (narrow)
              Row(
                children: <Widget>[
                  const SizedBox(width: HdsSize.iconButton),
                  gap,
                  ...options,
                  const SizedBox(width: HdsSpace.md),
                  Expanded(child: said),
                ],
              ),
            if (find.replacing)
              Padding(
                padding: const EdgeInsets.only(top: HdsSpace.xs),
                child: Row(
                  children: <Widget>[
                    const SizedBox(width: HdsSize.iconButton),
                    gap,
                    Expanded(
                      child: CallbackShortcuts(
                        bindings: <ShortcutActivator, VoidCallback>{
                          const SingleActivator(LogicalKeyboardKey.enter): () => unawaited(find.replace()),
                        },
                        child: TextField(
                          key: const ValueKey<String>('nb-replace-field'),
                          controller: find.replacement,
                          style: context.mono,
                          decoration: InputDecoration(hintText: find.regex ? r'Replace with ($1 is the first group)' : 'Replace with'),
                        ),
                      ),
                    ),
                    const SizedBox(width: HdsSpace.md),
                    for (final (String key, String label, Future<void> Function() run) in <(String, String, Future<void> Function())>[
                      ('nb-replace-one', 'Replace', find.replace),
                      ('nb-replace-all', narrow ? 'All' : 'Replace all', find.replaceAll),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(right: HdsSpace.xs),
                        child: Tooltip(
                          message: refusal ?? (label == 'All' ? 'Replace all' : ''),
                          child: OutlinedButton(
                            key: ValueKey<String>(key),
                            onPressed: find.canReplace ? () => unawaited(run()) : null,
                            child: Text(label),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
