import 'dart:math' show max;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/desktop/table_columns.dart';

/// A table's rows in a list the keyboard moves through, as in a desktop table: the arrow
/// keys a row at a time, Page Up and Page Down a screen at a time, and Home and End to either
/// end. Shift+F10 or the Menu key opens the focused row's menu, as Control+Return also does on
/// a Mac, and ⌘C or Ctrl+C copies what the row is known by.
///
/// Each row holds its own focus. The list only finds the row to move to, building it first
/// when it is off screen. Rows are one line, so they all take the first row's height, which
/// lets the list jump to any row without building the rows before it.
class TableRows extends StatefulWidget {
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  /// Opens the menu of the row at an index, at a global position under the row's start.
  final void Function(int index, Offset globalPosition)? onMenuKey;

  /// Copies what the row at an index is known by.
  final ValueChanged<int>? onCopy;

  /// The keyboard moved to the row at an index, from the row at [from] if it was on one, with
  /// Shift held when [extend] is set.
  final void Function(int index, {int? from, required bool extend})? onMoved;

  /// How far in from the row's start a menu opened from the keyboard sits.
  final double menuInset;

  /// Changes when the rows are a new set, as when a search changes, and then the list goes
  /// back to its top.
  final Object? resetKey;

  /// Where the row with a key is now. With it, a row that moves, as in a new sort, keeps its
  /// state and the keyboard with it. The rows' own keys are what it looks up.
  final int? Function(Key key)? indexOfKey;

  const TableRows({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.onMenuKey,
    this.onCopy,
    this.onMoved,
    this.menuInset = 12,
    this.indexOfKey,
    this.resetKey,
  });

  @override
  State<TableRows> createState() => TableRowsState();
}

class TableRowsState extends State<TableRows> {
  final _scroll = ScrollController();

  /// The rows built now, by index. Off-screen rows aren't built, so they aren't here.
  final _slots = <int, FocusNode>{};

  /// Counts the moves, so a move that waits for a row to be built gives way to a later one.
  int _moves = 0;

  @override
  void didUpdateWidget(TableRows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.resetKey != widget.resetKey && _scroll.hasClients) {
      _scroll.jumpTo(0);
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// The row the keyboard is on, if it is on one.
  int? get focusedIndex {
    for (final MapEntry(:key, :value) in _slots.entries) {
      if (value.hasFocus) return key;
    }
    return null;
  }

  /// Moves the keyboard to the row at [index], scrolling it into sight.
  void focusRow(int index, {bool extend = false}) {
    if (widget.itemCount == 0) return;
    final from = focusedIndex;
    final target = index.clamp(0, widget.itemCount - 1);
    final move = ++_moves;
    if (!_slots.containsKey(target)) _jumpToward(target, target >= (from ?? 0));
    // A row built by the jump only has its focus node after the next frame.
    void land() {
      if (!mounted || move != _moves) return;
      final landed = _slots.containsKey(target) ? target : _nearest(target);
      final slot = _slots[landed];
      if (landed == null || slot == null) return;
      slot.traversalDescendants.firstOrNull?.requestFocus();
      _reveal(slot);
      widget.onMoved?.call(landed, from: from, extend: extend);
    }

    if (_slots.containsKey(target)) {
      land();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => land());
    }
  }

  void _move(int delta, {bool extend = false}) {
    final from = focusedIndex ?? (delta > 0 ? -1 : widget.itemCount);
    focusRow(from + delta, extend: extend);
  }

  /// The built row nearest [index], for a jump that fell short of it.
  int? _nearest(int index) {
    final built = _slots.keys.toList();
    if (built.isEmpty) return null;
    built.sort((a, b) => (a - index).abs() - (b - index).abs());
    return built.first;
  }

  /// How tall one row is now. Rows are one line, so any built row tells.
  double _rowExtent() {
    for (final slot in _slots.values) {
      final box = slot.context?.findRenderObject();
      if (box is RenderBox && box.hasSize) return box.size.height;
    }
    return tableRowHeight;
  }

  int _pageRows() {
    if (!_scroll.hasClients) return 1;
    final rows = _scroll.position.viewportDimension ~/ _rowExtent();
    return max(1, rows - 1);
  }

