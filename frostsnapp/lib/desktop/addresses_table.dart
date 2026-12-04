import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/change_address.dart';
import 'package:frostsnap/desktop/row_menu.dart';
import 'package:frostsnap/desktop/table_columns.dart';
import 'package:frostsnap/desktop/table_keyboard.dart';
import 'package:frostsnap/desktop/table_layout.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';

/// The wallet's receive or change addresses, up to the next one it will
/// use, with what each has seen and where the unused gap begins.
class AddressesTable extends StatefulWidget {
  /// The receive or change rows. Only the keychain on show is read: each
  /// read walks the wallet's history.
  final List<AddressRow> Function(bool change) rowsFor;

  /// How many addresses past the next one the wallet asks its server about.
  final int scanAhead;
  final ValueChanged<AddressRow> onCopy;
  final ValueChanged<AddressRow> onEditLabel;

  /// Receive addresses only: the device derives just the receive keychain
  /// from an index, and change is never handed out.
  final ValueChanged<AddressRow> onVerify;
  final ValueChanged<AddressRow> onShowInReceive;

  /// Where the column widths and sort are kept. Without one they last while the table shows.
  final TableLayoutStore? layoutStore;

  const AddressesTable({
    super.key,
    required this.rowsFor,
    required this.scanAhead,
    required this.onCopy,
    required this.onEditLabel,
    required this.onVerify,
    required this.onShowInReceive,
    this.layoutStore,
  });

  @override
  State<AddressesTable> createState() => _AddressesTableState();
}

class _AddressesTableState extends State<AddressesTable> with ClosesRowMenu {
  bool _change = false;
  final _menu = MenuController();

  @override
  MenuController get rowMenu => _menu;
  final _firstMenuItem = FocusNode(debugLabel: 'first address menu item');
  (bool, int)? _menuRow;

  /// The shown keychain's rows, read once per wallet update rather than on
  /// every rebuild: reading them walks the wallet in Rust.
  List<AddressRow>? _rows;

  late final _layout = TableLayoutController<AddressRow>(
    columns: addressColumns,
    naturalSort: addressesNaturalSort,
    store: widget.layoutStore,
  );

  @override
  void initState() {
    super.initState();
    _layout.addListener(_relayout);
  }

  void _relayout() => setState(() {});

  @override
  void didUpdateWidget(AddressesTable oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A new table from the parent means the wallet changed.
    _rows = null;
  }

  @override
  void dispose() {
    _layout.removeListener(_relayout);
    _layout.dispose();
    _firstMenuItem.dispose();
    super.dispose();
  }

  AddressRow? _currentMenuRow(List<AddressRow> rows) {
    final target = _menuRow;
    if (target == null || target.$1 != _change) return null;
    return rows.where((row) => row.index == target.$2).firstOrNull;
  }

