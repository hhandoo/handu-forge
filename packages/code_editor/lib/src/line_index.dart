/// Where the lines of a text begin, to turn an offset into a line and back.
/// A line ends at `\n`; an empty last line counts.
class LineIndex {
  LineIndex(this.text) : _starts = _scan(text);

  final String text;
  final List<int> _starts;

  static List<int> _scan(String text) {
    final starts = <int>[0];
    for (var i = text.indexOf('\n'); i >= 0; i = text.indexOf('\n', i + 1)) {
      starts.add(i + 1);
    }
    return starts;
  }

  /// How many lines there are; at least one.
  int get count => _starts.length;

  /// Offset of the first character of [line], counted from zero.
  int start(int line) => _starts[line];

  /// Offset just after the last character of [line], before its line break.
  int end(int line) => line + 1 < _starts.length ? _starts[line + 1] - 1 : text.length;

  /// Offset just after the line break of [line], or the end of the text.
  int endWithBreak(int line) => line + 1 < _starts.length ? _starts[line + 1] : text.length;

  /// The text of [line] without its line break.
  String lineText(int line) => text.substring(start(line), end(line));

  /// The line that holds [offset]. An offset outside the text gives the
  /// first or the last line.
  int lineOf(int offset) {
    var lo = 0;
    var hi = _starts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (_starts[mid] <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  /// Line and character (UTF-16) of [offset], both counted from zero.
  ({int line, int character}) positionOf(int offset) {
    final at = offset.clamp(0, text.length);
    final line = lineOf(at);
    return (line: line, character: at - _starts[line]);
  }

  /// The offset of a line and character; what lies outside the text gives the
  /// nearest place in it.
  int offsetOf(int line, int character) {
    if (line < 0) {
      return 0;
    }
    if (line >= count) {
      return text.length;
    }
    return (start(line) + character).clamp(start(line), end(line));
  }
}
