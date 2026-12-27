import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/relocation_controller.dart' show asSentence;
import '../engine/engine.dart';

/// What a move of the data left for the person to do or to know, and whether
/// the old folder can go. [brief] is for the start page: long lists are cut,
/// and what needs nothing is left out.
class MoveReport extends StatelessWidget {
  const MoveReport({super.key, required this.receipt, this.brief = false});

  final RelocationReceiptDto receipt;
  final bool brief;

  static const int _briefItems = 3;

  @override
  Widget build(BuildContext context) {
    final r = receipt;
    Iterable<RelocationItemDto> projects(String state) => r.projects.where((RelocationItemDto p) => p.state == state);
    Iterable<RelocationItemDto> environments(String state) => r.environments.where((RelocationItemDto e) => e.state == state);
    List<String> named(Iterable<RelocationItemDto> items) => <String>[
      for (final i in items) i.detail.isEmpty ? i.name : '${i.name}: ${i.detail}',
    ];
    final removed = r.leftBehind.where((String p) => p.contains('.deleted')).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ..._list(context, 'Schedules that were paused. Look at them in Schedules, then turn them on again.', r.pausedSchedules),
        ..._list(context, 'Environments to create again, in Python', named(environments('needs_recreate'))),
        ..._list(context, 'Environments that are still being checked', named(environments('unchecked'))),
        ..._list(
          context,
          'Environments that work in notebooks, with a remark',
          named(environments('ok').where((RelocationItemDto e) => e.detail.isNotEmpty)),
        ),
        ..._list(context, 'Projects that are still in the old folder, and used there', named(projects('kept'))),
        ..._list(context, 'Still names the old folder', <String>[
          for (final p in r.stillPointing) '${p.what}: ${p.path}',
        ], more: r.stillPointingMore),
        if (r.unit == 'pending')
          _line(
            context,
            'The start-up entry of the background runtime could not be changed yet. handuFORGE tries again each time it starts.'
            '${r.unitProblem == null ? '' : ' ${asSentence(r.unitProblem!)}'}',
          ),
        ..._list(context, 'Older copies of projects from an interrupted attempt', r.earlierCopies),
        ..._list(context, 'What was in the way at the new place has another name now', r.setAside),
        if (!brief) ...<Widget>[
          ..._list(context, 'Projects whose folder is a link: they are where they were', named(projects('linked'))),
          ..._list(context, 'Folders that are links: their data is where it was', r.linked),
          ..._list(context, 'Not copied; still in the old folder', r.leftBehind),
        ] else if (removed.isNotEmpty)
          _line(context, 'Deleted environments and warehouses were not copied. They are still in the old folder.'),
        for (final n in r.notes) _line(context, asSentence(n)),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              r.oldFolderNeeded ? Icons.warning_amber : Icons.info_outline,
              size: HdsSize.iconMd,
              color: r.oldFolderNeeded ? context.hds.warning : context.hds.textMuted,
            ),
            const SizedBox(width: HdsSpace.md),
            Expanded(child: Text(_verdict, key: const ValueKey<String>('move-verdict'))),
          ],
        ),
      ],
    );
  }

  String get _verdict => receipt.oldFolderNeeded
      ? 'Do not delete the old folder: something above still needs it.'
      : 'handuFORGE no longer needs the old folder. Look at your projects${receipt.notes.isEmpty ? '' : ' and the points above'} first; '
            'then you can delete it yourself. Projects kept in other places were not looked into.';

  Widget _line(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(bottom: HdsSpace.md),
    child: SelectableText(text),
  );

  List<Widget> _list(BuildContext context, String title, List<String> items, {int more = 0}) {
    if (items.isEmpty && more == 0) {
      return const <Widget>[];
    }
    final shown = brief && items.length > _briefItems + 1 ? items.take(_briefItems).toList() : items;
    final rest = items.length - shown.length + more;
    return <Widget>[
      Text(title, style: context.text.bodyMedium?.copyWith(fontWeight: FontWeight.w500)),
      Padding(
        padding: const EdgeInsets.only(top: HdsSpace.xxs, bottom: HdsSpace.md),
        child: SelectableText(
          <String>[...shown, if (rest > 0) 'and $rest more'].join('\n'),
          style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
        ),
      ),
    ];
  }
}
