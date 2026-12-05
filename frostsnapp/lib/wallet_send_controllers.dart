import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/theme.dart';

const satoshisInOneBtc = 100000000;

class AddressInputController with ChangeNotifier {
  late final TextEditingController controller;
  late final BuildTxState state;

  String? _errorText;
  String? _lastSubmitted;

  AddressInputController(BuildTxState state) {
    controller = TextEditingController();
    controller.addListener(onTextEdit);
    this.state = state;
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  onTextEdit() {
    if (_lastSubmitted == controller.text) return;
    if (_errorText == null) return;
    _errorText = null;
    notifyListeners();
  }

  bool submit(int recipient) {
    // TODO: There is the URI thing we're not doing here.
    _lastSubmitted = controller.text;

    try {
      state.setRecipientWithUri(recipient: recipient, uri: controller.text);
    } on String catch (e) {
      _errorText = e;
      return false;
    }

    // We always notify listeners on submit (don't check for changes) for simplicity and safety.
    notifyListeners();
    return true;
  }

  String? get errorText => _errorText;
}

final defaultTextInputBorder = OutlineInputBorder(
  borderSide: BorderSide.none,
  borderRadius: BorderRadius.circular(8.0),
);

class AddressInput extends StatelessWidget {
  final AddressInputController controller;
  final InputDecoration? decoration;
  final bool autofocus;
  final Function(String)? onSubmitted;

  const AddressInput({
    super.key,
    required this.controller,
    this.decoration,
    this.autofocus = false,
    this.onSubmitted,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([controller, controller.controller]),
      builder: (context, _) {
        return TextField(
          controller: controller.controller,
          onSubmitted: onSubmitted,
          autofocus: autofocus,
          style: TextStyle(fontFamily: monospaceTextStyle.fontFamily),
          decoration: (decoration ?? InputDecoration()).copyWith(
            errorText: controller.errorText,
            suffixIcon: controller.controller.text.isEmpty
                ? null
                : IconButton(
                    onPressed: () => controller.controller.clear(),
                    icon: Icon(Icons.clear),
                  ),
          ),
          keyboardType: TextInputType.text,
          textCapitalization: TextCapitalization.none,
          autocorrect: false,
          enableIMEPersonalizedLearning: false,
          enableSuggestions: false,
          smartQuotesType: SmartQuotesType.disabled,
          smartDashesType: SmartDashesType.disabled,
          minLines: 1,
          maxLines: 4,
        );
      },
    );
  }
}

enum AmountUnit {
  satoshi(suffixText: ' sat', hintText: '0', hasDecimal: false),
  bitcoin(suffixText: ' \u20BF', hintText: '0.0', hasDecimal: true);

  const AmountUnit({
    required this.suffixText,
    required this.hintText,
    required this.hasDecimal,
  });

  final String suffixText;
  final String hintText;
  final bool hasDecimal;

  AmountDenomination get denomination => switch (this) {
    AmountUnit.satoshi => AmountDenomination.satoshi,
    AmountUnit.bitcoin => AmountDenomination.bitcoin,
  };

  TextInputFormatter get formatter {
    switch (this) {
      case AmountUnit.satoshi:
        return FilteringTextInputFormatter.digitsOnly;
      case AmountUnit.bitcoin:
        return FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d*$'));
    }
  }
}

class AmountInputController with ChangeNotifier {
  final BuildTxState state;

  /// Which of the form's recipients this amount is for. A form of several recipients moves it
  /// when an earlier one is removed.
  int recipient;

  AmountInputController({
    required BuildTxState state,
    this.recipient = 0,
    AmountUnit unit = AmountUnit.satoshi,
    int? amount,
    String? error,
  }) : _unit = unit,
       _amount = amount,
       _textError = error,
       this.state = state {
    _textEditingController = TextEditingController();
    _textEditingController.addListener(
      () => amountText = _textEditingController.text,
    );
  }

  @override
  void dispose() {
    _textEditingController.dispose();
    super.dispose();
  }

  late final TextEditingController _textEditingController;
  get textEditingController => _textEditingController;

  // The amount unit to use. Currently, bitcoin, satoshis are supported. Fiat support planned.
  AmountUnit _unit;
  AmountUnit get unit => _unit;
  set unit(AmountUnit value) {
    if (value == _unit) return;
    _unit = value;
    if (_textError != null) {
      // Keep the user's unparseable text and recheck the text in the new unit
      // instead of overwriting the field with an empty or prior amount.
      amountText = _textEditingController.text;
    } else {
      _textEditingController.text = amountText;
    }
    notifyListeners();
  }

