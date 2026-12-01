import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

  /// Receive addresses only: the device derives just the receive keychain
  /// from an index, and change is never handed out.
  final ValueChanged<AddressRow> onVerify;
  final ValueChanged<AddressRow> onShowInReceive;

  const AddressesTable({
    super.key,
    required this.rowsFor,
    required this.scanAhead,
    required this.onCopy,
    required this.onVerify,
    required this.onShowInReceive,
  });

  @override
  State<AddressesTable> createState() => _AddressesTableState();
}

class _AddressesTableState extends State<AddressesTable> {
  bool _change = false;
  final _menu = MenuController();
  (bool, int)? _menuRow;

  AddressRow? _currentMenuRow(List<AddressRow> rows) {
    final target = _menuRow;
    if (target == null || target.$1 != _change) return null;
    return rows.where((row) => row.index == target.$2).firstOrNull;
  }

  void _showMenu(AddressRow row, Offset globalPosition) {
    final box = context.findRenderObject()! as RenderBox;
    setState(() => _menuRow = (row.isChange, row.index));
    _menu.open(position: box.globalToLocal(globalPosition));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rows = widget.rowsFor(_change);
    final lastUsed = rows.lastIndexWhere((row) => row.used);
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
          leadingIcon: const Icon(Icons.copy_rounded),
          onPressed: () => onMenuRow(widget.onCopy),
          child: const Text('Copy address'),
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
                onSelectionChanged: (choice) =>
                    setState(() => _change = choice.single),
              ),
            ),
          ),
          const _AddressHeaderRow(),
          const Divider(height: 1),
          Expanded(
            child: ListView.builder(
              itemCount: rows.length,
              itemBuilder: (context, index) {
                final tile = _AddressRowTile(
                  row: rows[index],
                  onMenu: (position) => _showMenu(rows[index], position),
                );
                // A line where the unused gap begins: past it, nothing has
                // been paid yet.
                if (index != lastUsed || index == rows.length - 1) return tile;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    tile,
                    Divider(
                      key: const Key('address-gap'),
                      height: 1,
                      color: theme.colorScheme.outline,
                    ),
                  ],
                );
              },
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
                        'addresses after the last one shown. A payment further '
                        'out is not seen until the wallet gets there.',
              style: muted,
            ),
          ),
        ],
      ),
    );
  }
}

const _rowHeight = 40.0;
const _cellPadding = EdgeInsets.symmetric(horizontal: 12);
const _indexWidth = 64.0;
const _txsWidth = 120.0;
const _balanceWidth = 170.0;
const _statusWidth = 80.0;

class _AddressColumns extends StatelessWidget {
  final Widget index, address, txs, balance, status;

  const _AddressColumns({
    required this.index,
    required this.address,
    required this.txs,
    required this.balance,
    required this.status,
  });

  @override
  Widget build(BuildContext context) {
    Widget cell(Widget child, {AlignmentGeometry? align}) => Padding(
      padding: _cellPadding,
      child: Align(
        alignment: align ?? AlignmentDirectional.centerStart,
        child: child,
      ),
    );
    return Row(
      children: [
        SizedBox(
          width: _indexWidth,
          child: cell(index, align: AlignmentDirectional.centerEnd),
        ),
        Expanded(child: cell(address)),
        SizedBox(
          width: _txsWidth,
          child: cell(txs, align: AlignmentDirectional.centerEnd),
        ),
        SizedBox(
          width: _balanceWidth,
          child: cell(balance, align: AlignmentDirectional.centerEnd),
        ),
        SizedBox(width: _statusWidth, child: cell(status)),
      ],
    );
  }
}

class _AddressHeaderRow extends StatelessWidget {
  const _AddressHeaderRow();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DefaultTextStyle(
      style: theme.textTheme.labelMedium!.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
      child: const SizedBox(
        height: 32,
        child: _AddressColumns(
          index: Text('#'),
          address: Text('Address'),
          txs: Text('Transactions'),
          balance: Text('Balance'),
          status: Text('Status'),
        ),
      ),
    );
  }
}

class _AddressRowTile extends StatelessWidget {
  final AddressRow row;
  final ValueChanged<Offset> onMenu;

  const _AddressRowTile({required this.row, required this.onMenu});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = theme.textTheme.bodyMedium!;
    final muted = text.copyWith(color: theme.colorScheme.onSurfaceVariant);

    void menuFromKeyboard() {
      final box = context.findRenderObject()! as RenderBox;
      onMenu(box.localToGlobal(Offset(_indexWidth, box.size.height)));
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f10, shift: true):
            menuFromKeyboard,
        const SingleActivator(LogicalKeyboardKey.contextMenu): menuFromKeyboard,
      },
      child: GestureDetector(
        onSecondaryTapUp: (details) => onMenu(details.globalPosition),
        child: MergeSemantics(
          child: InkWell(
            onTap: () {},
            child: SizedBox(
              height: _rowHeight,
              child: DefaultTextStyle(
                style: text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                child: _AddressColumns(
                  index: Text('${row.index}', style: muted),
                  address: Text(
                    row.address,
                    style: monospaceTextStyle.copyWith(
                      fontSize: text.fontSize,
                      color: row.used ? muted.color : text.color,
                    ),
                  ),
                  txs: Text('${row.txCount}'),
                  balance: SatoshiText(value: row.balance, style: text),
                  status: Text(
                    row.isNext
                        ? 'Next'
                        : row.used
                        ? 'Used'
                        : '',
                    style: row.isNext
                        ? text.copyWith(color: theme.colorScheme.primary)
                        : muted,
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
