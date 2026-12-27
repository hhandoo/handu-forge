import 'dart:async';
import 'dart:math';

import 'package:code_editor/code_editor.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter/gestures.dart' show kDoubleTapSlop, kDoubleTapTimeout;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'notebook_controller.dart';
import 'notebook_find.dart';
import 'notebook_keys.dart';
import 'notebook_outputs.dart';

/// What gets the keyboard focus: nothing, the editor of a cell, or the cell
/// itself, where keys are commands.
enum _Give { nothing, editor, cell }

/// What the list has to bring into sight: a cell, a place in its text, and
/// what of it gets the keyboard focus.
typedef _Target = ({String id, TextRange? range, _Give focus});

/// The cells of the open notebook.
///
/// Only cells near the visible part are built. To go to a far one the list
/// starts anew at that cell, with the cells before it growing upwards, so
/// none of those in between is built or measured.
class NotebookCells extends StatefulWidget {
  const NotebookCells({super.key, required this.controller, required this.find, required this.keys, required this.lineNumbers});

  final NotebookController controller;
  final NotebookFind find;
  final NotebookKeys keys;
  final bool lineNumbers;

  @override
  State<NotebookCells> createState() => _NotebookCellsState();
}

class _NotebookCellsState extends State<NotebookCells> {
  final ScrollController _scroll = ScrollController();
  final Map<String, _CellViewState> _views = <String, _CellViewState>{};
  final GlobalKey _center = GlobalKey(debugLabel: 'nb-center');

  /// The cell the list starts at, when it is not the first, and its index
  /// when the list was built last.
  String? _anchor;
  int _anchorAt = 0;

  _Target? _target;
  int _tries = 0;
  bool _scheduled = false;

  /// The list started anew, so the end of the notebook may be above the end
  /// of the view.
  bool _unsettled = false;

  @override
  void initState() {
    super.initState();
    widget.find.onReveal = _onMatch;
  }

  @override
  void didUpdateWidget(NotebookCells old) {
    super.didUpdateWidget(old);
    if (!identical(old.find, widget.find)) {
      old.find.onReveal = null;
      widget.find.onReveal = _onMatch;
    }
  }

  @override
  void dispose() {
    widget.find.onReveal = null;
    _scroll.dispose();
    super.dispose();
  }

  /// Whether a cell, but not its editor, is about to get the focus.
  bool get _leaving => widget.controller.focusRequest?.outside ?? _target?.focus == _Give.cell;

  void _onMatch(FindMatch m) => _show((id: m.cell.id, range: m.range, focus: _Give.nothing));

  void _show(_Target target) {
    _target = target;
    _tries = 0;
    _schedule();
  }

