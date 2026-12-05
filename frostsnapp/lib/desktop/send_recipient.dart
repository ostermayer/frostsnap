import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/label_field.dart';
import 'package:frostsnap/src/rust/api/payments_table.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_send_controllers.dart';

/// One payment as the desktop Send form edits it. The Rust form holds what the payment is, and
/// checks it. This holds the text the user types, and when the address's error shows.
///
/// The address goes to the Rust form on every edit. Text that names no address clears the
/// payment's address there, so the form never pays an address its field no longer shows.
class RecipientDraft extends ChangeNotifier {
  final BuildTxState state;
  int _index;
  final address = TextEditingController();
  final label = TextEditingController();
  final addressFocus = FocusNode();
  final AmountInputController amount;

  String? _addressError;
  String _lastAddress = '';

  /// Whether the user has left or submitted the address field. A half-typed address is no error
  /// while the user is still typing.
  bool _addressChecked = false;

  /// The draft of the form's recipient `index`.
  RecipientDraft(this.state, {int index = 0})
    : _index = index,
      amount = AmountInputController(state: state, recipient: index) {
    address.addListener(_onAddressEdited);
    label.addListener(notifyListeners);
    // A unit change rewrites the errors, and a parse error holds Sign back.
    amount.addListener(notifyListeners);
    addressFocus.addListener(() {
      if (!addressFocus.hasFocus) checkAddress();
    });
  }

  /// Which of the form's recipients this is. It moves when an earlier one is removed.
  int get index => _index;
  set index(int index) {
    _index = index;
    amount.recipient = index;
  }

  /// The amount the field shows, back in the Rust form. Send max moving to another recipient
  /// leaves this one with no amount there, while its field still shows the one typed.
  void reapplyAmount() {
    final typed = amount.amount;
    if (typed == null || state.isSendMax(recipient: index)) return;
    if (state.recipient(recipient: index)?.amount == null) {
      state.setAmount(recipient: index, amount: typed);
    }
  }

  /// The address's error, once the user is done typing one.
  String? get addressError =>
      _addressChecked && address.text.trim().isNotEmpty ? _addressError : null;

  /// Whether the field holds an address the form pays.
  bool get hasAddress =>
      address.text.trim().isNotEmpty && _addressError == null;

  bool get hasLabel => hasVisibleText(label.text);

  /// Whether the user has put nothing into this payment yet. Amount text that doesn't parse
  /// is still something the user typed.
  bool get isBlank =>
      address.text.trim().isEmpty &&
      (amount.textEditingController as TextEditingController).text
          .trim()
          .isEmpty &&
      label.text.trim().isEmpty &&
      !state.isSendMax(recipient: index);

  /// Fill the payment in from a line of a table the wallet checked.
  void fill({
    required String address,
    required int sats,
    required String label,
  }) {
    this.address.text = address;
    _addressChecked = true;
    amount.amount = sats;
    // The field passes an amount on only when its text changes.
    state.setAmount(recipient: index, amount: sats);
    this.label.text = label;
  }

  /// Whether the amount field shows the amount the form pays. After text that doesn't parse,
  /// the field keeps the last amount that did, so the form would pay an amount the field no
  /// longer shows. Under Send Max the field is hidden and the form pays the max.
  bool get amountShown =>
      state.isSendMax(recipient: index) || amount.error == null;

  /// Show the address's error, if it has one.
  void checkAddress() {
    if (_addressChecked) return;
    _addressChecked = true;
    notifyListeners();
  }

  /// Put pasted text in the address field, checked straight away: nobody types after a paste.
  void pasteAddress(String text) {
    address.text = text.trim();
    _addressChecked = true;
    notifyListeners();
  }

  void _onAddressEdited() {
    // A move of the cursor notifies too.
    if (address.text == _lastAddress) return;
    _lastAddress = address.text;
    _addressChecked = false;
    try {
      final uriAmount = state.setAddressText(
        recipient: index,
        text: address.text,
      );
      _addressError = null;
      if (uriAmount != null) {
        amount.amount = uriAmount;
        // The field passes an amount on only when its text changes. The same
        // amount after Send Max would leave the form on Send Max.
        state.setAmount(recipient: index, amount: uriAmount);
      }
    } on String catch (error) {
      _addressError = error;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    address.dispose();
    label.dispose();
    addressFocus.dispose();
    amount.dispose();
    super.dispose();
  }
}

/// The payments of a send, in the order the user sees them, kept in step
/// with the Rust form's recipients: the draft at each place edits the
/// recipient at the same place.
class PaymentDrafts extends ChangeNotifier {
  final BuildTxState state;
  final List<RecipientDraft> _drafts = [];

  /// A send of one payment. The Rust form holds its recipient from the
  /// start, so Send Max works before anything is typed.
  PaymentDrafts(this.state) {
    _drafts.add(_draft(state.addRecipient()));
  }

