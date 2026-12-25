import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/engine.dart';
import 'brand.dart';

/// Shows what this build is: the running version, the system it runs on and
/// its DuckDB, the license, and the way to the open-source licenses.
///
/// [openUrl] opens a page in the browser. A page that is not known ([source]
/// is not configured in this build) has no button.
Future<void> showAboutHanduForge(
  BuildContext context, {
  required AppInfo info,
  required UpdateSourceInfo source,
  required void Function(String url) openUrl,
}) => showDialog<void>(
  context: context,
  builder: (BuildContext context) => _AboutDialog(info: info, source: source, openUrl: openUrl),
);

class _AboutDialog extends StatelessWidget {
  const _AboutDialog({required this.info, required this.source, required this.openUrl});

  final AppInfo info;
  final UpdateSourceInfo source;
  final void Function(String url) openUrl;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final releases = source.releasesPage;
    final quiet = context.text.bodyMedium?.copyWith(color: c.textMuted);
    TableRow fact(String label, String value) => TableRow(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(right: HdsSpace.xl, bottom: HdsSpace.xs),
          child: Text(label, style: quiet),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: HdsSpace.xs),
          child: SelectableText(value, style: context.mono),
        ),
      ],
    );
    return HdsDialog(
      title: 'About $productName',
      width: HdsSize.dialogSm,
      leadingActions: <Widget>[
        TextButton(
          onPressed: () => showLicensePage(
            context: context,
            applicationName: productName,
            applicationVersion: info.version,
            applicationIcon: const Padding(padding: EdgeInsets.all(HdsSpace.md), child: BrandLogo(size: 72)),
          ),
          child: const Text('Open-source licenses'),
        ),
      ],
      actions: <Widget>[OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const BrandLogo(size: 72),
          const SizedBox(height: HdsSpace.md),
          Text(productName, style: context.text.titleLarge),
          const SizedBox(height: HdsSpace.xl),
          Table(
            defaultColumnWidth: const IntrinsicColumnWidth(),
            defaultVerticalAlignment: TableCellVerticalAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: <TableRow>[
              fact('Version', info.version),
              fact('System', '${info.os} ${info.arch}'),
              fact('DuckDB', info.duckdbVersion),
            ],
          ),
          const SizedBox(height: HdsSpace.lg),
          Text('Licensed under the Apache License 2.0.', textAlign: TextAlign.center, style: quiet),
          Text('No accounts and no telemetry.', textAlign: TextAlign.center, style: quiet),
          if (releases != null || source.configured) ...<Widget>[
            const SizedBox(height: HdsSpace.xl),
            Wrap(
              spacing: HdsSpace.md,
              runSpacing: HdsSpace.md,
              alignment: WrapAlignment.center,
              children: <Widget>[
                if (releases != null) OutlinedButton(onPressed: () => openUrl(releases), child: const Text('Release notes')),
                if (source.configured)
                  OutlinedButton(
                    onPressed: () => openUrl('https://github.com/${source.owner}/${source.repository}/issues'),
                    child: const Text('Report an issue'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
