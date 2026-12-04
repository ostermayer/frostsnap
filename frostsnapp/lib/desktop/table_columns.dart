import 'dart:collection';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/table_layout.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

/// The height of a table row at the default text size. Larger text makes it taller.
const tableRowHeight = 40.0;

/// The space between a cell's edge and what it shows.
const tableCellPadding = EdgeInsets.symmetric(horizontal: 12);

/// How far either side of a column edge a drag picks the edge up.
const _resizeHandleWidth = 8.0;

/// The widest a drag makes a column: wider than any screen. The settings store refuses a
/// wider one, as `MAX_COLUMN_WIDTH` in `table_layout.rs`.
const maxColumnWidth = 10000.0;

/// One column of a desktop table: its heading, how wide it starts, and how rows sort by it.
class TableColumn<R> {
  /// Names the column in a saved layout. Never shown, and kept once released, or saved
  /// layouts lose the column.
  final String id;
  final String title;

  /// How wide it starts, at the default text size. A flexible column takes what the window
  /// leaves instead.
  final double width;

  /// The narrowest a drag makes it, or for a flexible column the narrowest the window does.
  final double minWidth;
  final bool flexible;
  final bool resizable;

  /// Whether its width follows the text size. A checkbox keeps one size.
  final bool scales;
  final AlignmentGeometry alignment;
  final bool padded;

  /// Orders two rows by this column, ascending. Null for a column that doesn't sort.
  final Comparator<R>? compare;

  /// Whether a row has nothing in this column, such as no label. Such rows sort last
  /// whichever way the column sorts.
  final bool Function(R row)? missing;

  const TableColumn({
    required this.id,
    required this.title,
    this.width = 0,
    required this.minWidth,
    this.flexible = false,
    this.resizable = true,
    this.scales = true,
    this.alignment = AlignmentDirectional.centerStart,
    this.padded = true,
    this.compare,
    this.missing,
  });

  bool get canResize => resizable && !flexible;
}

/// Orders two values, with a missing one after any present one.
int compareMissingLast<T extends Comparable<Object>>(T? a, T? b) {
  if (a == null || b == null) return (a == null ? 1 : 0) - (b == null ? 1 : 0);
  return a.compareTo(b);
}

/// Orders labels as people read them, case aside.
int compareLabels(String? a, String? b) =>
    compareMissingLast(a?.toLowerCase(), b?.toLowerCase());

/// Where a table keeps the layout the user leaves it in.
abstract interface class TableLayoutStore {
  TableLayout? load();
  void save(TableLayout layout);
}

/// Keeps a wallet's table layout in the app's settings, so it survives a restart.
class SettingsTableLayoutStore implements TableLayoutStore {
  final Settings settings;
  final KeyId wallet;
  final DesktopTable table;

  SettingsTableLayoutStore(this.settings, this.wallet, this.table);

  _LayoutWrites get _writes => _LayoutWrites.of(settings);

  /// The layout last saved, even while its write is still on its way to the settings: a
  /// table that leaves and comes back in that time opens as it was left.
  @override
  TableLayout? load() =>
      _writes.saved[(wallet, table)] ??
      settings.tableLayout(wallet: wallet, table: table);

  @override
  void save(TableLayout layout) =>
      _writes.save(settings, wallet, table, layout);
}

/// Every layout write to one settings store, in order. The bridge runs each write on a worker
/// thread, so writes wait their turn: two quick changes could otherwise land in either order
/// and leave the older one saved.
class _LayoutWrites {
  static final _bySettings = Expando<_LayoutWrites>();

  static _LayoutWrites of(Settings settings) =>
      _bySettings[settings] ??= _LayoutWrites();

  final saved = <(KeyId, DesktopTable), TableLayout>{};
  Future<void> _last = Future.value();

  void save(
    Settings settings,
    KeyId wallet,
    DesktopTable table,
    TableLayout layout,
  ) {
    saved[(wallet, table)] = layout;
    _last = _last
        .then(
          (_) => settings.setTableLayout(
            wallet: wallet,
            table: table,
            layout: layout,
          ),
        )
        .catchError((Object e) => debugPrint('Saving a table layout: $e'));
  }
}

/// A table's column widths and sort, as the user left them. Read from [store] once, and
/// written back after each change.
class TableLayoutController<R> extends ChangeNotifier {
  final List<TableColumn<R>> columns;
  final TableLayoutStore? store;

  /// The order the rows arrive in, which needs no sorting.
  final ColumnSort naturalSort;
  final _widths = <String, double>{};
  ColumnSort? _sort;

  TableLayoutController({
    required this.columns,
    required this.naturalSort,
    this.store,
  }) {
    final saved = store?.load();
    for (final width in saved?.widths ?? const <ColumnWidth>[]) {
      final column = _column(width.column);
      if (column != null && column.canResize) {
        _widths[column.id] = width.width.clamp(column.minWidth, maxColumnWidth);
      }
    }
    final sort = saved?.sort;
    if (sort != null && _column(sort.column)?.compare != null) _sort = sort;
  }

  TableColumn<R>? _column(String id) =>
      columns.where((column) => column.id == id).firstOrNull;

