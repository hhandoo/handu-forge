import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'window_frame.dart';

/// What the Linux runner decided before Dart started, passed as arguments
/// (`linux/runner/my_application.cc`). Null where the runner said nothing, as
/// on every other system.
@immutable
class WindowLaunch {
  const WindowLaunch({this.frame, this.file, this.startMicros});

  /// Reads the runner's arguments. It appends them, so the last occurrence of
  /// each counts and one typed by the user cannot win.
  factory WindowLaunch.parse(List<String> args) {
    String? last(String name) {
      final prefix = '--$name=';
      final found = args.lastIndexWhere((String a) => a.startsWith(prefix));
      return found < 0 ? null : args[found].substring(prefix.length);
    }

    final file = last('hf-window-file');
    final start = int.tryParse(last('hf-start-us') ?? '');
    return WindowLaunch(
      frame: switch (last('hf-frame')) {
        'app' => FramePolicy.app,
        'system' => FramePolicy.system,
        _ => null,
      },
      file: file == null || file.isEmpty ? null : file,
      startMicros: start == null || start < 0 ? null : start,
    );
  }

  /// Who draws the frame of this window.
  final FramePolicy? frame;

  /// The window settings file, whether it exists or not.
  final String? file;

  /// The monotonic clock, in microseconds, when the process started.
  final int? startMicros;
}

/// How the next start opens the window. The runner reads the same file before
/// the engine exists (`linux/runner/window_config.cc`), so both must agree on
/// its keys, limits and defaults.
@immutable
class WindowSettings {
  const WindowSettings({this.systemFrame = false, this.width = 1280, this.height = 800, this.maximized = false});

  /// Unknown keys are ignored; a damaged text or an unknown version gives the
  /// defaults.
  factory WindowSettings.parse(String ini) {
    final values = <String, String>{};
    var group = '';
    for (final raw in ini.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) {
        continue;
      }
      if (line.startsWith('[') && line.endsWith(']')) {
        group = line.substring(1, line.length - 1);
        continue;
      }
      final eq = line.indexOf('=');
      if (eq > 0 && group == 'window') {
        values[line.substring(0, eq).trim()] = line.substring(eq + 1).trim();
      }
    }
    const defaults = WindowSettings();
    if (values['version'] != '1') {
      return defaults;
    }
    return WindowSettings(
      systemFrame: values['frame'] == 'system',
      width: (int.tryParse(values['width'] ?? '') ?? defaults.width).clamp(minWidth, maxSize),
      height: (int.tryParse(values['height'] ?? '') ?? defaults.height).clamp(minHeight, maxSize),
      maximized: values['maximized'] == 'true',
    );
  }

  static const int minWidth = 800;
  static const int minHeight = 560;
  static const int maxSize = 16384;

  final bool systemFrame;
  final int width;
  final int height;
  final bool maximized;

  WindowSettings copyWith({bool? systemFrame, int? width, int? height, bool? maximized}) => WindowSettings(
    systemFrame: systemFrame ?? this.systemFrame,
    width: width ?? this.width,
    height: height ?? this.height,
    maximized: maximized ?? this.maximized,
  );

  String toIni() =>
      '[window]\n'
      'version=1\n'
      'frame=${systemFrame ? 'system' : 'app'}\n'
      'width=$width\n'
      'height=$height\n'
      'maximized=$maximized\n';

  @override
  bool operator ==(Object other) =>
      other is WindowSettings &&
      other.systemFrame == systemFrame &&
      other.width == width &&
      other.height == height &&
      other.maximized == maximized;

  @override
  int get hashCode => Object.hash(systemFrame, width, height, maximized);

  @override
  String toString() => 'WindowSettings(${systemFrame ? 'system' : 'app'}, $width x $height${maximized ? ', maximized' : ''})';
}

/// Reads and writes the window settings file.
class WindowSettingsStore {
  WindowSettingsStore(this.path);

  final String path;
  Future<void> _last = Future<void>.value();

  /// The saved settings, or the defaults if there are none or they cannot be
  /// read.
  Future<WindowSettings> load() async {
    try {
      return WindowSettings.parse(await File(path).readAsString());
    } on FileSystemException {
      return const WindowSettings();
    } on FormatException {
      return const WindowSettings();
    }
  }

  /// Replaces the file in one step, so the next start never reads half of it.
  /// Saves run one after the other, in the order they were asked for.
  Future<void> save(WindowSettings settings) => _next(() => _write(settings));

  /// Changes the settings in the file as it is now: another window
  /// (`--new-window`) may have saved since this one read it.
  Future<void> update(WindowSettings Function(WindowSettings saved) change) => _next(() async {
    final saved = await load();
    final settings = change(saved);
    if (settings != saved) {
      await _write(settings);
    }
  });

  Future<void> _next(Future<void> Function() action) {
    final done = _last.then((_) => action());
    // A failed save is reported to its caller and does not stop later ones.
    _last = done.then((_) {}, onError: (Object _) {});
    return done;
  }

  Future<void> _write(WindowSettings settings) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    final part = File('$path.$pid.part');
    try {
      await part.writeAsString(settings.toIni(), flush: true);
      await part.rename(path);
    } on FileSystemException {
      try {
        await part.delete();
      } on FileSystemException {
        // It was never written.
      }
      rethrow;
    }
  }
}