  void _schedule() {
    if (!_scheduled) {
      _scheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scheduled = false;
        if (mounted) {
          _go();
        }
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  void _go() {
    final ctl = widget.controller;
    if (_unsettled && _settle()) {
      _schedule();
      return;
    }
    final target = _target;
    if (target == null) {
      return;
    }
    final at = ctl.cells.indexWhere((NbCell c) => c.id == target.id);
    if (at < 0 || ctl.locked || !_scroll.hasClients || ++_tries > 8) {
      _target = null;
      return;
    }
    final view = _views[target.id];
    if (view == null || !view.inList) {
      _startAt(at);
      _schedule();
      return;
    }
    if (view.show(target)) {
      _target = null;
    } else {
      // Its editor is built with the next frame.
      _schedule();
    }
  }

  void _startAt(int index, {double offset = 0}) {
    setState(() => _anchor = index == 0 ? null : widget.controller.cells[index].id);
    _unsettled = true;
    _scroll.jumpTo(offset);
  }

  /// Leaves no empty space below the last cell; true when that needed
  /// something, which the next frame shows.
  bool _settle() {
    final sliver = _center.currentContext?.findRenderObject();
    if (!_scroll.hasClients || sliver is! RenderSliver || sliver.geometry == null) {
      return _unsettled = false;
    }
    final p = _scroll.position;
    final below = max(0.0, p.viewportDimension - sliver.geometry!.scrollExtent);
    final to = max(p.minScrollExtent, -below);
    if (below > 0 && p.pixels > to + 0.5) {
      p.jumpTo(to);
      return true;
    }
    _unsettled = false;
    if (p.pixels >= 0 || _anchor == null) {
      return false;
    }
    // Start at the first cell in sight, so that the list ends with the last.
    if (p.pixels <= p.minScrollExtent) {
      _startAt(0);
      _unsettled = false;
      return true;
    }
    final cells = widget.controller.cells;
    for (var i = 0; i < _anchorAt; i++) {
      final view = _views[cells[i].id];
      final box = view != null && view.inList ? view.context.findRenderObject() : null;
      if (box is RenderBox) {
        final top = RenderAbstractViewport.of(box).getOffsetToReveal(box, 0).offset;
        if (top + box.size.height > p.pixels) {
          _startAt(i, offset: i == 0 ? p.pixels - p.minScrollExtent : p.pixels - top);
          _unsettled = false;
          return true;
        }
      }
    }
    return false;
  }

  Widget _cells(int count, int Function(int i) indexOf, int? Function(int index) positionOf) => SliverList(
    delegate: SliverChildBuilderDelegate(
      (BuildContext context, int i) {
        final index = indexOf(i);
        final cell = widget.controller.cells[index];
        return _CellView(
          key: ValueKey<String>('nb-cell-${cell.id}'),
          list: this,
          controller: widget.controller,
          find: widget.find,
          keys: widget.keys,
          lineNumbers: widget.lineNumbers,
          cell: cell,
          index: index,
        );
      },
      childCount: count,
      // A moved cell keeps its editor.
      findChildIndexCallback: (Key k) {
        final i = widget.controller.cells.indexWhere((NbCell c) => k == ValueKey<String>('nb-cell-${c.id}'));
        return i < 0 ? null : positionOf(i);
      },
    ),
  );

  @override
  Widget build(BuildContext context) {
    final ctl = widget.controller;
    if (ctl.focusRequest case (:final String id, :final bool outside)) {
      ctl.focusDone();
      _show((id: id, range: null, focus: outside ? _Give.cell : _Give.editor));
    }
    final cells = ctl.cells;
    var start = _anchor == null ? 0 : cells.indexWhere((NbCell c) => c.id == _anchor);
    if (start < 0) {
      // That cell is gone; the next one is in its place.
      start = min(_anchorAt, max(0, cells.length - 1));
      _anchor = start == 0 ? null : cells[start].id;
      _unsettled = true;
      _schedule();
    }
    _anchorAt = start;
    const gap = HdsSpace.lg;
    return CustomScrollView(
      key: const ValueKey<String>('nb-cells'),
      controller: _scroll,
      center: _center,
      slivers: <Widget>[
        if (start > 0)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(gap, gap, gap, 0),
            sliver: _cells(start, (int i) => start - 1 - i, (int i) => i < start ? start - 1 - i : null),
          ),
        SliverPadding(
          key: _center,
          padding: EdgeInsets.fromLTRB(gap, start == 0 ? gap : 0, gap, gap),
          sliver: _cells(cells.length - start, (int i) => start + i, (int i) => i < start ? null : i - start),
        ),
      ],
    );
  }
}

const Map<String, String> _typeLabels = <String, String>{'code': 'Python', 'sql': 'SQL', 'markdown': 'Text', 'raw': 'Raw'};

class _CellView extends StatefulWidget {
  const _CellView({
    super.key,
    required this.list,
    required this.controller,
    required this.find,
    required this.keys,
    required this.lineNumbers,
    required this.cell,
    required this.index,
  });

  final _NotebookCellsState list;
  final NotebookController controller;
  final NotebookFind find;
  final NotebookKeys keys;
  final bool lineNumbers;
  final NbCell cell;
  final int index;

  @override
  State<_CellView> createState() => _CellViewState();
}

class _CellViewState extends State<_CellView> with AutomaticKeepAliveClientMixin<_CellView> {
  final GlobalKey<CodeEditorState> _editor = GlobalKey<CodeEditorState>();
  final FocusNode _focus = FocusNode(debugLabel: 'cell');

