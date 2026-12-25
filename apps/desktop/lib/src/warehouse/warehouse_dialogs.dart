import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/scope.dart';
import '../engine/engine.dart';

const List<String> _dataExtensions = <String>['parquet', 'csv', 'tsv', 'json', 'jsonl', 'ndjson'];

List<String> _list(String text) => text.split(',').map((String s) => s.trim()).where((String s) => s.isNotEmpty).toList();

/// Mutually exclusive choices, `value: label`, as tabs.
class _Choice extends StatelessWidget {
  const _Choice({required this.value, required this.options, required this.onChanged});

  final String value;
  final Map<String, String> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final values = options.keys.toList();
    return HdsViewTabs(labels: options.values.toList(), selected: values.indexOf(value), onChanged: (int i) => onChanged(values[i]));
  }
}

class _Label extends StatelessWidget {
  const _Label(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: HdsSpace.xl, bottom: HdsSpace.md),
    child: HdsSectionLabel(text),
  );
}

const SizedBox _gap = SizedBox(height: HdsSpace.lg);

/// A labelled text field; every change calls [onChanged].
class _TextInput extends StatelessWidget {
  const _TextInput({
    required this.fieldKey,
    required this.label,
    required this.controller,
    this.hint,
    this.helper,
    this.required = false,
    this.trailing,
    this.onChanged,
  });

  final String fieldKey;
  final String label;
  final TextEditingController controller;
  final String? hint;
  final String? helper;
  final bool required;
  final Widget? trailing;
  final VoidCallback? onChanged;

  @override
  Widget build(BuildContext context) => HdsField(
    label: label,
    helper: helper,
    required: required,
    trailing: trailing,
    child: TextField(
      key: ValueKey<String>(fieldKey),
      controller: controller,
      decoration: InputDecoration(hintText: hint),
      onChanged: (_) => onChanged?.call(),
    ),
  );
}

/// The schema and name of a table, side by side.
class _TableTarget extends StatelessWidget {
  const _TableTarget({
    required this.schemaKey,
    required this.nameKey,
    required this.schemas,
    required this.schema,
    required this.name,
    required this.onSchema,
    required this.onName,
  });

  final String schemaKey;
  final String nameKey;
  final List<String> schemas;
  final String schema;
  final TextEditingController name;
  final ValueChanged<String> onSchema;
  final VoidCallback onName;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Expanded(
        flex: 2,
        child: HdsField(
          label: 'Schema',
          child: DropdownButtonFormField<String>(
            key: ValueKey<String>(schemaKey),
            isExpanded: true,
            initialValue: schemas.contains(schema) ? schema : null,
            items: <DropdownMenuItem<String>>[
              for (final s in schemas)
                DropdownMenuItem<String>(
                  value: s,
                  child: Text(s, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (String? v) {
              if (v != null) {
                onSchema(v);
              }
            },
          ),
        ),
      ),
      const SizedBox(width: HdsSpace.lg),
      Expanded(
        flex: 3,
        child: _TextInput(fieldKey: nameKey, label: 'Table', controller: name, required: true, onChanged: onName),
      ),
    ],
  );
}

/// A yes or no with its text, aligned with the fields above it.
Widget _check(String key, String text, bool value, ValueChanged<bool> onChanged) => CheckboxListTile(
  key: ValueKey<String>(key),
  contentPadding: EdgeInsets.zero,
  dense: true,
  controlAffinity: ListTileControlAffinity.leading,
  value: value,
  title: Text(text),
  onChanged: (bool? v) => onChanged(v ?? false),
);

/// Where rows come from: a local file (with its format) or one query.
class _SourceEditor extends StatefulWidget {
  const _SourceEditor({required this.prefix, required this.state, required this.onChanged});

  final String prefix;
  final _SourceState state;

  /// The dialog's main button depends on the source being complete.
  final VoidCallback onChanged;

  @override
  State<_SourceEditor> createState() => _SourceEditorState();
}

class _SourceState {
  String kind = 'file';
  final TextEditingController path = TextEditingController();
  final TextEditingController sql = TextEditingController();
  String format = 'auto';

  bool get ready => kind == 'file' ? path.text.trim().isNotEmpty : sql.text.trim().isNotEmpty;

