import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

final RegExp _inline = RegExp(
  r'!\[(?<alt>[^\]]*)\]\(attachment:(?<file>[^)]*)\)'
  r'|\*\*(?<bold>.+?)\*\*'
  r'|\*(?<italic>[^*\s](?:[^*]*[^*\s])?)\*'
  r'|~~(?<gone>[^~]+)~~'
  r'|`(?<code>[^`]+)`'
  r'|\[(?<link>[^\]]+)\]\((?<to>[^)\s]+)\)',
);

/// Inline Markdown: `**bold**`, `*italic*`, `~~struck~~`, `` `code` `` and
/// links. A link shows its text and then its address; it is never opened. An
/// image attached to the notebook is named, not shown. Underscores are left as
/// written, so names like `snake_case` stay intact.
TextSpan markdownInline(String text, TextStyle? base, TextStyle mono, Color muted) {
  final spans = <InlineSpan>[];
  var at = 0;
  for (final m in _inline.allMatches(text)) {
    if (m.start > at) {
      spans.add(TextSpan(text: text.substring(at, m.start)));
    }
    if (m.namedGroup('file') case final String file) {
      final alt = m.namedGroup('alt')!;
      spans.add(
        TextSpan(
          text: 'The attached image "${alt.isEmpty ? file : alt}" is not shown.',
          style: TextStyle(color: muted, fontStyle: FontStyle.italic),
        ),
      );
    } else if (m.namedGroup('bold') case final String bold) {
      spans.add(
        TextSpan(
          text: bold,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
      );
    } else if (m.namedGroup('italic') case final String italic) {
      spans.add(
        TextSpan(
          text: italic,
          style: const TextStyle(fontStyle: FontStyle.italic),
        ),
      );
    } else if (m.namedGroup('gone') case final String gone) {
      spans.add(
        TextSpan(
          text: gone,
          style: const TextStyle(decoration: TextDecoration.lineThrough),
        ),
      );
    } else if (m.namedGroup('code') case final String code) {
      spans.add(
        TextSpan(
          text: code,
          style: mono.copyWith(fontSize: (base?.fontSize ?? HdsType.body) * 0.92),
        ),
      );
    } else {
      spans
        ..add(
          TextSpan(
            text: m.namedGroup('link'),
            style: const TextStyle(decoration: TextDecoration.underline),
          ),
        )
        ..add(
          TextSpan(
            text: ' (${m.namedGroup('to')})',
            style: TextStyle(color: muted),
          ),
        );
    }
    at = m.end;
  }
  if (at < text.length) {
    spans.add(TextSpan(text: text.substring(at)));
  }
  return TextSpan(style: base, children: spans);
}

final RegExp _fence = RegExp(r'^\s*(```+|~~~+)');
final RegExp _heading = RegExp(r'^\s{0,3}(#{1,6})\s+(.*?)(?:\s+#+)?\s*$');
final RegExp _rule = RegExp(r'^\s{0,3}([-*_])(?:\s*\1){2,}\s*$');
final RegExp _underline = RegExp(r'^\s{0,3}(=+|-+)\s*$');
final RegExp _quote = RegExp(r'^\s{0,3}> ?');
final RegExp _item = RegExp(r'^(\s*)([-*+]|\d{1,9}[.)])(\s+)(.*)$');
final RegExp _task = RegExp(r'^\[([ xX])\]\s+');
final RegExp _columns = RegExp(r'^\s*\|?\s*:?-+:?\s*(?:\|\s*:?-+:?\s*)*\|?\s*$');

/// Markdown cells and outputs: headings, paragraphs, lists (nested, and of
/// tasks), quotes, tables, code blocks, rules and [markdownInline]. HTML and
/// images from elsewhere are shown as written.
class SimpleMarkdown extends StatelessWidget {
  const SimpleMarkdown({super.key, required this.text});

  final String text;

  /// Lists and quotes deeper than this are shown as written.
  static const int _maxDepth = 8;

  /// Rows of a table that are shown.
  static const int _maxRows = 200;

  @override
  Widget build(BuildContext context) => _column(_blocks(context, text.replaceAll('\t', '    ').split('\n'), 0));

  static Widget _column(List<Widget> blocks) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      for (final b in blocks)
        Padding(
          padding: const EdgeInsets.only(bottom: HdsSpace.xs),
          child: b,
        ),
    ],
  );

  List<Widget> _blocks(BuildContext context, List<String> lines, int depth) {
    final c = context.hds;
    final t = context.text;
    final blocks = <Widget>[];
    final para = <String>[];
    TextSpan inline(String s, TextStyle? style) => markdownInline(s, style, context.mono, c.textMuted);
    void flush() {
      if (para.isNotEmpty) {
        blocks.add(SelectableText.rich(inline(para.join(' '), t.bodyMedium)));
        para.clear();
      }
    }

    void heading(int level, String title) {
      final style = switch (level) {
        1 => t.headlineSmall,
        2 => t.titleLarge,
        _ => t.titleSmall,
      };
      blocks.add(Semantics(header: true, child: Text.rich(inline(title, style?.copyWith(fontWeight: FontWeight.w600)))));
    }

    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      if (_fence.firstMatch(line) case final RegExpMatch open) {
        flush();
        final mark = open.group(1)!;
        final code = <String>[];
        for (i++; i < lines.length && !lines[i].trimLeft().startsWith(mark); i++) {
          code.add(lines[i]);
        }
        i++;
        blocks.add(
          Container(
            padding: const EdgeInsets.all(HdsSpace.sm),
            decoration: BoxDecoration(color: c.canvas, borderRadius: BorderRadius.circular(HdsRadius.sm)),
            child: SelectableText(code.join('\n'), style: context.mono),
          ),
        );
        continue;
      }
      if (line.trim().isEmpty) {
        flush();
        i++;
        continue;
      }
      if (para.isNotEmpty && _underline.hasMatch(line)) {
        final title = para.join(' ');
        para.clear();
        heading(line.contains('=') ? 1 : 2, title);
        i++;
        continue;
      }
      if (_heading.firstMatch(line) case final RegExpMatch h) {
        flush();
        heading(h.group(1)!.length, h.group(2)!);
        i++;
        continue;
      }
      if (_rule.hasMatch(line)) {
        flush();
        blocks.add(
          Container(
            height: 1,
            margin: const EdgeInsets.symmetric(vertical: HdsSpace.sm),
            color: c.border,
          ),
        );
        i++;
        continue;
      }
      if (_startsTable(lines, i)) {
        flush();
        final head = _cells(line);
        final marks = _cells(lines[i + 1]);
        final rows = <List<String>>[];
        for (i += 2; i < lines.length && lines[i].contains('|') && lines[i].trim().isNotEmpty; i++) {
          rows.add(_cells(lines[i]));
        }
        blocks.add(_table(context, head, marks, rows));
        continue;
      }
      if (depth < _maxDepth && _quote.hasMatch(line)) {
        flush();
        final inner = <String>[];
        for (; i < lines.length && _quote.hasMatch(lines[i]); i++) {
          inner.add(lines[i].replaceFirst(_quote, ''));
        }
        blocks.add(
          Container(
            padding: const EdgeInsets.only(left: HdsSpace.lg),
            decoration: BoxDecoration(
              border: Border(left: BorderSide(color: c.borderStrong, width: 2)),
            ),
            child: _column(_blocks(context, inner, depth + 1)),
          ),
        );
        continue;
      }
      if (depth < _maxDepth && _item.hasMatch(line)) {
        flush();
        final (List<String> body, int next) = _listItem(lines, i);
        blocks.add(_bullet(context, _item.firstMatch(line)!.group(2)!, body, depth));
        i = next;
        continue;
      }
      para.add(line.trim());
      i++;
    }
    flush();
    return blocks;
  }

  static bool _startsTable(List<String> lines, int at) {
    if (at + 1 >= lines.length || !lines[at].contains('|') || !lines[at + 1].contains('|') || !_columns.hasMatch(lines[at + 1])) {
      return false;
    }
    final head = _cells(lines[at]).length;
    return head > 0 && head == _cells(lines[at + 1]).length;
  }

  static int _indent(String line) => line.length - line.trimLeft().length;

  /// The lines of the item that begins at [at], without its marker and
  /// indentation, and where the next block begins.
  static (List<String>, int) _listItem(List<String> lines, int at) {
    final m = _item.firstMatch(lines[at])!;
    final base = m.group(1)!.length;
    final content = m.end - m.group(4)!.length;
    final body = <String>[m.group(4)!];
    var i = at + 1;
    for (; i < lines.length; i++) {
      final line = lines[i];
      if (line.trim().isEmpty) {
        final next = lines.indexWhere((String l) => l.trim().isNotEmpty, i);
        if (next < 0 || _indent(lines[next]) <= base) {
          break;
        }
        body.addAll(List<String>.filled(next - i, ''));
        i = next - 1;
        continue;
      }
      final indent = _indent(line);
      if (indent > base) {
        body.add(line.substring(indent < content ? indent : content));
      } else if (_item.hasMatch(line) ||
          _quote.hasMatch(line) ||
          _fence.hasMatch(line) ||
          _heading.hasMatch(line) ||
          _rule.hasMatch(line)) {
        break;
      } else {
        // A paragraph goes on without its indentation.
        body.add(line.trim());
      }
    }
    return (body, i);
  }

  Widget _bullet(BuildContext context, String marker, List<String> body, int depth) {
    final c = context.hds;
    final t = context.text;
    final task = _task.firstMatch(body.first);
    if (task != null) {
      body[0] = body.first.substring(task.end);
    }
    final done = task != null && task.group(1) != ' ';
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: marker.length > 3 ? 40 : 24,
          child: task == null
              ? Text(marker.length > 1 ? marker : '•', style: t.bodyMedium)
              : Align(
                  alignment: Alignment.centerLeft,
                  child: Icon(
                    done ? Icons.check_box_outlined : Icons.check_box_outline_blank,
                    size: HdsSize.iconMd,
                    color: c.textMuted,
                    semanticLabel: done ? 'Done' : 'Not done',
                  ),
                ),
        ),
        Expanded(child: _column(_blocks(context, body, depth + 1))),
      ],
    );
  }

  /// The cells of a row; `\|` does not divide it.
  static List<String> _cells(String line) {
    final s = line.trim();
    final cells = <String>[];
    final cell = StringBuffer();
    for (var i = s.startsWith('|') ? 1 : 0; i < s.length; i++) {
      if (s[i] == r'\' && i + 1 < s.length && s[i + 1] == '|') {
        cell.write('|');
        i++;
      } else if (s[i] == '|') {
        cells.add(cell.toString().trim());
        cell.clear();
      } else {
        cell.write(s[i]);
      }
    }
    if (cell.toString().trim().isNotEmpty || !s.endsWith('|')) {
      cells.add(cell.toString().trim());
    }
    return cells;
  }

  Widget _table(BuildContext context, List<String> head, List<String> marks, List<List<String>> rows) {
    final c = context.hds;
    TextAlign align(int i) {
      final mark = i < marks.length ? marks[i] : '';
      return mark.endsWith(':') ? (mark.startsWith(':') ? TextAlign.center : TextAlign.right) : TextAlign.left;
    }

    Widget cell(int i, String text, {bool header = false}) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md, vertical: HdsSpace.xs),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Text.rich(
          markdownInline(text, context.text.bodyMedium?.copyWith(fontWeight: header ? FontWeight.w600 : null), context.mono, c.textMuted),
          textAlign: align(i),
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SelectionArea(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Table(
              defaultColumnWidth: const IntrinsicColumnWidth(),
              border: TableBorder.all(color: c.border),
              children: <TableRow>[
                TableRow(
                  decoration: BoxDecoration(color: c.gridHeader),
                  children: <Widget>[for (var i = 0; i < head.length; i++) cell(i, head[i], header: true)],
                ),
                for (final r in rows.take(_maxRows))
                  TableRow(children: <Widget>[for (var i = 0; i < head.length; i++) cell(i, i < r.length ? r[i] : '')]),
              ],
            ),
          ),
        ),
        if (rows.length > _maxRows)
          Text('${rows.length} rows, first $_maxRows shown', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
      ],
    );
  }
}
