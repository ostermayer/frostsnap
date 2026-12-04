import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/csv_export.dart';
import 'package:frostsnap/desktop/desktop_wallet_view.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';

import 'support/coin_fakes.dart' show FakeOutPoint;
import 'support/fake_home.dart' as home;
import 'support/fakes.dart';
import 'support/rust_lib.dart';

/// Saves where the test says, and notes the name the app suggested.
class _Picker extends FilePicker {
  final String? saveTo;
  String? suggested;

  /// What the user does while the picker is open.
  void Function()? meanwhile;

  _Picker(this.saveTo);

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    suggested = fileName;
    meanwhile?.call();
    return saveTo;
  }
}

/// The lines of [csv], each without its CRLF.
List<String> lines(String csv) {
  expect(csv, endsWith('\r\n'));
  return csv.substring(0, csv.length - 2).split('\r\n');
}

void main() {
  setUpAll(initRustLibForTests);

  group('a field', () {
    test('is quoted when it holds a comma, a quote or a line break', () {
      expect(csvField('Rent'), 'Rent');
      expect(csvField('Rent, May'), '"Rent, May"');
      expect(csvField('the "good" coin'), '"the ""good"" coin"');
      expect(csvField('two\nlines'), '"two\nlines"');
      expect(csvField('two\r\nlines'), '"two\r\nlines"');
      expect(csvField(''), '');
    });

    test('of user text never starts like a formula', () {
      for (final start in ['=', '+', '-', '@', '\t', '\r', '\n', '\uff1d']) {
        expect(csvText('${start}SUM(A1)'), "'${start}SUM(A1)");
      }
      expect(csvText('Rent'), 'Rent');
      expect(csvText(null), '');
    });
  });

  test('dates are UTC to the second, and unconfirmed says so', () {
    expect(csvDate(1700000000), '2023-11-14 22:13:20');
    expect(csvDate(null), 'Unconfirmed');
  });

  test(
    'transactions have Sparrow\'s columns, newest first, labels escaped',
    () {
      final csv = transactionsCsv(
        TxState(
          txs: [
            FakeTx('c', delta: -300, confirmations: 0, paidFee: 141),
            // A payment in: its fee was the sender's.
            FakeTx('b', delta: 1000, paidFee: 99),
            FakeTx('a', delta: 500, seconds: 1700000000),
          ],
          balance: 1200,
          untrustedPendingBalance: 0,
        ),
        (tx) => switch (tx.txid) {
          'c' => 'Rent, "May"\nand June',
          'a' => '=HYPERLINK("x")',
          _ => null,
        },
      );
      expect(lines(csv), [
        'Date (UTC),Label,Value (sats),Balance (sats),Fee (sats),Txid',
        'Unconfirmed,"Rent, ""May""\nand June",-300,1200,141,c',
        '2023-11-14 22:13:20,,1000,1500,,b',
        '2023-11-14 22:13:20,"\'=HYPERLINK(""x"")",500,500,,a',
      ]);
    },
  );

  test('coins have Sparrow\'s UTXO columns', () {
    final csv = coinsCsv([
      Coin(
        outpoint: FakeOutPoint('${'ab' * 32}:1'),
        value: 5000,
        address: 'bc1qaddress',
        isChange: false,
        derivationIndex: 3,
        confirmationHeight: null,
        confirmationTime: null,
        frozen: true,
        label: 'tip, jar',
      ),
    ]);
    expect(lines(csv), [
      'Date (UTC),Output,Address,Label,Value (sats)',
      'Unconfirmed,${'ab' * 32}:1,bc1qaddress,"tip, jar",5000',
    ]);
  });

  test('addresses lead with Sparrow\'s four columns', () {
    final csv = addressesCsv([
      const AddressRow(
        index: 7,
        address: 'bc1qchange',
        isChange: true,
        used: true,
        txCount: 2,
        balance: 900,
        isNext: false,
        label: 'from "Bob"',
      ),
    ], (row) => '0/0/1/${row.index}');
    expect(lines(csv), [
      'Index,Payment Address,Derivation,Label,Transactions,Balance (sats)',
      '7,bc1qchange,0/0/1/7,"from ""Bob""",2,900',
    ]);
  });

  testWidgets(
    'File > Export Coins as CSV warns, then saves the wallet\'s coins',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('csv'),
      ))!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final picker = _Picker('${dir.path}/out.csv');
      FilePicker.platform = picker;
      await tester.pumpWidget(
        home.fakeHome([
          home.FakeHomeWallet(
            'Savings',
            txState: const TxState(
              txs: [],
              balance: 0,
              untrustedPendingBalance: 0,
            ),
            coins: [
              Coin(
                outpoint: home.FakeOutPoint('${'cd' * 32}:0'),
                value: 7000,
                address: 'bc1qcoin',
                isChange: false,
                derivationIndex: 0,
                confirmationHeight: 100,
                confirmationTime: 1700000000,
                frozen: false,
                label: 'a, b',
              ),
            ],
          ),
        ], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      await tester.tap(find.text('File'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export Coins as CSV…'));
      await tester.pumpAndSettle();
      expect(find.text('Export coins as CSV'), findsOneWidget);
      expect(
        find.text(
          'The file isn\'t encrypted. Anyone who opens it can see this '
          'wallet\'s coins and their labels.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Save'));
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(picker.suggested, 'Savings-coins.csv');
      final saved = (await tester.runAsync(
        () => File('${dir.path}/out.csv').readAsString(),
      ))!;
      expect(lines(saved), [
        'Date (UTC),Output,Address,Label,Value (sats)',
        '2023-11-14 22:13:20,${'cd' * 32}:0,bc1qcoin,"a, b",7000',
      ]);
      expect(find.text('The coins were saved as CSV.'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'an export the user moved to another wallet during saves nothing',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('csv'),
      ))!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final picker = _Picker('${dir.path}/out.csv');
      FilePicker.platform = picker;
      const quiet = TxState(txs: [], balance: 0, untrustedPendingBalance: 0);
      await tester.pumpWidget(
        home.fakeHome([
          home.FakeHomeWallet('Savings', txState: quiet),
          home.FakeHomeWallet('Spending', txState: quiet),
        ], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final wallets = HomeContext.of(
        tester.element(find.byType(DesktopWalletView)),
      )!.walletListController;
      picker.meanwhile = () => wallets.selectedIndex = 1;
      await tester.tap(find.text('File'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export Coins as CSV…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'The wallet changed while the file was being picked, so nothing was saved.',
        ),
        findsOneWidget,
      );
      expect(
        (await tester.runAsync(() => File('${dir.path}/out.csv').exists()))!,
        isFalse,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );
}