  void dispose() {
    path.dispose();
    sql.dispose();
  }
}

class _SourceEditorState extends State<_SourceEditor> {
  void _change(VoidCallback edit) {
    setState(edit);
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final p = widget.prefix;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _Choice(
          value: s.kind,
          options: const <String, String>{'file': 'A file on this computer', 'query': 'A query'},
          onChanged: (String v) => _change(() => s.kind = v),
        ),
        _gap,
        if (s.kind == 'file') ...<Widget>[
          _TextInput(
            fieldKey: '$p-path',
            label: 'File or pattern',
            hint: '/data/orders/*.parquet',
            controller: s.path,
            required: true,
            onChanged: () => _change(() {}),
            trailing: OutlinedButton(
              onPressed: () async {
                final picked = await AppScope.of(context).dialogs.openLocation(label: 'Data files', extensions: _dataExtensions);
                if (picked != null && mounted) {
                  _change(() => s.path.text = picked);
                }
              },
              child: const Text('Browse…'),
            ),
          ),
          _gap,
          Text('Format', style: context.text.labelMedium),
          _Choice(
            value: s.format,
            options: const <String, String>{'auto': 'From extension', 'parquet': 'Parquet', 'csv': 'CSV', 'json': 'JSON'},
            onChanged: (String v) => _change(() => s.format = v),
          ),
        ] else
          HdsField(
            label: 'Query',
            required: true,
            child: TextField(
              key: ValueKey<String>('$p-sql'),
              controller: s.sql,
              minLines: 3,
              maxLines: 8,
              style: context.mono,
              decoration: const InputDecoration(hintText: 'SELECT * FROM staging.orders WHERE …'),
              onChanged: (_) => _change(() {}),
            ),
          ),
      ],
    );
  }
}

/// Collect a load request: target, source and mode.
Future<WarehouseLoadRequestDto?> showLoadDialog(BuildContext context, {required List<String> schemas, String? schema, String? table}) =>
    showDialog<WarehouseLoadRequestDto>(
      context: context,
      builder: (BuildContext ctx) => _LoadDialog(schemas: schemas, schema: schema ?? 'main', table: table ?? ''),
    );

class _LoadDialog extends StatefulWidget {
  const _LoadDialog({required this.schemas, required this.schema, required this.table});

  final List<String> schemas;
  final String schema;
  final String table;

  @override
  State<_LoadDialog> createState() => _LoadDialogState();
}

class _LoadDialogState extends State<_LoadDialog> {
  late String _schema = widget.schema;
  late final TextEditingController _table = TextEditingController(text: widget.table);
  final _SourceState _source = _SourceState();
  final TextEditingController _watermark = TextEditingController();
  final TextEditingController _keys = TextEditingController();
  String _mode = 'append';
  bool _deleteMissing = false;
  bool _create = true;

  static const Map<String, String> _modes = <String, String>{
    'append': 'Append',
    'incremental': 'Incremental',
    'merge': 'Merge',
    'replace': 'Replace',
  };

  String get _help => switch (_mode) {
    'append' => 'Adds every source row.',
    'incremental' => 'Adds only rows whose watermark is newer than the table\'s latest. Rows without a watermark are skipped.',
    'merge' => 'Updates rows whose key matches and inserts the rest. Keys must be unique and not empty in the source.',
    _ => 'Replaces the table\'s rows and columns with the source.',
  };

  bool get _ready =>
      _table.text.trim().isNotEmpty &&
      _source.ready &&
      (_mode != 'incremental' || _watermark.text.trim().isNotEmpty) &&
      (_mode != 'merge' || _list(_keys.text).isNotEmpty);

