import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart' show describeError;
import '../app/scope.dart';
import '../connections/database_location_dialog.dart';
import '../engine/engine.dart';
import '../explorer/workspace_parts.dart' show groupDigits;
import 'model_doc.dart';
import 'modeler_controller.dart';

/// Show likely relationships of the open model, and add those the person
/// chooses.
Future<void> suggestRelationshipsFlow(BuildContext context, ModelerController ctl) async {
  final app = AppScope.of(context).app;
  final asked = ctl.model?.id;
  List<RelationshipSuggestionDto> found;
  List<String> bridges;
  try {
    found = await ctl.suggestions();
    bridges = await ctl.bridgeCandidates();
  } catch (e) {
    app.notify('Could not suggest relationships: ${describeError(e)}', isError: true);
    return;
  }
  // An undo makes a new document of the same model.
  final m = ctl.model;
  if (!context.mounted || m == null || m.id != asked) {
    return;
  }
  // The model could be edited while the engine worked: what was removed since
  // cannot be related any more.
  bool has(String table, Iterable<String> columns) {
    final e = ctl.index.entity(table);
    return e != null && columns.every((String c) => e.column(c) != null);
  }

  found = <RelationshipSuggestionDto>[
    for (final s in found)
      if (has(s.parentId, s.columns.map((ColumnPairDto p) => p.parent)) && has(s.childId, s.columns.map((ColumnPairDto p) => p.child))) s,
  ];
  bridges = <String>[
    for (final id in bridges)
      if (has(id, const <String>[])) id,
  ];
  final chosen = await showDialog<_Choice>(
    context: context,
    builder: (BuildContext context) => SuggestionsDialog(controller: ctl, suggestions: found, bridges: bridges),
  );
  if (chosen != null && identical(ctl.model, m)) {
    ctl.acceptSuggestions(chosen.relationships, bridges: chosen.bridges);
  }
}

typedef _Choice = ({List<RelationshipSuggestionDto> relationships, List<String> bridges});

class SuggestionsDialog extends StatefulWidget {
  const SuggestionsDialog({super.key, required this.controller, required this.suggestions, required this.bridges});

  final ModelerController controller;
  final List<RelationshipSuggestionDto> suggestions;

  /// Ids of tables that look like they only connect two others.
  final List<String> bridges;

  @override
  State<SuggestionsDialog> createState() => _SuggestionsDialogState();
}

class _SuggestionsDialogState extends State<SuggestionsDialog> {
  final TextEditingController _query = TextEditingController();

  /// Numbers in [SuggestionsDialog.suggestions].
  final Set<int> _chosen = <int>{};
  bool _markBridges = false;

  /// What the data said, or why it could not be asked.
  final Map<int, DataCheckDto> _checks = <int, DataCheckDto>{};
  final Map<int, String> _failures = <int, String>{};

  /// The check under way: which connection, how many of how many.
  ({String connection, int done, int total})? _checking;
  bool _stopped = false;
  late final List<String> _titles = <String>[for (final s in widget.suggestions) _describe(s)];

  @override
  void dispose() {
    if (_checking case (:final String connection, done: _, total: _)) {
      unawaited(widget.controller.cancelWork(connection));
    }
    _query.dispose();
    super.dispose();
  }

  /// `orders.customer_id → customers.id`: from the foreign key to the key.
  String _describe(RelationshipSuggestionDto s) {
    String names(String table, Iterable<String> ids) {
      final e = widget.controller.index.entity(table);
      final all = <String>[for (final id in ids) e?.column(id)?.name ?? '?'];
      return '${e?.qualifiedName ?? '?'}.${all.length == 1 ? all.single : '(${all.join(', ')})'}';
    }

    return '${names(s.childId, s.columns.map((ColumnPairDto x) => x.child))} → '
        '${names(s.parentId, s.columns.map((ColumnPairDto x) => x.parent))}';
  }

