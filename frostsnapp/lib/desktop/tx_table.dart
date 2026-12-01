import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/signing.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_tx_details.dart';

/// The wallet balance after each transaction, newest first, so the newest
/// counted row shows [currentBalance] — the balance in the header.
///
/// A transaction outside that balance (unconfirmed, spending none of our
/// coins) has no balance of its own, nor does anything older than a
/// transaction whose effect on the balance is unknown.
List<int?> runningBalances(
  List<Transaction> txsNewestFirst,
  int currentBalance,
) {
  final balances = <int?>[];
  int? running = currentBalance;
  for (final tx in txsNewestFirst) {
    if (tx.isUntrustedPending()) {
      balances.add(null);
      continue;
    }
    balances.add(running);
    final delta = tx.balanceDelta();
    running = (running == null || delta == null) ? null : running - delta;
  }
  return balances;
}

/// Relative for the last day, where "3 hours ago" reads faster than a time;
/// a sortable local date and time after that.
String txTimeLabel(DateTime? time, DateTime now) {
  if (time == null) return '—';
  if (now.difference(time) < const Duration(days: 1)) {
    return humanReadableTimeDifference(now, time);
  }
  String two(int n) => n.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}

/// One line of the transactions table, with everything it shows decided.
class TxTableRow {
  final String txid;
  final DateTime? time;
  final String type;

  /// The change to our balance; for a self-transfer, just the fee.
  final int amount;

  /// The balance after this transaction, if it is in the balance yet.
  final int? balance;
  final String status;

  /// Waiting on the user: signatures to collect or a broadcast to make.
  final bool needsAction;

  TxTableRow.canonical(Transaction tx, {required this.balance})
    : txid = tx.txid,
      time = _timeOf(tx),
      type = _directionOf(tx),
      amount = tx.balanceDelta() ?? 0,
      status = _confirmationsLabel(tx.confirmations),
      needsAction = false;

  /// A transaction we are signing or have signed but not broadcast.
  TxTableRow.unbroadcast(Transaction tx, SigningState? signing)
    : txid = tx.txid,
      time = _timeOf(tx),
      type = _isSigning(signing)
          ? 'Signing…'
          : tx.timestamp() == null
          ? 'Signed'
          : _directionOf(tx),
      amount = tx.balanceDelta() ?? 0,
      balance = null,
      status = _isSigning(signing)
          ? _signaturesLeftLabel(signing!)
          : tx.timestamp() == null
          ? 'Ready to broadcast'
          : 'Pending',
      needsAction = true;

  static bool _isSigning(SigningState? signing) =>
      signing != null && !isSigningDone(signing);

  static DateTime? _timeOf(Transaction tx) {
    final seconds = tx.timestamp();
    return seconds == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  }

  static String _directionOf(Transaction tx) {
    if ((tx.balanceDelta() ?? 0) >= 0) return 'Received';
    // Everything paid back to us: the only cost was the fee.
    final selfTransfer = tx.recipients().every((output) => output.isMine);
    return selfTransfer ? 'Self-transfer' : 'Sent';
  }

  static String _confirmationsLabel(int confirmations) =>
      switch (confirmations) {
        0 => 'Pending',
        1 => '1 confirmation',
        final n => '$n confirmations',
      };

  static String _signaturesLeftLabel(SigningState signing) {
    final left = signing.neededFrom.length - signing.gotShares.length;
    return left == 1 ? '1 signature left' : '$left signatures left';
  }
}

/// A dense, keyboard-reachable transactions table for the desktop layout.
class TxTable extends StatefulWidget {
  final List<TxTableRow> rows;
  final ValueChanged<TxTableRow> onOpen;
  final ValueChanged<TxTableRow> onCopyTxid;
  final ValueChanged<TxTableRow> onExplore;

  const TxTable({
    super.key,
    required this.rows,
    required this.onOpen,
    required this.onCopyTxid,
    required this.onExplore,
  });

  @override
  State<TxTable> createState() => _TxTableState();
}

class _TxTableState extends State<TxTable> {
  final _menu = MenuController();

  /// Where the menu was opened. The rows are rebuilt whenever the wallet
  /// changes, so a choice is applied to the current row for that
  /// transaction, not the one on screen when the menu opened.
  (int, String)? _menuTarget;

  void _showMenu(int index, Offset globalPosition) {
    final box = context.findRenderObject()! as RenderBox;
    _menuTarget = (index, widget.rows[index].txid);
    _menu.open(position: box.globalToLocal(globalPosition));
  }

