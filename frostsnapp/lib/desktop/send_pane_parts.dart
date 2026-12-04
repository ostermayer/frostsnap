import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/device_selector.dart';
import 'package:frostsnap/src/rust/api/send.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_send.dart';
import 'package:frostsnap/wallet_send_feerate_picker.dart';

/// A titled card of the Send pane.
class SendSection extends StatelessWidget {
  final String title;
  final List<Widget> children;

  /// At the end of the title's line, such as a button that removes the card.
  final Widget? trailing;

  const SendSection({
    super.key,
    required this.title,
    required this.children,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final trailing = this.trailing;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Row(
              children: [
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text(title, style: theme.textTheme.titleMedium),
                  ),
                ),
                ?trailing,
              ],
            ),
            ...children,
          ],
        ),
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

/// What the send pays and costs, as planned, and what the transaction will be
/// called. Empty until the form plans.
class SendSummary extends StatelessWidget {
  final SendPlan? plan;
  final int payments;

  /// The transaction's label, as the wallet will name it.
  final String label;

  const SendSummary({
    super.key,
    required this.plan,
    required this.payments,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    final plan = this.plan;
    if (plan == null) return const SizedBox.shrink();
    final pays = plan.inputTotal() - plan.fee() - (plan.changeValue() ?? 0);
    return SendSection(
      title: 'Summary',
      children: [
        if (payments > 1)
          Row(
            spacing: 16,
            children: [
              Text('Label', style: Theme.of(context).textTheme.bodyLarge),
              Expanded(
                child: Text(
                  label,
                  textAlign: TextAlign.end,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        _SummaryRow(
          label: payments > 1 ? 'Pays $payments payments' : 'Pays',
          value: pays,
        ),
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
