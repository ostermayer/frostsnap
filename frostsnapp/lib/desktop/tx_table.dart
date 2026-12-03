import 'dart:collection';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/desktop/row_menu.dart';
import 'package:frostsnap/desktop/table_layout.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/signing.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_tx_details.dart';

/// The wallet balance after each transaction, newest first, counted down
/// from [total]. That is the balance in the header, or
/// TxState.totalBelowZero where the header shows a total below zero as zero.
///
/// A transaction outside that balance (unconfirmed, spending none of our
/// coins) has no balance of its own, nor does anything older than a
/// transaction whose effect on the balance is unknown. Where the running
/// total is below zero, the row shows no balance.
List<int?> runningBalances(List<Transaction> txsNewestFirst, int total) {
  final balances = RunningBalances(txsNewestFirst, total);
  return [for (var i = 0; i < txsNewestFirst.length; i++) balances[i]];
}

/// [runningBalances], worked out only as far down the history as asked:
/// each step reads a transaction through Rust.
class RunningBalances {
  final List<Transaction> _txs;
  final _balances = <int?>[];
  int? _running;

  RunningBalances(this._txs, int total) : _running = total;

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

  /// [total] is what [runningBalances] starts from.
  TxRows({
    required this.unbroadcast,
    required this.history,
    required int total,
    required this.labelOf,
  }) : _balances = RunningBalances(history, total);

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

  /// The transaction ID of the row at [index], read without building the
  /// row.
  String txidAt(int index) =>
      _rows[index]?.txid ??
      (index < unbroadcast.length
          ? unbroadcast[index].$1.txid
          : history[index - unbroadcast.length].txid);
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

/// A dense, keyboard-reachable transactions table for the desktop layout.
class TxTable extends StatefulWidget {
  final List<TxTableRow> rows;
  final ValueChanged<TxTableRow> onOpen;
  final ValueChanged<TxTableRow> onCopyTxid;
  final ValueChanged<TxTableRow> onEditLabel;
  final ValueChanged<TxTableRow> onExplore;

  const TxTable({
    super.key,
    required this.rows,
    required this.onOpen,
    required this.onCopyTxid,
    required this.onEditLabel,
    required this.onExplore,
  });

  @override
  State<TxTable> createState() => _TxTableState();
}

class _TxTableState extends State<TxTable> with ClosesRowMenu {
  final _menu = MenuController();

  @override
  MenuController get rowMenu => _menu;
  final _firstMenuItem = FocusNode(debugLabel: 'first transaction menu item');

  /// Where the menu was opened. The rows are rebuilt whenever the wallet
  /// changes, so a choice is applied to the current row for that
  /// transaction, not the one on screen when the menu opened.
  (int, String)? _menuTarget;

  @override
  void dispose() {
    _firstMenuItem.dispose();
    super.dispose();
  }

  void _showMenu(int index, Offset globalPosition, bool fromKeyboard) {
    final box = context.findRenderObject()! as RenderBox;
    // Rebuilt so the menu offers what applies to this row.
    setState(() => _menuTarget = (index, widget.rows[index].txid));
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
    final target = _menuTarget;
    if (target == null) return null;
    final (index, txid) = target;
    final at = _indexOf(txid, near: index);
    return at == null ? null : widget.rows[at];
  }

  /// Where [txid]'s row is now, searching outward from [near], where it
  /// was. A refresh usually moves a row a little, if at all. The search
  /// reads transaction IDs alone, so it builds no row it passes.
  int? _indexOf(String txid, {required int near}) {
    final rows = widget.rows;
    if (rows.isEmpty) return null;
    String txidAt(int index) =>
        rows is TxRows ? rows.txidAt(index) : rows[index].txid;
    final start = near.clamp(0, rows.length - 1);
    final reach = max(start, rows.length - 1 - start);
    for (var distance = 0; distance <= reach; distance++) {
      for (final index in {start - distance, start + distance}) {
        if (index >= 0 && index < rows.length && txidAt(index) == txid) {
          return index;
        }
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final rows = widget.rows;
    final menuRow = _menu.isOpen ? _currentMenuRow() : null;
    if (_menu.isOpen && menuRow == null) {
      // Its transaction left the table, so the menu has nothing to act on.
      // It closes after the frame, since closing it rebuilds the overlay.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _menu.isOpen) _menu.close();
      });
    }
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
        minWidth: _minTableWidth * columnScale(context),
        child: Column(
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
                        onMenu: (position, fromKeyboard) =>
                            _showMenu(index, position, fromKeyboard),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

const _rowHeight = 40.0;
const _cellPadding = EdgeInsets.symmetric(horizontal: 12);
// Each fits its longest label in full at the default text size.
// desktop_window_test.dart checks this at the minimum window size.
const _dateWidth = 150.0;
const _typeWidth = 110.0;
const _statusWidth = 160.0;

/// Room for an amount such as "- 12.34 567 890 ₿". A longer one scales down.
/// The amounts keep this width, and the Label column takes what a wider
/// window adds.
const _amountWidth = 155.0;
const _minTableWidth =
    _dateWidth +
    _typeWidth +
    labelColumnMinWidth +
    2 * _amountWidth +
    _statusWidth;

/// Lays the six columns out the same way for the header and every row.
class _Columns extends StatelessWidget {
  final Widget date, type, label, amount, balance, status;

  const _Columns({
    required this.date,
    required this.type,
    required this.label,
    required this.amount,
    required this.balance,
    required this.status,
  });

  @override
  Widget build(BuildContext context) {
    final scale = columnScale(context);
    Widget cell(Widget child, {AlignmentGeometry? align}) => Padding(
      padding: _cellPadding,
      child: Align(
        alignment: align ?? AlignmentDirectional.centerStart,
        child: child,
      ),
    );
    Widget amountCell(Widget child) => SizedBox(
      width: _amountWidth * scale,
      child: cell(
        FittedAmount(child: child),
        align: AlignmentDirectional.centerEnd,
      ),
    );
    return Row(
      children: [
        SizedBox(width: _dateWidth * scale, child: cell(date)),
        SizedBox(width: _typeWidth * scale, child: cell(type)),
        Expanded(child: cell(label)),
        amountCell(amount),
        amountCell(balance),
        SizedBox(width: _statusWidth * scale, child: cell(status)),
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
      // A minimum, not a fixed height, so larger text still fits.
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: const _Columns(
          date: Text('Date'),
          type: Text('Type'),
          label: Text('Label'),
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

  /// Opens the row's menu at a global position, saying whether the
  /// keyboard asked for it.
  final void Function(Offset position, bool fromKeyboard) onMenu;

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
      onMenu(
        box.localToGlobal(Offset(_cellPadding.left, box.size.height)),
        true,
      );
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f10, shift: true):
            menuFromKeyboard,
        const SingleActivator(LogicalKeyboardKey.contextMenu): menuFromKeyboard,
      },
      child: GestureDetector(
        onSecondaryTapUp: (details) => onMenu(details.globalPosition, false),
        child: MergeSemantics(
          child: Semantics(
            button: true,
            child: InkWell(
              onTap: onOpen,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: _rowHeight),
                child: DefaultTextStyle(
                  style: text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  child: _Columns(
                    date: Text(txTimeLabel(row.time, now), style: muted),
                    type: Text(row.type),
                    label: LabelCell(row.label),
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
      ),
    );
  }
}
