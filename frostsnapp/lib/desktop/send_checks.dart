import 'package:frostsnap/desktop/send_recipient.dart';
import 'package:frostsnap/src/rust/api/send.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/wallet_send.dart';

/// What the Send pane checks before Sign: whether the form is one to sign,
/// why not when no field says, and whether a plan is the one on screen.
class SendChecks {
  final BuildTxState state;
  final SignerSelection selection;
  final PaymentDrafts payments;

  const SendChecks({
    required this.state,
    required this.selection,
    required this.payments,
  });

  /// Whether the form is one to sign: planned, as every field shows it, each
  /// payment labelled and paying an address of its own, and enough devices
  /// selected.
  bool canSign(SendPlan? plan) =>
      plan != null &&
      payments.labelled &&
      !payments.paysAnAddressTwice &&
      payments.all.every(_paymentShown) &&
      selection.remaining() == 0;

  /// Whether the form pays `draft` as its fields show it, an amount the
  /// wallet accepts.
  bool _paymentShown(RecipientDraft draft) {
    if (!draft.amountShown) return false;
    try {
      state.amount(
        recipient: draft.index,
        maxInputs: selection.maxSignableInputs(),
      );
      return true;
    } on AmountError {
      return false;
    }
  }

  /// Whether two plans pay and cost the same, so committing one is committing
  /// what the summary showed.
  bool samePlan(SendPlan? shown, SendPlan plan) =>
      shown != null &&
      shown.fee() == plan.fee() &&
      shown.inputTotal() == plan.inputTotal() &&
      shown.inputCount() == plan.inputCount() &&
      shown.changeValue() == plan.changeValue() &&
      payments.all.every(
        (draft) =>
            shown.recipientValue(index: draft.index) ==
            plan.recipientValue(index: draft.index),
      );

  /// Why Sign is off, when the fields don't already say so.
  String? blocked(SendPlan? plan, TryFinishTxError? planError) {
    if (payments.paysAnAddressTwice) return 'Two payments pay one address.';
    if (plan == null) return _planProblem(planError);
    if (!payments.labelled) {
      return payments.length == 1
          ? 'Add a label to sign.'
          : 'Every payment needs a label.';
    }
    return null;
  }

  /// A refusal from planning that no field shows. An unfinished form is no
  /// refusal: its fields show what is missing.
  String? _planProblem(TryFinishTxError? planError) => switch (planError) {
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
}
