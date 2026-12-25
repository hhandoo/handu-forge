import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/shell/window_frame.dart';
import 'package:handu_forge/src/shell/window_launch.dart';

void main() {
  group('WindowLaunch', () {
    test('reads what the runner appended', () {
      final launch = WindowLaunch.parse(const <String>['--hf-frame=app', '--hf-window-file=/tmp/a b/window.ini', '--hf-start-us=12345']);
      expect(launch.frame, FramePolicy.app);
      expect(launch.file, '/tmp/a b/window.ini');
      expect(launch.startMicros, 12345);
    });

    test('the last value wins, so the user cannot override the runner', () {
      final launch = WindowLaunch.parse(const <String>[
        '--hf-frame=app',
        '--hf-window-file=/typed',
        '--new-window',
        '--hf-start-us=1',
        '--hf-frame=system',
        '--hf-window-file=/runner=1',
        '--hf-start-us=2',
      ]);
      expect(launch.frame, FramePolicy.system);
      expect(launch.file, '/runner=1');
      expect(launch.startMicros, 2);
    });

    test('missing and bad values are null', () {
      for (final args in const <List<String>>[
        <String>[],
        <String>['--hf-frame', '--hf-window-file', '--hf-start-us'],
        <String>['--hf-frame=none', '--hf-window-file=', '--hf-start-us=soon'],
        <String>['--hf-frame=app', '--hf-start-us=5', '--hf-frame=', '--hf-start-us=-5'],
      ]) {
        final launch = WindowLaunch.parse(args);
        expect(launch.frame, isNull, reason: '$args');
        expect(launch.file, isNull, reason: '$args');
        expect(launch.startMicros, isNull, reason: '$args');
      }
    });
  });

  group('WindowSettings', () {
    test('round-trips through the file format', () {
      const settings = WindowSettings(systemFrame: true, width: 1444, height: 901, maximized: true);
      expect(WindowSettings.parse(settings.toIni()), settings);
      expect(WindowSettings.parse(const WindowSettings().toIni()), const WindowSettings());
    });

    test('ignores unknown keys, other groups, comments and Windows line ends', () {
      const ini = '# note\r\n[other]\r\nwidth=9999\r\n[window]\r\nversion = 1\r\ncolour=red\r\nwidth = 1000\r\nmaximized=true\r\n';
      expect(WindowSettings.parse(ini), const WindowSettings(width: 1000, maximized: true));
    });

    test('damaged text and unknown versions give the defaults', () {
      for (final ini in <String>[
        '',
        'nonsense',
        '\u0000\u0001',
        '[window]\nwidth=1000\n',
        '[window]\nversion=2\nframe=system\nwidth=1000\n',
        'version=1\nframe=system\n',
      ]) {
        expect(WindowSettings.parse(ini), const WindowSettings(), reason: ini);
      }
    });

    test('sizes are kept in the range the runner accepts', () {
      expect(WindowSettings.parse('[window]\nversion=1\nwidth=1\nheight=-4\n'), const WindowSettings(width: 800, height: 560));
      expect(WindowSettings.parse('[window]\nversion=1\nwidth=99999\nheight=99999\n'), const WindowSettings(width: 16384, height: 16384));
      expect(WindowSettings.parse('[window]\nversion=1\nwidth=wide\nheight=\n'), const WindowSettings());
    });
  });

  group('WindowSettingsStore', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('hf-window'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('no file gives the defaults; saving creates the folder and leaves only the file', () async {
      final store = WindowSettingsStore('${dir.path}/config/window.ini');
      expect(await store.load(), const WindowSettings());
      await store.save(const WindowSettings(width: 1111));
      expect(await store.load(), const WindowSettings(width: 1111));
      expect(Directory('${dir.path}/config').listSync().map((FileSystemEntity e) => e.path), <String>[store.path]);
    });

    test('a file that is not text gives the defaults', () async {
      final store = WindowSettingsStore('${dir.path}/window.ini');
      File(store.path).writeAsBytesSync(<int>[0xff, 0xfe, 0x00, 0xc3]);
      expect(await store.load(), const WindowSettings());
    });

    test('saves run in the order they were asked for', () async {
      final store = WindowSettingsStore('${dir.path}/window.ini');
      await Future.wait(<Future<void>>[for (var i = 0; i < 25; i++) store.save(WindowSettings(width: 1000 + i))]);
      expect(await store.load(), const WindowSettings(width: 1024));
    });

    test('a failed save is reported, keeps the old file and does not stop the next', () async {
      final target = '${dir.path}/folder/window.ini';
      final store = WindowSettingsStore(target);
      // A file where the folder should be.
      final blocker = File('${dir.path}/folder')..writeAsStringSync('x');
      await expectLater(store.save(const WindowSettings(width: 1001)), throwsA(isA<FileSystemException>()));
      blocker.deleteSync();
      await store.save(const WindowSettings(width: 1002));
      expect(await store.load(), const WindowSettings(width: 1002));

      // The rename cannot replace a folder; no temporary file stays behind.
      final odd = WindowSettingsStore('${dir.path}/odd');
      Directory('${dir.path}/odd/inside').createSync(recursive: true);
      await expectLater(odd.save(const WindowSettings()), throwsA(isA<FileSystemException>()));
      expect(dir.listSync().where((FileSystemEntity e) => e.path.endsWith('.part')), isEmpty);
    });
  });
}
