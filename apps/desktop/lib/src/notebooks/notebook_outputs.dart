import 'dart:convert';
import 'dart:math';

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../explorer/workspace_parts.dart' show countLabel;
import '../platform/safe_image.dart';
import 'notebook_markdown.dart';
import 'notebook_text.dart';

export 'notebook_markdown.dart';
export 'notebook_text.dart' show stripAnsi;

String _text(Object? v) => switch (v) {
  final String s => s,
  final List<Object?> l => l.whereType<String>().join(),
  _ => '',
};

/// Rows of a table output shown at once.
const int _maxTableRows = 200;

final RegExp _lastBreak = RegExp(r'\n$');

/// What a program wrote, as it is shown.
String _written(Object? v) => shownText(_text(v)).replaceFirst(_lastBreak, '');

/// The outputs as text, to copy them: tables with tabs between the values.
String outputsAsText(List<Map<String, Object?>> outputs) {
  final parts = <String>[];
  for (final o in outputs) {
    switch (o['output_type']) {
      case 'stream':
        parts.add(stripAnsi(_written(o['text'])));
      case 'error':
        parts.add(CellError(o).copied);
      case 'display_data' || 'execute_result':
        final data = o['data'];
        if (data is! Map) {
          continue;
        }
        final table = data['application/vnd.dataresource+json'];
        if (table is Map) {
          final t = _Resource(table.cast<String, Object?>());
          String value(Object? v) => v == null ? '' : (v is String ? v : jsonEncode(v)).replaceAll(RegExp(r'[\t\r\n]+'), ' ');
          parts.add(
            <String>[t.fields.join('\t'), for (final row in t.rows) t.fields.map((String f) => value(row[f])).join('\t')].join('\n'),
          );
        } else if (data['text/markdown'] ?? data['text/plain'] case final Object text) {
          parts.add(stripAnsi(_written(text)));
        }
    }
  }
  return parts.join('\n');
}

/// One line that says what the outputs are, for when they are collapsed.
String outputsInShort(List<Map<String, Object?>> outputs) {
  for (final o in outputs) {
    if (o['output_type'] == 'error') {
      return CellError(o).title.split('\n').first;
    }
  }
  final text = outputsAsText(outputs).trim();
  return text.isEmpty ? countLabel(outputs.length, 'output') : text.split('\n').first;
}

/// An error output: what it says and where it came from.
class CellError {
  CellError(Map<String, Object?> output)
    : name = '${output['ename'] ?? ''}',
      value = stripAnsi('${output['evalue'] ?? ''}'),
      trace = switch (output['traceback']) {
        final List<Object?> l => l.whereType<String>().join('\n').trimRight(),
        _ => '',
      };

  final String name;
  final String value;

  /// The traceback with its color codes.
  final String trace;

  /// Names a file that never existed; the place is in the traceback.
  static final RegExp _nowhere = RegExp(r' \(<ipython-input-[^>]*>, line \d+\)$');
  static final RegExp _place = RegExp(r'Cell In\[(\d+)\], line (\d+)');
  static final RegExp _heading = RegExp(r'^\S+\s+Traceback \(most recent call last\)$');
  static final RegExp _ruler = RegExp(r'^-+$');

  /// "NameError: name 'x' is not defined", in the error's own words.
  String get title {
    final v = value.replaceFirst(_nowhere, '');
    final t = name.isEmpty || v.isEmpty ? '$name$v' : '$name: $v';
    return t.length > 2000 ? '${t.substring(0, 2000)}…' : t;
  }

  /// The traceback without what the title says already.
  late final List<String> lines = () {
    final all = trace.isEmpty ? <String>[] : trace.split('\n');
    if (all.isNotEmpty && _ruler.hasMatch(stripAnsi(all.first))) {
      all.removeAt(0);
    }
    if (all.isNotEmpty && _heading.hasMatch(stripAnsi(all.first))) {
      // The name beside it is in the title.
      all[0] = 'Traceback (most recent call last)';
    }
    final said = title.split('\n');
    final from = all.length - said.length;
    if (from >= 0 && List<int>.generate(said.length, (int i) => i).every((int i) => stripAnsi(all[from + i]).trim() == said[i].trim())) {
      all.length = from;
    }
    while (all.isNotEmpty && stripAnsi(all.last).trim().isEmpty) {
      all.removeLast();
    }
    return all;
  }();

