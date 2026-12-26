import 'dart:math' as math;

import 'package:flutter/services.dart';

/// One change of a text: at [start], [removed] became [inserted].
class _Step {
  _Step(this.start, this.removed, this.inserted, this.before, this.after);

  int start;
  String removed;
  String inserted;

  /// The selection before and after the change.
  final TextSelection before;
  TextSelection after;

  int get size => removed.length + inserted.length;
}

/// The undo history of one text. It belongs to the text and not to the field
/// that shows it, so it outlives the field: a cell of a notebook that is
/// scrolled away, collapsed or shown as a preview can still be undone.
///
/// Typed characters are undone by words, repeated deletions together, and
/// every other change by itself. What an input method composes is one change,
/// from before it began to what it hands over.
class CodeHistory {
  /// The oldest steps are dropped beyond this many, or beyond [maxSize]
  /// characters in all steps.
  static const int maxSteps = 1000;
  static const int maxSize = 4000000;

  final List<_Step> _past = <_Step>[];
  final List<_Step> _future = <_Step>[];
  int _size = 0;

  /// Whether the last step may still grow.
  bool _open = false;

  /// The text before the input method began to compose.
  TextEditingValue? _composedFrom;

  bool get canUndo => _past.isNotEmpty;
  bool get canRedo => _future.isNotEmpty;

  /// The next change is a step of its own.
  void seal() => _open = false;

  /// The text went from [old] to [next].
  void record(TextEditingValue old, TextEditingValue next) {
    if (next.isComposingRangeValid && !next.composing.isCollapsed) {
      _composedFrom ??= old;
      return;
    }
    final from = _composedFrom ?? old;
    _composedFrom = null;
    if (from.text == next.text) {
      if (from.selection != next.selection) {
        seal();
      }
      return;
    }
    for (final s in _future) {
      _size -= s.size;
    }
    _future.clear();

    final step = _difference(from, next);
    final typed = _isTyped(step, next.selection);
    final erased = step.inserted.isEmpty && step.removed.length <= 4 && !step.removed.contains('\n');
    if (!(_open && _past.isNotEmpty && _join(_past.last, step, typed: typed, erased: erased))) {
      _past.add(step);
    }
    _size += step.size;
    _open = typed || erased;
    var drop = 0;
    while (_past.length - drop > 1 && (_past.length - drop > maxSteps || _size > maxSize)) {
      _size -= _past[drop++].size;
    }
    _past.removeRange(0, drop);
  }

  static _Step _difference(TextEditingValue from, TextEditingValue to) {
    final a = from.text;
    final b = to.text;
    final shorter = math.min(a.length, b.length);
    // Among equal characters the cursor tells which ones changed.
    final most = from.selection.isValid && to.selection.isValid
        ? math.min(shorter, math.min(from.selection.start, to.selection.start))
        : shorter;
    var head = 0;
    while (head < most && a.codeUnitAt(head) == b.codeUnitAt(head)) {
      head++;
    }
    var tail = 0;
    while (tail < shorter - head && a.codeUnitAt(a.length - 1 - tail) == b.codeUnitAt(b.length - 1 - tail)) {
      tail++;
    }
    return _Step(head, a.substring(head, a.length - tail), b.substring(head, b.length - tail), from.selection, to.selection);
  }

  /// One character put in at the cursor.
  static bool _isTyped(_Step s, TextSelection after) =>
      s.inserted != '\n' && s.inserted.runes.length == 1 && after.isCollapsed && after.baseOffset == s.start + s.inserted.length;

  static bool _isSpace(String s) => s.trim().isEmpty;

  static bool _join(_Step last, _Step next, {required bool typed, required bool erased}) {
    if (typed && next.removed.isEmpty && last.inserted.isNotEmpty) {
      if (next.start != last.start + last.inserted.length ||
          (_isSpace(next.inserted) && !_isSpace(last.inserted.substring(last.inserted.length - 1)))) {
        return false;
      }
      last.inserted += next.inserted;
    } else if (erased && last.inserted.isEmpty) {
      if (next.start + next.removed.length == last.start) {
        last
          ..start = next.start
          ..removed = next.removed + last.removed;
      } else if (next.start == last.start) {
        last.removed += next.removed;
      } else {
        return false;
      }
    } else {
      return false;
    }
    last.after = next.after;
    return true;
  }

  /// [text] without its last change, which can then be made again; null when
  /// there is none.
  TextEditingValue? undo(String text) {
    if (_past.isEmpty) {
      return null;
    }
    final s = _past.removeLast();
    _future.add(s);
    return _replay(text, s.start, s.inserted, s.removed, s.before);
  }

  /// [text] with the change made again that was undone last.
  TextEditingValue? redo(String text) {
    if (_future.isEmpty) {
      return null;
    }
    final s = _future.removeLast();
    _past.add(s);
    return _replay(text, s.start, s.removed, s.inserted, s.after);
  }

  TextEditingValue _replay(String text, int start, String out, String back, TextSelection selection) {
    _open = false;
    _composedFrom = null;
    return TextEditingValue(
      text: text.replaceRange(start, start + out.length, back),
      selection: selection.isValid ? selection : TextSelection.collapsed(offset: start + back.length),
    );
  }
}
