import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import 'model_doc.dart';

/// A unique key or an index: its name, and its columns in their order.
/// Returns the part as the model keeps it.
class KeyDialog extends StatefulWidget {
  const KeyDialog({super.key, required this.entity, required this.index, this.part});

  final EntityDoc entity;

  /// An index instead of a unique key.
  final bool index;

  /// The one to change; null for a new one.
  final Map<String, Object?>? part;

  @override
  State<KeyDialog> createState() => _KeyDialogState();
}

class _KeyDialogState extends State<KeyDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.part?['name'] is String ? widget.part!['name']! as String : '',
  );
  late final List<String> _columns = switch (widget.part?['columns']) {
    final List<Object?> l => l.whereType<String>().toList(),
    _ => <String>[],
  };
  late bool _unique = widget.part?['unique'] == true;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final quiet = context.text.bodySmall?.copyWith(color: context.hds.textMuted);
    final what = widget.index ? 'index' : 'unique key';
    final all = widget.entity.columns;
    return HdsDialog(
      title: widget.part == null ? 'New $what' : 'Change the $what',
      width: HdsSize.dialogSm,
      scrollable: false,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: HdsSpace.lg,
        children: <Widget>[
          HdsField(
            label: 'Name',
            child: TextField(
              key: const ValueKey<String>('key-name'),
              controller: _name,
              decoration: InputDecoration(hintText: widget.index ? 'made from the table and its columns' : 'chosen by the database'),
            ),
          ),
          Text('Columns, in the order you choose them', style: quiet),
          Flexible(
            child: ListView.builder(
              shrinkWrap: all.length < 30,
              itemCount: all.length,
              itemBuilder: (BuildContext context, int i) {
                final c = all[i];
                final at = _columns.indexOf(c.id);
                return CheckboxListTile(
                  key: ValueKey<String>('key-column-${c.id}'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: at >= 0,
                  title: Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  secondary: at < 0 ? null : Text('${at + 1}', style: quiet),
                  onChanged: (_) => setState(() => at < 0 ? _columns.add(c.id) : _columns.removeAt(at)),
                );
              },
            ),
          ),
          if (widget.index)
            CheckboxListTile(
              key: const ValueKey<String>('key-unique'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _unique,
              title: const Text('No two rows may have the same values'),
              onChanged: (bool? v) => setState(() => _unique = v ?? false),
            ),
        ],
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey<String>('key-save'),
          onPressed: _columns.isEmpty
              ? null
              : () => Navigator.of(context).pop(<String, Object?>{
                  'name': _name.text.trim(),
                  'columns': <Object?>[..._columns],
                  if (widget.index) 'unique': _unique,
                }),
          child: Text(widget.part == null ? 'Add' : 'Change'),
        ),
      ],
    );
  }
}

/// A condition that every row of a table has to meet.
class CheckDialog extends StatefulWidget {
  const CheckDialog({super.key, this.part});

  /// The one to change; null for a new one.
  final Map<String, Object?>? part;

  @override
  State<CheckDialog> createState() => _CheckDialogState();
}

class _CheckDialogState extends State<CheckDialog> {
  String _of(String key) => widget.part?[key] is String ? widget.part![key]! as String : '';
  late final TextEditingController _name = TextEditingController(text: _of('name'));
  late final TextEditingController _expression = TextEditingController(text: _of('expression'));

  @override
  void dispose() {
    _name.dispose();
    _expression.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: widget.part == null ? 'New check' : 'Change the check',
    width: HdsSize.dialogSm,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: HdsSpace.lg,
      children: <Widget>[
        HdsField(
          label: 'Name',
          child: TextField(
            key: const ValueKey<String>('check-name'),
            controller: _name,
            decoration: const InputDecoration(hintText: 'chosen by the database'),
          ),
        ),
        HdsField(
          label: 'Condition (SQL)',
          helper: 'Without the word CHECK, for example price >= 0',
          child: TextField(
            key: const ValueKey<String>('check-expression'),
            controller: _expression,
            maxLines: 3,
            style: context.mono,
            onChanged: (_) => setState(() {}),
          ),
        ),
      ],
    ),
    actions: <Widget>[
      TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
      FilledButton(
        key: const ValueKey<String>('check-save'),
        onPressed: _expression.text.trim().isEmpty
            ? null
            : () => Navigator.of(context).pop(<String, Object?>{'name': _name.text.trim(), 'expression': _expression.text.trim()}),
        child: Text(widget.part == null ? 'Add' : 'Change'),
      ),
    ],
  );
}