  /// Of what stands in place of the editor: the collapsed code, or the
  /// Markdown as it reads.
  final FocusNode _rest = FocusNode(debugLabel: 'cell-closed');

  /// Around the editor or what stands in its place.
  final FocusNode _around = FocusNode(debugLabel: 'cell-body', canRequestFocus: false, skipTraversal: true);
  late final TextEditingController _answer = TextEditingController(text: widget.cell.answer);

  /// What was built for the outputs, and said of them in one line. Both can
  /// be large, and typing in the cell does not change them.
  CellOutputs? _built;
  (List<Map<String, Object?>>, String)? _short;

  /// The last click on what stands in place of the editor.
  (Duration, Offset)? _click;

  /// The cell that has the focus stays when it is scrolled away: what is
  /// typed goes there. So does the field that waits for input. All else is
  /// kept by the cell itself.
  @override
  bool get wantKeepAlive => _around.hasFocus || widget.controller.pendingInput?.cellId == widget.cell.id;

  /// Whether this is one of the cells the list shows, not one kept aside.
  bool get inList {
    var r = context.findRenderObject();
    while (r != null && r.parent is! RenderSliverMultiBoxAdaptor) {
      r = r.parent;
    }
    return r != null && !(r.parentData! as SliverMultiBoxAdaptorParentData).keptAlive;
  }

  @override
  void initState() {
    super.initState();
    _attach();
    _focus.addListener(_onFocus);
    _rest.addListener(_onRest);
    _around.addListener(updateKeepAlive);
    _answer.addListener(() => widget.cell.answer = _answer.text);
  }

  void _attach() {
    widget.list._views[widget.cell.id] = this;
    widget.cell
      ..hold()
      ..addListener(_onCell);
  }

  void _detach(_CellView from) {
    from.cell
      ..removeListener(_onCell)
      ..release();
    if (identical(from.list._views[from.cell.id], this)) {
      from.list._views.remove(from.cell.id);
    }
  }

  void _onFocus() {
    updateKeepAlive();
    final ctl = widget.controller;
    final next = ctl.selectedId;
    if (_focus.hasFocus && next != null && next != widget.cell.id && widget.list._leaving) {
      // Enter came before the focus could follow a command to another cell:
      // it is for that one.
      ctl
        ..hide(next, code: false)
        ..focusCell(next);
      return;
    }
    if (_focus.hasFocus) {
      // Open for find only: it stays open for what is typed, also when that
      // leaves no match here.
      widget.cell.previewed = false;
      if (widget.cell.codeHidden) {
        widget.controller.hide(widget.cell.id, code: false);
      }
    }
    // Reached with Tab: what is typed goes here, so this is the selected cell.
    if (_focus.hasFocus && widget.controller.selectedId != widget.cell.id && widget.controller.cell(widget.cell.id) != null) {
      widget.controller.select(widget.cell.id);
    }
  }

  /// Reached with Tab: keys are for this cell, so it is the selected one.
  void _onRest() {
    final ctl = widget.controller;
    final cell = widget.cell;
    if (_rest.hasPrimaryFocus && ctl.selectedId != cell.id && ctl.cell(cell.id) != null) {
      cell.previewed = cell.type == 'markdown';
      ctl.select(cell.id);
    }
  }

  void _onCell() {
    if (mounted) {
      setState(() {});
      updateKeepAlive();
    }
  }

  @override
  void didUpdateWidget(_CellView old) {
    super.didUpdateWidget(old);
    if (!identical(old.cell, widget.cell)) {
      _detach(old);
      _attach();
    }
    if (_answer.text != widget.cell.answer) {
      _answer.text = widget.cell.answer;
    }
    updateKeepAlive();
  }

  @override
  void dispose() {
    _detach(widget);
    _focus.dispose();
    _rest.dispose();
    _around.dispose();
    _answer.dispose();
    super.dispose();
  }