  void _run(ValueChanged<TxTableRow> action) {
    final row = _currentMenuRow();
    if (row != null) action(row);
  }

  TxTableRow? _currentMenuRow() {
    final (index, txid) = _menuTarget ?? (-1, '');
    final rows = widget.rows;
    if (index >= 0 && index < rows.length && rows[index].txid == txid) {
      return rows[index];
    }
    // The transaction moved or left the table while the menu was open.
    return rows.where((row) => row.txid == txid).firstOrNull;
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final rows = widget.rows;
    return MenuAnchor(
      controller: _menu,
      menuChildren: [
        MenuItemButton(
          leadingIcon: const Icon(Icons.copy_rounded),
          onPressed: () => _run(widget.onCopyTxid),
          child: const Text('Copy transaction ID'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.receipt_long_rounded),
          onPressed: () => _run(widget.onOpen),
          child: const Text('Show details'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.open_in_new_rounded),
          onPressed: () => _run(widget.onExplore),
          child: const Text('View in block explorer'),
        ),
      ],
      child: LayoutBuilder(
        builder: (context, constraints) {
          final table = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _TxHeaderRow(),
              const Divider(height: 1),
              Expanded(
                child: rows.isEmpty
                    ? const Center(child: Text('No transactions yet'))
                    : ListView.builder(
                        itemCount: rows.length,
                        itemBuilder: (context, index) => _TxRow(
                          row: rows[index],
                          now: now,
                          onOpen: () => widget.onOpen(rows[index]),
                          onMenu: (position) => _showMenu(index, position),
                        ),
                      ),
              ),
            ],
          );
          if (constraints.maxWidth >= _minTableWidth) return table;
          // Too narrow for every amount to show in full: scroll sideways
          // rather than cut the digits that matter.
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: _minTableWidth,
              height: constraints.maxHeight,
              child: table,
            ),
          );
        },
      ),
    );
  }
}

const _rowHeight = 40.0;
const _cellPadding = EdgeInsets.symmetric(horizontal: 12);
const _dateWidth = 150.0;
const _typeWidth = 120.0;
const _statusWidth = 160.0;

/// Room for a full amount such as "- 0.00 012 345 ₿".
const _amountMinWidth = 150.0;
const _minTableWidth =
    _dateWidth + _typeWidth + _statusWidth + 2 * _amountMinWidth;

/// Lays the five columns out the same way for the header and every row.
class _Columns extends StatelessWidget {
  final Widget date, type, amount, balance, status;

  const _Columns({
    required this.date,
    required this.type,
    required this.amount,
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
        SizedBox(width: _dateWidth, child: cell(date)),
        SizedBox(width: _typeWidth, child: cell(type)),
        Expanded(child: cell(amount, align: AlignmentDirectional.centerEnd)),
        Expanded(child: cell(balance, align: AlignmentDirectional.centerEnd)),
        SizedBox(width: _statusWidth, child: cell(status)),
      ],
    );
  }
}

class _TxHeaderRow extends StatelessWidget {
  const _TxHeaderRow();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DefaultTextStyle(
      style: theme.textTheme.labelMedium!.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
      child: const SizedBox(
        height: 32,
        child: _Columns(
          date: Text('Date'),
          type: Text('Type'),
          amount: Text('Amount'),
          balance: Text('Balance'),
          status: Text('Status'),
        ),
      ),
    );
  }
}

class _TxRow extends StatelessWidget {
  final TxTableRow row;
  final DateTime now;
  final VoidCallback onOpen;
  final ValueChanged<Offset> onMenu;

  const _TxRow({
    required this.row,
    required this.now,
    required this.onOpen,
    required this.onMenu,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = theme.textTheme.bodyMedium!;
    final muted = text.copyWith(color: theme.colorScheme.onSurfaceVariant);

    // The keyboard opens the menu under the row's start, as a click would.
    void menuFromKeyboard() {
      final box = context.findRenderObject()! as RenderBox;
      onMenu(box.localToGlobal(Offset(_cellPadding.left, box.size.height)));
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
            onTap: onOpen,
            child: SizedBox(
              height: _rowHeight,
              child: DefaultTextStyle(
                style: text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                child: _Columns(
                  date: Text(txTimeLabel(row.time, now), style: muted),
                  type: Text(row.type),
                  amount: SatoshiText(
                    value: row.amount,
                    showSign: true,
                    style: text,
                  ),
                  balance: row.balance == null
                      ? Text('—', style: muted)
                      : SatoshiText(value: row.balance, style: text),
                  status: Text(
                    row.status,
                    style: row.needsAction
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