  String get copied => trace.isEmpty ? title : stripAnsi(trace);

  /// The line of the cell with number [count] that failed, counted from 1.
  int? line(int? count) {
    int? found;
    for (final m in _place.allMatches(stripAnsi(trace))) {
      if (int.tryParse(m.group(1)!) == count) {
        found = int.tryParse(m.group(2)!);
      }
    }
    return found;
  }
}

/// The outputs of one cell. Following D9, HTML and JavaScript outputs are
/// never run or shown; tables, images, text, Markdown and errors are.
class CellOutputs extends StatelessWidget {
  const CellOutputs({super.key, required this.outputs, this.stale = false, this.inset = HdsSpace.md, this.count, this.onLine});

  final List<Map<String, Object?>> outputs;

  /// They come from an earlier version of the cell: a dashed line above them,
  /// quieter tables and paler images say so.
  final bool stale;

  /// Where the text starts: under the text of the cell's editor.
  final double inset;

  /// The number of the run they come from.
  final int? count;

  /// Goes to a line of the cell, counted from 1; null when its lines are not
  /// those that ran.
  final ValueChanged<int>? onLine;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (stale) CustomPaint(size: const Size(double.infinity, 1), painter: _DashedLine(context.hds.borderStrong)),
        for (final o in outputs)
          Padding(
            // An error has its own box, which starts at the edge.
            padding: EdgeInsets.fromLTRB(o['output_type'] == 'error' ? 0 : inset, HdsSpace.xs, 0, 0),
            child: _output(context, o),
          ),
      ],
    );
  }

  Widget _output(BuildContext context, Map<String, Object?> o) {
    final c = context.hds;
    switch (o['output_type']) {
      case 'stream':
        return OutputText(_written(o['text']), color: o['name'] == 'stderr' ? c.warning : null);
      case 'error':
        return _ErrorOutput(output: o, inset: inset, count: count, onLine: onLine);
      case 'display_data':
      case 'execute_result':
        final data = o['data'];
        if (data is Map) {
          return _bundle(context, data.cast<String, Object?>());
        }
    }
    return Text('Output of an unknown kind is not shown.', style: TextStyle(color: c.textMuted));
  }

  Widget _bundle(BuildContext context, Map<String, Object?> data) {
    final c = context.hds;
    final table = data['application/vnd.dataresource+json'];
    if (table is Map) {
      return ResourceTable(resource: table.cast<String, Object?>(), quiet: stale);
    }
    final png = data['image/png'];
    if (png is String) {
      try {
        final bytes = base64Decode(png.replaceAll(RegExp(r'\s'), ''));
        return Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 480),
            child: Opacity(
              opacity: stale ? 0.7 : 1,
              child: SafeImage.memory(bytes, fit: BoxFit.contain),
            ),
          ),
        );
      } on FormatException {
        return Text('This image could not be read.', style: TextStyle(color: c.danger));
      }
    }
    final md = data['text/markdown'];
    if (md != null) {
      return SimpleMarkdown(text: _text(md));
    }
    final plain = data['text/plain'];
    if (plain != null) {
      return OutputText(_written(plain));
    }
    final what = data.containsKey('text/html')
        ? 'HTML output is not shown: notebook outputs never run web content.'
        : data.containsKey('image/svg+xml')
        ? 'SVG images are not shown yet.'
        : 'This output (${data.keys.join(', ')}) is not shown.';
    return Text(
      what,
      style: TextStyle(color: c.textMuted, fontStyle: FontStyle.italic),
    );
  }
}

/// What went wrong in bold, where in this cell, then the traceback.
class _ErrorOutput extends StatefulWidget {
  const _ErrorOutput({required this.output, required this.inset, required this.count, required this.onLine});

  final Map<String, Object?> output;
  final double inset;
  final int? count;
  final ValueChanged<int>? onLine;

  @override
  State<_ErrorOutput> createState() => _ErrorOutputState();
}

class _ErrorOutputState extends State<_ErrorOutput> {
  /// A longer traceback is collapsed.
  static const int _maxLines = 12;

  late CellError _error = CellError(widget.output);
  bool _open = false;

