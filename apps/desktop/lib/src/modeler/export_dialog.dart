import 'dart:async';
import 'dart:convert';

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart' show describeError;
import '../app/export_place.dart';
import '../app/scope.dart';
import '../engine/engine.dart';
import 'modeler_controller.dart';
import 'modeler_dialogs.dart';

/// What a model can be written as, with the ending of its file.
enum ModelTextFormat {
  sql('sql', 'SQL', 'sql'),
  dbml('dbml', 'DBML', 'dbml'),
  mermaid('mermaid', 'Mermaid diagram', 'mmd'),
  markdown('markdown_dictionary', 'Data dictionary (Markdown)', 'md'),
  csv('csv_dictionary', 'Data dictionary (CSV)', 'csv');

  const ModelTextFormat(this.token, this.label, this.extension);

  /// The engine's name for it.
  final String token;
  final String label;
  final String extension;
}

/// Write the open model, or the selected tables, as text for people and
/// other tools.
Future<void> showExportText(BuildContext context, ModelerController ctl) => showDialog<void>(
  context: context,
  builder: (BuildContext context) => _ExportDialog(controller: ctl),
);

class _ExportDialog extends StatefulWidget {
  const _ExportDialog({required this.controller});

  final ModelerController controller;

  @override
  State<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<_ExportDialog> {
  ModelTextFormat _format = ModelTextFormat.sql;
  late final List<String> _selected = widget.controller.selectedEntities.toList();
  late bool _onlySelected = _selected.isNotEmpty;
  ModelExportDto? _result;
  String _preview = '';
  bool _cut = false;
  String? _error;
  bool _loading = false;

  /// Counts the choices: an answer for an earlier one is dropped.
  int _choice = 0;

  /// The preview ends here; the file does not.
  static const int _previewLines = 400;

  List<String>? get _only => _onlySelected ? _selected : null;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final mine = ++_choice;
    setState(() {
      _loading = true;
      _error = null;
    });
    ModelExportDto? result;
    String? error;
    try {
      result = await widget.controller.exportText(_format.token, only: _only);
    } catch (e) {
      error = describeError(e);
    }
    if (!mounted || mine != _choice) {
      return;
    }
    final lines = const LineSplitter().convert(result?.text ?? '');
    setState(() {
      _loading = false;
      _result = result;
      _error = error;
      _cut = lines.length > _previewLines;
      _preview = lines.take(_previewLines).join('\n');
    });
  }

  Future<void> _save() async {
    final ctl = widget.controller;
    final to = await askExportPlace(
      context,
      suggestedName: '${ctl.model?.name ?? 'model'}.${_format.extension}',
      label: _format.label,
      extensions: <String>[_format.extension],
    );
    if (to != null && await ctl.exportTextFile(_format.token, to.path, only: _only, overwrite: to.overwrite) && mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    final text = _result?.text;
    final ready = text != null && !_loading && _error == null;
    return HdsDialog(
      title: 'Export as text',
      width: 760,
      scrollable: false,
      content: SizedBox(
        height: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: HdsSpace.lg,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: HdsSpace.lg,
              children: <Widget>[
                Expanded(
                  child: HdsField(
                    label: 'Format',
                    child: DropdownButtonFormField<ModelTextFormat>(
                      key: const ValueKey<String>('export-format'),
                      isExpanded: true,
                      initialValue: _format,
                      items: <DropdownMenuItem<ModelTextFormat>>[
                        for (final f in ModelTextFormat.values) DropdownMenuItem<ModelTextFormat>(value: f, child: Text(f.label)),
                      ],
                      onChanged: (ModelTextFormat? f) {
                        _format = f ?? _format;
                        unawaited(_load());
                      },
                    ),
                  ),
                ),
                Expanded(
                  child: HdsField(
                    label: 'Tables',
                    child: DropdownButtonFormField<bool>(
                      key: const ValueKey<String>('export-scope'),
                      isExpanded: true,
                      initialValue: _onlySelected,
                      items: <DropdownMenuItem<bool>>[
                        DropdownMenuItem<bool>(value: false, child: Text('All (${widget.controller.model?.entities.length ?? 0})')),
                        if (_selected.isNotEmpty) DropdownMenuItem<bool>(value: true, child: Text('Selected (${_selected.length})')),
                      ],
                      onChanged: (bool? v) {
                        _onlySelected = v ?? false;
                        unawaited(_load());
                      },
                    ),
                  ),
                ),
              ],
            ),
            if (_loading) const HdsActivityBar(),
            if (_error != null) Text(_error!, style: TextStyle(color: c.danger)),
            if (_result != null && text == null) ...<Widget>[
              const Text('Fix these first: SQL cannot be written from a model with errors.'),
              Expanded(
                child: ListView(children: <Widget>[for (final i in _result!.issues) IssueTile(issue: i)]),
              ),
            ],
            if (_result?.warnings case final List<String> warnings when warnings.isNotEmpty)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 96),
                child: ListView(
                  key: const ValueKey<String>('export-warnings'),
                  shrinkWrap: true,
                  children: <Widget>[for (final w in warnings) Text(w, style: context.text.bodySmall?.copyWith(color: c.warning))],
                ),
              ),
            if (ready)
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: c.canvas,
                    border: Border.all(color: c.border),
                    borderRadius: BorderRadius.circular(HdsRadius.md),
                  ),
                  padding: const EdgeInsets.all(HdsSpace.lg),
                  child: SingleChildScrollView(
                    child: SelectableText(_preview, key: const ValueKey<String>('export-preview'), style: context.mono),
                  ),
                ),
              ),
            if (ready && _cut) Text('The preview shows the first $_previewLines lines. Copy and save take all of it.', style: quiet),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        OutlinedButton.icon(
          onPressed: ready
              ? () async {
                  await Clipboard.setData(ClipboardData(text: text));
                  if (context.mounted) {
                    AppScope.of(context).app.notify('Copied');
                  }
                }
              : null,
          icon: const Icon(Icons.copy),
          label: const Text('Copy'),
        ),
        FilledButton(
          key: const ValueKey<String>('export-save'),
          onPressed: ready && !widget.controller.busy ? () => unawaited(_save()) : null,
          child: const Text('Save as…'),
        ),
      ],
    );
  }
}