  static const List<(String, String)> _levels = <(String, String)>[
    ('high', 'High confidence'),
    ('medium', 'Medium confidence'),
    ('low', 'Low confidence'),
  ];

  List<int> get _shown {
    final q = _query.text.trim().toLowerCase();
    return <int>[
      for (var i = 0; i < _titles.length; i++)
        if (_titles[i].toLowerCase().contains(q)) i,
    ];
  }

  Future<void> _check(List<int> which) async {
    final scope = AppScope.of(context);
    final at = await showDialog<DatabaseLocation>(
      context: context,
      builder: (BuildContext context) => DatabaseLocationDialog(
        connections: scope.connections,
        engine: scope.engine,
        title: 'Check against the data of',
        confirm: 'Check',
        writable: false,
      ),
    );
    if (at == null || !mounted) {
      return;
    }
    _stopped = false;
    for (final (n, i) in which.indexed) {
      setState(() => _checking = (connection: at.connectionId, done: n, total: which.length));
      DataCheckDto? r;
      String? why;
      try {
        r = await widget.controller.checkAgainstData(at.connectionId, at.database, widget.suggestions[i]);
      } catch (e) {
        why = describeError(e);
      }
      if (!mounted) {
        return;
      }
      if (_stopped) {
        break;
      }
      setState(() {
        _checks.remove(i);
        _failures.remove(i);
        if (r != null) {
          _checks[i] = r;
        } else if (why != null) {
          _failures[i] = why;
        }
      });
    }
    setState(() => _checking = null);
  }

  Future<void> _stop() async {
    final id = _checking?.connection;
    setState(() => _stopped = true);
    if (id != null) {
      await widget.controller.cancelWork(id);
    }
  }

  String _said(DataCheckDto r) {
    if (r.sampled == 0) {
      return 'There are no values to look at.';
    }
    final share = r.matched == r.sampled
        ? 'All ${groupDigits(r.sampled)} values looked at are in the parent table.'
        : '${groupDigits(r.matched)} of ${groupDigits(r.sampled)} values looked at are in the parent table.';
    return '$share ${groupDigits(r.distinct)} different ones.';
  }

