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

  test('the width of the list of tables is remembered', () {
    expect(LayoutPrefs.fromJson('{}').modelerTablesWidth, LayoutPrefs.defaultModelerTablesWidth);
    final wide = const LayoutPrefs().copyWith(modelerTablesWidth: 312);
    expect(wide, isNot(const LayoutPrefs()));
    expect(wide.copyWith(navCollapsed: true).modelerTablesWidth, 312);
    expect(LayoutPrefs.fromJson(wide.toJson()), wide);
    expect(LayoutPrefs.fromJson('{"modelerTablesWidth": "wide"}').modelerTablesWidth, LayoutPrefs.defaultModelerTablesWidth);
  });
}
