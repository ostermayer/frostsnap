import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/send_recipient.dart';
import 'package:frostsnap/label_field.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_send.dart';
import 'package:frostsnap/wallet_send_controllers.dart';

/// How wide the amount column is: a full amount in bitcoin and its unit.
const _amountWidth = 210.0;

/// The payments as a table, one line each, the way Send to Many shows them: a spreadsheet of
/// address, label and amount. Tab moves along a line, and Enter in the last amount starts a new
/// line.
class PaymentGrid extends StatelessWidget {
  final BuildTxState state;
  final PaymentDrafts payments;
  final int maxInputs;
  final bool coinsGone;

  /// Adds a line after the last, with focus in its address.
  final VoidCallback onAdd;

  /// Removes a line from the table.
  final ValueChanged<RecipientDraft> onRemove;

  /// Switches the unit across the send when a cell's own unit button is pressed.
  final VoidCallback onToggleUnit;

  const PaymentGrid({
    super.key,
    required this.state,
    required this.payments,
    required this.maxInputs,
    required this.coinsGone,
    required this.onAdd,
    required this.onRemove,
    required this.onToggleUnit,
  });

  @override
  Widget build(BuildContext context) {
    final drafts = payments.all;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _GridHeader(),
            for (final draft in drafts)
              _GridRow(
                key: ObjectKey(draft),
                state: state,
                draft: draft,
                maxInputs: maxInputs,
                coinsGone: coinsGone,
                onToggleSendMax: () => payments.toggleSendMax(draft),
                onToggleUnit: onToggleUnit,
                onRemove: drafts.length == 1 ? null : () => onRemove(draft),
                onAmountDone: draft == drafts.last && payments.canAdd
                    ? onAdd
                    : null,
              ),
          ],
        ),
      ),
    );
  }
}

class _GridHeader extends StatelessWidget {
  const _GridHeader();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.labelMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    Widget title(String text) => Text(text, style: style);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
      child: Row(
        spacing: 8,
        children: [
          SizedBox(width: 28, child: title('#')),
          Expanded(flex: 5, child: title('Pay to')),
          Expanded(flex: 3, child: title('Label')),
          SizedBox(width: _amountWidth, child: title('Amount')),
          // Send Max and remove.
          const SizedBox(width: 2 * 40),
        ],
      ),
    );
  }
}

class _GridRow extends StatelessWidget {
  final BuildTxState state;
  final RecipientDraft draft;
  final int maxInputs;
  final bool coinsGone;
  final VoidCallback onToggleSendMax;
  final VoidCallback onToggleUnit;
  final VoidCallback? onRemove;

  /// What Enter in the amount does, on the last line.
  final VoidCallback? onAmountDone;

  const _GridRow({
    super.key,
    required this.state,
    required this.draft,
    required this.maxInputs,
    required this.coinsGone,
    required this.onToggleSendMax,
    required this.onToggleUnit,
    required this.onRemove,
    required this.onAmountDone,
  });

  @override
  Widget build(BuildContext context) {
    final number = draft.index + 1;
    final isSendMax = state.isSendMax(recipient: draft.index);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          SizedBox(
            width: 28,
            child: Padding(
              padding: const EdgeInsets.only(top: 10, left: 4),
              child: Text('$number'),
            ),
          ),
          Expanded(flex: 5, child: _address()),
          Expanded(
            flex: 3,
            child: LabelField(controller: draft.label, dense: true),
          ),
          SizedBox(width: _amountWidth, child: _amount(isSendMax)),
          IconButton(
            onPressed: onToggleSendMax,
            isSelected: isSendMax,
            icon: const Icon(Icons.vertical_align_top_rounded),
            tooltip: 'Send Max for payment $number',
          ),
          IconButton(
            onPressed: onRemove,
            icon: const Icon(Icons.close_rounded),
            tooltip: 'Remove payment $number',
          ),
        ],
      ),
    );
  }

  Widget _address() {
    final duplicateOf = state.addressPaidBefore(recipient: draft.index);
    return TextField(
      controller: draft.address,
      focusNode: draft.addressFocus,
      // Send to Many opens with focus in the first address, so the paste
      // key takes rows straight away.
      autofocus: draft.index == 0,
      onSubmitted: (_) => draft.checkAddress(),
      style: TextStyle(fontFamily: monospaceTextStyle.fontFamily),
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      smartQuotesType: SmartQuotesType.disabled,
      smartDashesType: SmartDashesType.disabled,
      decoration: InputDecoration(
        isDense: true,
        hintText: 'Address',
        errorMaxLines: 2,
        errorText:
            draft.addressError ??
            switch (duplicateOf) {
              final earlier? =>
                'Payment ${earlier + 1} pays this address already.',
              null => null,
            },
        border: const OutlineInputBorder(),
      ),
    );
  }

  Widget _amount(bool isSendMax) {
    int? amount;
    Widget? error;
    try {
      amount = state.amount(recipient: draft.index, maxInputs: maxInputs);
    } on AmountError catch (e) {
      error = amountErrorText(
        e,
        coinsChosen: state.selectedCoins() != null,
        display: (sats) => switch (draft.amount.unit) {
          AmountUnit.satoshi => Text('$sats sat'),
          AmountUnit.bitcoin => SatoshiText(
            value: sats,
            hideLeadingWhitespace: true,
          ),
        },
      );
    }
    if (coinsGone) error = const Text(selectedCoinsGoneMessage);
    final decoration = InputDecoration(
      isDense: true,
      hintText: 'Amount',
      error: error,
      errorMaxLines: 3,
      border: const OutlineInputBorder(),
    );
    if (isSendMax) {
      return InputDecorator(
        decoration: decoration,
        child: SatoshiText(
          value: amount,
          align: TextAlign.start,
          hideLeadingWhitespace: true,
        ),
      );
    }
    return AmountInput(
      model: draft.amount,
      autofocus: false,
      decoration: decoration,
      onToggleUnit: onToggleUnit,
      onSubmitted: (_) => onAmountDone?.call(),
    );
  }
}
