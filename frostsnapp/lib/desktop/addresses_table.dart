import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/change_address.dart';
import 'package:frostsnap/desktop/row_menu.dart';
import 'package:frostsnap/desktop/table_columns.dart';
import 'package:frostsnap/desktop/table_keyboard.dart';
import 'package:frostsnap/desktop/table_layout.dart';
import 'package:frostsnap/desktop/table_search.dart';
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

class _AddressesTableState extends State<AddressesTable> {
  bool _change = false;
  final _menu = GlobalKey<RowMenuState<AddressRow>>();

  /// The shown keychain's rows, read once per wallet update rather than on
  /// every rebuild: reading them walks the wallet in Rust.
  List<AddressRow>? _rows;

  /// The rows in the order the table shows them, after sorting and search.
  List<AddressRow> _shown = const [];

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
    super.dispose();
  }

  /// A row's menu is keyed by its keychain and index, and acts on the row as
  /// the visible list has it now.
  AddressRow? _resolve(Object key) {
    final (change, index) = key as (bool, int);
    if (change != _change) return null;
    return _shown.where((row) => row.index == index).firstOrNull;
  }

  void _showMenu(AddressRow row, Offset globalPosition, bool fromKeyboard) =>
      _menu.currentState?.open(
        (row.isChange, row.index),
        globalPosition,
        fromKeyboard: fromKeyboard,
      );

  List<RowMenuItem<AddressRow>> _menuItems() {
    bool receive(AddressRow row) => !row.isChange;
    return [
      RowMenuItem(
        icon: Icons.copy_rounded,
        label: (row) => row.isChange ? 'Copy change address…' : 'Copy address',
        onSelected: _copy,
      ),
      RowMenuItem(
        icon: Icons.verified_user_outlined,
        label: (_) => 'Verify on device',
        shown: receive,
        onSelected: widget.onVerify,
      ),
      RowMenuItem(
        icon: Icons.qr_code_rounded,
        label: (_) => 'Show in Receive',
        shown: receive,
        onSelected: widget.onShowInReceive,
      ),
      RowMenuItem(
        icon: Icons.edit_rounded,
        label: (_) => 'Edit label…',
        onSelected: widget.onEditLabel,
      ),
    ];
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
    final query = TableSearchScope.queryOf(context);
    final searching = query.trim().isNotEmpty;
    final amounts = searching && searchesAmounts(context);
    final sorted = _layout.sorted(natural);
    final rows = _shown = !searching
        ? sorted
        : [
            for (final row in sorted)
              if (searchMatches(
                query,
                addressSearchTexts(row, amounts: amounts),
              ))
                row,
          ];
    // The unused gap only has a place in the keychain's own order, all of it.
    final lastUsed = _layout.isNatural && !searching
        ? rows.lastIndexWhere((row) => row.used)
        : null;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );

    return RowMenu<AddressRow>(
      key: _menu,
      items: _menuItems(),
      resolve: _resolve,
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
                    child: rows.isEmpty && searching
                        ? NoMatches(query)
                        : TableRows(
                            resetKey: query,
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
                                onMenu: (position, fromKeyboard) => _showMenu(
                                  rows[index],
                                  position,
                                  fromKeyboard,
                                ),
                              );
                              // A line where the unused gap begins: past it, nothing has
                              // been paid yet. With nothing used, it begins at the top.
                              final gapAbove =
                                  lastUsed != null &&
                                  lastUsed < 0 &&
                                  index == 0;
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

/// What a search finds an address by: its label, the address and, with [amounts], its
/// balance.
List<String?> addressSearchTexts(AddressRow row, {bool amounts = true}) => [
  row.label,
  row.address,
  if (amounts) ...amountSearchTexts(row.balance),
];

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
