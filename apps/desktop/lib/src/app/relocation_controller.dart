import 'dart:async';

import 'package:flutter/foundation.dart';

import '../engine/engine.dart';
import 'app_controller.dart' show describeError;

/// How far the question about the data of an earlier version is.
enum RelocationStep {
  /// There is nothing to ask, or it is answered.
  idle,

  /// The engine looks for such data.
  looking,

  /// There is data to move, and it can be moved now.
  offered,

  /// It cannot be moved now: [RelocationController.problem] says why.
  blocked,
  moving,
  failed,

  /// The move was stopped. What it copied is kept for the next one.
  cancelled,
}

/// The move of an earlier version's data, before the engine opens any data.
/// It never starts by itself: a person asks for it ([move]) or goes on with
/// the old folder ([useOldFolder]).
class RelocationController extends ChangeNotifier {
  RelocationController(this.engine);

  final Engine engine;

  RelocationStep step = RelocationStep.idle;

  /// What there is to move; null after a look that failed.
  RelocationPlanDto? plan;

  /// Of the move that runs, or of the last one.
  RelocationProgressDto? progress;

  /// Why it is [RelocationStep.blocked] or [RelocationStep.failed].
  String? problem;

  /// See [RelocationPlanDto.blockedKind].
  String? blockedKind;

  /// Copies of projects that stay although the move began anew.
  List<String> keptCopies = const <String>[];

  /// The engine works on it: nothing else can be asked for meanwhile, except
  /// to stop.
  bool get busy => _work != null;

  /// Whether the running work was told to stop.
  bool get stopping => busy && (_skip || _closing);

  /// From here on the engine finishes what it began.
  bool get canStop => !const <String>{'switching', 'finishing'}.contains(progress?.phase);

  /// Whether the data was moved since the app started.
  bool moved = false;

  static const Duration _again = Duration(seconds: 2);
  static const Duration _repeat = Duration(milliseconds: 500);

  /// Completes with whether the engine may open the data.
  Completer<bool>? _open;
  Future<void>? _work;
  Timer? _poll;
  bool _skip = false;
  bool _closing = false;
  bool _disposed = false;

  /// Looks for data to move and, if there is some, waits for the person's
  /// answer. True when the engine may open the data, in whichever folder it
  /// is then; false when the app is closing instead. Never throws.
  Future<bool> beforeOpening() {
    if (_closing || _disposed) {
      return Future<bool>.value(false);
    }
    final open = _open = Completer<bool>();
    step = RelocationStep.looking;
    plan = null;
    progress = null;
    keptCopies = const <String>[];
    unawaited(_run(_look));
    return open.future;
  }

  /// Moves the data, or tries it again.
  Future<void> move() => _run(_move);

  /// Looks again, for a move that could not begin.
  Future<void> lookAgain() => _run(_look);

  /// What "Try again" does.
  Future<void> retry() => plan == null || (step == RelocationStep.blocked && !_wanted) ? lookAgain() : move();

  /// Whether the person has asked for the move, so that trying again starts it.
  bool _wanted = false;

  /// Deletes what the last attempts copied and offers the move again.
  Future<void> startOver() => _run(() async {
    try {
      final kept = await engine.relocationStartOver();
      if (!_disposed) {
        keptCopies = kept;
        await _look();
      }
    } catch (e) {
      _fail(describeError(e));
    }
  });

  /// Goes on with the old folder. A move that runs is stopped first.
  void useOldFolder() {
    _skip = true;
    if (busy) {
      _notify();
      unawaited(_stopWork());
    } else {
      _decide(true);
    }
  }

  /// For an app that closes: stops what runs, which would otherwise count as
  /// a failed attempt, and opens no data. Completes when the work is over.
  Future<void> close() async {
    _closing = true;
    _poll?.cancel();
    if (busy) {
      _notify();
      await _stopWork();
    }
    _decide(false);
  }

  /// One piece of work at a time.
  Future<void> _run(Future<void> Function() work) async {
    if (busy || _closing || _disposed) {
      return;
    }
    _poll?.cancel();
    _skip = false;
    final done = Completer<void>();
    _work = done.future;
    try {
      await work();
    } finally {
      _work = null;
      done.complete();
    }
    if (_disposed) {
      return;
    }
    if (!_closing) {
      if (_skip) {
        _decide(true);
      } else if (step == RelocationStep.blocked && blockedKind == 'being_moved') {
        // The other window will be done at some time.
        _poll = Timer(_again, () => unawaited(lookAgain()));
      }
    }
    _notify();
  }

  /// A cancel that comes just before the work begins is forgotten by the
  /// engine, so it is repeated.
  Future<void> _stopWork() async {
    while (_work != null && !_disposed) {
      final work = _work!;
      unawaited(engine.cancelRelocation().catchError((Object _) {}));
      await work.timeout(_repeat, onTimeout: () {});
    }
  }

  Future<void> _look() async {
    try {
      _notify();
      final found = await engine.relocationPlan();
      if (_disposed) {
        return;
      }
      plan = found;
      problem = found?.blocked;
      blockedKind = found?.blockedKind;
      if (found == null) {
        // Also when another window has just moved it.
        if (!_closing) {
          _decide(true);
        }
      } else if (problem != null) {
        step = RelocationStep.blocked;
      } else {
        step = RelocationStep.offered;
        _wanted = false;
      }
    } catch (e) {
      plan = null;
      _fail(describeError(e));
    }
  }

  Future<void> _move() async {
    _wanted = true;
    step = RelocationStep.moving;
    progress = null;
    problem = null;
    blockedKind = null;
    _notify();
    try {
      await for (final p in engine.runRelocation()) {
        if (_disposed) {
          return;
        }
        progress = p;
        _notify();
      }
    } catch (e) {
      _fail(describeError(e));
      return;
    }
    final last = progress;
    if (last == null || !last.finished) {
      _fail('The move ended without an answer.');
    } else if (last.cancelled) {
      step = RelocationStep.cancelled;
    } else if (last.error case final String why) {
      _fail(why);
      if (last.blockedKind case final String kind) {
        step = RelocationStep.blocked;
        blockedKind = kind;
      }
    } else {
      moved = true;
      if (!_closing) {
        _decide(true);
      }
    }
  }

  void _fail(String why) {
    step = RelocationStep.failed;
    problem = why;
    blockedKind = null;
  }

  void _decide(bool open) {
    _poll?.cancel();
    final waiting = _open;
    _open = null;
    if (waiting != null && !waiting.isCompleted) {
      if (open) {
        step = RelocationStep.idle;
      }
      waiting.complete(open);
      _notify();
    }
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    if (busy) {
      unawaited(engine.cancelRelocation().catchError((Object _) {}));
    }
    _decide(false);
    super.dispose();
  }
}

/// An engine text as a sentence of its own. A first word that is a name or a
/// path stays as it is.
String asSentence(String text) {
  final t = text.trim();
  if (t.isEmpty) {
    return t;
  }
  final plain = RegExp(r"^[a-z]+(?=[\s,'])").hasMatch(t);
  final start = plain ? t.replaceRange(0, 1, t[0].toUpperCase()) : t;
  return RegExp(r'[.!?…]$').hasMatch(start) ? start : '$start.';
}
