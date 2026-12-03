import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/label_field.dart';
import 'package:frostsnap/src/rust/api/labels.dart';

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
