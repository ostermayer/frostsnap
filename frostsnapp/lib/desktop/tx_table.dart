import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/row_menu.dart';
import 'package:frostsnap/desktop/table_columns.dart';
import 'package:frostsnap/desktop/table_keyboard.dart';
import 'package:frostsnap/desktop/table_layout.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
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
  final balances = RunningBalances(txsNewestFirst, currentBalance);
  return [for (var i = 0; i < txsNewestFirst.length; i++) balances[i]];
}

/// [runningBalances], worked out only as far down the history as asked:
/// each step reads a transaction through Rust.
class RunningBalances {
  final List<Transaction> _txs;
  final _balances = <int?>[];
  int? _running;

  RunningBalances(this._txs, int currentBalance)
    : _running = currentBalance == 0 ? _countedTotal(_txs) : currentBalance;

  int? operator [](int index) {
    while (_balances.length <= index) {
      final tx = _txs[_balances.length];
      if (tx.isUntrustedPending()) {
        _balances.add(null);
        continue;
      }
      final running = _running;
      // Below zero only by spending incoming coins that don't count yet.
      _balances.add(running != null && running < 0 ? null : running);
      final delta = tx.balanceDelta();
      _running = (running == null || delta == null) ? null : running - delta;
    }
    return _balances[index];
  }
}

/// The table's rows: transactions still being signed or broadcast, then the
/// history. A row is built when the table first shows it, because each costs
/// a few calls into Rust, and a long history would otherwise pay for every
/// row on every wallet update.
class TxRows extends ListBase<TxTableRow> {
  final List<(Transaction, SigningState?)> unbroadcast;
  final List<Transaction> history;

  /// What each transaction is called, if anything.
  final String? Function(Transaction tx) labelOf;
  final RunningBalances _balances;
  final _rows = <int, TxTableRow>{};

  TxRows({
    required this.unbroadcast,
    required this.history,
    required int balance,
    required this.labelOf,
  }) : _balances = RunningBalances(history, balance);

  @override
  int get length => unbroadcast.length + history.length;

  @override
  set length(int _) => throw UnsupportedError('TxRows is read-only');

  @override
  TxTableRow operator [](int index) => _rows.putIfAbsent(index, () {
    if (index < unbroadcast.length) {
      final (tx, signing) = unbroadcast[index];
      return TxTableRow.unbroadcast(tx, signing, label: labelOf(tx));
    }
    final at = index - unbroadcast.length;
    final tx = history[at];
    return TxTableRow.canonical(tx, balance: _balances[at], label: labelOf(tx));
  });

  @override
  void operator []=(int index, TxTableRow value) =>
      throw UnsupportedError('TxRows is read-only');
}

/// The sum of the transactions in the balance, or `null` if any effect is
/// unknown.
///
/// [TxState] shows a total below zero as a zero balance. That happens when
/// a send spends incoming coins before they confirm: the send counts and
/// the coins don't. Rows older than that send need the real total.
int? _countedTotal(List<Transaction> txs) {
  var total = 0;
  for (final tx in txs) {
    if (tx.isUntrustedPending()) continue;
    final delta = tx.balanceDelta();
    if (delta == null) return null;
    total += delta;
  }
  return total;
}

/// Counts up to the six confirmations that settle a payment; past that the
/// count stops mattering in a table, and the details still have it.
String confirmationsLabel(int confirmations) => switch (confirmations) {
  1 => '1 confirmation',
  < 6 => '$confirmations confirmations',
  _ => 'Confirmed',
};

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
  final Transaction tx;
  final String txid;
  final DateTime? time;
  final String type;

  /// What the user called the transaction, or a received payment's address.
  final String? label;

  /// The change to our balance; for a self-transfer, just the fee.
  final int amount;

  /// The balance after this transaction, if it is in the balance yet.
  final int? balance;
  final String status;

  /// Waiting on the user: signatures to collect or a broadcast to make.
  final bool needsAction;

  /// Whether the network has seen it, so a block explorer can show it.
  /// Looking up a txid before then would tell the explorer about it.
  final bool canExplore;

  TxTableRow.canonical(this.tx, {required this.balance, this.label})
    : txid = tx.txid,
      time = _timeOf(tx),
      type = _directionOf(tx),
      amount = tx.balanceDelta() ?? 0,
      status = tx.confirmations == 0
          ? 'Pending'
          : confirmationsLabel(tx.confirmations),
      needsAction = false,
      canExplore = true;

  /// A transaction we are signing or have signed but not broadcast.
  TxTableRow.unbroadcast(this.tx, SigningState? signing, {this.label})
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
      needsAction = true,
      canExplore = tx.timestamp() != null;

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

  static String _signaturesLeftLabel(SigningState signing) {
    final left = signing.neededFrom.length - signing.gotShares.length;
    return left == 1 ? '1 signature left' : '$left signatures left';
  }
}

