import 'dart:async';

import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/copy_feedback.dart';
import 'package:frostsnap/desktop/receive_check.dart';
import 'package:frostsnap/desktop/receive_parts.dart';
import 'package:frostsnap/desktop/task_pane.dart';
import 'package:frostsnap/desktop/wallet_views.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/label_field.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/labels.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_list_controller.dart';
import 'package:frostsnap/wallet_receive.dart';

/// Receive on the desktop, after the offer to finish the wallet's backup,
/// as on phones: the Receive pane over the wallet's view.
Future<void> openReceivePane(
  BuildContext context,
  WalletContext walletCtx,
) async {
  if (!await readyToReceive(context, walletCtx)) return;
  if (!context.mounted) return;
  // Context sits above WalletHome, so the selected wallet or open task can
  // change while the backup prompt waits.
  final home = HomeContext.of(context);
  if (home == null) return;
  final selected = home.walletListController.selected;
  if (selected is! WalletItemKey ||
      selected.frostKey.keyId() != walletCtx.keyId) {
    return;
  }
  if (home.walletViews.taskOf(walletCtx.keyId) != null) return;
  showReceivePane(context, walletCtx);
}

/// The Receive pane on the receive address `index`, or on the next one when
/// null. With `verify`, the device check starts as it opens. An index the
/// wallet can't derive opens nothing, rather than another address that
/// nobody asked to hand out.
void showReceivePane(
  BuildContext context,
  WalletContext walletCtx, {
  int? index,
  bool verify = false,
}) {
  if (index != null && walletCtx.wallet.getAddressInfo(index) == null) return;
  HomeContext.of(context)!.walletViews.open(
    walletCtx.keyId,
    ReceiveTask(index: index, verify: verify),
  );
}

/// Receive in the wallet's content area: one address, its label, its QR
/// code and where it sits in the wallet, with Copy, Verify on device and
/// Next address. An address goes out only with a label, as on phones: Copy,
/// the QR code and the device check each save the label and mark the
/// address handed out first.
class DesktopReceivePane extends StatefulWidget {
  final WalletContext walletCtx;
  final ReceiveTask task;
  final WalletViews views;

  const DesktopReceivePane({
    super.key,
    required this.walletCtx,
    required this.task,
    required this.views,
  });

  @override
  State<DesktopReceivePane> createState() => _DesktopReceivePaneState();
}

class _DesktopReceivePaneState extends State<DesktopReceivePane> {
  WalletContext get walletCtx => widget.walletCtx;
  Wallet get wallet => walletCtx.wallet;

  late AddressInfo _address;
  final _label = TextEditingController();
  String? _savedLabel;
  late final StreamSubscription<TxState> _txSub;
  List<Transaction> _txs = const [];

  /// Whether this pane handed the address out, after which its QR code shows.
  var _handedOut = false;
  DeviceAddressCheck? _check;

  /// Whether the task asked for an address the wallet can't derive. The pane
  /// shows nothing, not even for the frame before it closes.
  var _missing = false;

  /// Whether a hand-out is being written. The actions wait for it, so two
  /// can't overlap and nothing moves the pane to another address under it.
  var _busy = false;

  /// Whether the user told the device check the payer has the right address.
  var _checked = false;