  @override
  void dispose() {
    _table.dispose();
    _source.dispose();
    _watermark.dispose();
    _keys.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return HdsDialog(
      title: 'Load data',
      width: HdsSize.dialogLg,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _TableTarget(
            schemaKey: 'wh-load-schema',
            nameKey: 'wh-load-table',
            schemas: widget.schemas,
            schema: _schema,
            name: _table,
            onSchema: (String v) => setState(() => _schema = v),
            onName: () => setState(() {}),
          ),
          _check(
            'wh-load-create',
            'Create the table from the source if it does not exist',
            _create,
            (bool v) => setState(() => _create = v),
          ),
          const _Label('Load from'),
          _SourceEditor(prefix: 'wh-load', state: _source, onChanged: () => setState(() {})),
          const _Label('Mode'),
          _Choice(value: _mode, options: _modes, onChanged: (String v) => setState(() => _mode = v)),
          const SizedBox(height: HdsSpace.md),
          Text(_help, style: context.text.bodySmall?.copyWith(color: context.hds.textMuted)),
          if (_mode == 'incremental') ...<Widget>[
            _gap,
            _TextInput(
              fieldKey: 'wh-load-watermark',
              label: 'Watermark column',
              hint: 'updated_at',
              controller: _watermark,
              required: true,
              onChanged: () => setState(() {}),
            ),
          ],
          if (_mode == 'merge') ...<Widget>[
            _gap,
            _TextInput(
              fieldKey: 'wh-load-keys',
              label: 'Key columns',
              hint: 'order_id',
              helper: 'Separate several with commas.',
              controller: _keys,
              required: true,
              onChanged: () => setState(() {}),
            ),
            _check(
              'wh-load-delete-missing',
              'Delete table rows whose key is not in the source (full sync)',
              _deleteMissing,
              (bool v) => setState(() => _deleteMissing = v),
            ),
          ],
        ],
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey<String>('wh-load-confirm'),
          onPressed: _ready
              ? () => Navigator.of(context).pop(
                  WarehouseLoadRequestDto(
                    schema: _schema,
                    table: _table.text.trim(),
                    sourceKind: _source.kind,
                    sourcePath: _source.path.text.trim(),
                    sourceFormat: _source.format,
                    sourceSql: _source.sql.text,
                    mode: _mode,
                    watermark: _watermark.text.trim(),
                    keys: _list(_keys.text),
                    deleteMissing: _deleteMissing,
                    createIfMissing: _create,
                  ),
                )
              : null,
          child: const Text('Load data'),
        ),
      ],
    );
  }
}

/// Collect an SCD2 run.
Future<WarehouseScd2RequestDto?> showScd2Dialog(BuildContext context, {required List<String> schemas, String? schema, String? table}) =>
    showDialog<WarehouseScd2RequestDto>(
      context: context,
      builder: (BuildContext ctx) => _Scd2Dialog(schemas: schemas, schema: schema ?? 'main', table: table ?? ''),
    );

class _Scd2Dialog extends StatefulWidget {
  const _Scd2Dialog({required this.schemas, required this.schema, required this.table});

  final List<String> schemas;
  final String schema;
  final String table;

  @override
  State<_Scd2Dialog> createState() => _Scd2DialogState();
}

class _Scd2DialogState extends State<_Scd2Dialog> {
  late String _schema = widget.schema;
  late final TextEditingController _table = TextEditingController(text: widget.table);
  final _SourceState _source = _SourceState()..kind = 'query';
  final TextEditingController _keys = TextEditingController();
  final TextEditingController _tracked = TextEditingController();
  final TextEditingController _asOf = TextEditingController();
  bool _closeMissing = false;

  bool get _ready => _table.text.trim().isNotEmpty && _source.ready && _list(_keys.text).isNotEmpty;

  @override
  void dispose() {
    _table.dispose();
    _source.dispose();
    _keys.dispose();
    _tracked.dispose();
    _asOf.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return HdsDialog(
      title: 'Slowly changing dimension (type 2)',
      width: HdsSize.dialogLg,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            'Keeps every version of each row. When a tracked column changes, the current version is closed '
            '(valid_to, is_current = false) and a new one opens. The table is created on the first run.',
            style: TextStyle(color: context.hds.textMuted),
          ),
          const _Label('Dimension'),
          _TableTarget(
            schemaKey: 'wh-scd-schema',
            nameKey: 'wh-scd-table',
            schemas: widget.schemas,
            schema: _schema,
            name: _table,
            onSchema: (String v) => setState(() => _schema = v),
            onName: () => setState(() {}),
          ),
          const _Label('Current snapshot'),
          _SourceEditor(prefix: 'wh-scd', state: _source, onChanged: () => setState(() {})),
          const _Label('Columns'),
          _TextInput(
            fieldKey: 'wh-scd-keys',
            label: 'Business key',
            hint: 'customer_id',
            helper: 'Separate several columns with commas.',
            controller: _keys,
            required: true,
            onChanged: () => setState(() {}),
          ),
          _gap,
          _TextInput(
            fieldKey: 'wh-scd-tracked',
            label: 'Tracked columns',
            helper: 'Separate several with commas. Empty: every column except the key.',
            controller: _tracked,
          ),
          _gap,
          _TextInput(fieldKey: 'wh-scd-as-of', label: 'Effective from', hint: '2026-12-01 00:00', helper: 'Empty: now.', controller: _asOf),
          _check(
            'wh-scd-close-missing',
            'Close the current version of keys missing from the snapshot',
            _closeMissing,
            (bool v) => setState(() => _closeMissing = v),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey<String>('wh-scd-confirm'),
          onPressed: _ready
              ? () => Navigator.of(context).pop(
                  WarehouseScd2RequestDto(
                    schema: _schema,
                    table: _table.text.trim(),
                    sourceKind: _source.kind,
                    sourcePath: _source.path.text.trim(),
                    sourceFormat: _source.format,
                    sourceSql: _source.sql.text,
                    keys: _list(_keys.text),
                    tracked: _list(_tracked.text),
                    closeMissing: _closeMissing,
                    asOf: _asOf.text.trim(),
                  ),
                )
              : null,
          child: const Text('Update history'),
        ),
      ],
    );
  }
}