  Widget _row(BuildContext context, int i) {
    final c = context.hds;
    final s = widget.suggestions[i];
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    final check = _checks[i];
    final failure = _failures[i];
    return CheckboxListTile(
      key: ValueKey<String>('suggestion-$i'),
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      value: _chosen.contains(i),
      title: Text(_titles[i]),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(s.evidence.join(' '), style: quiet),
          if (check != null)
            Text(
              _said(check),
              key: ValueKey<String>('suggestion-check-$i'),
              style: quiet?.copyWith(
                color: check.sampled == 0
                    ? null
                    : check.matched == check.sampled
                    ? c.success
                    : c.warning,
              ),
            ),
          if (failure != null) Text('Not checked: $failure', style: quiet?.copyWith(color: c.danger)),
        ],
      ),
      secondary: Text(RelationshipDoc.cardinalityLabel(s.cardinality), style: quiet),
      onChanged: (bool? v) => setState(() => v == true ? _chosen.add(i) : _chosen.remove(i)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final all = widget.suggestions;
    final bridges = widget.bridges;
    final checking = _checking;
    final quiet = context.text.bodySmall?.copyWith(color: context.hds.textMuted);
    final shown = _shown;
    // What a check looked at may be worth less than its name let hope.
    String level(int i) => _checks[i]?.confidence ?? all[i].confidence;
    final rows = <Object>[
      for (final (token, label) in _levels)
        if (<int>[
              for (final i in shown)
                if (level(i) == token) i,
            ]
            case final List<int> group when group.isNotEmpty) ...<Object>[(label, group.length), ...group],
    ];
    final sure = <int>[
      for (final i in shown)
        if (level(i) == 'high') i,
    ];
    final toCheck = _chosen.isEmpty ? shown : (_chosen.toList()..sort());
    final count = _chosen.length + (_markBridges ? bridges.length : 0);
    return HdsDialog(
      title: 'Suggested relationships',
      width: 640,
      scrollable: false,
      closable: checking == null,
      content: all.isEmpty && bridges.isEmpty
          ? const Text('No likely relationships were found from column names and types.')
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: HdsSpace.md,
              children: <Widget>[
                if (all.isNotEmpty) ...<Widget>[
                  Text('Suggestions are guesses from names, types and keys. Nothing is added until you choose.', style: quiet),
                  Row(
                    spacing: HdsSpace.md,
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          key: const ValueKey<String>('suggestion-filter'),
                          controller: _query,
                          decoration: const InputDecoration(hintText: 'Filter by table or column'),
                          onChanged: (_) => setState(() {}),
                        ),
                      ),
                      TextButton(
                        onPressed: sure.isEmpty ? null : () => setState(() => _chosen.addAll(sure)),
                        child: Text('Select all high (${sure.length})'),
                      ),
                    ],
                  ),
                  Flexible(
                    child: rows.isEmpty
                        ? Text('Nothing matches the filter.', style: quiet)
                        : ListView.builder(
                            shrinkWrap: rows.length < 30,
                            itemCount: rows.length,
                            itemBuilder: (BuildContext context, int n) => switch (rows[n]) {
                              (final String label, final int count) => Padding(
                                padding: const EdgeInsets.only(top: HdsSpace.md),
                                child: HdsSectionLabel(label, count: count),
                              ),
                              final int i => _row(context, i),
                              _ => const SizedBox.shrink(),
                            },
                          ),
                  ),
                ],
                if (bridges.isNotEmpty)
                  CheckboxListTile(
                    key: const ValueKey<String>('mark-bridges'),
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _markBridges,
                    title: Text('Mark ${countOf(bridges.length, 'table')} as bridge ${bridges.length == 1 ? 'table' : 'tables'}'),
                    subtitle: Text(
                      'They look like they only connect two others: '
                      '${bridges.take(8).map((String id) => widget.controller.index.entity(id)?.name ?? id).join(', ')}'
                      '${bridges.length > 8 ? ' and ${bridges.length - 8} more' : ''}.',
                      style: quiet,
                    ),
                    onChanged: (bool? v) => setState(() => _markBridges = v ?? false),
                  ),
                if (checking != null)
                  HdsProgress(
                    value: checking.done / checking.total,
                    label: _stopped ? 'Stopping…' : 'Checking ${checking.done + 1} of ${checking.total}',
                  ),
              ],
            ),
      leadingActions: <Widget>[
        if (checking != null)
          OutlinedButton(onPressed: _stopped ? null : () => unawaited(_stop()), child: const Text('Stop checking'))
        else if (all.isNotEmpty)
          Tooltip(
            message: 'Looks up a sample of the values in the parent table. It only reads.',
            child: OutlinedButton(
              key: const ValueKey<String>('suggestion-check'),
              onPressed: toCheck.isEmpty ? null : () => unawaited(_check(toCheck)),
              child: Text(_chosen.isEmpty ? 'Check against data…' : 'Check ${_chosen.length} against data…'),
            ),
          ),
      ],
      actions: <Widget>[
        TextButton(
          onPressed: checking == null ? () => Navigator.of(context).pop() : null,
          child: Text(all.isEmpty && bridges.isEmpty ? 'Close' : 'Cancel'),
        ),
        if (all.isNotEmpty || bridges.isNotEmpty)
          FilledButton(
            onPressed: count == 0 || checking != null
                ? null
                : () => Navigator.of(context).pop((
                    relationships: <RelationshipSuggestionDto>[for (final i in _chosen.toList()..sort()) all[i]],
                    bridges: _markBridges ? bridges : const <String>[],
                  )),
            child: Text(
              _chosen.isEmpty
                  ? _markBridges
                        ? 'Mark'
                        : 'Add'
                  : 'Add ${_chosen.length}',
            ),
          ),
      ],
    );
  }
}
