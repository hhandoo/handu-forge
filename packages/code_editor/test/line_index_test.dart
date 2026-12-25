import 'package:code_editor/code_editor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('lines begin after a line break, and an empty last line counts', () {
    final lines = LineIndex('ab\n\ncd\n');
    expect(lines.count, 4);
    expect(<String>[for (var i = 0; i < lines.count; i++) lines.lineText(i)], <String>['ab', '', 'cd', '']);
    expect((lines.start(2), lines.end(2), lines.endWithBreak(2)), (4, 6, 7));
    expect((lines.start(3), lines.end(3), lines.endWithBreak(3)), (7, 7, 7));
    expect(LineIndex('').count, 1);
  });

  test('every offset goes to its line and character and back', () {
    const text = 'a\u{1F600}b\n\n  x\nlast';
    final lines = LineIndex(text);
    for (var i = 0; i <= text.length; i++) {
      final at = lines.positionOf(i);
      expect(at.line, '\n'.allMatches(text.substring(0, i)).length, reason: '$i');
      expect(lines.offsetOf(at.line, at.character), i);
    }
    expect(lines.positionOf(4), (line: 0, character: 4), reason: 'an emoji counts as two');
  });

  test('a place outside the text gives the nearest one in it', () {
    final lines = LineIndex('ab\ncd');
    expect(lines.offsetOf(0, 99), 2);
    expect(lines.offsetOf(9, 0), 5);
    expect(lines.offsetOf(-1, 4), 0);
    expect(lines.lineOf(99), 1);
    expect(lines.lineOf(-1), 0);
  });
}
