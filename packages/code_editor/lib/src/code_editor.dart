import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'code_controller.dart';
import 'edit_rules.dart';
import 'gutter.dart';

/// A code editor on Flutter's [TextField]: line numbers, the colors of the
/// controller's language, and the [EditRules] of that language.
///
/// It grows with its text, for a notebook cell, or with [expands] fills the
/// space it is given and scrolls inside.
///
/// Tab indents, so it does not leave the editor. Escape does: then Tab moves
/// on, and Enter goes back in.
class CodeEditor extends StatefulWidget {
  const CodeEditor({
    super.key,
    required this.controller,
    this.focusNode,
    this.expands = false,
    this.readOnly = false,
    this.lineNumbers = true,
    this.style,
    this.hintText,
    this.onChanged,
    this.onTap,
    this.semanticLabel,
  });

  /// The text, its language and what is marked in it.
  final CodeController controller;
  final FocusNode? focusNode;
  final bool expands;
  final bool readOnly;
  final bool lineNumbers;

  /// Defaults to the code font.
  final TextStyle? style;
  final String? hintText;

  /// Called with each new text the person makes: typed, by a command, or by
  /// undo.
  final ValueChanged<String>? onChanged;
  final VoidCallback? onTap;

  /// What this editor is, for a screen reader, such as "Python cell 3". The
  /// number of lines is added.
  final String? semanticLabel;

  /// What an input decoration adds beside its content.
  static const double _decorationGap = 4;

  /// How far from its left edge the text of an editor in a cell starts, with
  /// numbers for [lines] lines or, when null, without numbers.
  static double textInset(BuildContext context, int? lines) =>
      HdsSpace.md + _decorationGap + (lines == null ? 0 : CodeGutter.widthFor(context, lines));

  @override
  State<CodeEditor> createState() => CodeEditorState();
}

class CodeEditorState extends State<CodeEditor> {
  final GlobalKey _fieldKey = GlobalKey(debugLabel: 'code-field');

  /// Has the focus after Escape.
  final FocusNode _outside = FocusNode(debugLabel: 'code-editor-left', skipTraversal: true);
  final ScrollController _scroll = ScrollController();
  FocusNode? _own;
  late FocusNode _focus;
  late final CodeInputFormatter _formatter = CodeInputFormatter(_rules);
  late int _lines = widget.controller.lines.count;
  late final Map<ShortcutActivator, bool Function()> _keys = _shortcuts();

  EditRules get _rules {
    final controller = widget.controller;
    // The controller already knows the tokens of the text on screen.
    return EditRules(controller.language, (String text) => text == controller.text ? controller.tokens : controller.tokensOf(text));
  }

  @override
  void initState() {
    super.initState();
    _focus = widget.focusNode ?? (_own = FocusNode(debugLabel: 'code-editor'));
    _outside.addListener(_onOutside);
    widget.controller.addListener(_onController);
    _formatter.track(widget.controller.value);
  }

