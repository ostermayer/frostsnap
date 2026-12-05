import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/owned_address.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/labels_file.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_list_controller.dart';

/// A wallet's tables as CSV files, with Sparrow's columns in Sparrow's order where Sparrow
/// exports the same table. Amounts are in sats and dates in UTC, as Sparrow writes them.
enum CsvExport {
  transactions('transactions'),
  coins('coins'),
  addresses('addresses');

  /// Names the file and the dialogs.
  final String noun;

  const CsvExport(this.noun);
}

/// [header] and [rows] as RFC 4180 CSV: a field holding a comma, a quote or a line break is
/// quoted with its quotes doubled, and each line ends with CRLF.
String csvDocument(List<String> header, Iterable<List<String>> rows) =>
    [header, ...rows].map((row) => '${row.map(csvField).join(',')}\r\n').join();

String csvField(String field) {
  final quoted =
      field.contains(',') ||
      field.contains('"') ||
      field.contains('\n') ||
      field.contains('\r');
  return quoted ? '"${field.replaceAll('"', '""')}"' : field;
}

/// Text the user wrote, such as a label, as a spreadsheet should show it. One that starts
/// like a formula would run as one when the file is opened, so it gets a leading apostrophe,
/// which spreadsheets hide.
String csvText(String? text) {
  if (text == null) return '';
  // With the full-width forms some spreadsheets also read as formulas.
  const formulaStarts = [
    '=', '+', '-', '@', '\t', '\r', '\n', //
    '\uff1d', '\uff0b', '\uff0d', '\uff20',
  ];
  return formulaStarts.any(text.startsWith) ? "'$text" : text;
}

/// A Unix time as `yyyy-MM-dd HH:mm:ss` in UTC, or "Unconfirmed" without one.
String csvDate(int? unixSeconds) {
  if (unixSeconds == null) return 'Unconfirmed';
  final time = DateTime.fromMillisecondsSinceEpoch(
    unixSeconds * 1000,
    isUtc: true,
  );
  String two(int n) => n.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
}

/// The wallet's history, newest first, with the balance after each transaction as the
/// Transactions table shows it.
String transactionsCsv(
  TxState state,
  String? Function(Transaction tx) labelOf,
) {
  final txs = state.txs;
  final balances = runningBalances(txs, state.balance);
  return csvDocument(
    [
      'Date (UTC)',
      'Label',
      'Value (sats)',
      'Balance (sats)',
      'Fee (sats)',
      'Txid',
    ],
    [
      for (final (i, tx) in txs.indexed)
        [
          tx.confirmations == 0 ? 'Unconfirmed' : csvDate(tx.timestamp()),
          csvText(labelOf(tx)),
          '${tx.balanceDelta() ?? ''}',
          '${balances[i] ?? ''}',
          // Only a fee the wallet paid, as Sparrow writes it: a payment in shows no fee.
          tx.spendsOurs() ? '${tx.fee() ?? ''}' : '',
          tx.txid,
        ],
    ],
  );
}

/// The wallet's coins, frozen ones too, as Sparrow exports its UTXOs.
String coinsCsv(List<Coin> coins) => csvDocument(
  ['Date (UTC)', 'Output', 'Address', 'Label', 'Value (sats)'],
  [
    for (final coin in coins)
      [
        csvDate(coin.confirmationTime),
        '${coin.outpoint}',
        coin.address,
        csvText(coin.label),
        '${coin.value}',
      ],
  ],
);

/// The receive addresses, then the change addresses, as far as the Addresses table lists
/// them. Sparrow's four columns come first, and the counts the table shows follow them.
String addressesCsv(
  List<AddressRow> rows,
  String Function(AddressRow row) derivationOf,
) => csvDocument(
  [
    'Index',
    'Payment Address',
    'Derivation',
    'Label',
    'Transactions',
    'Balance (sats)',
  ],
  [
    for (final row in rows)
      [
        '${row.index}',
        row.address,
        derivationOf(row),
        csvText(row.label),
        '${row.txCount}',
        '${row.balance}',
      ],
  ],
);

/// The CSV of [what] for the wallet as it is now.
String walletCsv(WalletContext walletCtx, CsvExport what) {
  final superWallet = walletCtx.superWallet;
  final masterAppkey = walletCtx.masterAppkey;
  switch (what) {
    case CsvExport.transactions:
      return transactionsCsv(
        superWallet.txState(masterAppkey: masterAppkey),
        (tx) => txLabel(walletCtx, tx),
      );
    case CsvExport.coins:
      return coinsCsv(superWallet.listCoins(masterAppkey: masterAppkey));
    case CsvExport.addresses:
      List<AddressRow> rows(bool change) => superWallet.addressRows(
        coord: coord,
        masterAppkey: masterAppkey,
        change: change,
      );
      return addressesCsv(
        [...rows(false), ...rows(true)],
        (row) => derivationPathOf(
          walletCtx,
          address: row.address,
          index: row.index,
          change: row.isChange,
        ),
      );
  }
}

/// Warns what the file shows, then saves the wallet's [what] as CSV where the user picks.
Future<void> exportCsv(
  BuildContext context,
  WalletContext walletCtx,
  CsvExport what,
) async {
  // Capture before awaiting so async continuations never call HomeContext.of.
  final wallets = context
      .getInheritedWidgetOfExactType<HomeContext>()
      ?.walletListController;
  if (!await _confirmExport(context, what) || !context.mounted) return;
  final walletName = walletCtx.wallet.frostKey()?.keyName() ?? '';
  void showError(String message) {
    if (rootNavKey.currentState?.overlay != null) {
      showErrorSnackbar(context, message);
    }
  }

  try {
    // Read before the picker opens: the file holds the wallet as it was when the user asked.
    final csv = walletCsv(walletCtx, what);
    final path = await FilePicker.platform.saveFile(
      dialogTitle: 'Export ${what.noun} as CSV',
      fileName: walletFileName(walletName, '${what.noun}.csv'),
    );
    if (path == null) return;
    if (!context.mounted && rootNavKey.currentState?.overlay == null) return;
    // A desktop picker leaves the app usable. As with labels, nothing is written once the
    // user has moved to another wallet.
    if (_selectedWallet(wallets) != walletCtx.keyId) {
      showError(
        'The wallet changed while the file was being picked, so nothing was saved.',
      );
      return;
    }
    await File(path).writeAsString(csv, flush: true);
  } catch (e) {
    showError('Exporting the ${what.noun} failed. $e');
    return;
  }
  if (rootNavKey.currentState?.overlay != null) {
    showMessageSnackbar(context, 'The ${what.noun} were saved as CSV.');
  }
}

/// The wallet selected in the sidebar.
KeyId? _selectedWallet(WalletListController? wallets) =>
    switch (wallets?.selected) {
      WalletItemKey item => item.frostKey.keyId(),
      _ => null,
    };

Future<bool> _confirmExport(BuildContext context, CsvExport what) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Export ${what.noun} as CSV'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Text(
            'The file isn\'t encrypted. Anyone who opens it can see this '
            'wallet\'s ${what.noun} and their labels.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Save'),
          ),
        ],
      ),
    ) ??
    false;
