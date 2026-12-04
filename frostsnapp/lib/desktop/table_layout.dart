import 'dart:math' show max;

import 'package:flutter/material.dart';

/// The text size the fixed column widths were measured at.
const _measuredAt = 14.0;

/// How much wider a table's fixed columns get with the user's text size, so
/// their labels still fit at large text. Never narrower than measured.
double columnScale(BuildContext context) =>
    max(1.0, MediaQuery.textScalerOf(context).scale(_measuredAt) / _measuredAt);

/// An amount in a table cell. One too long for its column scales down to
/// fit, so an amount never loses a digit.
class FittedAmount extends StatelessWidget {
  final Widget child;

  const FittedAmount({super.key, required this.child});

  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.scaleDown,
    alignment: AlignmentDirectional.centerEnd,
    child: child,
  );
}

/// Lays a table out at [minWidth] or wider, and scrolls it sideways when the
/// space is narrower, as with large text in a small window, rather than
/// squeeze a column. Crossing [minWidth] keeps the table's own state, such
/// as how far down it is scrolled.
class ScrollsWhenNarrow extends StatefulWidget {
  final double minWidth;
  final Widget child;

  const ScrollsWhenNarrow({
    super.key,
    required this.minWidth,
    required this.child,
  });

  @override
  State<ScrollsWhenNarrow> createState() => _ScrollsWhenNarrowState();
}

class _ScrollsWhenNarrowState extends State<ScrollsWhenNarrow> {
  final _scroll = ScrollController();
  final _table = GlobalKey();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final table = KeyedSubtree(key: _table, child: widget.child);
      // Only when needed: a scroll view would take every click in the
      // table, and a click on empty space should close a row's menu.
      if (constraints.maxWidth >= widget.minWidth) return table;
      return Scrollbar(
        controller: _scroll,
        child: SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: widget.minWidth,
            height: constraints.maxHeight,
            child: table,
          ),
        ),
      );
    },
  );
}

/// [top] over [fill], which takes the height left over. When large text or a
/// short window leaves [fill] less than [minFillHeight], the whole page
/// scrolls instead, so [fill] never shrinks to nothing.
class ScrollsWhenShort extends StatelessWidget {
  final List<Widget> top;
  final Widget fill;
  final double minFillHeight;

  const ScrollsWhenShort({
    super.key,
    required this.top,
    required this.fill,
    required this.minFillHeight,
  });

  @override
  Widget build(BuildContext context) => CustomScrollView(
    slivers: [
      for (final widget in top) SliverToBoxAdapter(child: widget),
      SliverLayoutBuilder(
        builder: (context, constraints) {
          // What the page leaves below [top], however far it is scrolled.
          final left =
              constraints.viewportMainAxisExtent -
              constraints.precedingScrollExtent;
          return SliverToBoxAdapter(
            child: SizedBox(height: max(left, minFillHeight), child: fill),
          );
        },
      ),
    ],
  );
}

/// How narrow a Label column gets before its table scrolls sideways: its
/// heading and the start of a label. A wider table gives the column the rest.
const labelColumnMinWidth = 100.0;

/// A label in a table cell: one line, cut short with an ellipsis, and whole
/// in a tooltip. Empty for a record without one.
class LabelCell extends StatelessWidget {
  final String? label;

  const LabelCell(this.label, {super.key});

  @override
  Widget build(BuildContext context) {
    final label = this.label;
    if (label == null) return const SizedBox.shrink();
    return Tooltip(
      message: label,
      // The row reads the label out already.
      excludeFromSemantics: true,
      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
    );
  }
}

/// A cell holding something people copy, such as an address. Pointing at the cell shows a
/// copy button at its end, which does what the row menu's Copy does. The keyboard copies with
/// ⌘C or Ctrl+C instead, so the button is never a tab stop.
class CopyCell extends StatefulWidget {
  final Widget child;
  final String tooltip;
  final VoidCallback onCopy;

  const CopyCell({
    super.key,
    required this.child,
    required this.tooltip,
    required this.onCopy,
  });

  @override
  State<CopyCell> createState() => _CopyCellState();
}

const _copyButtonSize = 28.0;

class _CopyCellState extends State<CopyCell> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: widget.child),
          if (_hovered)
            // The row reads as one item to a screen reader, and its menu has Copy.
            ExcludeSemantics(
              child: ExcludeFocus(
                child: IconButton(
                  constraints: const BoxConstraints.tightFor(
                    width: _copyButtonSize,
                    height: _copyButtonSize,
                  ),
                  padding: EdgeInsets.zero,
                  iconSize: 16,
                  tooltip: widget.tooltip,
                  onPressed: widget.onCopy,
                  icon: const Icon(Icons.copy_rounded),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
