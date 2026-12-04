import 'dart:async';

import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/send_pane_parts.dart';
import 'package:frostsnap/desktop/send_recipient.dart';
import 'package:frostsnap/desktop/task_pane.dart';
import 'package:frostsnap/desktop/wallet_views.dart';
import 'package:frostsnap/device_selector.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart' show OutPoint;
import 'package:frostsnap/src/rust/api/send.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/signing.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_send.dart';

/// Send on the desktop: the send still waiting to be signed or broadcast,
/// as on phones, or else the Send pane over the wallet's view.
Future<void> openSendPane(
  BuildContext context,
  WalletContext walletCtx, {
  List<OutPoint>? coins,
}) {
  final views = HomeContext.of(context)!.walletViews;
  return showPickOutgoingTxDialog(
    context,
    walletCtx,
    coins: coins,
    startNewSend: () => views.open(walletCtx.keyId, SendTask(coins: coins)),
  );
}

/// Send in the wallet's content area: the phone's Send sheet laid out as one
/// desktop form. It edits the same Rust form, plans the same way, and ends in
/// the same signing flow, whose device prompts stay modal.
class DesktopSendPane extends StatefulWidget {
  final WalletContext walletCtx;
  final SendTask task;

  /// Where the task is kept, which the pane ends when it goes.
  final WalletViews views;

  const DesktopSendPane({
    super.key,
    required this.walletCtx,
    required this.task,
    required this.views,
  });

  @override
  State<DesktopSendPane> createState() => _DesktopSendPaneState();
}

class _DesktopSendPaneState extends State<DesktopSendPane> {
  WalletContext get walletCtx => widget.walletCtx;

  void _close() => widget.views.close(walletCtx.keyId);

  late final BuildTxState state;
  late final SignerSelection selection;
  late final RecipientDraft recipient;
  final _subscriptions = <StreamSubscription<Object?>>[];

  /// The form as the wallet would pay it now, or null while it can't be
  /// planned. Rebuilt on every change, so the summary and Sign never act on
  /// an older form.
  SendPlan? plan;
  TryFinishTxError? planError;

  /// The inputs the devices were last told to hold nonces for.
  int? _noncesRequired;

  @override
  void initState() {
    super.initState();
    state = walletCtx.superWallet.buildTx(
      coord: coord,
      masterAppkey: walletCtx.masterAppkey,
    )!;
    if (widget.task.coins case final coins? when coins.isNotEmpty) {
      state.setSelectedCoins(outpoints: coins);
    }
    // One access structure for now, as on phones.
    final accessStructure = state.accessStructures().first;
    state.setAccessId(accessId: accessStructure.accessStructureId());
    selection = coord.signerSelection(accessStructure: accessStructure);
    if (state.confirmationEstimates() == null) _refreshEstimates();
    // The form pays its one recipient from the start, so Send Max works
    // before anything is typed.
    state.addRecipient();
    recipient = RecipientDraft(state)..addListener(_rebuild);
    _subscriptions.addAll([
      state.changes().watch().listen((_) => _changed()),
      // A sync can spend a chosen coin while the form is open.
      walletCtx.txStream.listen((_) => _changed()),
    ]);
    _replan();
  }