  ColumnSort get sort => _sort ?? naturalSort;

  bool get isNatural =>
      sort.column == naturalSort.column &&
      sort.ascending == naturalSort.ascending;

  /// The width [column] takes at the default text size.
  double widthOf(TableColumn<R> column) => _widths[column.id] ?? column.width;

  /// The narrowest the table lays out before it scrolls sideways.
  double minWidth(double scale) => columns.fold(0.0, (sum, column) {
    final width = column.flexible ? column.minWidth : widthOf(column);
    return sum + width * (column.scales ? scale : 1);
  });

  /// Sets [column]'s width, within its minimum and [maxColumnWidth]. Saved by [save].
  void resize(TableColumn<R> column, double width) {
    _widths[column.id] = width.clamp(column.minWidth, maxColumnWidth);
    notifyListeners();
  }

  /// Puts [column] back to its starting width.
  void resetWidth(TableColumn<R> column) {
    _widths.remove(column.id);
    notifyListeners();
    save();
  }

  /// Sorts by [column], or turns the sort around when it already sorts by it.
  void sortBy(TableColumn<R> column) {
    if (column.compare == null) return;
    final current = sort;
    _sort = ColumnSort(
      column: column.id,
      ascending: current.column == column.id ? !current.ascending : true,
    );
    notifyListeners();
    save();
  }

  void save() => store?.save(
    TableLayout(
      widths: [
        for (final MapEntry(:key, :value) in _widths.entries)
          ColumnWidth(column: key, width: value),
      ],
      sort: _sort,
    ),
  );

  /// The last sort, kept so a rebuild that changes neither the rows nor the sort, such as
  /// each frame of a column drag, doesn't sort again.
  List<R>? _sortedFrom;
  ColumnSort? _sortedBy;
  List<R> _sortedRows = const [];

  /// [rows], which arrive in [naturalSort]'s order, in the order the table sorts by. Rows
  /// that tie keep the order they arrived in.
  List<R> sorted(List<R> rows) {
    final sort = this.sort;
    if (isNatural) return rows;
    if (identical(rows, _sortedFrom) && sort == _sortedBy) return _sortedRows;
    _sortedFrom = rows;
    _sortedBy = sort;
    return _sortedRows = sort.column == naturalSort.column
        ? _Reversed(rows)
        : _stableSort(rows, _column(sort.column)!, sort.ascending);
  }
}

List<R> _stableSort<R>(List<R> rows, TableColumn<R> column, bool ascending) {
  final compare = column.compare!;
  final missing = column.missing ?? (_) => false;
  final direction = ascending ? 1 : -1;
  final indexed = [for (var i = 0; i < rows.length; i++) (i, rows[i])];
  indexed.sort((a, b) {
    final (aMissing, bMissing) = (missing(a.$2), missing(b.$2));
    if (aMissing != bMissing) return aMissing ? 1 : -1;
    final order = aMissing ? 0 : compare(a.$2, b.$2) * direction;
    return order != 0 ? order : a.$1 - b.$1;
  });
  return [for (final (_, row) in indexed) row];
}

/// [rows] back to front, reading each row only when asked: the transactions table builds a
/// row on first read.
class _Reversed<T> extends ListBase<T> {
  final List<T> rows;

  _Reversed(this.rows);

  @override
  int get length => rows.length;

  @override
  set length(int _) => throw UnsupportedError('read-only');

  @override
  T operator [](int index) => rows[rows.length - 1 - index];

  @override
  void operator []=(int index, T value) => throw UnsupportedError('read-only');
}

/// Lays one row's cells out under the table's columns, at the widths the user left them.
class TableCells<R> extends StatelessWidget {
  final TableLayoutController<R> layout;
  final Widget Function(TableColumn<R> column) cell;

  const TableCells({super.key, required this.layout, required this.cell});

  @override
  Widget build(BuildContext context) {
    final scale = columnScale(context);
    return Row(
      children: [
        for (final column in layout.columns)
          _sized(column, scale, _placed(column, cell(column))),
      ],
    );
  }

  Widget _placed(TableColumn<R> column, Widget child) {
    final placed = Align(alignment: column.alignment, child: child);
    return column.padded
        ? Padding(padding: tableCellPadding, child: placed)
        : placed;
  }

  Widget _sized(TableColumn<R> column, double scale, Widget child) {
    // Flexible columns share what is left in step with their minimums, so none drops
    // below its own.
    if (column.flexible) {
      return Expanded(flex: column.minWidth.round(), child: child);
    }
    final width = layout.widthOf(column) * (column.scales ? scale : 1);
    return SizedBox(width: width, child: child);
  }
}

/// A table's headings. A click on one sorts by it and a second click turns the sort around.
/// Dragging a column's edge resizes the column, and a double click puts it back.
class TableHeader<R> extends StatelessWidget {
  final TableLayoutController<R> layout;

  const TableHeader({super.key, required this.layout});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final flexibleAt = layout.columns.indexWhere((column) => column.flexible);
    return DefaultTextStyle(
      style: theme.textTheme.labelMedium!.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      // A minimum, not a fixed height, so larger text still fits.
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: IntrinsicHeight(
          child: _HeaderCells(layout: layout, flexibleAt: flexibleAt),
        ),
      ),
    );
  }
}

