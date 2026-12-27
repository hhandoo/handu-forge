import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/engine.dart';
import 'source_control_controller.dart' show countOf;

/// A file's changes: line hunks for text, cell by cell for notebooks, and a
/// size summary for binary or very large files.
class DiffView extends StatelessWidget {
  const DiffView({super.key, required this.diff});

  final GitDiffDto diff;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    switch (diff.kind) {
      case 'binary':
        return EmptyState(
          icon: Icons.memory,
          title: 'Binary changes are not shown',
          message: 'The file went from ${_size(diff.oldSize)} to ${_size(diff.newSize)}.',
        );
      case 'too_large':
        return EmptyState(
          icon: Icons.data_array,
          title: 'Too large to compare here',
          message: 'The file went from ${_size(diff.oldSize)} to ${_size(diff.newSize)}.',
        );
      case 'notebook':
        final changed = diff.cells.where((GitCellDto x) => x.status != 'unchanged').length;
        return ListView(
          key: const ValueKey<String>('notebook-diff'),
          padding: const EdgeInsets.all(HdsSpace.lg),
          children: <Widget>[
            Wrap(
              spacing: HdsSpace.sm,
              runSpacing: HdsSpace.xs,
              children: <Widget>[
                StatusBadge(label: '$changed of ${diff.cells.length} cells changed', tone: HdsTone.info),
                if (diff.metadataChanged) const StatusBadge(label: 'Notebook metadata changed', tone: HdsTone.warning),
              ],
            ),
            const SizedBox(height: HdsSpace.md),
            for (final cell in diff.cells) _CellCard(cell: cell),
          ],
        );
      default:
        if (diff.hunks.isEmpty) {
          return const EmptyState(icon: Icons.check, title: 'No line changes');
        }
        return ListView(
          key: const ValueKey<String>('text-diff'),
          padding: const EdgeInsets.symmetric(vertical: HdsSpace.sm),
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.xs),
              child: Row(
                children: <Widget>[
                  Text(
                    '+${diff.added}',
                    semanticsLabel: '${countOf(diff.added, 'line')} added',
                    style: context.mono.copyWith(color: c.success),
                  ),
                  const SizedBox(width: HdsSpace.md),
                  Text(
                    '−${diff.removed}',
                    semanticsLabel: '${countOf(diff.removed, 'line')} removed',
                    style: context.mono.copyWith(color: c.danger),
                  ),
                ],
              ),
            ),
            for (final h in diff.hunks) HunkView(hunk: h),
          ],
        );
    }
  }
}

String _size(BigInt b) {
  final n = b.toInt();
  if (n < 1024) {
    return '$n B';
  }
  if (n < 1024 * 1024) {
    return '${(n / 1024).toStringAsFixed(1)} KB';
  }
  return '${(n / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// One hunk with old and new line numbers.
class HunkView extends StatelessWidget {
  const HunkView({super.key, required this.hunk});

  final GitHunkDto hunk;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final mono = context.mono;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Container(
          color: c.panelAlt,
          padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.xxs),
          child: Text(hunk.header, style: mono.copyWith(color: c.info)),
        ),
        for (final l in hunk.lines)
          Container(
            color: switch (l.kind) {
              '+' => c.success.withValues(alpha: 0.14),
              '-' => c.danger.withValues(alpha: 0.14),
              _ => null,
            },
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _LineNo(l.oldLine),
                _LineNo(l.newLine),
                const SizedBox(width: HdsSpace.md),
                SizedBox(
                  width: HdsSpace.xl,
                  child: Text(l.kind, style: mono.copyWith(color: c.textMuted)),
                ),
                Expanded(child: SelectableText(l.text.replaceAll('\n', ''), style: mono)),
              ],
            ),
          ),
      ],
    );
  }
}

class _LineNo extends StatelessWidget {
  const _LineNo(this.n);

  final int? n;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 44,
    child: Text(
      n?.toString() ?? '',
      textAlign: TextAlign.right,
      style: context.mono.copyWith(color: context.hds.textSubtle),
    ),
  );
}

class _CellCard extends StatelessWidget {
  const _CellCard({required this.cell});

  final GitCellDto cell;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final (label, tone) = switch (cell.status) {
      'added' => ('Added', HdsTone.success),
      'removed' => ('Removed', HdsTone.danger),
      'modified' => ('Modified', HdsTone.warning),
      _ => ('Unchanged', HdsTone.neutral),
    };
    final where = cell.newIndex != null ? 'Cell ${cell.newIndex! + 1}' : 'Was cell ${cell.oldIndex! + 1}';
    return Container(
      margin: const EdgeInsets.only(bottom: HdsSpace.sm),
      decoration: BoxDecoration(
        color: c.panel,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(HdsRadius.md),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.xs),
            child: Wrap(
              spacing: HdsSpace.md,
              runSpacing: HdsSpace.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Text(where, style: context.text.labelMedium?.copyWith(color: c.text)),
                Text(cell.cellType, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                StatusBadge(label: label, tone: tone),
                if (cell.outputsChanged) const StatusBadge(label: 'Outputs changed', tone: HdsTone.info),
              ],
            ),
          ),
          if (cell.status != 'unchanged')
            for (final h in cell.hunks) HunkView(hunk: h),
        ],
      ),
    );
  }
}

/// The three versions of a conflicted file, side by side.
class ConflictView extends StatelessWidget {
  const ConflictView({super.key, required this.conflict});

  final GitConflictDto conflict;

  @override
  Widget build(BuildContext context) {
    if (conflict.binary) {
      return const EmptyState(
        icon: Icons.memory,
        title: 'A binary file is in conflict',
        message: 'Its versions cannot be shown side by side. Keep this branch’s version (ours) or the merged one (theirs).',
      );
    }
    Widget side(String title, String? text) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          PanelHeader(title: title),
          Expanded(
            child: text == null
                ? const EmptyState(icon: Icons.remove_circle_outline, title: 'Not in this version')
                : SingleChildScrollView(
                    padding: const EdgeInsets.all(HdsSpace.lg),
                    child: SelectableText(text, style: context.mono),
                  ),
          ),
        ],
      ),
    );
    return Row(
      key: const ValueKey<String>('conflict-view'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        side('This branch (ours)', conflict.ours),
        VerticalDivider(width: 1, color: context.hds.border),
        side('Merged branch (theirs)', conflict.theirs),
        VerticalDivider(width: 1, color: context.hds.border),
        side('Common ancestor', conflict.ancestor),
      ],
    );
  }
}