  // Bitcoin amount in satoshis. The `null` value means user has not yet provided any input.
  int? _amount;
  int? get amount => _amount;
  set amount(int? v) {
    _amount = v;
    _textEditingController.text = amountText;
    notifyListeners();
  }

  // Error that can be set externally.
  String? _customError;
  set customError(String value) {
    if (value == _customError) return;
    _customError = value;
    notifyListeners();
  }

  // Error string for when user input is not a valid bitcoin/satoshi amount.
  String? _textError;
  // Error string for when amount specified surpasses available.
  String? _availableError;
  String? get error {
    if (_textEditingController.text.isEmpty) return null;
    if (_textError != null) return _textError;
    if (_availableError != null) return _availableError;
    if (_customError != null) return _customError;
    return null;
  }

  /// Switch to the next [unit].
  nextUnit() {
    unit = switch (_unit) {
      AmountUnit.satoshi => AmountUnit.bitcoin,
      AmountUnit.bitcoin => AmountUnit.satoshi,
    };
  }

  /// Amount as a text representation.
  String get amountText {
    if (_amount == null) return '';
    switch (_unit) {
      case AmountUnit.satoshi:
        return _amount.toString();
      case AmountUnit.bitcoin:
        return (_amount! / satoshisInOneBtc)
            .toStringAsFixed(8)
            // Remove trailing zeros and/or a trailing dot, but preserve significant digits
            .replaceAllMapped(
              RegExp(r'(\.[0-9]*?[1-9])0+$'),
              (match) => match.group(1)!,
            );
    }
  }

  /// Update state by applying an [text] from user input.
  set amountText(String text) {
    if (text.isEmpty) {
      _amount = null;
      _textError = null;
      _customError = null;
      state.clearAmount(recipient: recipient);
      notifyListeners();
      return;
    }

    int? newAmount;
    String? newError;

    try {
      newAmount = parseAmount(text: text, denomination: _unit.denomination);
      newError = null;
    } on ParseAmountError catch (e) {
      newAmount = null;
      newError = switch (e) {
        ParseAmountError.tooPrecise => 'Too many decimal places.',
        ParseAmountError.tooLarge => 'Amount is too large.',
        ParseAmountError.invalid => switch (_unit) {
          AmountUnit.satoshi => 'Invalid satoshi amount.',
          AmountUnit.bitcoin => 'Invalid bitcoin amount.',
        },
      };
    }

    _amount = newAmount;
    if (newAmount != null) {
      state.setAmount(recipient: recipient, amount: newAmount);
    } else {
      state.clearAmount(recipient: recipient);
    }

    var isChanged = newError != _textError;
    _textError = newError;
    _customError = null;
    if (isChanged) notifyListeners();
  }
}

class AmountInput extends StatelessWidget {
  final AmountInputController model;
  final void Function(String)? onSubmitted;
  final InputDecoration? decoration;

  /// On the phone's amount step the field is the step, so it takes focus. A form with other
  /// fields leaves focus where the user puts it.
  final bool autofocus;

  /// Runs when the field's own unit button is pressed. Defaults to toggling this field alone, as
  /// on phones.
  final VoidCallback? onToggleUnit;

  const AmountInput({
    super.key,
    required this.model,
    this.decoration,
    this.onSubmitted,
    this.autofocus = true,
    this.onToggleUnit,
  });

  void onUnitButtonPressed() => (onToggleUnit ?? model.nextUnit)();

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: model,
      builder: (context, child) => TextField(
        controller: model.textEditingController,
        style: TextStyle(fontFamily: monospaceTextStyle.fontFamily),
        decoration: (decoration ?? InputDecoration()).copyWith(
          error: model.error != null ? Text(model.error!) : null,
          suffixIcon: TextButton.icon(
            onPressed: onUnitButtonPressed,
            iconAlignment: IconAlignment.end,
            icon: Icon(
              Icons.swap_vert,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            label: Text(
              model.unit.suffixText.trim(),
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          // A form of outlined fields outlines this one too.
          border: decoration?.border ?? defaultTextInputBorder,
        ),
        keyboardType: TextInputType.numberWithOptions(
          signed: false,
          decimal: model.unit.hasDecimal,
        ),
        inputFormatters: [model.unit.formatter],
        autofocus: autofocus,
        onSubmitted: onSubmitted,
      ),
    );
  }
}
