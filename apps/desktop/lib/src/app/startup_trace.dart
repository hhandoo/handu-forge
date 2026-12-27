import 'dart:async';
import 'dart:convert';
import 'dart:developer' show Timeline;
import 'dart:io';

import '../engine/engine.dart';

/// When each step of a start was reached, in microseconds since the process
/// began. The names are fixed (the engine refuses others), so nothing about
/// the user can get into the log this way.
class StartupTrace {
  /// [processStart] is the monotonic clock when the process began, as the
  /// Linux runner passes it. Without a believable one the times count from
  /// here.
  StartupTrace({int? processStart, int Function()? clock}) : _clock = clock ?? _monotonic {
    final now = _clock();
    final sinceStart = processStart == null ? -1 : now - processStart;
    fromProcessStart = sinceStart >= 0 && sinceStart < _tooLong.inMicroseconds;
    _origin = fromProcessStart ? processStart! : now;
    mark('dart_main');
  }

  static const Duration _tooLong = Duration(minutes: 10);
  static int _monotonic() => Timeline.now;

  final int Function() _clock;
  late final int _origin;

  /// False when the times count from the start of the Dart code instead.
  late final bool fromProcessStart;

  final Map<String, int> _marks = <String, int>{};

  Map<String, int> get marks => Map<String, int>.unmodifiable(_marks);

  /// Notes that [name] was reached now; a later mark of the same name (a
  /// retry) replaces it.
  void mark(String name) => _marks[name] = _clock() - _origin;

  /// Writes the times, with the engine's own [stages], to the local log and,
  /// with `HDS_STARTUP_TRACE=1`, to stderr. Never throws.
  Future<void> report(Engine engine, List<StartupStageDto> stages, {Map<String, String>? environment, StringSink? sink}) async {
    if ((environment ?? Platform.environment)['HDS_STARTUP_TRACE'] == '1') {
      (sink ?? stderr).writeln(
        'hf-dart ${jsonEncode(<String, Object>{
          'from': fromProcessStart ? 'process start' : 'dart_main',
          'marks_us': _marks,
          'engine_us': <String, int>{for (final StartupStageDto s in stages) s.name: s.micros},
        })}',
      );
    }
    try {
      await engine.recordStartup(<StartupStageDto>[
        for (final MapEntry<String, int> m in _marks.entries) StartupStageDto(name: m.key, micros: m.value),
        ...stages,
      ]);
    } on Object {
      // A start that worked is not worth a message about its own timing.
    }
  }
}
