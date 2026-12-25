import 'package:flutter/services.dart';

/// A text with its cursor written as `|`, or a selection between two of them.
TextEditingValue marked(String s) {
  final first = s.indexOf('|');
  final second = s.indexOf('|', first + 1);
  final text = s.replaceAll('|', '');
  return TextEditingValue(
    text: text,
    selection: TextSelection(baseOffset: first, extentOffset: second < 0 ? first : second - 1),
  );
}

/// The reverse of [marked].
String show(TextEditingValue v) {
  final sel = v.selection;
  final s = v.text.replaceRange(sel.end, sel.end, '|');
  return sel.isCollapsed ? s : s.replaceRange(sel.start, sel.start, '|');
}
