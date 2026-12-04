import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/label_field.dart';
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
  final address = TextEditingController();
  final label = TextEditingController();
  final addressFocus = FocusNode();
  final AmountInputController amount;

  String? _addressError;
  String _lastAddress = '';

  /// Whether the user has left or submitted the address field. A half-typed address is no error
  /// while the user is still typing.
  bool _addressChecked = false;

  RecipientDraft(this.state) : amount = AmountInputController(state: state) {
    address.addListener(_onAddressEdited);
    label.addListener(notifyListeners);
    // A unit change rewrites the errors, and a parse error holds Sign back.
    amount.addListener(notifyListeners);
    addressFocus.addListener(() {
      if (!addressFocus.hasFocus) checkAddress();
    });
  }

  /// The address's error, once the user is done typing one.
  String? get addressError =>
      _addressChecked && address.text.trim().isNotEmpty ? _addressError : null;

  /// Whether the field holds an address the form pays.
  bool get hasAddress =>
      address.text.trim().isNotEmpty && _addressError == null;

  bool get hasLabel => hasVisibleText(label.text);

  /// Whether the amount field shows the amount the form pays. After text that doesn't parse,
  /// the field keeps the last amount that did, so the form would pay an amount the field no
  /// longer shows. Under Send Max the field is hidden and the form pays the max.
  bool get amountShown => state.isSendMax(recipient: 0) || amount.error == null;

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
      final uriAmount = state.setAddressText(recipient: 0, text: address.text);
      _addressError = null;
      if (uriAmount != null) {
        amount.amount = uriAmount;
        // The field passes an amount on only when its text changes. The same
        // amount after Send Max would leave the form on Send Max.
        state.setAmount(recipient: 0, amount: uriAmount);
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

/// The address field, with Paste at its end.
class RecipientAddressField extends StatelessWidget {
  final RecipientDraft draft;
  final bool autofocus;

  /// What the wallet calls the address, when it is one of the wallet's own.
  final String? ownedLabel;

  const RecipientAddressField({
    super.key,
    required this.draft,
    this.autofocus = false,
    this.ownedLabel,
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
        errorText: draft.addressError,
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
