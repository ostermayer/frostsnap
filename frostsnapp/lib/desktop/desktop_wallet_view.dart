import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/copy_feedback.dart';
import 'package:frostsnap/desktop/app_intents.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_more.dart';
import 'package:frostsnap/wallet_stranded_coins.dart';
import 'package:frostsnap/wallet_tx_details.dart';

/// The selected wallet in the desktop layout: a header with the balance and
/// the main actions over the transactions table. It opens the same sheets
/// as the phone layout.
class DesktopWalletView extends StatelessWidget {
  const DesktopWalletView({super.key});

  @override
  Widget build(BuildContext context) {
    // Absent for a frame or two while a deleted wallet leaves the list.
    final walletCtx = WalletContext.of(context);
    if (walletCtx == null) return const SizedBox();
    final frostKey = coord.getFrostKey(keyId: walletCtx.keyId);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StreamBuilder<int>(
          stream: walletCtx.unbroadcastedTxCount(),
          initialData: 0,
          builder: (context, outgoing) => DesktopWalletHeader(
            name: frostKey?.keyName() ?? 'Unknown',
            balance: DesktopBalance(txStream: walletCtx.txStream),
            outgoing: outgoing.data ?? 0,
            onMore: () => showWalletMore(context, walletCtx),
          ),
        ),
        if (frostKey != null)
          BackupWarningBanner(frostKey: frostKey, shrink: false),
        const StrandedCoinsBanner(),
        Expanded(child: _WalletTxTable(walletCtx: walletCtx)),
      ],
    );
  }
}

/// The wallet's name and balance beside its main actions.
class DesktopWalletHeader extends StatelessWidget {
  final String name;
  final Widget balance;
  final int outgoing;
  final VoidCallback onMore;

  const DesktopWalletHeader({
    super.key,
    required this.name,
    required this.balance,
    required this.outgoing,
    required this.onMore,
  });

  /// Below this the key hints move into tooltips, leaving the balance room.
  static const _compactWidth = 760.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 20, 16, 12),
      child: LayoutBuilder(
        builder: (context, constraints) => Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          spacing: 16,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 4,
                children: [
                  Text(
                    name,
                    style: theme.textTheme.titleMedium,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  balance,
                ],
              ),
            ),
            DesktopWalletActions(
              outgoing: outgoing,
              onMore: onMore,
              compact: constraints.maxWidth < _compactWidth,
            ),
          ],
        ),
      ),
    );
  }
}

/// Receive, Send and More, labelled with their keys. Receive and Send run
/// the same intents as the menu bar and the keyboard.
class DesktopWalletActions extends StatelessWidget {
  /// Transactions still to sign or broadcast; Send continues those first.
  final int outgoing;
  final VoidCallback onMore;

  /// Leave the key hints to the tooltips.
  final bool compact;

  const DesktopWalletActions({
    super.key,
    required this.outgoing,
    required this.onMore,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 8,
      children: [
        _IntentButton(
          icon: Icons.south_east,
          label: 'Receive',
          intent: const ReceiveIntent(),
          showKey: !compact,
        ),
        Badge.count(
          count: outgoing,
          isLabelVisible: outgoing > 0,
          child: _IntentButton(
            icon: Icons.north_east,
            label: outgoing > 0 ? 'Continue' : 'Send',
            intent: const SendIntent(),
            showKey: !compact,
          ),
        ),
        IconButton(
          onPressed: onMore,
          icon: const Icon(Icons.more_vert_rounded),
          tooltip: 'More actions',
        ),
      ],
    );
  }
}

class _IntentButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Intent intent;
  final bool showKey;

  const _IntentButton({
    required this.icon,
    required this.label,
    required this.intent,
    required this.showKey,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final key = shortcutFor(intent, defaultTargetPlatform);
    final keyLabel = key == null
        ? null
        : shortcutLabel(key, defaultTargetPlatform);
    return Tooltip(
      message: keyLabel == null ? label : '$label ($keyLabel)',
      child: FilledButton.tonalIcon(
        onPressed: () => Actions.maybeInvoke(context, intent),
        icon: Icon(icon),
        label: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            Text(label),
            if (keyLabel != null && showKey)
              Text(
                keyLabel,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSecondaryContainer.withValues(
                    alpha: 0.72,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class DesktopBalance extends StatelessWidget {
  final Stream<TxState> txStream;

  const DesktopBalance({required this.txStream});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final settings = SettingsContext.of(context)!.settings;
    final pendingStyle = theme.textTheme.bodyMedium?.copyWith(
      color: theme.disabledColor,
    );
    return StreamBuilder<TxState>(
      stream: txStream,
      builder: (context, snapshot) {
        final txState = snapshot.data;
        final pending = txState?.untrustedPendingBalance ?? 0;
        // Scaled down rather than cut off when the window is narrow.
        return FittedBox(
          fit: BoxFit.scaleDown,
          alignment: AlignmentDirectional.centerStart,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            spacing: 12,
            children: [
              InkWell(
                borderRadius: const BorderRadius.all(Radius.circular(8)),
                onTap: () => toggleHideBalance(settings),
                child: SatoshiText(
                  value: txState?.balance ?? 0,
                  style: theme.textTheme.headlineMedium,
                  hideLeadingWhitespace: true,
                  align: TextAlign.start,
                ),
              ),
              if (pending > 0)
                Tooltip(
                  message: 'Incoming, not yet confirmed',
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.hourglass_top,
                        size: pendingStyle?.fontSize,
                        color: theme.disabledColor,
                      ),
                      SatoshiText(
                        value: pending,
                        showSign: true,
                        style: pendingStyle,
                        disabledColor: theme.colorScheme.outlineVariant,
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Feeds [TxTable] from the wallet: transactions still being signed or
/// broadcast on top, then the history.
class _WalletTxTable extends StatelessWidget {
  final WalletContext walletCtx;

  const _WalletTxTable({required this.walletCtx});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<TxState>(
      stream: walletCtx.txStream,
      builder: (context, txState) {
        if (!txState.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        return StreamBuilder<void>(
          stream: walletCtx.signingSessionSignals,
          builder: (context, _) => _table(context, txState.data!),
        );
      },
    );
  }

  Widget _table(BuildContext context, TxState txState) {
    final opens = <TxTableRow, VoidCallback>{};
    void add(TxTableRow row, VoidCallback open) => opens[row] = open;

    final unbroadcasted = coord.unbroadcastedTxs(
      sWallet: walletCtx.superWallet,
      masterAppkey: walletCtx.masterAppkey,
    );
    for (final tx in unbroadcasted) {
      add(
        TxTableRow.unbroadcast(tx.tx, tx.activeSession?.state()),
        () => showUnbroadcastedTxDetails(context, walletCtx, tx),
      );
    }
    final balances = runningBalances(txState.txs, txState.balance);
    final now = DateTime.now();
    for (final (i, tx) in txState.txs.indexed) {
      add(
        TxTableRow.canonical(tx, balance: balances[i]),
        () =>
            showTxDetails(context, walletCtx, TxDetailsModel(tx: tx, now: now)),
      );
    }

    return TxTable(
      rows: opens.keys.toList(),
      onOpen: (row) => opens[row]!(),
      onCopyTxid: (row) => copyToClipboard(row.txid),
      onExplore: (row) => explorerAction(context, txid: row.txid),
    );
  }
}