  bool get _selected => widget.controller.selectedId == widget.cell.id;

  /// The match find stands on is here, so its text has to be seen.
  bool get _found => widget.find.stands(widget.cell);

  bool get _collapsed => widget.cell.codeHidden && !_found;

  bool get _editing {
    final cell = widget.cell;
    return cell.type != 'markdown' || cell.source.isEmpty || _found || (_selected && !cell.previewed);
  }

  /// Brings [target] into sight; false when its editor is not built yet.
  bool show(_Target target) {
    final closed = _collapsed || !_editing;
    final editor = _editor.currentState;
    if (closed ? _rest.context == null : editor == null) {
      return false;
    }
    void reveal(BuildContext what) {
      // Its start, when it is taller than the view.
      unawaited(Scrollable.ensureVisible(what, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd));
      unawaited(Scrollable.ensureVisible(what, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart));
    }

    if (target.focus != _Give.nothing && closed) {
      _rest.requestFocus();
      reveal(target.focus == _Give.cell ? context : _rest.context!);
    } else if (target.focus == _Give.cell) {
      editor!.leave();
      reveal(context);
      return true;
    } else if (target.focus == _Give.editor) {
      _focus.requestFocus();
    }
    if (closed) {
      return true;
    }
    final caret = widget.cell.code.selection;
    editor!.reveal(target.range ?? (caret.isValid ? TextRange.collapsed(caret.extentOffset) : const TextRange.collapsed(0)));
    return true;
  }

  void _goToLine(int line) {
    final code = widget.cell.code;
    final lines = code.lines;
    final at = min(line, lines.count) - 1;
    code.selection = TextSelection.collapsed(offset: lines.start(max(0, at)));
    widget.controller
      ..hide(widget.cell.id, code: false)
      ..focusCell(widget.cell.id);
  }

