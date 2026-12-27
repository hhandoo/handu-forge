import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/engine.dart';
import 'workspace_parts.dart';

extension FilterOperatorLabels on FilterOperator {
  String get label => switch (this) {
    FilterOperator.contains => 'contains',
    FilterOperator.equals => '=',
    FilterOperator.notEquals => '≠',
    FilterOperator.greaterThan => '>',
    FilterOperator.lessThan => '<',
    FilterOperator.isNull => 'is empty',
    FilterOperator.isNotNull => 'is not empty',
  };

  bool get needsValue => this != FilterOperator.isNull && this != FilterOperator.isNotNull;
}

String describeFilter(FilterDto f) => f.op.needsValue ? '${f.column} ${f.op.label} "${f.value}"' : '${f.column} ${f.op.label}';

/// Collects one column filter. Returns null when cancelled.
class FilterDialog extends StatefulWidget {
  const FilterDialog({super.key, required this.columns, this.initialColumn});

  final List<ColumnDto> columns;
  final String? initialColumn;

  @override
  State<FilterDialog> createState() => _FilterDialogState();
}

class _FilterDialogState extends State<FilterDialog> {
  late String _column = widget.initialColumn ?? widget.columns.first.name;
  FilterOperator _op = FilterOperator.contains;
  final TextEditingController _value = TextEditingController();

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  bool get _valid => !_op.needsValue || _value.text.isNotEmpty;

  void _submit() {
    if (_valid) {
      Navigator.pop(context, FilterDto(column: _column, op: _op, value: _op.needsValue ? _value.text : ''));
    }
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Add filter',
    width: HdsSize.dialogSm,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        HdsField(
          label: 'Column',
          child: DropdownButtonFormField<String>(
            initialValue: _column,
            isExpanded: true,
            items: <DropdownMenuItem<String>>[
              for (final c in widget.columns)
                DropdownMenuItem<String>(
                  value: c.name,
                  child: ColumnLabel(name: c.name, type: c.dataType),
                ),
            ],
            onChanged: (String? v) => setState(() => _column = v ?? _column),
          ),
        ),
        const SizedBox(height: HdsSpace.lg),
        HdsField(
          label: 'Condition',
          child: DropdownButtonFormField<FilterOperator>(
            initialValue: _op,
            isExpanded: true,
            items: <DropdownMenuItem<FilterOperator>>[
              for (final o in FilterOperator.values) DropdownMenuItem<FilterOperator>(value: o, child: Text(o.label)),
            ],
            onChanged: (FilterOperator? v) => setState(() => _op = v ?? _op),
          ),
        ),
        if (_op.needsValue) ...<Widget>[
          const SizedBox(height: HdsSpace.lg),
          HdsField(
            label: 'Value',
            child: TextField(
              key: const ValueKey<String>('filter-value'),
              controller: _value,
              autofocus: true,
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
            ),
          ),
        ],
      ],
    ),
    actions: <Widget>[
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(onPressed: _valid ? _submit : null, child: const Text('Apply')),
    ],
  );
}
