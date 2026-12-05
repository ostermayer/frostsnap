import 'dart:async';

import 'package:flutter/material.dart';
import 'package:frostsnap/device_action_fullscreen_dialog.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_receive.dart';

/// A receive address shown on the wallet's devices for the user to check
/// against the one they gave the payer: the phone's Verify Address, run
/// from the desktop Receive pane. The device prompt is the phone's, modal
/// over everything, with the same words and buttons.
class DeviceAddressCheck {
  late final StreamSubscription<VerifyAddressProtocolState> _protocol;
  late final FullscreenActionDialogController<void> _prompt;
  var _confirmed = false;
  var _ended = false;

  /// Starts showing `address` on the devices of `wallet`. `onEnded` hears
  /// whether the user said the payer has the right address.
  DeviceAddressCheck(
    BuildContext context, {
    required Wallet wallet,
    required AddressInfo address,
    required void Function(bool confirmed) onEnded,
  }) {
    final devices = wallet
        .frostKey()!
        .accessStructures()
        .expand((access) => access.devices())
        .toSet();
    _prompt = FullscreenActionDialogController(
      context: context,
      devices: devices,
      title: 'Verify address on device',
      body: (context) => verifyAddressPromptBody(context, address),
      actionButtons: [
        OutlinedButton(
          onPressed: () => _prompt.enabled = false,
          child: const Text('Cancel'),
        ),
        OutlinedButton(
          onPressed: () {
            _confirmed = true;
            _prompt.enabled = false;
          },
          child: const Text('Sender has correct address'),
        ),
      ],
      onDismissed: () {
        _end();
        onEnded(_confirmed);
      },
    );
    // Started last, once nothing above can fail, so no protocol runs without
    // a check to stop it.
    _protocol = coord
        .verifyAddress(keyId: wallet.keyId(), addressIndex: address.index)
        .listen((_) {});
  }

  /// Whether the device prompt route is open on screen.
  bool get isPromptShowing => _prompt.isShowing;

  /// Stops the check, as when the pane closes under it or the user skips it.
  void cancel() => _end();

  void _end() {
    if (_ended) return;
    _ended = true;
    coord.cancelProtocol();
    _protocol.cancel();
    // A prompt on screen closes its own route once the controller hides it,
    // so the controller is let go only after. Hiding it redraws the prompt,
    // which waits until the pane that ends the check is done tearing down.
    scheduleMicrotask(() {
      _prompt.enabled = false;
      unawaited(_prompt.awaitDismissed().then((_) => _prompt.dispose()));
    });
  }
}
