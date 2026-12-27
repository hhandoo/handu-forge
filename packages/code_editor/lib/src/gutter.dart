import 'dart:async';
import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'code_controller.dart';
import 'line_index.dart';

/// The state of the text in the [TextField] with this [key], once it is built.
EditableTextState? editableStateOf(GlobalKey key) {
  final state = key.currentState;
  return state is TextSelectionGestureDetectorBuilderDelegate
      ? (state as TextSelectionGestureDetectorBuilderDelegate).editableTextKey.currentState
      : null;
}

/// The text of the [TextField] with this [key] as it is laid out, once it is.
RenderEditable? renderEditableOf(GlobalKey key) {
  final editable = editableStateOf(key)?.renderEditable;
  return editable != null && editable.attached && editable.hasSize ? editable : null;
}

/// The line numbers beside a [TextField]. A line that wraps has one number,
/// at its first row. A click selects a line, a drag or Shift+click several.
/// Numbers are painted, so they are never part of what is copied.
///
/// Give it the height of the field; it finds each line where the field laid
/// it out, and measures only the lines that can be seen.
class CodeGutter extends StatefulWidget {
  const CodeGutter({
    super.key,
    required this.controller,
    required this.fieldKey,
    required this.focusNode,
    this.scrollController,
    this.groupId = EditableText,
    this.surface = true,
  });

  final CodeController controller;

  /// The key of the [TextField].
  final GlobalKey fieldKey;
  final FocusNode focusNode;

  /// The field's own scrolling, if it scrolls inside.
  final ScrollController? scrollController;

  /// The field's [TextField.groupId]: a press here is not one outside it.
  final Object groupId;

  /// Whether it is a column of its own with an edge, or numbers on what is
  /// behind it.
  final bool surface;

  static TextStyle _style(BuildContext context) => context.mono.copyWith(fontSize: HdsType.small, color: context.hds.textSubtle);

  /// How wide it is for [lines] lines: room for two digits at least.
  static double widthFor(BuildContext context, int lines) {
    final digits = TextPainter(
      text: TextSpan(
        text: '0' * math.max(2, '$lines'.length),
        style: _style(context).copyWith(fontWeight: FontWeight.w600),
      ),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    // Whole steps, so that the text beside it starts on the spacing grid.
    final width = ((digits.width + HdsSpace.lg + HdsSpace.md) / HdsSpace.xs).ceil() * HdsSpace.xs;
    digits.dispose();
    return width;
  }

  /// The selection of whole lines from [from] to [to], as a drag makes it.
  static TextSelection selectLines(LineIndex lines, int from, int to) => to < from
      ? TextSelection(baseOffset: lines.endWithBreak(from), extentOffset: lines.start(to))
      : TextSelection(baseOffset: lines.start(from), extentOffset: lines.endWithBreak(to));

  @override
  State<CodeGutter> createState() => CodeGutterState();
}

class CodeGutterState extends State<CodeGutter> {
  final GlobalKey _paintKey = GlobalKey(debugLabel: 'code-gutter');
  final ValueNotifier<int> _moved = ValueNotifier<int>(0);
  late int _lines = widget.controller.lines.count;

  /// The stretch of the gutter, from top to bottom, whose numbers are painted.
  (double, double)? _painted;

  /// Where the text was at the last look.
  (Size, double)? _place;

  /// Height of the window.
  double _window = 0;

  /// The line a drag began on.
  int _anchor = 0;

  /// Goes on selecting while a drag is held past the edge of what can be seen.
  Timer? _beyond;

  /// The scrolling of the list around the editor, and where it was when the
  /// numbers were painted last.
  ScrollPosition? _around;
  double _paintedAt = 0;

