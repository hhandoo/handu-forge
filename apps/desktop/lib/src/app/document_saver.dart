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

  /// The last project change this was flushed for.
  ProjectChange? _change;
  int _document = 0;

  bool get dirty {
    final text = current();
    return text != null && text != _saved;
  }

  /// Whether nothing is unsaved and nothing is being written.
  bool get _settled => !dirty && _running == null && _held == null;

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
  ///
  /// While the engine changes the project this waits: the text would go into
  /// whichever project is open by then.
  Future<bool> flush() async {
    _timer?.cancel();
    ProjectChange._join(this);
    while (true) {
      final Future<void>? busy = _held ?? _change?._hold ?? _running;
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

/// One change of the open project, as the documents in it see it.
///
/// The handlers of `AppController.addBeforeProjectChange` run in a zone that
/// carries the change. Each [DocumentSaver] they flush takes part in it by
/// that alone: its handler runs again when the document was edited since, and
/// it writes nothing from [hold] to [end].
class ProjectChange {
  final Map<DocumentSaver, Set<Future<void> Function()>> _savers = <DocumentSaver, Set<Future<void> Function()>>{};
  final Completer<void> _over = Completer<void>();
  bool _holding = false;

  /// Completes when the change is done, called off or failed.
  Future<void> get over => _over.future;

  Future<void>? get _hold => _holding && !_over.isCompleted ? _over.future : null;

  Future<void> run(Future<void> Function() handler) =>
      runZoned(handler, zoneValues: <Object?, Object?>{ProjectChange: (change: this, handler: handler)});

  /// The handlers whose documents were edited after they had saved them.
  Set<Future<void> Function()> get unsaved => <Future<void> Function()>{
    for (final MapEntry(key: saver, value: handlers) in _savers.entries)
      if (!saver._settled) ...handlers,
  };

  /// The engine changes the project from here on.
  void hold() => _holding = true;

  /// The documents of the old project are closed, or it stays open after all.
  void end() => _over.complete();

  static void _join(DocumentSaver saver) {
    if (Zone.current[ProjectChange] case (:final ProjectChange change, :final Future<void> Function() handler)
        // A timer started by a handler still carries the change later on.
        when !change._over.isCompleted) {
      (change._savers[saver] ??= <Future<void> Function()>{}).add(handler);
      saver._change = change;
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
