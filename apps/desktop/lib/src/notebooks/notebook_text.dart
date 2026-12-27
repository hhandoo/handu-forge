import 'dart:async';
import 'dart:math';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Colors a program sets with escape codes, brought to those of the theme.
enum AnsiColor {
  red,
  green,
  yellow,
  blue,
  magenta,
  cyan,
  gray;

  Color of(HdsColors c) => switch (this) {
    red => c.danger,
    green => c.sqlString,
    yellow => c.warning,
    blue => c.sqlFunction,
    magenta => c.sqlKeyword,
    cyan => c.sqlNumber,
    gray => c.textMuted,
  };
}

/// How escape codes make text look.
@immutable
class AnsiLook {
  const AnsiLook({this.color, this.bold = false, this.italic = false, this.underline = false, this.marked = false});

  static const AnsiLook plain = AnsiLook();

  final AnsiColor? color;
  final bool bold;
  final bool italic;
  final bool underline;

  /// Has a background, such as the place of an error in a traceback.
  final bool marked;

  /// The look after the numbers of one color code.
  AnsiLook after(List<int> codes) {
    var look = this;
    AnsiLook set({AnsiColor? color, bool keep = true, bool? bold, bool? italic, bool? underline, bool? marked}) => AnsiLook(
      color: keep ? color ?? look.color : color,
      bold: bold ?? look.bold,
      italic: italic ?? look.italic,
      underline: underline ?? look.underline,
      marked: marked ?? look.marked,
    );
    for (var i = 0; i < codes.length; i++) {
      final code = codes[i];
      if (code == 38 || code == 48) {
        AnsiColor? extended;
        if (i + 2 < codes.length && codes[i + 1] == 5) {
          extended = _palette(codes[i + 2]);
          i += 2;
        } else if (i + 4 < codes.length && codes[i + 1] == 2) {
          extended = _nearest(codes[i + 2], codes[i + 3], codes[i + 4]);
          i += 4;
        } else {
          break;
        }
        look = code == 38 ? set(color: extended, keep: false) : set(marked: true);
        continue;
      }
      look = switch (code) {
        0 => plain,
        1 => set(bold: true),
        3 => set(italic: true),
        4 => set(underline: true),
        22 => set(bold: false),
        23 => set(italic: false),
        24 => set(underline: false),
        >= 30 && <= 37 => set(color: _palette(code - 30), keep: false),
        39 => set(keep: false),
        >= 40 && <= 47 || >= 100 && <= 107 => set(marked: true),
        49 => set(marked: false),
        >= 90 && <= 97 => set(color: _palette(code - 82), keep: false),
        _ => look,
      };
    }
    return look;
  }

  /// One of the 256 colors; null for black and white, which are the text's own.
  static AnsiColor? _palette(int n) {
    if (n < 16) {
      return const <AnsiColor?>[
        null,
        AnsiColor.red,
        AnsiColor.green,
        AnsiColor.yellow,
        AnsiColor.blue,
        AnsiColor.magenta,
        AnsiColor.cyan,
        null,
        AnsiColor.gray,
        AnsiColor.red,
        AnsiColor.green,
        AnsiColor.yellow,
        AnsiColor.blue,
        AnsiColor.magenta,
        AnsiColor.cyan,
        null,
      ][max(0, n)];
    }
    if (n > 231) {
      return null;
    }
    int level(int step) => step == 0 ? 0 : 55 + 40 * step;
    final cube = n - 16;
    return _nearest(level(cube ~/ 36), level(cube ~/ 6 % 6), level(cube % 6));
  }

  static AnsiColor? _nearest(int r, int g, int b) {
    final hsv = HSVColor.fromColor(Color.fromARGB(255, r.clamp(0, 255), g.clamp(0, 255), b.clamp(0, 255)));
    if (hsv.saturation < 0.25) {
      return null;
    }
    return switch (hsv.hue) {
      < 20 || >= 340 => AnsiColor.red,
      < 75 => AnsiColor.yellow,
      < 160 => AnsiColor.green,
      < 200 => AnsiColor.cyan,
      < 265 => AnsiColor.blue,
      _ => AnsiColor.magenta,
    };
  }