  /// The marked line under the pointer.
  ({String message, double top, double height})? _hovered;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onText);
    WidgetsBinding.instance.addPostFrameCallback(_afterFrame);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final around = Scrollable.maybeOf(context)?.position;
    if (!identical(around, _around)) {
      _around?.removeListener(_onAround);
      _around = around?..addListener(_onAround);
    }
  }

  /// A jump past the numbers painted needs others in the same frame.
  void _onAround() {
    final around = _around;
    if (around != null && around.hasPixels && (around.pixels - _paintedAt).abs() > _window / 2) {
      _moved.value++;
    }
  }

  @override
  void didUpdateWidget(CodeGutter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onText);
      widget.controller.addListener(_onText);
      _lines = widget.controller.lines.count;
      _hovered = null;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onText);
    _around?.removeListener(_onAround);
    _beyond?.cancel();
    _moved.dispose();
    super.dispose();
  }

  void _onText() {
    final lines = widget.controller.lines.count;
    if (lines != _lines || _hovered != null) {
      setState(() {
        _lines = lines;
        _hovered = null;
      });
    }
  }

  RenderBox? get _box {
    final box = _paintKey.currentContext?.findRenderObject();
    return box is RenderBox && box.attached && box.hasSize ? box : null;
  }

  /// The part of [box] inside the window, in its own coordinates.
  (double, double) _visible(RenderBox box) {
    final a = box.globalToLocal(Offset.zero).dy;
    final b = box.globalToLocal(Offset(0, _window)).dy;
    return (math.max(0, a), math.min(box.size.height, b));
  }

  /// The stretch to paint: what is visible, and half a window more on both
  /// sides, so that scrolling rarely needs new numbers.
  (double, double) _stretch(RenderBox box) {
    final (top, bottom) = _visible(box);
    final more = _window / 2;
    if (_around case final ScrollPosition around when around.hasPixels) {
      _paintedAt = around.pixels;
    }
    return _painted = (top - more, bottom + more);
  }

  /// Looks after each frame whether the numbers painted are still the right
  /// ones. A list around the editor scrolls, and a resized field wraps its
  /// lines anew, without painting this widget again. It asks for no frame
  /// itself unless something moved.
  void _afterFrame(Duration _) {
    if (!mounted) {
      return;
    }
    final box = _box;
    final editable = renderEditableOf(widget.fieldKey);
    if (box != null && editable != null) {
      final (top, bottom) = _visible(box);
      final place = (editable.size, _textTop(box, editable));
      final painted = _painted;
      final uncovered = bottom > top && (painted == null || top < painted.$1 || bottom > painted.$2);
      if (uncovered || place != _place) {
        _place = place;
        _stretch(box);
        _moved.value++;
      }
    }
    WidgetsBinding.instance.addPostFrameCallback(_afterFrame);
  }

  /// Where the text's own coordinates begin in those of the gutter.
  static double _textTop(RenderBox box, RenderEditable editable) => box.globalToLocal(editable.localToGlobal(Offset.zero)).dy;

  /// The line at [y] in the gutter; above and below the text its first and
  /// last line.
  int? _lineAt(double y) {
    final box = _box;
    final editable = renderEditableOf(widget.fieldKey);
    if (box == null || editable == null) {
      return null;
    }
    final point = Offset(editable.localToGlobal(Offset.zero).dx, box.localToGlobal(Offset(0, y)).dy);
    return widget.controller.lines.lineOf(editable.getPositionForPoint(point).offset);
  }

  void _press(double y) {
    final line = _lineAt(y);
    if (line == null) {
      return;
    }
    final old = widget.controller.selection;
    _anchor = line;
    if (HardwareKeyboard.instance.isShiftPressed && old.isValid) {
      final lines = widget.controller.lines;
      _anchor = lines.lineOf(old.baseOffset);
      // Made upwards, a selection begins behind the line break of its last line.
      if (_anchor > 0 && old.baseOffset > old.extentOffset && old.baseOffset == lines.start(_anchor)) {
        _anchor--;
      }
    }
    widget.focusNode.requestFocus();
    _extendTo(line);
  }

  void _drag(double y) {
    _beyond?.cancel();
    final line = _lineAt(y);
    final box = _box;
    if (line == null || box == null) {
      return;
    }
    _extendTo(line);
    final (top, bottom) = _visible(box);
    if (y < top || y > bottom) {
      editableStateOf(widget.fieldKey)?.bringIntoView(widget.controller.selection.extent);
      _beyond = Timer(const Duration(milliseconds: 50), () => _drag(y));
    }
  }

  void _dragEnd() => _beyond?.cancel();

  void _extendTo(int line) {
    final lines = widget.controller.lines;
    widget.controller.selection = CodeGutter.selectLines(lines, math.min(_anchor, lines.count - 1), line);
  }

  /// The most serious mark of each line that has one.
  static Map<int, CodeMark> _marked(CodeController controller) {
    final marked = <int, CodeMark>{};
    for (final m in controller.marks) {
      final line = controller.lines.lineOf(m.range.start);
      final other = marked[line];
      if (other == null || m.severity.index < other.severity.index) {
        marked[line] = m;
      }
    }
    return marked;
  }

  void _hover(PointerHoverEvent event) {
    final controller = widget.controller;
    ({String message, double top, double height})? next;
    if (controller.marks.isNotEmpty) {
      final line = _lineAt(event.localPosition.dy);
      final box = _box;
      final editable = renderEditableOf(widget.fieldKey);
      if (line != null && box != null && editable != null) {
        final messages = <String>[
          for (final m in controller.marks)
            if (controller.lines.lineOf(m.range.start) == line) m.message,
        ];
        final rect = editable.getLocalRectForCaret(TextPosition(offset: controller.lines.start(line)));
        final top = rect.top + _textTop(box, editable);
        if (messages.isNotEmpty && event.localPosition.dy >= top && event.localPosition.dy <= top + rect.height) {
          next = (message: messages.join('\n'), top: top, height: rect.height);
        }
      }
    }
    if (next != _hovered) {
      setState(() => _hovered = next);
    }
  }

  @override
  Widget build(BuildContext context) {
    _window = MediaQuery.sizeOf(context).height;
    final c = context.hds;
    final controller = widget.controller;
    final hovered = _hovered;
    return ExcludeSemantics(
      child: TextFieldTapRegion(
        groupId: widget.groupId,
        child: MouseRegion(
          cursor: SystemMouseCursors.basic,
          onHover: _hover,
          onExit: (_) {
            if (_hovered != null) {
              setState(() => _hovered = null);
            }
          },
          // A finger scrolls; only a tap of it selects a line.
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            supportedDevices: const <PointerDeviceKind>{PointerDeviceKind.touch},
            onTapUp: (TapUpDetails d) => _press(d.localPosition.dy),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              supportedDevices: const <PointerDeviceKind>{
                PointerDeviceKind.mouse,
                PointerDeviceKind.stylus,
                PointerDeviceKind.invertedStylus,
                PointerDeviceKind.unknown,
              },
              dragStartBehavior: DragStartBehavior.down,
              onVerticalDragDown: (DragDownDetails d) => _press(d.localPosition.dy),
              onVerticalDragUpdate: (DragUpdateDetails d) => _drag(d.localPosition.dy),
              onVerticalDragEnd: (_) => _dragEnd(),
              onVerticalDragCancel: _dragEnd,
              child: Container(
                width: CodeGutter.widthFor(context, _lines),
                decoration: widget.surface
                    ? BoxDecoration(
                        color: c.panelAlt,
                        border: Border(right: BorderSide(color: c.border)),
                      )
                    : null,
                child: ClipRect(
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      CustomPaint(
                        key: _paintKey,
                        painter: _GutterPainter(
                          state: this,
                          controller: controller,
                          repaint: Listenable.merge(<Listenable?>[widget.scrollController, controller, _moved]),
                          style: CodeGutter._style(context),
                          textScaler: MediaQuery.textScalerOf(context),
                          colors: c,
                        ),
                      ),
                      if (hovered != null)
                        Positioned(
                          left: 0,
                          right: 0,
                          top: hovered.top,
                          height: hovered.height,
                          child: Tooltip(
                            message: hovered.message,
                            child: const ColoredBox(color: Colors.transparent),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Paints the numbers at the y of each line's first character as the field
/// laid it out. The first line is found by binary search, so that a long text
/// costs the same as a short one.
class _GutterPainter extends CustomPainter {
  _GutterPainter({
    required this.state,
    required this.controller,
    required super.repaint,
    required this.style,
    required this.textScaler,
    required this.colors,
  });

  final CodeGutterState state;
  final CodeController controller;
  final TextStyle style;
  final TextScaler textScaler;
  final HdsColors colors;

  /// Width of the mark at the edge of a line with a problem.
  static const double _markWidth = 3;

  @override
  void paint(Canvas canvas, Size size) {
    final box = state._box;
    final editable = renderEditableOf(state.widget.fieldKey);
    if (box == null || editable == null) {
      return;
    }
    final lines = controller.lines;
    final top = CodeGutterState._textTop(box, editable);
    final (stretchTop, stretchBottom) = state._stretch(box);
    final from = math.max(0.0, stretchTop);
    final to = math.min(size.height, stretchBottom);
    Rect rectOf(int line) => editable.getLocalRectForCaret(TextPosition(offset: lines.start(line))).shift(Offset(0, top));
    // The last line that begins above the stretch, or the first line.
    var lo = 0;
    var hi = lines.count - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (rectOf(mid).top <= from) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    final selection = controller.selection;
    final current = selection.isValid ? lines.lineOf(selection.extentOffset) : -1;
    final marked = CodeGutterState._marked(controller);
    for (var line = lo; line < lines.count; line++) {
      final rect = rectOf(line);
      if (rect.top > to) {
        break;
      }
      if (rect.bottom < from) {
        continue; // the last rows of a long line reach into the view
      }
      final mark = marked[line];
      if (mark != null) {
        canvas.drawRect(Rect.fromLTWH(0, rect.top, _markWidth, rect.height), Paint()..color = mark.color(colors));
      }
      final number = TextPainter(
        text: TextSpan(
          text: '${line + 1}',
          style: line == current ? style.copyWith(color: colors.text, fontWeight: FontWeight.w600) : style,
        ),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
      )..layout();
      number.paint(canvas, Offset(size.width - number.width - HdsSpace.md, rect.top + (rect.height - number.height) / 2));
      number.dispose();
    }
  }

  @override
  bool shouldRepaint(_GutterPainter old) =>
      old.style != style || old.textScaler != textScaler || old.colors != colors || old.controller != controller;
}
