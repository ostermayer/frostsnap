import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/desktop/send_recipient.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api/payments_table.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/wallet_send_controllers.dart';

/// Where a table of payments came from, which names it when something in it is wrong.
enum TableSource {
  file('Fix what is listed here, then import the file again.'),
  paste('Fix what is listed here, then paste the rows again.');

  final String fix;

  const TableSource(this.fix);
}

/// Adds the payments in `table`, a CSV file's bytes or rows pasted from a spreadsheet, to the
/// send. The wallet reads and checks every line. When any line is wrong, nothing is added, and a
/// dialog lists each problem by its line. Amounts are in `unit` unless the table's header names
/// a unit.
Future<void> addPaymentsTable(
  BuildContext context, {
  required BuildTxState state,
  required PaymentDrafts payments,
  required List<int> table,
  required AmountUnit unit,
  required TableSource source,
}) async {
  final read = state.readPaymentsTable(
    table: table,
    unit: unit.denomination,
    kept: payments.kept,
  );
  if (read.problems.isEmpty) {
    payments.addFromTable(read.payments, unit: unit);
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (context) =>
        _TableProblems(problems: read.problems, source: source),
  );
}

/// Asks for a CSV file of payments, one per line as an address, an amount and a label, and adds
/// them to the send through [addPaymentsTable].
Future<void> importPaymentsFile(
  BuildContext context, {
  required BuildTxState state,
  required PaymentDrafts payments,
  required AmountUnit unit,
}) async {
  final List<int> bytes;
  try {
    final picked = await FilePicker.platform.pickFiles(
      dialogTitle: 'Import payments',
      type: FileType.custom,
      allowedExtensions: const ['csv', 'tsv', 'txt'],
      withData: true,
    );
    final file = picked?.files.single;
    final path = file?.path;
    if (file == null || !context.mounted) return;
    if (file.bytes case final data?) {
      bytes = data;
    } else if (path != null) {
      bytes = await File(path).readAsBytes();
    } else {
      return;
    }
  } catch (e) {
    if (context.mounted)
      showErrorSnackbar(context, 'Opening the file failed. $e');
    return;
  }
  // The send can close while the file is picked, and then there's nothing to add the payments
  // to.
  if (!context.mounted) return;
  await addPaymentsTable(
    context,
    state: state,
    payments: payments,
    table: bytes,
    unit: unit,
    source: TableSource.file,
  );
}

/// Adds the rows on the clipboard, as a spreadsheet copies them, to the send through
/// [addPaymentsTable].
Future<void> pastePaymentRows(
  BuildContext context, {
  required BuildTxState state,
  required PaymentDrafts payments,
  required AmountUnit unit,
}) async {
  final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
  if (text == null || !context.mounted) return;
  await addPaymentsTable(
    context,
    state: state,
    payments: payments,
    table: utf8.encode(text),
    unit: unit,
    source: TableSource.paste,
  );
}

/// Whether clipboard text holds rows of a table rather than a single address: more than one
/// line, or columns.
bool looksLikeRows(String text) => text.trim().contains(RegExp('[\r\n\t]'));

class _TableProblems extends StatelessWidget {
  final List<TableProblem> problems;
  final TableSource source;

  const _TableProblems({required this.problems, required this.source});

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Nothing was imported'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              Text(source.fix),
              for (final problem in problems) Text(problem.message),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('OK'),
        ),
      ],
    );
  }
}