  @override
  void didUpdateWidget(_ErrorOutput old) {
    super.didUpdateWidget(old);
    if (!identical(old.output, widget.output)) {
      _error = CellError(widget.output);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final trace = _error.lines;
    final long = trace.length > _maxLines;
    final go = widget.onLine;
    final line = go == null ? null : _error.line(widget.count);
    return Container(
      padding: EdgeInsets.fromLTRB(widget.inset, HdsSpace.sm, HdsSpace.sm, HdsSpace.sm),
      decoration: BoxDecoration(color: c.danger.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(HdsRadius.sm)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: SelectableText(
                  _error.title,
                  key: const ValueKey<String>('nb-error-title'),
                  style: context.mono.copyWith(color: c.danger, fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: HdsSpace.sm),
              CopyButton(key: const ValueKey<String>('nb-error-copy'), text: () => _error.copied, tooltip: 'Copy the error'),
            ],
          ),
          if (line != null || long)
            Wrap(
              spacing: HdsSpace.md,
              children: <Widget>[
                if (line != null)
                  TextButton(
                    key: const ValueKey<String>('nb-error-line'),
                    onPressed: () => go!(line),
                    child: Text('Line $line of this cell'),
                  ),
                if (long)
                  TextButton(
                    key: const ValueKey<String>('nb-error-trace'),
                    onPressed: () => setState(() => _open = !_open),
                    child: Text(_open ? 'Hide the traceback' : 'Show the traceback (${trace.length} lines)'),
                  ),
              ],
            ),
          if (trace.isNotEmpty && (!long || _open))
            Padding(
              padding: const EdgeInsets.only(top: HdsSpace.xs),
              child: OutputText(trace.join('\n')),
            ),
        ],
      ),
    );
  }
}

class _DashedLine extends CustomPainter {
  const _DashedLine(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    for (var x = 0.0; x < size.width; x += 8) {
      canvas.drawLine(Offset(x, 0.5), Offset(min(x + 4, size.width), 0.5), paint);
    }
  }

  @override
  bool shouldRepaint(_DashedLine old) => old.color != color;
}

/// The columns and rows of a table output.
class _Resource {
  _Resource(Map<String, Object?> resource)
    : fields = <String>[
        if (resource['schema'] case {'fields': final List<Object?> l})
          for (final f in l)
            if (f is Map) '${f['name']}',
      ],
      rows = switch (resource['data']) {
        final List<Object?> l => l.whereType<Map<Object?, Object?>>().toList(),
        _ => const <Map<Object?, Object?>>[],
      };

  final List<String> fields;
  final List<Map<Object?, Object?>> rows;
}

/// A Table Schema data resource (from SQL cells, or pandas with
/// `display.html.table_schema`), first rows only.
class ResourceTable extends StatelessWidget {
  const ResourceTable({super.key, required this.resource, this.quiet = false});

  final Map<String, Object?> resource;

  /// Quiet text instead of lower opacity, which would make it hard to read.
  final bool quiet;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final mono = context.mono;
    final table = _Resource(resource);
    final fields = table.fields;
    final rows = table.rows;
    final shown = rows.take(_maxTableRows).toList();
    Widget cell(String text, {bool header = false, bool isNull = false}) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.sm, vertical: 3),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: mono.copyWith(
          fontWeight: header ? FontWeight.w600 : null,
          color: isNull
              ? c.nullValue
              : quiet
              ? c.textMuted
              : null,
          fontStyle: isNull ? FontStyle.italic : null,
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 4000),
            child: Table(
              defaultColumnWidth: const IntrinsicColumnWidth(),
              border: TableBorder(
                horizontalInside: BorderSide(color: c.border, width: 0.5),
                bottom: BorderSide(color: c.border, width: 0.5),
              ),
              children: <TableRow>[
                TableRow(
                  decoration: BoxDecoration(color: c.gridHeader),
                  children: <Widget>[for (final f in fields) cell(f, header: true)],
                ),
                for (final r in shown)
                  TableRow(
                    children: <Widget>[
                      for (final f in fields)
                        r[f] == null ? cell('NULL', isNull: true) : cell(r[f] is String ? r[f]! as String : jsonEncode(r[f])),
                    ],
                  ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: HdsSpace.xs),
          child: Text(
            rows.length > shown.length ? '${rows.length} rows kept, first ${shown.length} shown' : countLabel(rows.length, 'row'),
            style: TextStyle(color: c.textMuted, fontSize: HdsType.small),
          ),
        ),
      ],
    );
  }
}