  Future<void> _refreshEstimates() async {
    try {
      await state.refreshConfirmationEstimates();
    } catch (_) {
      // The Fee row offers a custom rate while no estimate is to be had.
    }
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  void _changed() {
    if (mounted) setState(_replan);
  }

  void _replan() {
    try {
      final plan = state.tryFinish(maxInputs: selection.maxSignableInputs());
      this.plan = plan;
      planError = null;
      // Telling the selection redraws every device row, so it hears only of
      // a new requirement, not of each keystroke that plans the same inputs.
      if (plan.inputCount() != _noncesRequired) {
        _noncesRequired = plan.inputCount();
        selection.requireNonces(nonces: plan.inputCount());
      }
    } on TryFinishTxError catch (e) {
      plan = null;
      planError = e;
    }
  }

  @override
  void dispose() {
    // The pane goes without Cancel when the user picks another wallet, or
    // the wallet is deleted. Its form goes with it, so the task ends too,
    // rather than come back empty later. Not while the tree is being torn
    // down, which a change of the views would disturb.
    final views = widget.views;
    final keyId = walletCtx.keyId;
    final task = widget.task;
    scheduleMicrotask(() => views.end(keyId, task));
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
    recipient.dispose();
    state.dispose();
    super.dispose();
  }

  /// What the wallet calls the address the payment pays, when it is one of
  /// the wallet's own. Read from the address the form pays, so a `bitcoin:`
  /// link to one of them says so too.
  String? get _ownedLabel {
    final paid = state.recipient(recipient: 0)?.address;
    if (paid == null) return null;
    return walletCtx.superWallet.ownedAddressLabel(
      masterAppkey: walletCtx.masterAppkey,
      addressStr: paid.toString(),
    );
  }

  bool get _coinsGone =>
      state.selectedCoins() != null && state.selectedCoinsUnavailable();

  Future<void> _sign() async {
    // A wallet update can still be on its way here. Planning again reads the
    // wallet as it is now. A plan that differs from the one on screen waits
    // for the user to see it, and a plan of more inputs can leave a selected
    // device without the nonces to sign, so everything is checked again.
    final shown = this.plan;
    setState(_replan);
    final plan = this.plan;
    if (plan == null || !_canSign || !_samePlan(shown, plan)) return;
    if (_unfinishedSend) {
      showErrorSnackbar(
        context,
        'Finish or cancel the send you started first.',
      );
      return;
    }
    final UnsignedTx unsignedTx;
    try {
      unsignedTx = walletCtx.superWallet.commitSend(
        coord: coord,
        plan: plan,
        label: recipient.label.text.trim(),
      );
    } catch (e) {
      // A planned coin was spent or frozen since the plan was made.
      showErrorSnackbar(
        context,
        _coinsGone
            ? selectedCoinsGoneMessage
            : 'Wallet changed while building: $e',
      );
      setState(_replan);
      return;
    }
    await signCommittedSend(
      context,
      superWallet: walletCtx.superWallet,
      unsignedTx: unsignedTx,
      selection: selection,
      close: _close,
    );
  }

  /// Whether the form is one to sign: planned, as every field shows it, with
  /// a label, and with enough devices selected.
  bool get _canSign {
    if (plan == null || !recipient.amountShown || !recipient.hasLabel) {
      return false;
    }
    try {
      state.amount(recipient: 0, maxInputs: selection.maxSignableInputs());
    } on AmountError {
      return false;
    }
    return selection.remaining() == 0;
  }

  /// Whether two plans pay and cost the same, so committing one is committing
  /// what the summary showed.
  bool _samePlan(SendPlan? shown, SendPlan plan) =>
      shown != null &&
      shown.fee() == plan.fee() &&
      shown.inputTotal() == plan.inputTotal() &&
      shown.inputCount() == plan.inputCount() &&
      shown.changeValue() == plan.changeValue() &&
      shown.recipientValue(index: 0) == plan.recipientValue(index: 0);

  /// Whether a send of this wallet is still waiting to be signed or
  /// broadcast. A second one can't start over it, as on phones.
  bool get _unfinishedSend => coord
      .unbroadcastedTxs(
        sWallet: walletCtx.superWallet,
        masterAppkey: walletCtx.masterAppkey,
      )
      .isNotEmpty;

  /// Why Sign is off, when the fields don't already say so.
  String? get _blocked {
    if (plan == null) return _planProblem;
    if (!recipient.hasLabel) return 'Add a label to sign.';
    return null;
  }

  /// A refusal from planning that no field shows. An unfinished form is no
  /// refusal: its fields show what is missing.
  String? get _planProblem => switch (planError) {
    null ||
    TryFinishTxError.incompleteRecipientValues ||
    TryFinishTxError.amountBelowDust ||
    TryFinishTxError.missingFeerate => null,
    final error => planErrorText(
      error,
      chosen: state.selectedCoins(),
      maxInputs: selection.maxSignableInputs(),
    ),
  };

  @override
  Widget build(BuildContext context) {
    final frostKey = coord.getFrostKey(keyId: walletCtx.keyId);
    final blocked = _blocked;
    return TaskPane(
      title: 'Send',
      walletName: frostKey?.keyName() ?? '',
      onCancel: _close,
      status: blocked == null ? null : Text(blocked),
      actions: [
        SignerSelectionBuilder(
          selection: selection,
          builder: (context) => SignButton(
            remaining: selection.remaining(),
            onPressed: _canSign ? _sign : null,
          ),
        ),
      ],
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [
          PaymentCard(
            state: state,
            draft: recipient,
            maxInputs: selection.maxSignableInputs(),
            coinsGone: _coinsGone,
            ownedLabel: _ownedLabel,
          ),
          SpendingCard(
            state: state,
            selection: selection,
            onPickCoins: _pickCoins,
            onPickFee: _pickFee,
          ),
          SignersCard(selection: selection),
          SendSummary(plan: plan),
        ],
      ),
    );
  }

  Future<void> _pickCoins() async {
    await pickSendCoins(
      context,
      state: state,
      superWallet: walletCtx.superWallet,
      masterAppkey: walletCtx.masterAppkey,
    );
  }

  Future<void> _pickFee() => showFeeRatePicker(context, walletCtx, state);
}
