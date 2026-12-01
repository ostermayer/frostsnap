import 'package:flutter/material.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_send_controllers.dart';

/// The send flow's amount step: the amount field, Send Max, and Done.
///
/// Done and the keyboard's submit both continue only through [_confirm],
/// which checks the form and the field as they are at that moment.
class SendAmountCard extends StatelessWidget {
  final BuildTxState form;
  final AmountInputController amount;

  /// Continues to the next step.
  final VoidCallback onConfirm;

  const SendAmountCard({
    super.key,
    required this.form,
    required this.amount,
    required this.onConfirm,
  });

  /// Whether the amount step may continue, read from [form] and [amount]
  /// now rather than at the last build.
  bool get _isConfirmable {
    int? formAmount;
    try {
      formAmount = form.amount(recipient: 0);
    } on AmountError {
      formAmount = null;
    }
    return canConfirmAmount(
      formAmount: formAmount,
      isSendMax: form.isSendMax(recipient: 0),
      fieldError: amount.error,
    );
  }

  void _confirm() {
    if (_isConfirmable) onConfirm();
  }

  Widget _amountDisplay(int sats) => switch (amount.unit) {
    AmountUnit.satoshi => Text('$sats sat'),
    AmountUnit.bitcoin => SatoshiText(value: sats, hideLeadingWhitespace: true),
  };

  // The form reports only its own changes; a field error that leaves the
  // form's amount as it was must still turn Done off.
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: amount,
    builder: (context, _) => _card(context),
  );

  Widget _card(BuildContext context) {
    final theme = Theme.of(context);
    final availableAmount = form.availableAmount(recipient: 0);
    final isSendMax = form.isSendMax(recipient: 0);

    Widget? amountErr;
    try {
      form.amount(recipient: 0);
    } on AmountError catch (e) {
      amountErr = switch (e) {
        AmountError_UnspecifiedFeerate() => Text('No feerate set.'),
        AmountError_UnspecifiedAmount() => null,
        AmountError_NoAmountAvailable() => Text('No balance available.'),
        AmountError_TargetExceedsAvailable(:final target, :final available) =>
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Exceeds max by '),
              _amountDisplay(target - available),
            ],
          ),
        AmountError_UnspecifiedAddress() => Text('No recipient address.'),
        AmountError_AmountBelowDust(:final minNonDust) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Minimum amount is '),
            _amountDisplay(minNonDust.toInt()),
          ],
        ),
      };
    }

    return Card.outlined(
      color: theme.colorScheme.surfaceContainerHigh,
      shape: cardShape(context),
      margin: EdgeInsets.all(0.0),
      child: Padding(
        padding: EdgeInsets.all(12.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12.0,
          children: [
            if (!isSendMax)
              AmountInput(
                model: amount,
                onSubmitted: (_) => _confirm(),
                decoration: InputDecoration(
                  filled: false,
                  errorMaxLines: 2,
                  hintText: 'Amount',
                  error: amountErr,
                ),
              ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                TextButton.icon(
                  onPressed: (availableAmount ?? 0) == 0
                      ? null
                      : () => form.toggleSendMax(
                          recipient: 0,
                          // The amount kept through a parse error is not on
                          // screen, so it must not come back as the amount.
                          fallbackAmount: amount.error == null
                              ? amount.amount
                              : null,
                        ),
                  label: Row(
                    spacing: 4.0,
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('Send Max'),
                      SatoshiText(value: availableAmount),
                    ],
                  ),
                  icon: Icon(
                    isSendMax ? Icons.check_box : Icons.check_box_outline_blank,
                  ),
                ),
                IconButton.filled(
                  onPressed: _isConfirmable ? _confirm : null,
                  icon: Icon(Icons.done),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
