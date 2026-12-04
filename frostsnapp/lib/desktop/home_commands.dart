import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/app_commands.dart';
import 'package:frostsnap/desktop/csv_export.dart';
import 'package:frostsnap/desktop/wallet_views.dart';
import 'package:frostsnap/labels_file.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_list_controller.dart';
import 'package:frostsnap/wallet_more.dart';

/// The app commands on the home screen, each running the flow the mobile
/// layout opens for it. Wallet commands act on the selected wallet and are
/// unavailable without one.
AppCommands homeCommands(
  BuildContext context,
  WalletListController wallets, {
  required bool balanceHidden,
}) {
  final settings = SettingsContext.of(context)!.settings;
  final views = HomeContext.of(context)!.walletViews;
  final walletCtx = switch (wallets.selected) {
    WalletItemKey item => SuperWalletContext.of(
      context,
    )!.walletContext(item.frostKey.keyId()),
    _ => null,
  };

  // The view on screen is greyed out, as a command that would do nothing.
  VoidCallback? show(WalletView view) =>
      walletCtx == null || views.of(walletCtx.keyId) == view
      ? null
      : () => views.show(walletCtx.keyId, view);

  VoidCallback? csv(CsvExport what) =>
      walletCtx == null ? null : () => exportCsv(context, walletCtx, what);

  return AppCommands(
    // The drawer's "Create or restore" destination offers both.
    newWallet: () => wallets.selectedIndex = null,
    openSettings: () => openSettings(context),
    toggleHideBalance: () => toggleHideBalance(settings),
    balanceHidden: balanceHidden,
    showTransactions: show(WalletView.transactions),
    showCoins: show(WalletView.coins),
    showAddresses: show(WalletView.addresses),
    openPsbt: walletCtx == null ? null : () => showLoadPsbt(context, walletCtx),
    send: walletCtx == null
        ? null
        : () => showPickOutgoingTxDialog(context, walletCtx),
    receive: walletCtx == null ? null : () => showReceive(context, walletCtx),
    exportLabels: walletCtx == null
        ? null
        : () => exportLabels(context, walletCtx: walletCtx),
    importLabels: walletCtx == null
        ? null
        : () => importLabels(context, walletCtx: walletCtx),
    find: walletCtx == null
        ? null
        : () => views.searchOf(walletCtx.keyId).request(),
    exportTransactionsCsv: csv(CsvExport.transactions),
    exportCoinsCsv: csv(CsvExport.coins),
    exportAddressesCsv: csv(CsvExport.addresses),
  );
}