  @override
  void initState() {
    super.initState();
    final index = widget.task.index;
    final asked = index == null ? null : wallet.getAddressInfo(index);
    _address = asked ?? wallet.nextAddress();
    // An address the wallet can't derive was asked for. Another one is no
    // stand-in, so the pane closes rather than offer one.
    _missing = index != null && asked == null;
    if (_missing) scheduleMicrotask(_close);
    _loadLabel();
    _label.addListener(() => setState(() {}));
    _txSub = walletCtx.txStream.listen((state) {
      if (!mounted) return;
      setState(() {
        _txs = state.txs;
        _address = wallet.getAddressInfo(_address.index) ?? _address;
        final current = wallet.superWallet.label(
          masterAppkey: wallet.masterAppkey,
          r: _labelRef,
        );
        if (current != _savedLabel) {
          final unedited = _label.text.trim() == (_savedLabel ?? '');
          _savedLabel = current;
          if (unedited) _label.text = current ?? '';
        }
      });
    });
    if (widget.task.verify && !_missing) {
      // After the first frame: checking pushes the device prompt.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _verify();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Subscribe on mount so pushing another route over the pane notifies this
    // state. A check waiting for a device holds the coordinator protocol open
    // without a modal route of its own, so another dialog would collide with
    // the protocol or cancel the coordinator behind this pane's back.
    final isCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final check = _check;
    if (!isCurrent && check != null && !check.isPromptShowing) {
      check.cancel();
      _check = null;
    }
  }

  @override
  void dispose() {
    // The pane goes without Cancel when the user picks another wallet, or
    // the wallet is deleted, and the task goes with it.
    final views = widget.views;
    final keyId = walletCtx.keyId;
    final task = widget.task;
    scheduleMicrotask(() => views.end(keyId, task));
    _check?.cancel();
    _txSub.cancel();
    _label.dispose();
    super.dispose();
  }

  void _close() => widget.views.close(walletCtx.keyId);

  LabelRefFfi get _labelRef => LabelRefFfi.addr(_address.address.toString());

  /// Show the label the wallet keeps on the address. A label typed for
  /// another address and never saved went with that address.
  void _loadLabel() {
    _savedLabel = wallet.superWallet.label(
      masterAppkey: wallet.masterAppkey,
      r: _labelRef,
    );
    _label.text = _savedLabel ?? '';
  }

  bool get _hasLabel => hasVisibleText(_label.text);

  /// Whether the field holds the non-empty label saved in the wallet.
  bool get _labelSaved => _hasLabel && _label.text.trim() == _savedLabel;

  /// Whether the pane still shows `address`.
  bool _isShowing(AddressInfo address) => _address.index == address.index;

  /// Runs `action` with the actions held back until it ends.
  Future<void> _exclusively(Future<void> Function() action) async {
    if (_busy || _check != null) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Save the label and mark `address` handed out, waiting until both are
  /// written. Only then may it be copied, shown as a QR code or checked on a
  /// device, so an address handed out is never offered again, even after a
  /// crash. False when either write failed, after saying why, or when the
  /// pane no longer shows the address.
  Future<bool> _handOut(AddressInfo address) async {
    if (!mounted || !_isShowing(address) || !_hasLabel || !_saveLabel()) {
      return false;
    }
    final marked = await markHandedOut(
      context,
      wallet,
      index: address.index,
      receive: true,
    );
    if (!marked || !mounted || !_isShowing(address)) return false;
    setState(() {
      _address = wallet.getAddressInfo(address.index) ?? address;
      _handedOut = true;
    });
    return true;
  }

  bool _saveLabel() {
    final label = _label.text.trim();
    if (label == _savedLabel) return true;
    try {
      wallet.superWallet.setLabel(
        masterAppkey: wallet.masterAppkey,
        r: _labelRef,
        label: label,
      );
      _savedLabel = label;
      return true;
    } catch (e) {
      showErrorSnackbar(
        context,
        'Saving the label failed. ${displayExceptionMessage(e)}',
      );
      return false;
    }
  }

  /// Copy the address, then check it on a device, as after Copy on phones.
  /// The check is of the address copied, never one shown since.
  Future<void> _copy() => _exclusively(() async {
    final address = _address;
    if (!await _handOut(address)) return;
    final copied = await copyToClipboard(address.address.toString());
    if (copied && mounted && _isShowing(address)) _startCheck(address);
  });

  Future<void> _showQr() => _exclusively(() => _handOut(_address));

  /// Show the address on the wallet's devices for the user to check.
  Future<void> _verify() => _exclusively(() async {
    final address = _address;
    if (await _handOut(address) && mounted && _isShowing(address)) {
      _startCheck(address);
    }
  });

  void _startCheck(AddressInfo address) {
    // Another modal route can open while a hand-out or clipboard write runs.
    if (ModalRoute.of(context)?.isCurrent == false) return;
    late final DeviceAddressCheck check;
    check = DeviceAddressCheck(
      context,
      wallet: wallet,
      address: address,
      onEnded: (confirmed) {
        // A check the user skipped ended already.
        if (!mounted || !identical(_check, check)) return;
        setState(() {
          _check = null;
          _checked = confirmed;
        });
      },
    );
    setState(() {
      _checked = false;
      _check = check;
    });
  }

  /// Stops the device check: with no device plugged in, nothing else would.
  void _skipCheck() {
    _check?.cancel();
    setState(() => _check = null);
  }

  /// The address Next address moves to: the next one the wallet hasn't handed
  /// out, past the one showing, or one step further while still inside the
  /// wallet's gap limit, or null beyond that limit or what the wallet derives.
  AddressInfo? get _nextAddress {
    final next = wallet.nextAddress();
    if (next.index > _address.index) return next;
    final candidate = _address.index + 1;
    if (candidate - next.index >= wallet.superWallet.addressGapLimit()) {
      return null;
    }
    return wallet.getAddressInfo(candidate);
  }

  /// Move to the next address the wallet hasn't handed out.
  void _next() {
    final address = _nextAddress;
    if (address == null) return;
    setState(() {
      _address = address;
      _handedOut = false;
      _checked = false;
      _loadLabel();
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_missing) return const SizedBox.shrink();
    final frostKey = coord.getFrostKey(keyId: walletCtx.keyId);
    final checking = _check != null;
    final busy = _busy || checking;
    return TaskPane(
      title: 'Receive',
      walletName: frostKey?.keyName() ?? '',
      onCancel: _close,
      status: switch ((checking, _hasLabel)) {
        (true, _) => const Text(
          'Plug in a device to verify the address on a device screen.',
        ),
        (false, false) => const Text(
          'Copy, the QR code and Verify on device wait for a label.',
        ),
        (false, true) => null,
      },
      actions: [
        if (checking)
          TextButton(onPressed: _skipCheck, child: const Text('Skip')),
        OutlinedButton(
          onPressed: busy || _nextAddress == null ? null : _next,
          child: const Text('Next address'),
        ),
        OutlinedButton(
          onPressed: busy || !_hasLabel ? null : _verify,
          child: const Text('Verify on device'),
        ),
        FilledButton.icon(
          onPressed: busy || !_hasLabel ? null : _copy,
          icon: const Icon(Icons.copy_rounded),
          label: const Text('Copy'),
        ),
      ],
      body: ReceiveLayout(
        address: _address,
        lastUsed: lastPaidAt(_txs, _address),
        checked: _checked,
        label: LabelField(controller: _label, autofocus: true),
        qr: ReceiveQr(
          address: _address,
          shown: _handedOut && _labelSaved,
          onShow: busy || !_hasLabel ? null : _showQr,
        ),
      ),
    );
  }
}
