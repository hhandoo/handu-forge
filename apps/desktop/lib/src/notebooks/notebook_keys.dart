import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'notebook_controller.dart';

/// Whether an input method composes a word in the field that has the focus:
/// the keys are its own then.
bool get composingNow {
  final field = FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>();
  final range = field?.textEditingValue.composing;
  return range != null && range.isValid && !range.isCollapsed;
}

/// The keys of the notebook's cells: those that run a cell, and those that
/// are commands while a cell has the focus but its text has not.
class NotebookKeys {
  NotebookKeys(this.notebook, {required this.onDelete, required this.onRetype});

  final NotebookController notebook;

  /// Deletes a cell; may ask first.
  final void Function(String id) onDelete;

  /// Changes the type of a cell; may ask first. True when it was changed.
  final Future<bool> Function(String id, String type) onRetype;

  /// How soon the second D has to follow the first.
  static const Duration twice = Duration(seconds: 1);

  /// The cell for which D was pressed once.
  String? _first;
  Timer? _timer;

  void dispose() => _timer?.cancel();

  /// Shift+Enter runs [cell] and goes on, Ctrl+Enter runs it and stays,
  /// Alt+Enter runs it and adds one below.
  KeyEventResult run(NbCell cell, KeyEvent event) {
    final enter = event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (event is KeyUpEvent || !enter) {
      return KeyEventResult.ignored;
    }
    final keys = HardwareKeyboard.instance;
    final shift = keys.isShiftPressed;
    final alt = keys.isAltPressed;
    final primary = keys.isControlPressed || (defaultTargetPlatform == TargetPlatform.macOS && keys.isMetaPressed);
    if ((shift || alt || primary) && composingNow) {
      return KeyEventResult.skipRemainingHandlers;
    }
    final Future<void> Function()? action = switch ((shift, primary, alt)) {
      (true, false, false) => notebook.runSelectedAndAdvance,
      (false, false, true) => () => notebook.runSelectedAndAdvance(insert: true),
      (false, true, false) => () => notebook.runCell(cell.id),
      _ => null,
    };
    if (action == null) {
      return KeyEventResult.ignored;
    }
    // Held: it ran already, and is not a new line in the text either.
    if (event is! KeyRepeatEvent) {
      if (notebook.selectedId != cell.id) {
        notebook.select(cell.id);
      }
      unawaited(action());
    }
    return KeyEventResult.handled;
  }

  /// A key pressed on a cell but not in its text. Only to be called when the
  /// focus is there. It is for the selected cell: the focus follows the
  /// selection with the next frame, and keys may come faster.
  KeyEventResult command(KeyEvent event) {
    final id = notebook.cell(notebook.selectedId ?? '')?.id;
    final keys = HardwareKeyboard.instance;
    if (event is KeyUpEvent || notebook.locked) {
      return KeyEventResult.ignored;
    }
    final first = _first;
    if (event is KeyDownEvent) {
      _timer?.cancel();
      _first = null;
    }
    if (keys.isControlPressed || keys.isShiftPressed || keys.isAltPressed || keys.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (id != null && (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.arrowDown)) {
      final cells = notebook.cells;
      final to = cells.indexWhere((NbCell c) => c.id == id) + (key == LogicalKeyboardKey.arrowUp ? -1 : 1);
      notebook.focusOutside(to >= 0 && to < cells.length ? cells[to].id : id);
      return KeyEventResult.handled;
    }
    final VoidCallback? action = switch (key) {
      LogicalKeyboardKey.keyA => () => notebook.focusOutside(notebook.addCell('code', before: id)),
      LogicalKeyboardKey.keyB => () => notebook.focusOutside(notebook.addCell('code', after: id)),
      LogicalKeyboardKey.keyZ when notebook.deletedCount > 0 => notebook.undoDelete,
      LogicalKeyboardKey.keyM when id != null => () => unawaited(_retype(id, 'markdown')),
      LogicalKeyboardKey.keyY when id != null => () => unawaited(_retype(id, 'code')),
      LogicalKeyboardKey.keyD when id != null => () => _delete(id, again: first == id),
      LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter when id != null => () {
        notebook
          ..hide(id, code: false)
          ..focusCell(id);
      },
      _ => null,
    };
    if (action == null) {
      return KeyEventResult.ignored;
    }
    if (event is! KeyRepeatEvent) {
      action();
    }
    return KeyEventResult.handled;
  }

  Future<void> _retype(String id, String type) async {
    if (notebook.cell(id)?.running ?? false) {
      notebook.app.notify('The type of a running cell cannot be changed.', isError: true);
      return;
    }
    if (await onRetype(id, type)) {
      notebook.focusOutside(id);
    }
  }

  void _delete(String id, {required bool again}) {
    if (again) {
      onDelete(id);
    } else {
      _first = id;
      _timer = Timer(twice, () => _first = null);
    }
  }
}
