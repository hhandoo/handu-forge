import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/scope.dart';
import '../app/shutdown.dart';
import '../engine/engine.dart';
import '../platform/links.dart';
import 'update_controller.dart';

String formatBytes(int bytes) {
  const units = <String>['B', 'KB', 'MB', 'GB'];
  var v = bytes.toDouble();
  var u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return '${v.toStringAsFixed(u == 0 ? 0 : 1)} ${units[u]}';
}

/// "A new version is available" notification with Download / Release notes /
/// Remind me later / Skip this version. Nothing is installed without the
/// user confirming the verified install plan.
///
/// There is one such dialog at a time: a check the person started and the
/// shell's own prompt both ask for it.
Future<void> showUpdateDialog(BuildContext context) {
  final updates = AppScope.of(context).updates;
  return updates.openDialog ??= showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (BuildContext ctx) => _UpdateDialog(updates: updates),
  ).whenComplete(() => updates.openDialog = null);
}

/// Closes the dialog after an answer that took a while. It may have been
/// closed meanwhile, and then the page behind it must stay.
void _close(BuildContext context) {
  if (context.mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
    Navigator.pop(context);
  }
}

/// Runs the installer. One that replaces the app needs it to exit, so open
/// work is saved before the installer starts; if that fails, nothing starts.
Future<void> _install(BuildContext context, UpdateController updates, {required bool requiresExit}) async {
  final scope = AppScope.of(context);
  var quit = false;
  final started = await updates.install(
    saveFirst: !requiresExit
        ? null
        : () async {
            final unsaved = await saveOpenWork(scope);
            return unsaved.isEmpty
                ? null
                : '${unsaved.map((UnsavedWork w) => w.what).join(', ')} could not be saved, so the update was not installed. '
                      'Close this dialog, save your work and try again.';
          },
    onStarted: !requiresExit
        ? null
        : () async {
            if (await prepareForExit(scope)) {
              quit = true;
              updates.quit(); // the installer upgrades in place; user data lives elsewhere
            }
          },
  );
  if (started && !quit && context.mounted) {
    _close(context);
  }
}

class _UpdateDialog extends StatelessWidget {
  const _UpdateDialog({required this.updates});

  final UpdateController updates;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: updates,
      builder: (BuildContext context, _) {
        final s = updates.status;
        final c = context.hds;
        if (s == null || s.state != UpdateState.available) {
          return HdsDialog(
            title: 'Updates',
            width: HdsSize.dialogSm,
            content: Text(s?.message ?? 'No update information.'),
            actions: <Widget>[TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
          );
        }
        final d = updates.download;
        final verified = d != null && d.done && d.error == null;
        final canVerify = updates.source.canVerifyDownloads;
        return HdsDialog(
          title: s.prerelease ? 'A new pre-release of handuFORGE is available' : 'A new version of handuFORGE is available',
          width: HdsSize.dialogLg,
          // A running download is stopped with Cancel or Remind me later.
          closable: !updates.downloading && !updates.installing,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              KeyValueTable(
                labelWidth: 140,
                rows: <(String, String)>[
                  ('Installed version', s.currentVersion),
                  ('Available version', s.latestVersion ?? '?'),
                  if (s.publishedAt != null) ('Released', s.publishedAt!.split('T').first),
                  if (s.artifactName != null) ('Package', '${s.artifactName} (${formatBytes(s.artifactSize ?? 0)})'),
                ],
              ),
              const SizedBox(height: HdsSpace.lg),
              Row(
                children: <Widget>[
                  Expanded(child: Text('What’s new', style: context.text.titleSmall)),
                  TextButton(
                    onPressed: s.releaseUrl == null ? null : () => openGithubPage(s.releaseUrl!),
                    child: const Text('View release notes'),
                  ),
                ],
              ),
              const SizedBox(height: HdsSpace.xs),
              Container(
                constraints: const BoxConstraints(maxHeight: 220),
                padding: const EdgeInsets.all(HdsSpace.lg),
                decoration: BoxDecoration(
                  color: c.panelAlt,
                  border: Border.all(color: c.border),
                  borderRadius: BorderRadius.circular(HdsRadius.md),
                ),
                child: SingleChildScrollView(
                  primary: false,
                  child: SelectableText(
                    (s.releaseNotes ?? '').trim().isEmpty ? 'No release notes were published.' : s.releaseNotes!.trim(),
                  ),
                ),
              ),
              if (!canVerify) ...<Widget>[
                const SizedBox(height: HdsSpace.lg),
                Text(
                  'This build has no verification key, so it cannot check a download and does not offer one.',
                  style: TextStyle(color: c.warning),
                ),
              ],
              if (updates.downloading || d != null || updates.error != null) ...<Widget>[
                const SizedBox(height: HdsSpace.lg),
                _DownloadStatus(updates: updates),
              ],
            ],
          ),
          actions: verified
              ? <Widget>[
                  TextButton(onPressed: updates.installing ? null : () => _close(context), child: const Text('Not now')),
                  if (d.platformInstallerPath == null)
                    FilledButton(
                      onPressed: updates.installing ? null : () => _install(context, updates, requiresExit: d.requiresExit),
                      child: Text(d.requiresExit ? 'Install and restart' : 'Install'),
                    ),
                ]
              : <Widget>[
                  TextButton(
                    onPressed: updates.downloading
                        ? null
                        : () async {
                            await updates.skip(s.latestVersion ?? '');
                            if (context.mounted) {
                              _close(context);
                            }
                          },
                    child: const Text('Skip this version'),
                  ),
                  TextButton(
                    onPressed: () async {
                      if (updates.downloading) {
                        await updates.cancelDownload();
                      }
                      await updates.remindLater();
                      if (context.mounted) {
                        _close(context);
                      }
                    },
                    child: const Text('Remind me later'),
                  ),
                  FilledButton(
                    onPressed: updates.downloading || !canVerify ? null : updates.startDownload,
                    child: const Text('Download update'),
                  ),
                ],
        );
      },
    );
  }
}