  @override
  void didUpdateWidget(CodeEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      _focus.skipTraversal = false;
      _focus = widget.focusNode ?? (_own ??= FocusNode(debugLabel: 'code-editor'));
      _focus.skipTraversal = _outside.hasPrimaryFocus;
    }
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onController);
      widget.controller.addListener(_onController);
      _lines = widget.controller.lines.count;
      _formatter
        ..forget()
        ..rules = _rules
        ..track(widget.controller.value);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onController);
    _focus.skipTraversal = false;
    _outside.dispose();
    _own?.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onController() {
    final controller = widget.controller;
    if (_formatter.rules.language != controller.language) {
      _formatter.rules = _rules;
    }
    _formatter.track(controller.value);
    if (controller.lines.count != _lines) {
      setState(() => _lines = controller.lines.count);
    }
  }

  void _onOutside() {
    setState(() {});
    // Not during the focus change this is called from.
    scheduleMicrotask(() {
      if (mounted) {
        _focus.skipTraversal = _outside.hasPrimaryFocus;
      }
    });
  }

  Map<ShortcutActivator, bool Function()> _shortcuts() {
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    SingleActivator primary(LogicalKeyboardKey key, {bool shift = false}) => SingleActivator(key, control: !mac, meta: mac, shift: shift);
    return <ShortcutActivator, bool Function()>{
      const SingleActivator(LogicalKeyboardKey.tab): indent,
      const SingleActivator(LogicalKeyboardKey.tab, shift: true): unindent,
      // By key and by character: on many layouts "/" needs Shift.
      primary(LogicalKeyboardKey.slash): toggleComment,
      primary(LogicalKeyboardKey.slash, shift: true): toggleComment,
      primary(LogicalKeyboardKey.numpadDivide): toggleComment,
      CharacterActivator('/', control: !mac, meta: mac): toggleComment,
      const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () => moveLines(up: true),
      const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () => moveLines(up: false),
      primary(LogicalKeyboardKey.keyD, shift: true): duplicateLines,
      const SingleActivator(LogicalKeyboardKey.escape): leave,
    };
  }

  /// Tab: indents the selected lines, or inserts spaces up to the next level.
  bool indent() => _edit((EditRules r, TextEditingValue v) => r.indent(v));

  /// Shift+Tab: takes one level of indentation from the selected lines.
  bool unindent() => _edit((EditRules r, TextEditingValue v) => r.unindent(v));

  /// Ctrl+/: makes the selected lines comments, or code again.
  bool toggleComment() => _edit((EditRules r, TextEditingValue v) => r.toggleComment(v));

  /// Alt+Up and Alt+Down: moves the selected lines.
  bool moveLines({required bool up}) => _edit((EditRules r, TextEditingValue v) => r.moveLines(v, up: up));

  /// Ctrl+Shift+D: repeats the selected lines below.
  bool duplicateLines() => _edit((EditRules r, TextEditingValue v) => r.duplicateLines(v));

  /// Escape: leaves the editor without moving on.
  bool leave() {
    // The editor is not the next stop of Tab right after it was left.
    _focus.skipTraversal = true;
    _outside.requestFocus();
    return true;
  }

  /// Ctrl+Z: takes back the last change.
  void undo() => _replay(widget.controller.undo);

  /// Ctrl+Shift+Z or Ctrl+Y: makes the change again that was undone last.
  void redo() => _replay(widget.controller.redo);

  void _replay(bool Function(void Function(TextEditingValue value)) step) {
    final field = _editable;
    if (widget.readOnly || field == null || _composing) {
      return;
    }
    step((TextEditingValue value) {
      _formatter.unchanged(() => field.userUpdateTextEditingValue(value, SelectionChangedCause.keyboard));
      field.bringIntoView(value.selection.extent);
    });
  }

  /// Puts in what the clipboard holds, exactly as it is: one character that
  /// is pasted is not one that was typed. Only line ends of Windows change.
  Future<void> paste(SelectionChangedCause cause) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.replaceAll('\r\n', '\n');
    final field = _editable;
    final value = widget.controller.value;
    if (!mounted || widget.readOnly || field == null || text == null || !value.selection.isValid) {
      return;
    }
    final next = TextEditingValue(
      text: value.text.replaceRange(value.selection.start, value.selection.end, text),
      selection: TextSelection.collapsed(offset: value.selection.start + text.length),
    );
    widget.controller.history.seal();
    _formatter.unchanged(() => field.userUpdateTextEditingValue(next, cause));
    widget.controller.history.seal();
    if (cause == SelectionChangedCause.toolbar) {
      field.hideToolbar();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (field.mounted) {
        field.bringIntoView(field.textEditingValue.selection.extent);
      }
    });
  }

  /// Scrolls until [range] can be seen, in the editor and in what is around it.
  void reveal(TextRange range) {
    final field = _editable;
    final length = widget.controller.text.length;
    if (field != null && range.isValid) {
      field
        ..bringIntoView(TextPosition(offset: range.end.clamp(0, length)))
        ..bringIntoView(TextPosition(offset: range.start.clamp(0, length)));
    }
  }

  bool get _composing {
    final composing = widget.controller.value.composing;
    return composing.isValid && !composing.isCollapsed;
  }

  Widget _contextMenu(BuildContext context, EditableTextState field) => AdaptiveTextSelectionToolbar.buttonItems(
    anchors: field.contextMenuAnchors,
    buttonItems: <ContextMenuButtonItem>[
      for (final item in field.contextMenuButtonItems)
        item.type == ContextMenuButtonType.paste ? item.copyWith(onPressed: () => unawaited(paste(SelectionChangedCause.toolbar))) : item,
    ],
  );

  /// Makes an edit as if it had been typed: it is reported to
  /// [CodeEditor.onChanged] and can be undone. False when nothing can be
  /// edited; a rule that has nothing to change counts as done.
  bool _edit(TextEditingValue? Function(EditRules rules, TextEditingValue value) rule) {
    final field = _editable;
    final value = widget.controller.value;
    if (widget.readOnly || field == null || !value.selection.isValid) {
      return false;
    }
    final next = rule(_formatter.rules, value);
    if (next != null) {
      widget.controller.history.seal();
      _formatter.unchanged(() => field.userUpdateTextEditingValue(next, SelectionChangedCause.keyboard));
      widget.controller.history.seal();
      field.bringIntoView(next.selection.extent);
    }
    return true;
  }

  EditableTextState? get _editable {
    final state = _fieldKey.currentState;
    return state is TextSelectionGestureDetectorBuilderDelegate
        ? (state as TextSelectionGestureDetectorBuilderDelegate).editableTextKey.currentState
        : null;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (_outside.hasPrimaryFocus) {
      if (event is KeyDownEvent &&
          (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
          !HardwareKeyboard.instance.isControlPressed &&
          !HardwareKeyboard.instance.isShiftPressed &&
          !HardwareKeyboard.instance.isAltPressed &&
          !HardwareKeyboard.instance.isMetaPressed) {
        _focus.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    for (final MapEntry<ShortcutActivator, bool Function()>(key: activator, value: action) in _keys.entries) {
      if (activator.accepts(event, HardwareKeyboard.instance)) {
        if (_composing) {
          // The key belongs to the input method.
          return KeyEventResult.skipRemainingHandlers;
        }
        return action() ? KeyEventResult.handled : KeyEventResult.ignored;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final style = widget.style ?? context.mono;
    final numbers = widget.lineNumbers ? CodeGutter.widthFor(context, _lines) : 0.0;
    final corners = BorderRadius.circular(HdsRadius.md);
    OutlineInputBorder border(BorderSide side) => OutlineInputBorder(borderRadius: corners, borderSide: side);
    Widget field = TextField(
      key: _fieldKey,
      controller: widget.controller,
      focusNode: _focus,
      readOnly: widget.readOnly,
      expands: widget.expands,
      minLines: widget.expands ? null : 1,
      maxLines: null,
      keyboardType: TextInputType.multiline,
      textAlignVertical: TextAlignVertical.top,
      scrollController: _scroll,
      style: style,
      inputFormatters: <TextInputFormatter>[_formatter],
      // Code is taken as it is typed.
      autocorrect: false,
      enableSuggestions: false,
      smartDashesType: SmartDashesType.disabled,
      smartQuotesType: SmartQuotesType.disabled,
      onChanged: widget.onChanged,
      onTap: widget.onTap,
      contextMenuBuilder: _contextMenu,
      decoration: InputDecoration(
        isDense: true,
        filled: !widget.expands,
        fillColor: c.canvas,
        // Filling a pane it is a surface; in a cell it shows its focus.
        border: InputBorder.none,
        enabledBorder: widget.expands ? InputBorder.none : border(BorderSide.none),
        focusedBorder: widget.expands ? InputBorder.none : border(BorderSide(color: c.focusRing)),
        contentPadding: EdgeInsets.fromLTRB(numbers + HdsSpace.md, HdsSpace.md, HdsSpace.md, HdsSpace.md),
        hintText: widget.hintText,
        hintStyle: style.copyWith(color: c.textSubtle),
      ),
    );
    if (widget.semanticLabel case final String label) {
      field = Semantics(label: '$label, $_lines ${_lines == 1 ? 'line' : 'lines'}', child: field);
    }
    return Actions(
      actions: <Type, Action<Intent>>{
        UndoTextIntent: CallbackAction<UndoTextIntent>(onInvoke: (_) => undo()),
        RedoTextIntent: CallbackAction<RedoTextIntent>(onInvoke: (_) => redo()),
        PasteTextIntent: CallbackAction<PasteTextIntent>(onInvoke: (PasteTextIntent i) => unawaited(paste(i.cause))),
      },
      child: Focus(
        focusNode: _outside,
        includeSemantics: false,
        onKeyEvent: _onKey,
        child: HdsFocusRing(
          focused: _outside.hasPrimaryFocus,
          child: Stack(
            fit: widget.expands ? StackFit.expand : StackFit.passthrough,
            children: <Widget>[
              field,
              if (widget.lineNumbers)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  child: CodeGutter(
                    controller: widget.controller,
                    fieldKey: _fieldKey,
                    focusNode: _focus,
                    scrollController: _scroll,
                    surface: widget.expands,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
