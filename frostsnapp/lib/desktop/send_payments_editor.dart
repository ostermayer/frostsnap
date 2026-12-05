import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/desktop/send_payment.dart';
import 'package:frostsnap/desktop/send_recipient.dart';
import 'package:frostsnap/desktop/send_table.dart';
import 'package:frostsnap/desktop/send_table_import.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/wallet_send_controllers.dart';

/// The send's payments, as cards or as a table, under the tools that add
/// them: Add payment, Import CSV, Paste rows, and the unit amounts are typed
/// and imported in.
class PaymentsEditor extends StatefulWidget {
  final BuildTxState state;
  final PaymentDrafts payments;
  final int maxInputs;
  final bool coinsGone;

  /// What the wallet calls a payment's address, when it is one of its own.
  final String? Function(RecipientDraft draft) ownedLabel;

  /// Whether the payments start as a table rather than as cards.
  final bool table;

  const PaymentsEditor({
    super.key,
    required this.state,
    required this.payments,
    required this.maxInputs,
    required this.coinsGone,
    required this.ownedLabel,
    this.table = false,
  });

  @override
  State<PaymentsEditor> createState() => _PaymentsEditorState();
}

class _PaymentsEditorState extends State<PaymentsEditor> {
  late var _table = widget.table;
  var _unit = AmountUnit.satoshi;

  BuildTxState get state => widget.state;
  PaymentDrafts get payments => widget.payments;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        _toolbar(),
        if (_table)
          Actions(actions: {PasteTextIntent: _paste}, child: _grid())
        else
          ..._cards(),
      ],
    );
  }

  /// Add a payment, with focus in its address once the field is there.
  void _add() {
    if (!payments.canAdd) return;
    final draft = payments.add()..amount.unit = _unit;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) draft.addressFocus.requestFocus();
    });
  }

  /// Amounts in `unit` everywhere: typed into every payment and read from
  /// tables.
  void _setUnit(AmountUnit unit) {
    setState(() => _unit = unit);
    for (final draft in payments.all) {
      // Rewriting the field in the new unit passes its amount on again,
      // which would take Send Max off the payment.
      final sendMax = state.isSendMax(recipient: draft.index);
      draft.amount.unit = unit;
      if (sendMax) state.setSendMax(recipient: draft.index);
    }
  }

  Future<void> _import() => importPaymentsFile(
    context,
    state: state,
    payments: payments,
    unit: _unit,
  );

  Future<void> _pasteRows() =>
      pastePaymentRows(context, state: state, payments: payments, unit: _unit);

  late final _paste = _PasteRowsAction(_takeRows);

  /// Takes rows copied from a spreadsheet as payments, and says whether it
  /// took any. Anything else is the field's to paste.
  Future<bool> _takeRows() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text == null || !mounted || !looksLikeRows(text)) return false;
    await addPaymentsTable(
      context,
      state: state,
      payments: payments,
      table: utf8.encode(text),
      unit: _unit,
      source: TableSource.paste,
    );
    return true;
  }

  Widget _toolbar() => Wrap(
    alignment: WrapAlignment.spaceBetween,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: 8,
    runSpacing: 8,
    children: [
      Wrap(
        spacing: 4,
        children: [
          TextButton.icon(
            onPressed: payments.canAdd ? _add : null,
            icon: const Icon(Icons.add_rounded),
            label: const Text('Add payment'),
          ),
          TextButton.icon(
            onPressed: _import,
            icon: const Icon(Icons.upload_file_rounded),
            label: const Text('Import CSV…'),
          ),
          TextButton.icon(
            onPressed: _pasteRows,
            icon: const Icon(Icons.content_paste_rounded),
            label: const Text('Paste rows'),
          ),
        ],
      ),
      Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          SegmentedButton<AmountUnit>(
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
            segments: const [
              ButtonSegment(value: AmountUnit.satoshi, label: Text('sat')),
              ButtonSegment(value: AmountUnit.bitcoin, label: Text('BTC')),
            ],
            selected: {_unit},
            onSelectionChanged: (units) => _setUnit(units.single),
          ),
          SegmentedButton<bool>(
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
            segments: const [
              ButtonSegment(value: false, label: Text('Cards')),
              ButtonSegment(value: true, label: Text('Table')),
            ],
            selected: {_table},
            onSelectionChanged: (choice) =>
                setState(() => _table = choice.single),
          ),
        ],
      ),
    ],
  );

  Widget _grid() => PaymentGrid(
    state: state,
    payments: payments,
    maxInputs: widget.maxInputs,
    coinsGone: widget.coinsGone,
    onAdd: _add,
  );

  List<Widget> _cards() => [
    for (final draft in payments.all)
      PaymentCard(
        key: ObjectKey(draft),
        state: state,
        draft: draft,
        payments: payments.length,
        maxInputs: widget.maxInputs,
        coinsGone: widget.coinsGone,
        ownedLabel: widget.ownedLabel(draft),
        // The first payment's address has focus as the pane opens.
        autofocus: draft.index == 0,
        onToggleSendMax: () => payments.toggleSendMax(draft),
        onRemove: payments.length == 1 ? null : () => payments.remove(draft),
      ),
  ];
}

/// Paste over the table, from the key or from the Edit menu. Both reach a text
/// field's own paste, and this overrides it, so whichever gets the key on
/// macOS pastes rows. Rows copied from a spreadsheet become payments, and
/// anything else goes into the field with focus, as paste does anywhere else.
class _PasteRowsAction extends Action<PasteTextIntent> {
  final Future<bool> Function() takeRows;

  _PasteRowsAction(this.takeRows);

  @override
  Object? invoke(PasteTextIntent intent) {
    final fieldPaste = callingAction;
    final focus = FocusManager.instance.primaryFocus;
    final field = focus?.context;
    takeRows().then((took) {
      // The field pastes only while it is still there and still has focus.
      // Its focus can pass to a new field as the view changes, while the
      // field that asked goes.
      if (took || focus == null || field == null || !field.mounted) return;
      if (focus.hasPrimaryFocus && focus.context == field) {
        fieldPaste?.invoke(intent);
      }
    });
    return null;
  }
}