  RecipientDraft _draft(int index) =>
      RecipientDraft(state, index: index)..addListener(notifyListeners);

  List<RecipientDraft> get all => List.unmodifiable(_drafts);
  int get length => _drafts.length;

  /// Whether one more payment fits in a send.
  bool get canAdd => _drafts.length < maxPayments();

  /// How many payments stay when a table's payments take the place of the
  /// blank ones. The wallet counts them against the most a send makes.
  int get kept => _drafts.where((draft) => !draft.isBlank).length;

  /// Add the payments a table holds, in place of payments left blank, so
  /// importing into a new send leaves no empty payment behind. Every one
  /// shows its amount in `unit`, the unit the table was read in.
  void addFromTable(List<TablePayment> table, {required AmountUnit unit}) {
    for (final blank in _drafts.where((d) => d.isBlank).toList()) {
      if (_drafts.length > 1) remove(blank);
    }
    for (final payment in table) {
      final reuse = _drafts.length == 1 && _drafts.single.isBlank;
      // The wallet checked the count. This only keeps the form whole if
      // that ever slips.
      if (!reuse && !canAdd) return;
      final draft = reuse ? _drafts.single : add();
      draft.amount.unit = unit;
      draft.fill(
        address: payment.address,
        sats: payment.amount,
        label: payment.label,
      );
    }
  }

  /// Add an empty payment at the end.
  RecipientDraft add() {
    final draft = _draft(state.addRecipient());
    _drafts.add(draft);
    notifyListeners();
    return draft;
  }

  /// Remove `draft`, unless it is the only payment. The ones after it move
  /// up a place, in the Rust form and here alike.
  void remove(RecipientDraft draft) {
    // Found by itself rather than by its index, so a second remove of the
    // same payment, before the page redraws, takes nothing else with it.
    final index = _drafts.indexOf(draft);
    if (_drafts.length == 1 || index < 0) return;
    state.removeRecipient(recipient: index);
    _drafts.removeAt(index);
    for (var i = index; i < _drafts.length; i++) {
      _drafts[i].index = i;
    }
    draft.dispose();
    notifyListeners();
  }

  /// Turn Send Max on or off for `draft`. Send Max moves rather than
  /// spreads, and the payment it moves from takes its typed amount back.
  void toggleSendMax(RecipientDraft draft) {
    state.toggleSendMax(
      recipient: draft.index,
      fallbackAmount: draft.amount.amount,
    );
    for (final other in _drafts) {
      if (other != draft) other.reapplyAmount();
    }
  }

  /// Each payment's label, as typed, in order.
  List<String> get labels => [
    for (final draft in _drafts) draft.label.text.trim(),
  ];

  bool get labelled => _drafts.every((draft) => draft.hasLabel);

  /// Whether two payments pay one address.
  bool get paysAnAddressTwice => _drafts.any(
    (draft) => state.addressPaidBefore(recipient: draft.index) != null,
  );

  @override
  void dispose() {
    for (final draft in _drafts) {
      draft.dispose();
    }
    super.dispose();
  }
}

/// The address field, with Paste at its end.
class RecipientAddressField extends StatelessWidget {
  final RecipientDraft draft;
  final bool autofocus;

  /// What the wallet calls the address, when it is one of the wallet's own.
  final String? ownedLabel;

  /// The earlier payment that pays this address already, counted from 1.
  final int? duplicateOf;

  const RecipientAddressField({
    super.key,
    required this.draft,
    this.autofocus = false,
    this.ownedLabel,
    this.duplicateOf,
  });

  /// The field's context, checked after the clipboard answers: the pane can close while it
  /// reads.
  Future<void> _paste(BuildContext context) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && context.mounted) draft.pasteAddress(text);
  }

  @override
  Widget build(BuildContext context) {
    final ownedLabel = this.ownedLabel;
    return TextField(
      controller: draft.address,
      focusNode: draft.addressFocus,
      autofocus: autofocus,
      onSubmitted: (_) => draft.checkAddress(),
      style: TextStyle(fontFamily: monospaceTextStyle.fontFamily),
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      smartQuotesType: SmartQuotesType.disabled,
      smartDashesType: SmartDashesType.disabled,
      decoration: InputDecoration(
        labelText: 'Pay to',
        hintText: 'Address or bitcoin: link',
        errorText:
            draft.addressError ??
            switch (duplicateOf) {
              final payment? => 'Payment $payment pays this address already.',
              null => null,
            },
        errorMaxLines: 2,
        helperText: ownedLabel == null ? null : 'To self: $ownedLabel',
        border: const OutlineInputBorder(),
        suffixIcon: TextButton.icon(
          onPressed: () => _paste(context),
          icon: const Icon(Icons.paste),
          label: const Text('Paste'),
        ),
      ),
    );
  }
}