  TextStyle? style(HdsColors c) => this == plain
      ? null
      : TextStyle(
          color: marked ? c.text : color?.of(c),
          backgroundColor: marked ? c.textSelection : null,
          fontWeight: bold ? FontWeight.w600 : null,
          fontStyle: italic ? FontStyle.italic : null,
          decoration: underline ? TextDecoration.underline : null,
        );

  @override
  bool operator ==(Object other) =>
      other is AnsiLook &&
      other.color == color &&
      other.bold == bold &&
      other.italic == italic &&
      other.underline == underline &&
      other.marked == marked;

  @override
  int get hashCode => Object.hash(color, bold, italic, underline, marked);
}

/// Escape codes: those with parameters, those with a text, and short ones.
final RegExp _escapes = RegExp('\x1B(?:\\[([0-?]*)[ -/]*([@-~])|\\][^\x07\x1B]*(?:\x07|\x1B\\\\)?|[@-Z\\\\^_]|)');

/// [s] without escape codes.
String stripAnsi(String s) => s.contains('\x1B') ? s.replaceAll(_escapes, '') : s;

/// [s] as pieces of one look each, beginning with [from]; and the look it
/// ends with. No escape code is left in them.
(List<(String, AnsiLook)>, AnsiLook) parseAnsi(String s, {AnsiLook from = AnsiLook.plain}) {
  final pieces = <(String, AnsiLook)>[];
  var look = from;
  var at = 0;
  void add(int end) {
    if (end > at) {
      pieces.add((s.substring(at, end), look));
    }
  }

  if (s.contains('\x1B')) {
    for (final m in _escapes.allMatches(s)) {
      add(m.start);
      at = m.end;
      if (m.group(2) == 'm') {
        look = look.after(<int>[for (final n in m.group(1)!.split(RegExp('[;:]'))) int.tryParse(n) ?? 0]);
      }
    }
  }
  add(s.length);
  return (pieces, look);
}

final RegExp _returns = RegExp(r'\r+\n');

/// [s] as a terminal shows it: what follows a carriage return replaces the
/// line, so a progress bar is its last state.
String shownText(String s) {
  if (!s.contains('\r')) {
    return s;
  }
  return s
      .replaceAll(_returns, '\n')
      .split('\n')
      .map((String line) => line.contains('\r') ? line.split('\r').lastWhere((String part) => part.isNotEmpty, orElse: () => '') : line)
      .join('\n');
}

/// "12,345" for 12345.
String grouped(int n) => '$n'.replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',');

/// Text a program wrote, in its colors. A long one shows its end; all of it
/// is shown on request, in a list that builds only what is in sight.
class OutputText extends StatefulWidget {
  const OutputText(this.text, {super.key, this.color});

  final String text;

  /// Of what has no color of its own.
  final Color? color;

  /// What is shown of a longer text.
  static const int maxLines = 2000;
  static const int maxChars = 100000;

  @override
  State<OutputText> createState() => _OutputTextState();
}

class _OutputTextState extends State<OutputText> {
  late String _shown;

  /// How many lines there are, and how many of them are in [_shown].
  late int _lines;
  late int _shownLines;

  /// How the text looks where [_shown] begins.
  late AnsiLook _look;
  bool _all = false;

  @override
  void initState() {
    super.initState();
    _read();
  }

