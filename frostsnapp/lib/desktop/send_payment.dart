import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/send_pane_parts.dart';
import 'package:frostsnap/desktop/send_recipient.dart';
import 'package:frostsnap/label_field.dart';
import 'package:frostsnap/nonce_limit_warning.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_send.dart';
import 'package:frostsnap/wallet_send_controllers.dart';

/// Who one payment pays, what it is called, and how much it pays.
class PaymentCard extends StatelessWidget {
  final BuildTxState state;
  final RecipientDraft draft;

  /// How many payments the send makes. With one, the card needs no number.
  final int payments;
  final int maxInputs;
  final bool coinsGone;
  final String? ownedLabel;
  final bool autofocus;

  /// Removes the payment, when the send has others.
  final VoidCallback? onRemove;

  /// Turns Send Max on or off for this payment.
  final VoidCallback onToggleSendMax;

  /// Switches the unit across the send when the field's own unit button is pressed.
  final VoidCallback? onToggleUnit;

  const PaymentCard({
    super.key,
    required this.state,
    required this.draft,
    required this.payments,
    required this.maxInputs,
    required this.coinsGone,
    required this.onToggleSendMax,
    this.onToggleUnit,
    this.ownedLabel,
    this.autofocus = false,
    this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final number = draft.index + 1;
    final onRemove = this.onRemove;
    return SendSection(
      title: payments > 1 ? 'Payment $number' : 'Payment',
      trailing: onRemove == null
          ? null
          : IconButton(
              onPressed: onRemove,
              icon: const Icon(Icons.close_rounded),
              tooltip: 'Remove payment $number',
            ),
      children: [
        RecipientAddressField(
          draft: draft,
          autofocus: autofocus,
          ownedLabel: ownedLabel,
          duplicateOf: switch (state.addressPaidBefore(
            recipient: draft.index,
          )) {
            final earlier? => earlier + 1,
            null => null,
          },
        ),
        LabelField(controller: draft.label),
        AmountRow(
          state: state,
          draft: draft,
          maxInputs: maxInputs,
          coinsGone: coinsGone,
          onToggleSendMax: onToggleSendMax,
          onToggleUnit: onToggleUnit,
        ),
      ],
    );
  }
}

/// The amount field, or the amount Send Max pays, beside the Send Max switch.
/// Its errors are the phone's, word for word.
class AmountRow extends StatelessWidget {
  final BuildTxState state;
  final RecipientDraft draft;
  final int maxInputs;
  final bool coinsGone;
  final VoidCallback onToggleSendMax;
  final VoidCallback? onToggleUnit;

  const AmountRow({
    super.key,
    required this.state,
    required this.draft,
    required this.maxInputs,
    required this.coinsGone,
    required this.onToggleSendMax,
    this.onToggleUnit,
  });

  Widget _display(int sats) => switch (draft.amount.unit) {
    AmountUnit.satoshi => Text('$sats sat'),
    AmountUnit.bitcoin => SatoshiText(value: sats, hideLeadingWhitespace: true),
  };

  @override
  Widget build(BuildContext context) {
    final recipient = draft.index;
    final isSendMax = state.isSendMax(recipient: recipient);
    int? amount;
    Widget? error;
    try {
      amount = state.amount(recipient: recipient, maxInputs: maxInputs);
    } on AmountError catch (e) {
      error = amountErrorText(
        e,
        coinsChosen: state.selectedCoins() != null,
        display: _display,
      );
    }
    if (coinsGone) error = const Text(selectedCoinsGoneMessage);
    final decoration = InputDecoration(
      labelText: 'Amount',
      error: error,
      errorMaxLines: 2,
      border: const OutlineInputBorder(),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 12,
      children: [
        Expanded(
          child: isSendMax
              ? InputDecorator(
                  decoration: decoration,
                  child: SatoshiText(
                    value: amount,
                    align: TextAlign.start,
                    hideLeadingWhitespace: true,
                  ),
                )
              : AmountInput(
                  model: draft.amount,
                  autofocus: false,
                  decoration: decoration,
                  onToggleUnit: onToggleUnit,
                ),
        ),
        SendMaxButton(
          state: state,
          recipient: recipient,
          maxInputs: maxInputs,
          coinsGone: coinsGone,
          onToggle: onToggleSendMax,
        ),
      ],
    );
  }
}

/// Send Max with what it would pay, and the nonce limit's warning when the
/// devices can sign less than the balance.
class SendMaxButton extends StatelessWidget {
  final BuildTxState state;
  final int recipient;
  final int maxInputs;
  final bool coinsGone;
  final VoidCallback onToggle;

  const SendMaxButton({
    super.key,
    required this.state,
    required this.recipient,
    required this.maxInputs,
    required this.coinsGone,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final isSendMax = state.isSendMax(recipient: recipient);
    final available = state.availableAmount(
      recipient: recipient,
      maxInputs: maxInputs,
    );
    final balance =
        state.availableAmountIgnoringNonces(recipient: recipient) ?? 0;
    final chosen = state.selectedCoins()?.length;
    final showNonceLimit = !coinsGone && (available ?? 0) < balance;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton.icon(
            // Turning it off stays possible even when nothing is left to
            // send, or the amount field would stay hidden behind it.
            onPressed: (available ?? 0) == 0 && !isSendMax ? null : onToggle,
            icon: Icon(
              isSendMax ? Icons.check_box : Icons.check_box_outline_blank,
            ),
            label: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4,
              children: [
                const Text('Send Max'),
                SatoshiText(value: available),
              ],
            ),
          ),
          if (showNonceLimit)
            NonceLimitWarning(
              action: NonceLimitedAction.send,
              maxInputs: maxInputs,
              spendable: available ?? 0,
              total: balance,
              frozen: chosen == null
                  ? (state.availableAmountIfUnfrozen(recipient: recipient) ??
                            balance) -
                        balance
                  : null,
              chosenCoins: chosen,
            ),
        ],
      ),
    );
  }
}