  void _showMenu(AddressRow row, Offset globalPosition, bool fromKeyboard) {
    final box = context.findRenderObject()! as RenderBox;
    setState(() => _menuRow = (row.isChange, row.index));
    _menu.open(position: box.globalToLocal(globalPosition));
    // A menu opened from the keyboard takes the focus, so the arrow keys and
    // Enter act on it rather than on the rows under it. Closing it hands the
    // focus back to the row.
    if (fromKeyboard) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _menu.isOpen) _firstMenuItem.requestFocus();
      });
    }
  }

  /// A change address is the wallet's own, for its change. Handing it out
  /// would put someone else's payment beside that change, so copying one
  /// takes a second look.
  Future<void> _copyChange(AddressRow row) async {
    if (await confirmCopyChangeAddress(context)) widget.onCopy(row);
  }

  static Key _rowKey(AddressRow row) => ValueKey((row.isChange, row.index));

  void _copy(AddressRow row) =>
      row.isChange ? _copyChange(row) : widget.onCopy(row);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final natural = _rows ??= widget.rowsFor(_change);
    final rows = _layout.sorted(natural);
    // The unused gap only has a place in the keychain's own order.
    final lastUsed = _layout.isNatural
        ? rows.lastIndexWhere((row) => row.used)
        : null;
    final menuRow = _currentMenuRow(rows);
    // Applies a menu choice to the row as the list has it now.
    void onMenuRow(ValueChanged<AddressRow> action) {
      if (menuRow != null) action(menuRow);
    }

    final receiveRow = menuRow != null && !menuRow.isChange;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );

    return MenuAnchor(
      controller: _menu,
      menuChildren: [
        MenuItemButton(
          focusNode: _firstMenuItem,
          leadingIcon: const Icon(Icons.copy_rounded),
          onPressed: () => onMenuRow(_copy),
          child: Text(
            menuRow?.isChange == true ? 'Copy change address…' : 'Copy address',
          ),
        ),
        if (receiveRow) ...[
          MenuItemButton(
            leadingIcon: const Icon(Icons.verified_user_outlined),
            onPressed: () => onMenuRow(widget.onVerify),
            child: const Text('Verify on device'),
          ),
          MenuItemButton(
            leadingIcon: const Icon(Icons.qr_code_rounded),
            onPressed: () => onMenuRow(widget.onShowInReceive),
            child: const Text('Show in Receive'),
          ),
        ],
        MenuItemButton(
          leadingIcon: const Icon(Icons.edit_rounded),
          onPressed: () => onMenuRow(widget.onEditLabel),
          child: const Text('Edit label…'),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: SegmentedButton<bool>(
                showSelectedIcon: false,
                style: const ButtonStyle(visualDensity: VisualDensity.compact),
                segments: const [
                  ButtonSegment(value: false, label: Text('Receive')),
                  ButtonSegment(value: true, label: Text('Change')),
                ],
                selected: {_change},
                onSelectionChanged: (choice) => setState(() {
                  _change = choice.single;
                  _rows = null;
                }),
              ),
            ),
          ),
          Expanded(
            child: ScrollsWhenNarrow(
              minWidth: _layout.minWidth(columnScale(context)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TableHeader(layout: _layout),
                  const Divider(height: 1),
                  Expanded(
                    child: TableRows(
                      itemCount: rows.length,
                      menuInset: _indexWidth,
                      onMenuKey: (index, position) =>
                          _showMenu(rows[index], position, true),
                      onCopy: (index) => _copy(rows[index]),
                      indexOfKey: (key) {
                        final at = rows.indexWhere(
                          (row) => _rowKey(row) == key,
                        );
                        return at < 0 ? null : at;
                      },
                      itemBuilder: (context, index) {
                        final key = _rowKey(rows[index]);
                        final tile = _AddressRowTile(
                          row: rows[index],
                          layout: _layout,
                          onCopy: () => _copy(rows[index]),
                          onMenu: (position, fromKeyboard) =>
                              _showMenu(rows[index], position, fromKeyboard),
                        );
                        // A line where the unused gap begins: past it, nothing has
                        // been paid yet. With nothing used, it begins at the top.
                        final gapAbove =
                            lastUsed != null && lastUsed < 0 && index == 0;
                        final gapBelow =
                            index == lastUsed && index < rows.length - 1;
                        if (!gapAbove && !gapBelow) {
                          return KeyedSubtree(key: key, child: tile);
                        }
                        final gap = Semantics(
                          label:
                              'The addresses below this line have no payments yet.',
                          child: Divider(
                            key: const Key('address-gap'),
                            height: 1,
                            color: theme.colorScheme.outline,
                          ),
                        );
                        // Over the row's edge rather than beside it, so every row keeps
                        // one height.
                        return Stack(
                          key: key,
                          children: [
                            tile,
                            Positioned(
                              left: 0,
                              right: 0,
                              top: gapAbove ? 0 : null,
                              bottom: gapAbove ? null : 0,
                              child: gap,
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              _change
                  ? 'Change addresses are never handed out, so they are not '
                        'verified on a device. The wallet watches the next '
                        '${widget.scanAhead} addresses after the last one shown.'
                  : 'The wallet watches the next ${widget.scanAhead} '
                        'addresses after the last one shown. A payment to an '
                        'address further out is not seen until the wallet '
                        'reaches that address.',
              style: muted,
            ),
          ),
        ],
      ),
    );
  }
}

const _indexWidth = 64.0;

/// The addresses table's columns. The ids name saved layouts, so they never change.
final List<TableColumn<AddressRow>> addressColumns = [
  TableColumn(
    id: 'index',
    title: '#',
    width: _indexWidth,
    minWidth: 40,
    alignment: AlignmentDirectional.centerEnd,
    compare: (a, b) => a.index.compareTo(b.index),
  ),
  // The address and its label share what the window leaves, in step with their minimums,
  // so neither drops below its own. Below that the table scrolls sideways.
  TableColumn(
    id: 'address',
    title: 'Address',
    minWidth: 160,
    flexible: true,
    compare: (a, b) => a.address.compareTo(b.address),
  ),
  TableColumn(
    id: 'label',
    title: 'Label',
    minWidth: labelColumnMinWidth,
    flexible: true,
    compare: (a, b) => compareLabels(a.label, b.label),
  ),
  TableColumn(
    id: 'transactions',
    title: 'Transactions',
    width: 120,
    minWidth: 60,
    alignment: AlignmentDirectional.centerEnd,
    compare: (a, b) => a.txCount.compareTo(b.txCount),
  ),
  TableColumn(
    id: 'balance',
    title: 'Balance',
    width: 170,
    minWidth: 60,
    alignment: AlignmentDirectional.centerEnd,
    compare: (a, b) => a.balance.compareTo(b.balance),
  ),
  TableColumn(
    id: 'status',
    title: 'Status',
    width: 80,
    minWidth: 50,
    // The next address first, then the used ones.
    compare: (a, b) => _statusRank(a) - _statusRank(b),
  ),
];

int _statusRank(AddressRow row) => row.isNext
    ? 0
    : row.used
    ? 1
    : 2;

/// The wallet lists a keychain's addresses in order.
const addressesNaturalSort = ColumnSort(column: 'index', ascending: true);

class _AddressRowTile extends StatelessWidget {
  final AddressRow row;
  final TableLayoutController<AddressRow> layout;
  final VoidCallback onCopy;

  /// Opens the row's menu at a global position, saying whether the
  /// keyboard asked for it.
  final void Function(Offset position, bool fromKeyboard) onMenu;

  const _AddressRowTile({
    required this.row,
    required this.layout,
    required this.onCopy,
    required this.onMenu,
  });

  Widget _cell(
    TableColumn<AddressRow> column,
    ThemeData theme,
    TextStyle text,
    TextStyle muted,
  ) => switch (column.id) {
    'index' => Text('${row.index}', style: muted),
    'address' => CopyCell(
      tooltip: row.isChange ? 'Copy change address…' : 'Copy address',
      onCopy: onCopy,
      child: Text(
        row.address,
        style: monospaceTextStyle.copyWith(
          fontSize: text.fontSize,
          color: row.used ? muted.color : text.color,
        ),
      ),
    ),
    'label' => LabelCell(row.label),
    'transactions' => Text('${row.txCount}'),
    'balance' => FittedAmount(
      child: SatoshiText(value: row.balance, style: text),
    ),
    'status' => Text(
      row.isNext
          ? 'Next'
          : row.used
          ? 'Used'
          : '',
      style: row.isNext
          ? text.copyWith(color: theme.colorScheme.primary)
          : muted,
    ),
    _ => const SizedBox.shrink(),
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = theme.textTheme.bodyMedium!;
    final muted = text.copyWith(color: theme.colorScheme.onSurfaceVariant);

    void menuUnderRow() {
      final box = context.findRenderObject()! as RenderBox;
      onMenu(box.localToGlobal(Offset(_indexWidth, box.size.height)), true);
    }

    // A row's actions are all in its menu, so activating the row opens it:
    // at the pointer for a click, under the row for Enter or a screen reader.
    Offset? pointer;

    return GestureDetector(
      onSecondaryTapUp: (details) => onMenu(details.globalPosition, false),
      child: MergeSemantics(
        child: Semantics(
          button: true,
          child: InkWell(
            onTapDown: (details) => pointer = details.globalPosition,
            // A press that became a drag leaves no pointer for Enter.
            onTapCancel: () => pointer = null,
            onTap: () {
              final at = pointer;
              pointer = null;
              at == null ? menuUnderRow() : onMenu(at, false);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: tableRowHeight),
              child: DefaultTextStyle(
                style: text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                child: TableCells(
                  layout: layout,
                  cell: (column) => _cell(column, theme, text, muted),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