class _DownloadStatus extends StatelessWidget {
  const _DownloadStatus({required this.updates});

  final UpdateController updates;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final d = updates.download;
    if (updates.error != null) {
      return Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: HdsSize.iconMd, color: c.danger),
          const SizedBox(width: HdsSpace.sm),
          Expanded(
            child: Text(updates.error!, style: TextStyle(color: c.danger)),
          ),
        ],
      );
    }
    if (d == null || !d.done) {
      final total = d?.total;
      final value = total == null || total == 0 ? null : (d!.downloaded / total);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (value == null) const HdsActivityBar(height: 3, semanticsLabel: null) else LinearProgressIndicator(value: value, minHeight: 3),
          const SizedBox(height: HdsSpace.xs),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  d == null
                      ? 'Starting download…'
                      : 'Downloaded ${formatBytes(d.downloaded)}${total == null ? '' : ' of ${formatBytes(total)}'}',
                ),
              ),
              TextButton(onPressed: updates.cancelDownload, child: const Text('Cancel')),
            ],
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(Icons.verified_outlined, size: HdsSize.iconMd, color: c.success),
            const SizedBox(width: HdsSpace.sm),
            const Expanded(child: Text('Download verified: signature and SHA-256 checksum match.')),
          ],
        ),
        const SizedBox(height: HdsSpace.sm),
        Text(d.installSummary ?? ''),
        if (d.manualCommand != null) ...<Widget>[
          const SizedBox(height: HdsSpace.sm),
          Row(
            children: <Widget>[
              Expanded(child: SelectableText(d.manualCommand!, style: context.mono)),
              const SizedBox(width: HdsSpace.sm),
              ToolbarIconButton(
                tooltip: 'Copy command',
                icon: Icons.copy,
                onPressed: () => Clipboard.setData(ClipboardData(text: d.manualCommand!)),
              ),
            ],
          ),
        ],
        if (d.platformInstallerPath != null) ...<Widget>[
          const SizedBox(height: HdsSpace.sm),
          Text(
            'Verified package saved at ${d.platformInstallerPath}. Open it to let the system installer ask for confirmation.',
            style: TextStyle(color: c.textMuted),
          ),
        ],
      ],
    );
  }
}
