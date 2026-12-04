import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/app_commands.dart';
import 'package:frostsnap/desktop/receive_pane.dart';
import 'package:frostsnap/desktop/send_pane.dart';
import 'package:frostsnap/desktop/wallet_views.dart';
import 'package:frostsnap/labels_file.dart';
import 'package:frostsnap/settings.dart';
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

  // Send is open already, and a second Send or a PSBT signed over it would
  // start a send beside the one being built.
  final sending =
      walletCtx != null && views.taskOf(walletCtx.keyId) is SendTask;

  // The view on screen is greyed out, as a command that would do nothing,
  // unless a task covers it: then the command ends the task.
  VoidCallback? show(WalletView view) =>
      walletCtx == null ||
          (views.of(walletCtx.keyId) == view &&
              views.taskOf(walletCtx.keyId) == null)
      ? null
      : () => views.show(walletCtx.keyId, view);

  return AppCommands(
    // The drawer's "Create or restore" destination offers both.
    newWallet: () => wallets.selectedIndex = null,
    openSettings: () => openSettings(context),
    toggleHideBalance: () => toggleHideBalance(settings),
    balanceHidden: balanceHidden,
    showTransactions: show(WalletView.transactions),
    showCoins: show(WalletView.coins),
    showAddresses: show(WalletView.addresses),
    openPsbt: walletCtx == null || sending
        ? null
        : () => showLoadPsbt(context, walletCtx),
    send: walletCtx == null || sending
        ? null
        : () => openSendPane(context, walletCtx),
    // Receive over an open Send would take its place and lose the form. Over
    // an open Receive it would only start again and drop a label being typed.
    // Send may still replace Receive, like Esc, since a label goes into the
    // wallet once the address is handed out and an address nobody has been
    // given loses nothing.
    receive:
        walletCtx == null ||
            sending ||
            views.taskOf(walletCtx.keyId) is ReceiveTask
        ? null
        : () => openReceivePane(context, walletCtx),
    exportLabels: walletCtx == null
        ? null
        : () => exportLabels(context, walletCtx: walletCtx),
    importLabels: walletCtx == null
        ? null
        : () => importLabels(context, walletCtx: walletCtx),
  );
}