  @override
  void didUpdateWidget(OutputText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) {
      _read();
    }
  }

  void _read() {
    final text = widget.text;
    _lines = '\n'.allMatches(text).length + 1;
    var from = 0;
    if (_lines > OutputText.maxLines) {
      from = text.length;
      for (var i = 0; i < OutputText.maxLines; i++) {
        from = text.lastIndexOf('\n', from - 1);
      }
      from++;
    }
    if (text.length - from > OutputText.maxChars) {
      final cut = _whole(text, text.length - OutputText.maxChars);
      final next = text.indexOf('\n', cut) + 1;
      from = next > 0 && next < text.length ? next : cut;
    }
    _shown = from == 0 ? text : text.substring(from);
    _shownLines = from == 0 ? _lines : '\n'.allMatches(_shown).length + 1;
    _look = from == 0 ? AnsiLook.plain : parseAnsi(text.substring(0, from)).$2;
  }

  /// [at], or the place after it that is not inside a character.
  static int _whole(String text, int at) => at < text.length && (text.codeUnitAt(at) & 0xFC00) == 0xDC00 ? at + 1 : at;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final style = context.mono.copyWith(color: widget.color);
    if (_shown.length == widget.text.length) {
      return SelectableText.rich(TextSpan(style: style, children: _spans(_shown, _look, c)));
    }
    final cut = _shownLines < _lines
        ? 'The last ${grouped(_shownLines)} of ${grouped(_lines)} lines'
        : 'The last ${grouped(_shown.length)} of ${grouped(widget.text.length)} characters';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Flexible(
              child: Text(_all ? '${grouped(_lines)} lines' : cut, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
            ),
            const SizedBox(width: HdsSpace.md),
            TextButton(
              key: const ValueKey<String>('nb-text-all'),
              onPressed: () => setState(() => _all = !_all),
              child: Text(_all ? 'Show the end' : 'Show all'),
            ),
          ],
        ),
        if (_all)
          _AllText(text: widget.text, style: style)
        else
          SelectableText.rich(TextSpan(style: style, children: _spans(_shown, _look, c))),
      ],
    );
  }
}

List<TextSpan> _spans(String text, AnsiLook from, HdsColors c) => <TextSpan>[
  for (final (String piece, AnsiLook look) in parseAnsi(text, from: from).$1) TextSpan(text: piece, style: look.style(c)),
];

/// A long text in blocks, of which only those in sight are laid out.
class _AllText extends StatefulWidget {
  const _AllText({required this.text, required this.style});

  final String text;
  final TextStyle style;

  @override
  State<_AllText> createState() => _AllTextState();
}

class _AllTextState extends State<_AllText> {
  static const int _blockLines = 100;
  static const int _blockChars = 10000;

  final ScrollController _scroll = ScrollController();
  late List<(String, AnsiLook)> _blocks = _split();

  @override
  void didUpdateWidget(_AllText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) {
      _blocks = _split();
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  List<(String, AnsiLook)> _split() {
    final text = widget.text;
    final blocks = <(String, AnsiLook)>[];
    var look = AnsiLook.plain;
    var from = 0;
    while (from < text.length) {
      var end = from;
      for (var i = 0; i < _blockLines && end < text.length; i++) {
        final next = text.indexOf('\n', end) + 1;
        if (next == 0 || next - from > _blockChars) {
          if (end == from || next == 0) {
            // One line that is longer than a block, or the rest.
            end = min(text.length, max(end, _OutputTextState._whole(text, min(text.length, from + _blockChars))));
          }
          break;
        }
        end = next;
      }
      final block = text.substring(from, end);
      blocks.add((block.endsWith('\n') ? block.substring(0, block.length - 1) : block, look));
      look = parseAnsi(block, from: look).$2;
      from = end;
    }
    return blocks;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      height: 420,
      decoration: BoxDecoration(
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(HdsRadius.sm),
      ),
      child: SelectionArea(
        child: Scrollbar(
          controller: _scroll,
          child: ListView.builder(
            key: const ValueKey<String>('nb-text-list'),
            controller: _scroll,
            padding: const EdgeInsets.all(HdsSpace.sm),
            itemCount: _blocks.length,
            itemBuilder: (BuildContext context, int i) {
              final (String text, AnsiLook look) = _blocks[i];
              return Text.rich(TextSpan(style: widget.style, children: _spans(text, look, c)));
            },
          ),
        ),
      ),
    );
  }
}

/// Copies [text], and says so for a moment.
class CopyButton extends StatefulWidget {
  const CopyButton({super.key, required this.text, required this.tooltip});

  final String Function() text;
  final String tooltip;

  @override
  State<CopyButton> createState() => _CopyButtonState();
}

class _CopyButtonState extends State<CopyButton> {
  Timer? _done;

  @override
  void dispose() {
    _done?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text()));
    if (mounted) {
      _done?.cancel();
      setState(() => _done = Timer(const Duration(seconds: 2), () => setState(() => _done = null)));
    }
  }

  @override
  Widget build(BuildContext context) => ToolbarIconButton(
    icon: _done == null ? Icons.copy_outlined : Icons.check,
    tooltip: _done == null ? widget.tooltip : 'Copied',
    onPressed: () => unawaited(_copy()),
  );
}