/// The transactions table's columns. The ids name saved layouts, so they never change.
final List<TableColumn<TxTableRow>> txColumns = [
  TableColumn(
    id: 'date',
    title: 'Date',
    // Each fits its longest label in full at the default text size.
    // desktop_window_test.dart checks this at the minimum window size.
    width: 150,
    minWidth: 80,
    // Not yet in a block, or not yet sent, counts as newest.
    compare: (a, b) => compareMissingLast(a.time, b.time),
  ),
  TableColumn(
    id: 'type',
    title: 'Type',
    width: 110,
    minWidth: 60,
    compare: (a, b) => a.type.compareTo(b.type),
  ),
  TableColumn(
    id: 'label',
    title: 'Label',
    minWidth: labelColumnMinWidth,
    flexible: true,
    compare: (a, b) => compareLabels(a.label, b.label),
  ),
  TableColumn(
    id: 'amount',
    title: 'Amount',
    // Room for an amount such as "- 12.34 567 890 ₿". A longer one scales down.
    width: 155,
    minWidth: 60,
    alignment: AlignmentDirectional.centerEnd,
    compare: (a, b) => a.amount.compareTo(b.amount),
  ),
  TableColumn(
    id: 'balance',
    title: 'Balance',
    width: 155,
    minWidth: 60,
    alignment: AlignmentDirectional.centerEnd,
    compare: (a, b) => compareMissingLast(a.balance, b.balance),
  ),
  TableColumn(
    id: 'status',
    title: 'Status',
    width: 160,
    minWidth: 60,
    // Waiting on the user first, then the least settled.
    compare: (a, b) => _settledness(a).compareTo(_settledness(b)),
  ),
];

int _settledness(TxTableRow row) => row.needsAction ? -1 : row.tx.confirmations;

/// The rows arrive newest first.
const txNaturalSort = ColumnSort(column: 'date', ascending: false);

/// A dense, keyboard-reachable transactions table for the desktop layout.
class TxTable extends StatefulWidget {
  final List<TxTableRow> rows;
  final ValueChanged<TxTableRow> onOpen;
  final ValueChanged<TxTableRow> onCopyTxid;
  final ValueChanged<TxTableRow> onEditLabel;
  final ValueChanged<TxTableRow> onExplore;

  /// Where the column widths and sort are kept. Without one they last while the table shows.
  final TableLayoutStore? layoutStore;

  const TxTable({
    super.key,
    required this.rows,
    required this.onOpen,
    required this.onCopyTxid,
    required this.onEditLabel,
    required this.onExplore,
    this.layoutStore,
  });

  @override
  State<TxTable> createState() => _TxTableState();
}

class _TxTableState extends State<TxTable> with ClosesRowMenu {
  final _menu = MenuController();

  @override
  MenuController get rowMenu => _menu;
  final _firstMenuItem = FocusNode(debugLabel: 'first transaction menu item');

  late final _layout = TableLayoutController<TxTableRow>(
    columns: txColumns,
    naturalSort: txNaturalSort,
    store: widget.layoutStore,
  );

  /// The rows in the order the table shows them.
  List<TxTableRow> _shown = const [];

  /// Where the menu was opened. The rows are rebuilt whenever the wallet
  /// changes, so a choice is applied to the current row for that
  /// transaction, not the one on screen when the menu opened.
  (int, String)? _menuTarget;

