import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/engine.dart';
import 'driver_catalog.dart';

/// Chooses a database type: a search field, the categories and the list.
/// The parent holds the choice and shows the button that confirms it.
///
/// The keyboard starts in the search field. Down goes to the list, where Up,
/// Down, Home and End move the choice; Enter confirms it from both.
class DriverPicker extends StatefulWidget {
  const DriverPicker({super.key, required this.drivers, required this.selected, required this.onSelected, required this.onConfirm});

  final List<DriverInfoDto> drivers;

  /// Token of the chosen type; null when the list shows none.
  final String? selected;
  final ValueChanged<String?> onSelected;
  final VoidCallback onConfirm;

  @override
  State<DriverPicker> createState() => _DriverPickerState();
}

class _DriverPickerState extends State<DriverPicker> {
  static const double _rowHeight = 36;
  static const double _headingHeight = 30;

  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final FocusNode _listFocus = FocusNode(debugLabel: 'database types');
  final ScrollController _scroll = ScrollController();
  DriverCategoryDto? _category;

  @override
  void initState() {
    super.initState();
    _listFocus.addListener(_onListFocus);
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
  }

  @override
  void dispose() {
    _listFocus.removeListener(_onListFocus);
    _search.dispose();
    _searchFocus.dispose();
    _listFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// The ring around the chosen row follows the focus.
  void _onListFocus() => setState(() {});

  bool get _searching => _search.text.trim().isNotEmpty;

  /// The list: a heading is a String. Search results are in order of match,
  /// so they have no headings.
  List<Object> get _items {
    final inCategory = _category == null ? widget.drivers : widget.drivers.where((DriverInfoDto d) => d.category == _category).toList();
    if (_searching) {
      return searchDrivers(inCategory, _search.text);
    }
    return <Object>[
      for (final (DriverCategoryDto c, List<DriverInfoDto> drivers) in groupDrivers(inCategory)) ...<Object>[categoryLabel(c), ...drivers],
    ];
  }

  List<DriverInfoDto> get _shown => _items.whereType<DriverInfoDto>().toList();

  /// After the search or the category changed: the choice is always a row
  /// that can be seen.
  void _filterChanged() {
    setState(() {});
    final shown = _shown;
    if (_searching || !shown.any((DriverInfoDto d) => d.token == widget.selected)) {
      final first = shown.firstOrNull?.token;
      if (first != widget.selected) {
        widget.onSelected(first);
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
  }

  void _clear() {
    _search.clear();
    _category = null;
    _searchFocus.requestFocus();
    _filterChanged();
  }

  void _move(int Function(int current, int last) to) {
    final shown = _shown;
    if (shown.isEmpty) {
      return;
    }
    final last = shown.length - 1;
    final current = shown.indexWhere((DriverInfoDto d) => d.token == widget.selected);
    widget.onSelected(shown[to(current, last).clamp(0, last)].token);
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
  }

  /// Scrolls the chosen row into view.
  void _reveal() {
    if (!mounted || !_scroll.hasClients) {
      return;
    }
    var top = 0.0;
    for (final item in _items) {
      if (item is DriverInfoDto && item.token == widget.selected) {
        final p = _scroll.position;
        if (top < p.pixels) {
          _scroll.jumpTo(math.max(top, p.minScrollExtent));
        } else if (top + _rowHeight > p.pixels + p.viewportDimension) {
          // Not limited to maxScrollExtent, which a lazy list only estimates.
          _scroll.jumpTo(top + _rowHeight - p.viewportDimension);
        }
        return;
      }
      top += item is String ? _headingHeight : _rowHeight;
    }
  }

  KeyEventResult _onSearchKey(FocusNode _, KeyEvent e) {
    if (e is! KeyUpEvent && e.logicalKey == LogicalKeyboardKey.arrowDown && _shown.isNotEmpty) {
      _listFocus.requestFocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _onListKey(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    switch (e.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        _move((int i, _) => i + 1);
      case LogicalKeyboardKey.arrowUp:
        if (_shown.firstOrNull?.token == widget.selected) {
          _searchFocus.requestFocus();
        } else {
          _move((int i, _) => i - 1);
        }
      case LogicalKeyboardKey.home:
        _move((_, _) => 0);
      case LogicalKeyboardKey.end:
        _move((_, int last) => last);
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter:
        // Not a key that is held down: it would press what comes next.
        if (e is KeyDownEvent) {
          _confirm();
        }
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _confirm() {
    if (widget.selected != null) {
      widget.onConfirm();
    }
  }

  void _setCategory(DriverCategoryDto? c) {
    _category = c;
    _filterChanged();
  }

  @override
  Widget build(BuildContext context) {
    final search = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onSearchKey,
      child: Semantics(
        label: 'Search databases',
        child: TextField(
          key: const Key('picker.search'),
          controller: _search,
          focusNode: _searchFocus,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: 'Search databases',
            prefixIcon: Icon(Icons.search, size: HdsSize.iconMd),
            prefixIconConstraints: BoxConstraints(minWidth: 32),
          ),
          onChanged: (_) => _filterChanged(),
          onSubmitted: (_) => _confirm(),
        ),
      ),
    );
    final groups = groupDrivers(widget.drivers);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints box) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          search,
          const SizedBox(height: HdsSpace.lg),
          Expanded(
            child: box.maxWidth < 560
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      _categoryMenu(groups),
                      const SizedBox(height: HdsSpace.md),
                      Expanded(child: _list(context)),
                    ],
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      SizedBox(width: 176, child: _categoryRail(context, groups)),
                      const SizedBox(width: HdsSpace.lg),
                      VerticalDivider(width: 1, color: context.hds.border),
                      const SizedBox(width: HdsSpace.lg),
                      Expanded(child: _list(context)),
                    ],
                  ),
          ),
          const SizedBox(height: HdsSpace.lg),
          _description(context),
        ],
      ),
    );
  }

  Widget _categoryRail(BuildContext context, List<(DriverCategoryDto, List<DriverInfoDto>)> groups) {
    Widget row(DriverCategoryDto? c, String label, int count) => HdsPressable(
      key: ValueKey<String>('picker.category.${c?.name ?? 'all'}'),
      onPressed: () => _setCategory(c),
      selected: _category == c,
      marker: true,
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm),
      child: Row(
        children: <Widget>[
          Expanded(child: Text(label, overflow: TextOverflow.ellipsis)),
          Text('$count', style: context.text.bodySmall?.copyWith(color: context.hds.textMuted)),
        ],
      ),
    );
    return ListView(
      primary: false,
      children: <Widget>[
        row(null, 'All', widget.drivers.length),
        for (final (DriverCategoryDto c, List<DriverInfoDto> drivers) in groups) row(c, categoryFilterLabel(c), drivers.length),
      ],
    );
  }

  Widget _categoryMenu(List<(DriverCategoryDto, List<DriverInfoDto>)> groups) => Semantics(
    label: 'Category',
    child: HdsDropdownHeight(
      child: DropdownButtonFormField<DriverCategoryDto?>(
        key: const Key('picker.categoryMenu'),
        isExpanded: true,
        initialValue: _category,
        items: <DropdownMenuItem<DriverCategoryDto?>>[
          DropdownMenuItem<DriverCategoryDto?>(child: Text('All (${widget.drivers.length})')),
          for (final (DriverCategoryDto c, List<DriverInfoDto> drivers) in groups)
            DropdownMenuItem<DriverCategoryDto?>(value: c, child: Text('${categoryFilterLabel(c)} (${drivers.length})')),
        ],
        onChanged: _setCategory,
      ),
    ),
  );

  Widget _list(BuildContext context) {
    final items = _items;
    if (items.isEmpty) {
      return EmptyState(
        icon: Icons.search_off,
        title: 'No database type matches',
        message: 'This build cannot connect to a database of that name.',
        actions: <Widget>[OutlinedButton(key: const Key('picker.clear'), onPressed: _clear, child: const Text('Clear search'))],
      );
    }
    final selected = widget.drivers.where((DriverInfoDto d) => d.token == widget.selected).firstOrNull;
    return Semantics(
      container: true,
      label: 'Database types',
      // The list keeps the focus while the choice moves, so it says it.
      value: selected == null ? null : driverSemantics(selected),
      child: Focus(
        key: const Key('picker.list'),
        focusNode: _listFocus,
        onKeyEvent: _onListKey,
        child: ListView.builder(
          controller: _scroll,
          itemCount: items.length,
          itemExtentBuilder: (int i, _) => i >= items.length ? null : (items[i] is String ? _headingHeight : _rowHeight),
          itemBuilder: (BuildContext context, int i) => switch (items[i]) {
            final DriverInfoDto d => _row(context, d),
            final Object heading => Padding(
              padding: const EdgeInsets.fromLTRB(HdsSpace.lg, 0, HdsSpace.lg, HdsSpace.xs),
              child: Align(alignment: Alignment.bottomLeft, child: HdsSectionLabel('$heading')),
            ),
          },
        ),
      ),
    );
  }

  Widget _row(BuildContext context, DriverInfoDto d) {
    final chosen = d.token == widget.selected;
    return HdsFocusRing(
      focused: chosen && _listFocus.hasFocus,
      // One stop for the Tab key; the arrow keys move inside the list.
      child: ExcludeFocus(
        child: HdsPressable(
          key: ValueKey<String>('picker.${d.token}'),
          selected: chosen,
          marker: true,
          semanticsLabel: driverSemantics(d),
          onPressed: () {
            _listFocus.requestFocus();
            widget.onSelected(d.token);
          },
          padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg),
          child: ExcludeSemantics(
            child: SizedBox(
              height: _rowHeight,
              child: Row(
                children: <Widget>[
                  Icon(driverIcon(d), size: HdsSize.iconMd, color: context.hds.textMuted),
                  const SizedBox(width: HdsSpace.md),
                  Expanded(child: Text(d.label, overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: HdsSpace.md),
                  StatusBadge(label: supportLabel(d.support.level), tone: supportTone(d.support.level)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// What the chosen type is and how far it was tested. It scrolls rather
  /// than push the list away.
  Widget _description(BuildContext context) {
    final d = widget.drivers.where((DriverInfoDto d) => d.token == widget.selected).firstOrNull;
    return SizedBox(
      height: MediaQuery.textScalerOf(context).scale(56),
      child: d == null
          ? null
          : SingleChildScrollView(
              key: const Key('picker.description'),
              primary: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('${d.label}: ${d.summary}'),
                  Text(
                    <String>[supportDetails(d), ...d.notes].join(' '),
                    style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
                  ),
                ],
              ),
            ),
    );
  }
}