/// The answers of the external-table dialog.
typedef ExternalTableRequest = ({String schema, String name, String location, String format, bool hive});

/// Collect an external table registration.
Future<ExternalTableRequest?> showExternalDialog(BuildContext context, {required List<String> schemas, String? schema}) =>
    showDialog<ExternalTableRequest>(
      context: context,
      builder: (BuildContext ctx) => _ExternalDialog(schemas: schemas, schema: schema ?? 'main'),
    );

class _ExternalDialog extends StatefulWidget {
  const _ExternalDialog({required this.schemas, required this.schema});

  final List<String> schemas;
  final String schema;

  @override
  State<_ExternalDialog> createState() => _ExternalDialogState();
}

class _ExternalDialogState extends State<_ExternalDialog> {
  late String _schema = widget.schema;
  final TextEditingController _name = TextEditingController();
  final TextEditingController _location = TextEditingController();
  String _format = 'parquet';
  bool _hive = false;

  bool get _ready => _name.text.trim().isNotEmpty && _location.text.trim().isNotEmpty;

  @override
  void dispose() {
    _name.dispose();
    _location.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dialogs = AppScope.of(context).dialogs;
    return HdsDialog(
      title: 'External table',
      width: HdsSize.dialogLg,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            'Query files where they are, without copying them into the warehouse. Removing the external table '
            'later never touches the files. Only files on this computer can be used.',
            style: TextStyle(color: context.hds.textMuted),
          ),
          const SizedBox(height: HdsSpace.xl),
          _TableTarget(
            schemaKey: 'wh-ext-schema',
            nameKey: 'wh-ext-name',
            schemas: widget.schemas,
            schema: _schema,
            name: _name,
            onSchema: (String v) => setState(() => _schema = v),
            onName: () => setState(() {}),
          ),
          _gap,
          _TextInput(
            fieldKey: 'wh-ext-location',
            label: 'File or pattern',
            hint: '/data/events/*/*.parquet',
            controller: _location,
            required: true,
            onChanged: () => setState(() {}),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                OutlinedButton(
                  onPressed: () async {
                    final picked = await dialogs.openLocation(label: 'Data files', extensions: _dataExtensions);
                    if (picked != null && mounted) {
                      setState(() => _location.text = picked);
                    }
                  },
                  child: const Text('File…'),
                ),
                const SizedBox(width: HdsSpace.md),
                OutlinedButton(
                  onPressed: () async {
                    final picked = await dialogs.folder(confirm: 'Use folder');
                    if (picked != null && mounted) {
                      final sep = picked.contains('\\') && !picked.contains('/') ? '\\' : '/';
                      setState(() => _location.text = '$picked$sep**$sep*.$_format');
                    }
                  },
                  child: const Text('Folder…'),
                ),
              ],
            ),
          ),
          _gap,
          Text('Format', style: context.text.labelMedium),
          _Choice(
            value: _format,
            options: const <String, String>{'parquet': 'Parquet', 'csv': 'CSV', 'json': 'JSON'},
            onChanged: (String v) => setState(() => _format = v),
          ),
          const SizedBox(height: HdsSpace.xs),
          _check(
            'wh-ext-hive',
            'Folder names like year=2026 become columns (Hive partitioning)',
            _hive,
            (bool v) => setState(() => _hive = v),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey<String>('wh-ext-confirm'),
          onPressed: _ready
              ? () =>
                    Navigator.of(context)
                        .pop((schema: _schema, name: _name.text.trim(), location: _location.text.trim(), format: _format, hive: _hive))
              : null,
          child: const Text('Register files'),
        ),
      ],
    );
  }
}
