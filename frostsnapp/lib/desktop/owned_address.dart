import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/copy_feedback.dart';
import 'package:frostsnap/label_field.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/labels.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/wallet_receive.dart';

/// Copy `address`, one of the wallet's own at `index` on its keychain, for someone to pay. It
/// goes through the same Label gate as Copy in Receive. An address with a label is marked handed
/// out first, and reaches the clipboard only once the wallet has written the mark, so the wallet
/// never offers the address again. An address without a label opens in Receive instead, where
/// Copy waits for a label. Returns whether the address was copied.
Future<bool> copyOwnedAddress(
  BuildContext context,
  WalletContext walletCtx, {
  required String address,
  required int index,
  required bool change,
}) async {
  if (!context.mounted) return false;
  final label = walletCtx.superWallet.label(
    masterAppkey: walletCtx.masterAppkey,
    r: LabelRefFfi.addr(address),
  );
  if (!hasVisibleText(label ?? '')) {
    showOwnedAddressInReceive(
      context,
      walletCtx,
      address: address,
      index: index,
      change: change,
    );
    return false;
  }
  final marked = await markHandedOut(
    context,
    walletCtx.wallet,
    index: index,
    receive: !change,
  );
  // The page can go while the wallet writes, as when the user picks another wallet, and then
  // nothing is copied.
  if (!marked || !context.mounted) return false;
  return copyToClipboard(address);
}

/// Open `address`, one of the wallet's own at `index` on its keychain, in the receive sheet,
/// where Copy, QR Code and Verify Address wait for its label. With `verify`, straight into
/// checking it on a device once it has a label.
void showOwnedAddressInReceive(
  BuildContext context,
  WalletContext walletCtx, {
  required String address,
  required int index,
  required bool change,
  bool verify = false,
}) {
  final info = change
      ? _changeAddressInfo(walletCtx, address)
      : walletCtx.wallet.getAddressInfo(index);
  if (info == null) return;
  showAddressInReceive(context, walletCtx, info, verify: verify);
}

/// The derivation path of `address`, one of the wallet's own at `index` on its keychain, from the
/// wallet's key, as Receive shows it: "0/0/1/7" for change address 7. Empty when the wallet
/// doesn't know the address.
String derivationPathOf(
  WalletContext walletCtx, {
  required String address,
  required int index,
  required bool change,
}) {
  final info = change
      ? _changeAddressInfo(walletCtx, address)
      : walletCtx.wallet.getAddressInfo(index);
  return info?.derivationPath.join('/') ?? '';
}

/// Receive derives a receive address from its index alone. A change address is looked up by its
/// script instead.
AddressInfo? _changeAddressInfo(WalletContext walletCtx, String address) {
  final parsed = Address.fromString(s: address, network: walletCtx.network);
  if (parsed == null) return null;
  return walletCtx.superWallet.ownedAddressInfo(
    masterAppkey: walletCtx.masterAppkey,
    address: parsed,
  );
}

/// Label one of the wallet's addresses, or change its label. Receive asks for an address label
/// before handing the address out, so the label can change but never go.
Future<void> editAddressLabel(
  BuildContext context,
  WalletContext walletCtx,
  String address,
) {
  final ref = LabelRefFfi.addr(address);
  return editLabel(
    context,
    title: 'Address',
    current: walletCtx.superWallet.label(
      masterAppkey: walletCtx.masterAppkey,
      r: ref,
    ),
    required: true,
    save: (label) => walletCtx.superWallet.setLabel(
      masterAppkey: walletCtx.masterAppkey,
      r: ref,
      label: label,
    ),
  );
}