  /// Scrolls so the unbuilt row at [index] comes on screen and gets built.
  void _jumpToward(int index, bool down) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    final extent = _rowExtent();
    final top = index * extent;
    final offset = down ? top + extent - position.viewportDimension : top;
    _scroll.jumpTo(offset.clamp(0.0, position.maxScrollExtent));
  }

  /// Scrolls the list, and only the list, just far enough to show [slot]'s row in full. The
  /// page around the table stays where the user left it.
  void _reveal(FocusNode slot) {
    final box = slot.context?.findRenderObject();
    if (box is! RenderBox || !_scroll.hasClients) return;
    final viewport = RenderAbstractViewport.maybeOf(box);
    if (viewport == null) return;
    final position = _scroll.position;
    final atTop = viewport.getOffsetToReveal(box, 0).offset;
    final atBottom = viewport.getOffsetToReveal(box, 1).offset;
    if (position.pixels > atTop) {
      _scroll.jumpTo(atTop.clamp(0.0, position.maxScrollExtent));
    } else if (position.pixels < atBottom) {
      _scroll.jumpTo(atBottom.clamp(0.0, position.maxScrollExtent));
    }
  }

  void _openMenu() {
    final index = focusedIndex;
    final onMenuKey = widget.onMenuKey;
    final box = _slots[index]?.context?.findRenderObject();
    if (index == null || onMenuKey == null || box is! RenderBox) return;
    onMenuKey(
      index,
      box.localToGlobal(Offset(widget.menuInset, box.size.height)),
    );
  }

  Map<ShortcutActivator, VoidCallback> _bindings() {
    final apple = defaultTargetPlatform == TargetPlatform.macOS;
    const down = LogicalKeyboardKey.arrowDown;
    const up = LogicalKeyboardKey.arrowUp;
    return {
      const SingleActivator(down): () => _move(1),
      const SingleActivator(up): () => _move(-1),
      const SingleActivator(down, shift: true): () => _move(1, extend: true),
      const SingleActivator(up, shift: true): () => _move(-1, extend: true),
      const SingleActivator(LogicalKeyboardKey.pageDown): () =>
          _move(_pageRows()),
      const SingleActivator(LogicalKeyboardKey.pageUp): () =>
          _move(-_pageRows()),
      const SingleActivator(LogicalKeyboardKey.home): () => focusRow(0),
      const SingleActivator(LogicalKeyboardKey.end): () =>
          focusRow(widget.itemCount - 1),
      if (apple) const SingleActivator(up, meta: true): () => focusRow(0),
      if (apple)
        const SingleActivator(down, meta: true): () =>
            focusRow(widget.itemCount - 1),
      const SingleActivator(LogicalKeyboardKey.f10, shift: true): _openMenu,
      const SingleActivator(LogicalKeyboardKey.contextMenu): _openMenu,
      // Macs have no Menu key.
      if (apple)
        const SingleActivator(LogicalKeyboardKey.enter, control: true):
            _openMenu,
    };
  }

  @override
  Widget build(BuildContext context) {
    return Actions(
      actions: {
        // ⌘C (Ctrl+C elsewhere) and the Edit menu's Copy both arrive as this intent.
        CopySelectionTextIntent: _CopyRowAction(this),
      },
      child: CallbackShortcuts(
        bindings: _bindings(),
        child: ListView.builder(
          controller: _scroll,
          itemCount: widget.itemCount,
          prototypeItem: widget.itemCount == 0
              ? null
              : widget.itemBuilder(context, 0),
          findChildIndexCallback: switch (widget.indexOfKey) {
            final indexOf? =>
              (key) => key is ValueKey<Key> ? indexOf(key.value) : null,
            null => null,
          },
          itemBuilder: (context, index) {
            final row = widget.itemBuilder(context, index);
            // Keyed as its row is, so a row that moves, as in a new sort, keeps its state and
            // the keyboard with it.
            final key = row.key;
            return _RowSlot(
              key: key == null ? null : ValueKey(key),
              rows: this,
              index: index,
              child: row,
            );
          },
        ),
      ),
    );
  }
}

/// Copies the focused row. With no row focused the key goes on to whatever else wants it, and
/// so does Cut, which a row can't do.
class _CopyRowAction extends Action<CopySelectionTextIntent> {
  final TableRowsState rows;

  _CopyRowAction(this.rows);

  @override
  bool isEnabled(CopySelectionTextIntent intent) =>
      !intent.collapseSelection &&
      rows.widget.onCopy != null &&
      rows.focusedIndex != null;

  @override
  void invoke(CopySelectionTextIntent intent) {
    final index = rows.focusedIndex;
    if (index != null) rows.widget.onCopy?.call(index);
  }
}

/// Holds one built row's place in the list, so the keyboard can find and focus it.
class _RowSlot extends StatefulWidget {
  final TableRowsState rows;
  final int index;
  final Widget child;

  const _RowSlot({
    super.key,
    required this.rows,
    required this.index,
    required this.child,
  });

  @override
  State<_RowSlot> createState() => _RowSlotState();
}

class _RowSlotState extends State<_RowSlot> {
  /// Never focused itself: it only knows when the row in it is.
  final _node = FocusNode(canRequestFocus: false, skipTraversal: true);

  @override
  void didUpdateWidget(_RowSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index) _release(oldWidget.index);
  }

  @override
  void dispose() {
    _release(widget.index);
    _node.dispose();
    super.dispose();
  }

  void _release(int index) {
    final slots = widget.rows._slots;
    if (slots[index] == _node) slots.remove(index);
  }

  @override
  Widget build(BuildContext context) {
    widget.rows._slots[widget.index] = _node;
    return Focus(focusNode: _node, child: widget.child);
  }
}