class _HeaderCells<R> extends StatelessWidget {
  final TableLayoutController<R> layout;
  final int flexibleAt;

  const _HeaderCells({required this.layout, required this.flexibleAt});

  @override
  Widget build(BuildContext context) {
    final scale = columnScale(context);
    final children = <Widget>[];
    for (final (index, column) in layout.columns.indexed) {
      final title = _HeaderTitle(layout: layout, column: column);
      final width = column.flexible
          ? null
          : layout.widthOf(column) * (column.scales ? scale : 1);
      final cell = column.canResize
          ? _Resizable(
              layout: layout,
              column: column,
              scale: scale,
              // The edge away from the flexible column moves with the pointer, since the
              // flexible column takes up the difference.
              handleAtEnd: flexibleAt < 0 || index < flexibleAt,
              child: title,
            )
          : title;
      final key = ValueKey('column ${column.id}');
      children.add(
        width == null
            ? Expanded(
                flex: column.minWidth.round(),
                child: KeyedSubtree(key: key, child: cell),
              )
            : SizedBox(key: key, width: width, child: cell),
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }
}

class _HeaderTitle<R> extends StatelessWidget {
  final TableLayoutController<R> layout;
  final TableColumn<R> column;

  const _HeaderTitle({required this.layout, required this.column});

  @override
  Widget build(BuildContext context) {
    final sort = layout.sort;
    final sorted = sort.column == column.id;
    final title = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 2,
      children: [
        Flexible(child: Text(column.title)),
        if (sorted)
          Icon(
            sort.ascending
                ? Icons.arrow_upward_rounded
                : Icons.arrow_downward_rounded,
            size: 14,
          ),
      ],
    );
    final placed = Align(alignment: column.alignment, child: title);
    final padded = column.padded
        ? Padding(padding: tableCellPadding, child: placed)
        : placed;
    if (column.compare == null) return padded;
    // Not a tab stop, as in native tables, so Tab goes straight to the rows. A screen
    // reader still finds and presses it.
    return Semantics(
      button: true,
      label: 'Sort by ${column.title}',
      value: sorted
          ? (sort.ascending ? 'Sorted ascending' : 'Sorted descending')
          : null,
      onTap: () => layout.sortBy(column),
      excludeSemantics: true,
      child: InkWell(
        canRequestFocus: false,
        onTap: () => layout.sortBy(column),
        child: padded,
      ),
    );
  }
}

/// A heading with a handle on one edge that resizes its column.
class _Resizable<R> extends StatefulWidget {
  final TableLayoutController<R> layout;
  final TableColumn<R> column;
  final double scale;
  final bool handleAtEnd;
  final Widget child;

  const _Resizable({
    required this.layout,
    required this.column,
    required this.scale,
    required this.handleAtEnd,
    required this.child,
  });

  @override
  State<_Resizable<R>> createState() => _ResizableState<R>();
}

class _ResizableState<R> extends State<_Resizable<R>> {
  /// The column's width when the drag began, while a drag is under way.
  double? _startWidth;
  double _dragged = 0;

  void _start(DragStartDetails _) {
    _startWidth = widget.layout.widthOf(widget.column);
    _dragged = 0;
  }

  void _update(DragUpdateDetails details) {
    final start = _startWidth;
    if (start == null) return;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    // Toward the handle's own side widens the column.
    final outward = widget.handleAtEnd != rtl ? 1.0 : -1.0;
    _dragged += details.delta.dx * outward;
    widget.layout.resize(widget.column, start + _dragged / widget.scale);
  }

  void _end(DragEndDetails _) {
    _startWidth = null;
    widget.layout.save();
  }

  /// A drag cut short puts the column back as it was. A press that never became a drag, such
  /// as a click, changed nothing.
  void _cancel() {
    final start = _startWidth;
    _startWidth = null;
    if (start != null) widget.layout.resize(widget.column, start);
  }

  @override
  Widget build(BuildContext context) {
    final handle = MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        // From the press, so the edge stays under the pointer.
        dragStartBehavior: DragStartBehavior.down,
        onHorizontalDragStart: _start,
        onHorizontalDragUpdate: _update,
        onHorizontalDragEnd: _end,
        onHorizontalDragCancel: _cancel,
        onDoubleTap: () => widget.layout.resetWidth(widget.column),
        child: const SizedBox(width: _resizeHandleWidth),
      ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        PositionedDirectional(
          top: 0,
          bottom: 0,
          start: widget.handleAtEnd ? null : 0,
          end: widget.handleAtEnd ? 0 : null,
          child: ExcludeSemantics(child: handle),
        ),
      ],
    );
  }
}

/// A store that keeps a layout only while the app runs. For tests and wallets without one.
class MemoryTableLayoutStore implements TableLayoutStore {
  TableLayout? layout;

  MemoryTableLayoutStore([this.layout]);

  @override
  TableLayout? load() => layout;

  @override
  void save(TableLayout layout) => this.layout = layout;
}
