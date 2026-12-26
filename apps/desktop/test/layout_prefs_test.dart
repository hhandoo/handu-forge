import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/layout_prefs.dart';

void main() {
  test('line numbers in notebooks are on until turned off, and the choice is remembered', () {
    expect(LayoutPrefs.fromJson('{"navCollapsed": true}').notebookLineNumbers, isTrue, reason: 'preferences of an earlier version');
    const on = LayoutPrefs();
    final off = on.copyWith(notebookLineNumbers: false);
    expect(off, isNot(on));
    expect(off.copyWith(navCollapsed: true).notebookLineNumbers, isFalse);
    final read = LayoutPrefs.fromJson(off.toJson());
    expect(read, off);
    expect(read.hashCode, off.hashCode);
  });
}
