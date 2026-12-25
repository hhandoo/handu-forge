import 'dart:async';
import 'dart:io';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../shell/brand.dart';
import '../shell/window_frame.dart';
import 'app_controller.dart';

/// Shown instead of the workbench when the start failed: what went wrong,
/// where the files are, and another try.
class StartupFailure extends StatefulWidget {
  const StartupFailure({super.key, required this.app, required this.window, this.onQuit, this.openFolder = _openFolder});

  final AppController app;
  final WindowFrame window;

  /// Ends the app; null hides the button.
  final VoidCallback? onQuit;

  /// Shows a folder in the desktop's file manager; false when it could not.
  final Future<bool> Function(String path) openFolder;

  static Future<bool> _openFolder(String path) => launchUrl(Uri.directory(path));

  @override
  State<StartupFailure> createState() => _StartupFailureState();
}

class _StartupFailureState extends State<StartupFailure> {
  /// Whether there is a log folder to open.
  bool _hasLogs = false;

  /// What a button did, when it cannot be seen otherwise.
  String _note = '';

  @override
  void initState() {
    super.initState();
    unawaited(_lookForLogs());
  }

  /// Another try may have failed so fast that this screen never left.
  @override
  void didUpdateWidget(StartupFailure old) {
    super.didUpdateWidget(old);
    unawaited(_lookForLogs());
  }

  Future<void> _lookForLogs() async {
    final logs = widget.app.startupPaths?.logDir;
    final there = logs != null && await Directory(logs).exists();
    if (mounted && there != _hasLogs) {
      setState(() => _hasLogs = there);
    }
  }

  String get _message => describeError(widget.app.startupError ?? 'The cause is not known.');

  String _details() {
    final app = widget.app;
    final paths = app.startupPaths;
    return <String>[
      '$productName ${app.version ?? '(version not known)'} could not start',
      '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      _message,
      if (paths != null) ...<String>['Data folder: ${paths.dataDir}', 'Log folder: ${paths.logDir}'],
    ].join('\n');
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _details()));
    if (mounted) {
      setState(() => _note = 'Details copied.');
    }
  }

  Future<void> _openLogs() async {
    var opened = false;
    try {
      opened = await widget.openFolder(widget.app.startupPaths!.logDir);
    } on Object {
      // Said below: no file manager answered.
    }
    if (mounted) {
      setState(() => _note = opened ? '' : 'The folder could not be opened.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final paths = widget.app.startupPaths;
    final about = widget.app.version == null
        ? 'The installation may be damaged. Reinstalling keeps your data.'
        : "Your projects were not changed. The app's own database is backed up before any upgrade."
              '${paths?.logging ?? false ? ' Details are in the log file.' : ''}';
    final muted = context.text.bodySmall?.copyWith(color: c.textMuted);
    return Scaffold(
      body: Column(
        children: <Widget>[
          PlainTitleBar(window: widget.window, title: productName),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                primary: false,
                padding: const EdgeInsets.all(HdsSpace.xxl),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: HdsSize.dialogMd),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(Icons.error_outline, size: HdsSize.iconEmpty, color: c.danger),
                          const SizedBox(width: HdsSpace.md),
                          Expanded(
                            child: Semantics(header: true, child: Text('$productName could not start', style: context.text.headlineSmall)),
                          ),
                        ],
                      ),
                      const SizedBox(height: HdsSpace.lg),
                      SelectableText(_message, key: const ValueKey<String>('startup-error')),
                      const SizedBox(height: HdsSpace.lg),
                      Text(about, style: muted),
                      if (paths != null) ...<Widget>[
                        const SizedBox(height: HdsSpace.lg),
                        _folder('Data folder', paths.dataDir, muted),
                        const SizedBox(height: HdsSpace.xs),
                        _folder('Log folder', paths.logDir, muted),
                      ],
                      const SizedBox(height: HdsSpace.xl),
                      Wrap(
                        spacing: HdsSpace.md,
                        runSpacing: HdsSpace.md,
                        children: <Widget>[
                          FilledButton(
                            key: const ValueKey<String>('startup-retry'),
                            autofocus: true,
                            onPressed: () => unawaited(widget.app.retry()),
                            child: const Text('Try again'),
                          ),
                          OutlinedButton(
                            key: const ValueKey<String>('startup-copy'),
                            onPressed: () => unawaited(_copy()),
                            child: const Text('Copy details'),
                          ),
                          if (_hasLogs)
                            OutlinedButton(
                              key: const ValueKey<String>('startup-logs'),
                              onPressed: () => unawaited(_openLogs()),
                              child: const Text('Open log folder'),
                            ),
                          if (widget.onQuit != null)
                            OutlinedButton(
                              key: const ValueKey<String>('startup-quit'),
                              onPressed: widget.onQuit,
                              child: const Text('Quit'),
                            ),
                        ],
                      ),
                      const SizedBox(height: HdsSpace.md),
                      Semantics(liveRegion: true, child: Text(_note, style: muted)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _folder(String label, String path, TextStyle? style) => SelectableText('$label: $path', style: style);
}