  @override
  void initState() {
    super.initState();
    _layout.addListener(_relayout);
  }

  @override
  void dispose() {
    _layout.removeListener(_relayout);
    _layout.dispose();
    _firstMenuItem.dispose();
    super.dispose();
  }

  void _relayout() => setState(() {});

  void _showMenu(int index, Offset globalPosition, bool fromKeyboard) {
    final box = context.findRenderObject()! as RenderBox;
    // Rebuilt so the menu offers what applies to this row.
    setState(() => _menuTarget = (index, _shown[index].txid));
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

  void _run(ValueChanged<TxTableRow> action) {
    final row = _currentMenuRow();
    if (row != null) action(row);
  }

  TxTableRow? _currentMenuRow() {
    final (index, txid) = _menuTarget ?? (-1, '');
    final rows = _shown;
    if (index >= 0 && index < rows.length && rows[index].txid == txid) {
      return rows[index];
    }
    // The transaction moved or left the table while the menu was open.
    return rows.where((row) => row.txid == txid).firstOrNull;
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final rows = _shown = _layout.sorted(widget.rows);
    final menuRow = _menu.isOpen ? _currentMenuRow() : null;
    return MenuAnchor(
      controller: _menu,
      menuChildren: [
        MenuItemButton(
          focusNode: _firstMenuItem,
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
          onPressed: menuRow?.canExplore == true
              ? () => _run(widget.onExplore)
              : null,
          child: const Text('View in block explorer'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.edit_rounded),
          onPressed: () => _run(widget.onEditLabel),
          child: const Text('Edit label…'),
        ),
      ],
      child: ScrollsWhenNarrow(
        minWidth: _layout.minWidth(columnScale(context)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TableHeader(layout: _layout),
            const Divider(height: 1),
            Expanded(
              child: rows.isEmpty
                  ? const Center(child: Text('No transactions yet'))
                  : TableRows(
                      itemCount: rows.length,
                      onMenuKey: (index, position) =>
                          _showMenu(index, position, true),
                      onCopy: (index) => widget.onCopyTxid(rows[index]),
                      itemBuilder: (context, index) => _TxRow(
                        // A transaction can be both still being broadcast and in the
                        // history, so which list it came from is part of its key.
                        key: ValueKey((
                          rows[index].needsAction,
                          rows[index].txid,
                        )),
                        row: rows[index],
                        layout: _layout,
                        now: now,
                        onOpen: () => widget.onOpen(rows[index]),
                        onMenu: (position) => _showMenu(index, position, false),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TxRow extends StatelessWidget {
  final TxTableRow row;
  final TableLayoutController<TxTableRow> layout;
  final DateTime now;
  final VoidCallback onOpen;

  /// Opens the row's menu at a global position.
  final ValueChanged<Offset> onMenu;

  const _TxRow({
    super.key,
    required this.row,
    required this.layout,
    required this.now,
    required this.onOpen,
    required this.onMenu,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = theme.textTheme.bodyMedium!;
    final muted = text.copyWith(color: theme.colorScheme.onSurfaceVariant);

    Widget cell(TableColumn<TxTableRow> column) => switch (column.id) {
      'date' => Text(txTimeLabel(row.time, now), style: muted),
      'type' => Text(row.type),
      'label' => LabelCell(row.label),
      'amount' => FittedAmount(
        child: SatoshiText(value: row.amount, showSign: true, style: text),
      ),
      'balance' => FittedAmount(
        child: row.balance == null
            ? Text('—', style: muted)
            : SatoshiText(value: row.balance, style: text),
      ),
      'status' => Text(
        row.status,
        style: row.needsAction
            ? text.copyWith(color: theme.colorScheme.primary)
            : muted,
      ),
      _ => const SizedBox.shrink(),
    };

    return GestureDetector(
      onSecondaryTapUp: (details) => onMenu(details.globalPosition),
      child: MergeSemantics(
        child: Semantics(
          button: true,
          child: InkWell(
            onTap: onOpen,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: tableRowHeight),
              child: DefaultTextStyle(
                style: text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                child: TableCells(layout: layout, cell: cell),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