  void _move(int delta) {
    final had = _focus.hasFocus;
    widget.controller.moveCell(widget.cell.id, delta);
    if (had) {
      // Moving past the start of the list builds the cell anew.
      widget.controller.focusCell(widget.cell.id);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final ran = widget.keys.run(widget.cell, event);
    if (ran != KeyEventResult.ignored) {
      return ran;
    }
    // On what stands in place of the editor, or on the editor after Escape
    // left it; not in the text, nor in a menu.
    final on = FocusManager.instance.primaryFocus;
    return _rest.hasPrimaryFocus || (on != null && identical(on.parent, _around)) ? widget.keys.command(event) : ran;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final ctl = widget.controller;
    final cell = widget.cell;
    final c = context.hds;
    final id = cell.id;
    final waiting = ctl.pendingInput?.cellId == id ? ctl.pendingInput : null;
    final edited = cell.editedSinceRun;
    final numbers = widget.lineNumbers && cell.runs;
    final inset = CodeEditor.textInset(context, numbers ? cell.code.lines.count : null);
    final borderColor = cell.status == 'error'
        ? c.danger
        : _selected
        ? c.accent
        : c.border;
    return Padding(
      padding: const EdgeInsets.only(bottom: HdsSpace.md),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => ctl.focusCell(id),
        child: Container(
          decoration: BoxDecoration(
            color: c.panel,
            border: Border.all(color: borderColor, width: _selected ? 1.5 : 1),
            borderRadius: BorderRadius.circular(HdsRadius.md),
          ),
          padding: const EdgeInsets.all(HdsSpace.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              LayoutBuilder(
                builder: (BuildContext context, BoxConstraints box) =>
                    _header(context, edited, narrow: box.maxWidth < MediaQuery.textScalerOf(context).scale(360)),
              ),
              Focus(focusNode: _around, includeSemantics: false, onKeyEvent: _onKey, child: _body(context, numbers)),
              if (cell.outputs.isNotEmpty)
                Padding(
                  key: ValueKey<String>('nb-output-$id'),
                  padding: const EdgeInsets.only(top: HdsSpace.xs),
                  child: cell.outputsHidden ? _hiddenOutput(context, inset) : _shownOutput(edited, inset),
                ),
              if (waiting != null)
                Padding(
                  padding: EdgeInsets.only(left: inset, top: HdsSpace.sm),
                  child: Row(
                    children: <Widget>[
                      Flexible(child: Text(waiting.prompt.isEmpty ? 'Input:' : waiting.prompt, style: context.mono)),
                      const SizedBox(width: HdsSpace.sm),
                      Expanded(
                        flex: 3,
                        child: TextField(
                          key: const ValueKey<String>('nb-input-field'),
                          controller: _answer,
                          autofocus: true,
                          obscureText: waiting.password,
                          style: context.mono,
                          onSubmitted: (_) => _send(),
                        ),
                      ),
                      const SizedBox(width: HdsSpace.sm),
                      FilledButton(key: const ValueKey<String>('nb-input-send'), onPressed: _send, child: const Text('Send')),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// Up, down and delete, which are in the menu of a [narrow] cell.
  List<(String, IconData, String, VoidCallback?)> _moves() {
    final cell = widget.cell;
    return <(String, IconData, String, VoidCallback?)>[
      ('nb-up', Icons.arrow_upward, 'Move up', widget.index > 0 ? () => _move(-1) : null),
      ('nb-down', Icons.arrow_downward, 'Move down', widget.index < widget.controller.cells.length - 1 ? () => _move(1) : null),
      ('nb-delete-cell', Icons.delete_outline, 'Delete cell', cell.running ? null : () => widget.keys.onDelete(cell.id)),
    ];
  }

  Widget _header(BuildContext context, bool edited, {required bool narrow}) {
    final ctl = widget.controller;
    final cell = widget.cell;
    final c = context.hds;
    final id = cell.id;
    final count = cell.running
        ? '*'
        : cell.queued
        ? '…'
        : cell.executionCount?.toString() ?? ' ';
    final oldKernel = cell.type == 'code' && cell.executionCount != null && !cell.running && !cell.queued && !ctl.ranInThisKernel(cell);
    Widget number = Text(
      cell.runs ? '[$count]' : '',
      key: ValueKey<String>('nb-count-$id'),
      style: context.mono.copyWith(color: oldKernel || cell.executionCount == null ? c.textMuted : c.text),
    );
    if (oldKernel) {
      number = Tooltip(message: 'Ran in a previous kernel; its variables are gone', child: number);
    }
    return Row(
      children: <Widget>[
        ToolbarIconButton(
          key: ValueKey<String>('nb-collapse-$id'),
          icon: _collapsed ? Icons.chevron_right : Icons.expand_more,
          tooltip: _collapsed ? 'Show the ${_word(cell)}' : 'Collapse the ${_word(cell)}',
          onPressed: cell.source.isEmpty && !cell.codeHidden ? null : () => ctl.hide(id, code: !cell.codeHidden),
        ),
        SizedBox(
          width: 44,
          child: Align(alignment: Alignment.centerLeft, child: number),
        ),
        if (cell.runs)
          ToolbarIconButton(
            key: ValueKey<String>('nb-run-$id'),
            icon: Icons.play_arrow,
            tooltip: 'Run (Ctrl+Enter)',
            onPressed: ctl.trusted && !cell.running && !cell.queued ? () => unawaited(ctl.runCell(id)) : null,
          ),
        DropdownButton<String>(
          key: ValueKey<String>('nb-type-$id'),
          value: cell.type,
          isDense: true,
          underline: const SizedBox.shrink(),
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: c.textMuted, fontSize: HdsType.small),
          items: <DropdownMenuItem<String>>[
            for (final e in _typeLabels.entries) DropdownMenuItem<String>(value: e.key, child: Text(e.value)),
          ],
          onChanged: cell.running ? null : (String? v) => unawaited(widget.keys.onRetype(id, v!)),
        ),
        const SizedBox(width: HdsSpace.md),
        if (cell.type == 'markdown' && cell.source.isNotEmpty && !_collapsed)
          ToolbarIconButton(
            key: ValueKey<String>('nb-preview-$id'),
            icon: _editing ? Icons.visibility_outlined : Icons.edit_outlined,
            tooltip: _editing ? 'Show as text' : 'Edit',
            onPressed: () => ctl.preview(id, on: _editing),
          ),
        Expanded(
          // How the run went gives way in a narrow cell.
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints box) => Row(
              children: <Widget>[
                Expanded(
                  child: edited ? _EditedMarker(id: id, hasOutput: cell.outputs.isNotEmpty) : const SizedBox.shrink(),
                ),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: edited ? box.maxWidth / 2 : box.maxWidth),
                  child: _RunFacts(cell: cell, clock: ctl.clock),
                ),
              ],
            ),
          ),
        ),
        if (!narrow)
          for (final (String key, IconData icon, String label, VoidCallback? run) in _moves())
            ToolbarIconButton(key: ValueKey<String>('$key-$id'), icon: icon, tooltip: label, onPressed: run),
        _menu(context, narrow: narrow),
      ],
    );
  }

  static String _word(NbCell cell) => cell.runs ? 'code' : 'text';

  Widget _menu(BuildContext context, {required bool narrow}) {
    final ctl = widget.controller;
    final cell = widget.cell;
    final id = cell.id;
    final output = cell.outputs.isNotEmpty;
    final outputs = cell.outputs;
    MenuItemButton item(String key, String label, VoidCallback? run) =>
        MenuItemButton(key: ValueKey<String>('nb-$key-$id'), onPressed: run, child: Text(label));
    return MenuAnchor(
      menuChildren: <Widget>[
        item(
          'hide-code',
          '${cell.codeHidden ? 'Show' : 'Collapse'} the ${_word(cell)}',
          cell.source.isEmpty && !cell.codeHidden ? null : () => ctl.hide(id, code: !cell.codeHidden),
        ),
        if (cell.runs) ...<Widget>[
          item('run-above', 'Run the cells above', ctl.trusted && ctl.runsAbove(id) ? () => unawaited(ctl.runAbove(id)) : null),
          item('run-below', 'Run this cell and those below', ctl.trusted ? () => unawaited(ctl.runBelow(id)) : null),
          item(
            'hide-output',
            cell.outputsHidden ? 'Show the output' : 'Collapse the output',
            output || cell.outputsHidden ? () => ctl.hide(id, outputs: !cell.outputsHidden) : null,
          ),
          item('copy-output', 'Copy the output', output ? () => unawaited(_copyOutput(outputs)) : null),
          item(
            'clear-output',
            'Clear the output',
            (output || cell.executionCount != null) && !cell.running && !cell.queued ? () => ctl.clearOutput(id) : null,
          ),
        ],
        if (narrow)
          for (final (String key, _, String label, VoidCallback? run) in _moves()) item(key.substring(3), label, run),
      ],
      builder: (BuildContext context, MenuController menu, _) => ToolbarIconButton(
        key: ValueKey<String>('nb-more-$id'),
        icon: Icons.more_horiz,
        tooltip: 'More actions',
        onPressed: () => menu.isOpen ? menu.close() : menu.open(),
      ),
    );
  }

  Future<void> _copyOutput(List<Map<String, Object?>> outputs) async {
    final text = outputsAsText(outputs);
    if (text.isEmpty) {
      widget.controller.app.notify('This output has no text to copy.');
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      widget.controller.app.notify('The output is copied');
    }
  }

  Widget _body(BuildContext context, bool numbers) {
    final ctl = widget.controller;
    final cell = widget.cell;
    final id = cell.id;
    if (_collapsed) {
      return _hiddenCode(context);
    }
    if (!_editing) {
      return _reading(context);
    }
    return KeyedSubtree(
      key: ValueKey<String>('nb-editor-$id'),
      child: CodeEditor(
        key: _editor,
        controller: cell.code,
        focusNode: _focus,
        readOnly: ctl.locked,
        lineNumbers: numbers,
        style: cell.type == 'markdown' ? context.text.bodyMedium : null,
        semanticLabel: '${_typeLabels[cell.type]} cell ${widget.index + 1}',
        hintText: switch (cell.type) {
          'sql' => 'SELECT … (runs in the notebook\'s warehouse)',
          'markdown' => 'Notes in Markdown',
          'raw' => 'Raw text (not run)',
          _ => 'Python',
        },
        onTap: () => ctl.select(id),
      ),
    );
  }

  Widget _hiddenCode(BuildContext context) {
    final c = context.hds;
    final cell = widget.cell;
    final lines = cell.source.trimRight().split('\n');
    final first = lines.indexWhere((String l) => l.trim().isNotEmpty);
    final more = lines.length - 1;
    return HdsPressable(
      key: ValueKey<String>('nb-hidden-code-${cell.id}'),
      focusNode: _rest,
      onPressed: () => widget.controller
        ..hide(cell.id, code: false)
        ..focusCell(cell.id),
      semanticsLabel: 'Collapsed ${_typeLabels[cell.type]} cell ${widget.index + 1}',
      padding: EdgeInsets.symmetric(horizontal: CodeEditor.textInset(context, null), vertical: HdsSpace.sm),
      child: Row(
        children: <Widget>[
          Flexible(
            child: Text(
              first < 0 ? '' : lines[first].trim(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: cell.type == 'markdown' ? context.text.bodyMedium : context.mono,
            ),
          ),
          if (more > 0) ...<Widget>[
            const SizedBox(width: HdsSpace.lg),
            Text(more == 1 ? '1 more line' : '$more more lines', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
          ],
        ],
      ),
    );
  }

  Widget _shownOutput(bool edited, double inset) {
    final cell = widget.cell;
    final onLine = cell.type == 'code' && cell.linesAsRun ? _goToLine : null;
    final old = _built;
    if (old != null &&
        identical(old.outputs, cell.outputs) &&
        old.stale == edited &&
        old.inset == inset &&
        old.count == cell.executionCount &&
        old.onLine == onLine) {
      return old;
    }
    return _built = CellOutputs(outputs: cell.outputs, stale: edited, inset: inset, count: cell.executionCount, onLine: onLine);
  }

  Widget _hiddenOutput(BuildContext context, double inset) {
    final c = context.hds;
    final cell = widget.cell;
    if (!identical(_short?.$1, cell.outputs)) {
      _short = (cell.outputs, outputsInShort(cell.outputs));
    }
    final failed = cell.outputs.any((Map<String, Object?> o) => o['output_type'] == 'error');
    return HdsPressable(
      key: ValueKey<String>('nb-hidden-output-${cell.id}'),
      onPressed: () => widget.controller.hide(cell.id, outputs: false),
      tooltip: 'Show the output',
      padding: EdgeInsets.fromLTRB(inset, HdsSpace.xs, HdsSpace.md, HdsSpace.xs),
      child: Row(
        children: <Widget>[
          Icon(failed ? Icons.error_outline : Icons.chevron_right, size: HdsSize.iconMd, color: failed ? c.danger : c.textMuted),
          const SizedBox(width: HdsSpace.sm),
          Expanded(
            child: Text(
              _short!.$2,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.mono.copyWith(color: failed ? c.danger : c.textMuted),
            ),
          ),
        ],
      ),
    );
  }

  /// Markdown as it reads. Enter or a double click edits it.
  Widget _reading(BuildContext context) {
    final cell = widget.cell;
    void edit() => widget.controller.focusCell(cell.id);
    return Listener(
      onPointerDown: (PointerDownEvent e) {
        final last = _click;
        _click = (e.timeStamp, e.position);
        if (last != null && e.timeStamp - last.$1 < kDoubleTapTimeout && (e.position - last.$2).distance < kDoubleTapSlop) {
          _click = null;
          edit();
        }
      },
      child: Focus(
        focusNode: _rest,
        onKeyEvent: (FocusNode node, KeyEvent event) {
          final keys = HardwareKeyboard.instance;
          if (event is KeyDownEvent &&
              node.hasPrimaryFocus &&
              event.logicalKey == LogicalKeyboardKey.enter &&
              !keys.isShiftPressed &&
              !keys.isControlPressed &&
              !keys.isMetaPressed &&
              !keys.isAltPressed) {
            edit();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: ListenableBuilder(
          listenable: _rest,
          builder: (_, Widget? child) => HdsFocusRing(focused: _rest.hasPrimaryFocus, child: child!),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: CodeEditor.textInset(context, null), vertical: HdsSpace.xs),
            child: SimpleMarkdown(text: cell.source),
          ),
        ),
      ),
    );
  }

  void _send() {
    final v = _answer.text;
    _answer.clear();
    unawaited(widget.controller.replyInput(v));
  }
}

/// How the last run went: that it was stopped, and how long it took.
class _RunFacts extends StatelessWidget {
  const _RunFacts({required this.cell, required this.clock});

  final NbCell cell;
  final Duration Function() clock;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    Widget fact(String key, String text, Color color) => Flexible(
      child: Padding(
        padding: const EdgeInsets.only(left: HdsSpace.sm, right: HdsSpace.xxs),
        child: Text(
          text,
          key: ValueKey<String>('$key-${cell.id}'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: context.text.bodySmall?.copyWith(color: color),
        ),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (cell.runningSince case final Duration since)
          Flexible(
            child: Padding(
              padding: const EdgeInsets.only(left: HdsSpace.sm, right: HdsSpace.xxs),
              child: _RunTimer(key: ValueKey<String>('nb-running-${cell.id}'), since: since, clock: clock),
            ),
          ),
        if (cell.status == 'aborted') fact('nb-aborted', 'Stopped', c.warning),
        if (cell.elapsedMs != null && !cell.running) fact('nb-elapsed', '${cell.elapsedMs} ms', c.textMuted),
      ],
    );
  }
}

/// How long a cell has been running. It counts by itself, so nothing else is
/// built each second.
class _RunTimer extends StatefulWidget {
  const _RunTimer({super.key, required this.since, required this.clock});

  final Duration since;
  final Duration Function() clock;

  @override
  State<_RunTimer> createState() => _RunTimerState();
}

class _RunTimerState extends State<_RunTimer> {
  Timer? _next;

  @override
  void initState() {
    super.initState();
    _wait();
  }

  /// Until the next full second of the run.
  void _wait() {
    final ran = widget.clock() - widget.since;
    _next = Timer(Duration(milliseconds: 1000 - ran.inMilliseconds % 1000), () {
      setState(() {});
      _wait();
    });
  }

  @override
  void didUpdateWidget(_RunTimer old) {
    super.didUpdateWidget(old);
    if (old.since != widget.since) {
      _next?.cancel();
      _wait();
    }
  }

  @override
  void dispose() {
    _next?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(
    'Running ${runTime(widget.clock() - widget.since)}',
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
  );
}

/// "12 s", "2 min 5 s" or "1 h 2 min".
String runTime(Duration d) => d.inMinutes < 1
    ? '${d.inSeconds} s'
    : d.inHours < 1
    ? '${d.inMinutes} min ${d.inSeconds % 60} s'
    : '${d.inHours} h ${d.inMinutes % 60} min';

/// Says that a cell is not what ran last.
class _EditedMarker extends StatelessWidget {
  const _EditedMarker({required this.id, required this.hasOutput});

  final String id;
  final bool hasOutput;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    Widget marker(String label) => Align(
      alignment: Alignment.centerLeft,
      child: Tooltip(
        message: hasOutput
            ? 'The output below is from an earlier version of this cell.'
            : 'The last run was of an earlier version of this cell.',
        child: Row(
          key: ValueKey<String>('nb-edited-$id'),
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            HdsDot(color: c.warning, size: 6),
            const SizedBox(width: HdsSpace.sm),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.text.bodySmall?.copyWith(color: c.warning),
              ),
            ),
          ],
        ),
      ),
    );
    return LayoutBuilder(builder: (_, BoxConstraints box) => marker(box.maxWidth < 160 ? 'Edited' : 'Edited since last run'));
  }
}
