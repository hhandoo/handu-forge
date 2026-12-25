import 'dart:async';

import 'package:flutter/widgets.dart';

import 'app_controller.dart' show describeError;

/// Saves the text of one open document whenever it changes.
///
/// Saves never overlap: an older one that ended last would put old content
/// into the file. A save that fails keeps the document unsaved, with the
/// reason in [error], until a later one works.
class DocumentSaver {
  DocumentSaver({required this.delay, required this.current, required this.write, required this.onError, required this.changed});

  /// How long autosave waits after the last edit.
  final Duration delay;

  /// The document as it is now; null when none is open that can be saved.
  final String? Function() current;
  final Future<void> Function(String text) write;

  /// Told why a save failed, once for each reason and not on every try.
  final void Function(String why) onError;

  /// Called when [saving] or [error] changed.
  final VoidCallback changed;

  bool saving = false;
  String? error;

  /// What the file holds, as far as is known.
  String? get saved => _saved;
  String? _saved;
  Timer? _timer;

  /// The save in progress.
  Future<bool>? _running;

  /// While set, no save starts; see [exclusive].
  Future<void>? _held;
  int _document = 0;

  bool get dirty {
    final text = current();
    return text != null && text != _saved;
  }

  /// Another document is open, whose file holds [text]; null when none is.
  void opened(String? text) {
    _timer?.cancel();
    _document++;
    _saved = text;
    error = null;
  }

  /// Save a moment after the last edit.
  void schedule() {
    _timer?.cancel();
    _timer = Timer(delay, () => unawaited(flush()));
  }

  /// Forget the save [schedule] planned.
  void cancel() => _timer?.cancel();

  /// Save now until nothing is unsaved, edits made during a save included.
  /// False when a save failed. Never throws.
  Future<bool> flush() async {
    _timer?.cancel();
    while (true) {
      final Future<void>? busy = _held ?? _running;
      if (busy != null) {
        await busy;
        continue;
      }
      final text = current();
      if (text == null || text == _saved) {
        if (error != null) {
          // Undone back to what the file holds.
          error = null;
          changed();
        }
        return true;
      }
      if (!await (_running = _write(text).whenComplete(() => _running = null))) {
        return false;
      }
    }
  }

  Future<bool> _write(String text) async {
    final document = _document;
    saving = true;
    changed();
    try {
      await write(text);
      if (document == _document) {
        _saved = text;
        error = null;
      }
      return true;
    } catch (e) {
      final why = describeError(e);
      if (error != why) {
        onError(why);
      }
      if (document == _document) {
        error = why;
      }
      return false;
    } finally {
      saving = false;
      changed();
    }
  }

  /// Run [action] after the save in progress, and start no other until it is
  /// done: a save that ends after a deletion would bring the file back.
  /// [action] must not call [flush].
  Future<void> exclusive(Future<void> Function() action) async {
    while (_held != null) {
      await _held;
    }
    final done = Completer<void>();
    _held = done.future;
    try {
      await _running;
      await action();
    } finally {
      _held = null;
      done.complete();
    }
  }
}

/// Lets the field that is being typed in hand over its text: fields do that
/// when they lose the focus, and a shortcut or the window's close button does
/// not take it from them. What had the focus before gets it back, so that
/// shortcuts go on working.
Future<void> commitFocusedField() async {
  final focus = FocusManager.instance.primaryFocus;
  if (focus?.context?.findAncestorWidgetOfExactType<EditableText>() == null) {
    return;
  }
  focus!.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
  // The focus moves in a microtask that is already in the queue.
  await Future<void>.microtask(() {});
}
