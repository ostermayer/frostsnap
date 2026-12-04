import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/send_recipient.dart';
import 'package:frostsnap/device_selector.dart';
import 'package:frostsnap/label_field.dart';
import 'package:frostsnap/nonce_limit_warning.dart';
import 'package:frostsnap/src/rust/api/send.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_send.dart';
import 'package:frostsnap/wallet_send_controllers.dart';
import 'package:frostsnap/wallet_send_feerate_picker.dart';

/// A titled card of the Send pane.
class SendSection extends StatelessWidget {
  final String title;
  final List<Widget> children;

  const SendSection({super.key, required this.title, required this.children});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Semantics(
              header: true,
              child: Text(title, style: theme.textTheme.titleMedium),
            ),
            ...children,
          ],
        ),
      ),
    );
  }
}

/// Who gets paid, what the payment is called, and how much it pays.
class PaymentCard extends StatelessWidget {
  final BuildTxState state;
  final RecipientDraft draft;
  final int maxInputs;
  final bool coinsGone;
  final String? ownedLabel;

  const PaymentCard({
    super.key,
    required this.state,
    required this.draft,
    required this.maxInputs,
    required this.coinsGone,
    this.ownedLabel,
  });

  @override
  Widget build(BuildContext context) {
    return SendSection(
      title: 'Payment',
      children: [
        RecipientAddressField(
          draft: draft,
          autofocus: true,
          ownedLabel: ownedLabel,
        ),
        LabelField(controller: draft.label),
        AmountRow(
          state: state,
          draft: draft,
          maxInputs: maxInputs,
          coinsGone: coinsGone,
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

  const AmountRow({
    super.key,
    required this.state,
    required this.draft,
    required this.maxInputs,
    required this.coinsGone,
  });

  Widget _display(int sats) => switch (draft.amount.unit) {
    AmountUnit.satoshi => Text('$sats sat'),
    AmountUnit.bitcoin => SatoshiText(value: sats, hideLeadingWhitespace: true),
  };

  @override
  Widget build(BuildContext context) {
    final isSendMax = state.isSendMax(recipient: 0);
    final chosen = state.selectedCoins();
    int? amount;
    Widget? error;
    try {
      amount = state.amount(recipient: 0, maxInputs: maxInputs);
    } on AmountError catch (e) {
      error = amountErrorText(
        e,
        coinsChosen: chosen != null,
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
                ),
        ),
        SendMaxButton(
          state: state,
          draft: draft,
          maxInputs: maxInputs,
          coinsGone: coinsGone,
        ),
      ],
    );
  }
}

/// Send Max with what it would pay, and the nonce limit's warning when the
/// devices can sign less than the balance.
class SendMaxButton extends StatelessWidget {
  final BuildTxState state;
  final RecipientDraft draft;
  final int maxInputs;
  final bool coinsGone;

  const SendMaxButton({
    super.key,
    required this.state,
    required this.draft,
    required this.maxInputs,
    required this.coinsGone,
  });

  @override
  Widget build(BuildContext context) {
    final isSendMax = state.isSendMax(recipient: 0);
    final available = state.availableAmount(recipient: 0, maxInputs: maxInputs);
    final balance = state.availableAmountIgnoringNonces(recipient: 0) ?? 0;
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
            onPressed: (available ?? 0) == 0 && !isSendMax
                ? null
                : () => state.toggleSendMax(
                    recipient: 0,
                    fallbackAmount: draft.amount.amount,
                  ),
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
                  ? (state.availableAmountIfUnfrozen(recipient: 0) ?? balance) -
                        balance
                  : null,
              chosenCoins: chosen,
            ),
        ],
      ),
    );
  }
}

/// Which coins pay, and the fee rate.
class SpendingCard extends StatelessWidget {
  final BuildTxState state;
  final SignerSelection selection;
  final VoidCallback onPickCoins;
  final VoidCallback onPickFee;

  const SpendingCard({
    super.key,
    required this.state,
    required this.selection,
    required this.onPickCoins,
    required this.onPickFee,
  });

  @override
  Widget build(BuildContext context) {
    final feerate = state.feerate();
    final blocks = state.confirmationBlocksOfFeerate();
    return SendSection(
      title: 'Spending',
      children: [
        CoinsRow(
          selectedCount: state.selectedCoins()?.length,
          onTap: onPickCoins,
        ),
        ListTile(
          onTap: onPickFee,
          leading: const Icon(Icons.speed_rounded),
          title: const Text('Fee rate'),
          subtitle: Text(
            feerate == null
                ? 'Choose a fee rate.'
                : '${feerate.toStringAsFixed(1)} sat/vB',
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              if (blocks != null) Text('Confirms in ~${blocks * 10} min'),
              const Icon(Icons.chevron_right_rounded),
            ],
          ),
        ),
      ],
    );
  }
}

/// Opens the phone's fee rate picker over the form.
Future<void> showFeeRatePicker(
  BuildContext context,
  WalletContext walletCtx,
  BuildTxState state,
) => showDialog<ConfirmationTarget>(
  context: context,
  builder: (context) => BackdropFilter(
    filter: blurFilter,
    child: FeeRatePickerDialog(walletContext: walletCtx, state: state),
  ),
);

/// The devices that will sign.
class SignersCard extends StatelessWidget {
  final SignerSelection selection;

  const SignersCard({super.key, required this.selection});

  @override
  Widget build(BuildContext context) {
    return Card.outlined(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: DeviceSelectorList(
        selection: selection,
        title: 'Signers',
        trailing: '${selection.threshold()} required',
      ),
    );
  }
}

/// What the send pays and costs, as planned. Empty until the form plans.
class SendSummary extends StatelessWidget {
  final SendPlan? plan;

  const SendSummary({super.key, required this.plan});

  @override
  Widget build(BuildContext context) {
    final plan = this.plan;
    if (plan == null) return const SizedBox.shrink();
    final pays = plan.inputTotal() - plan.fee() - (plan.changeValue() ?? 0);
    return SendSection(
      title: 'Summary',
      children: [
        _SummaryRow(label: 'Pays', value: pays),
        _SummaryRow(label: 'Fee', value: plan.fee()),
        _SummaryRow(label: 'Total', value: pays + plan.fee(), strong: true),
      ],
    );
  }
}

class _SummaryRow extends StatelessWidget {
  final String label;
  final int value;
  final bool strong;

  const _SummaryRow({
    required this.label,
    required this.value,
    this.strong = false,
  });

  @override
  Widget build(BuildContext context) {
    final style = strong
        ? Theme.of(context).textTheme.titleMedium
        : Theme.of(context).textTheme.bodyLarge;
    return Row(
      children: [
        Expanded(child: Text(label, style: style)),
        SatoshiText(value: value, style: style),
      ],
    );
  }
}

/// Sign, or how many more devices to select first.
class SignButton extends StatelessWidget {
  final int remaining;
  final VoidCallback? onPressed;

  const SignButton({super.key, required this.remaining, this.onPressed});

  @override
  Widget build(BuildContext context) {
    return FilledButton(
      onPressed: remaining == 0 ? onPressed : null,
      child: Text(
        remaining > 0 ? 'Select $remaining more' : 'Sign transaction',
      ),
    );
  }
}
