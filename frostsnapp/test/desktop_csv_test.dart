import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/csv_export.dart';
import 'package:frostsnap/desktop/desktop_wallet_view.dart';
import 'package:frostsnap/desktop/table_search.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';

import 'support/coin_fakes.dart' show FakeOutPoint;
import 'support/fake_home.dart' as home;
import 'support/fakes.dart';
import 'support/native_menu.dart';
import 'support/rust_lib.dart';

/// Saves where the test says, and notes the name the app suggested.
class _Picker extends FilePicker {
  final String? saveTo;
  String? suggested;

  /// What the user does while the picker is open.
  void Function()? meanwhile;

  /// When set, [saveFile] waits on this so the test can pump frames while the
  /// picker is open.
  Completer<String?>? pending;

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
    if (pending case final wait?) return wait.future;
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
          synced: true,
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
              synced: true,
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
      const quiet = TxState(
        txs: [],
        balance: 0,
        untrustedPendingBalance: 0,
        synced: true,
      );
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

  testWidgets(
    'File > Export Addresses as CSV exports receive and change derivations',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('csv'),
      ))!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final picker = _Picker('${dir.path}/addresses.csv');
      FilePicker.platform = picker;
      const receiveAddr = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';
      const changeAddr =
          'bc1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3qccfmv3';
      final wallet =
          home.FakeHomeWallet(
              'Savings',
              txState: const TxState(
                txs: [],
                balance: 0,
                untrustedPendingBalance: 0,
                synced: true,
              ),
              deriveReceiveInfo: true,
              receiveRows: const [
                AddressRow(
                  index: 0,
                  address: receiveAddr,
                  isChange: false,
                  used: true,
                  txCount: 1,
                  balance: 5000,
                  isNext: false,
                ),
              ],
              changeRows: const [
                AddressRow(
                  index: 7,
                  address: changeAddr,
                  isChange: true,
                  used: true,
                  txCount: 2,
                  balance: 900,
                  isNext: false,
                ),
              ],
            )
            ..labels[receiveAddr] = 'Paycheck'
            ..labels[changeAddr] = 'Change, #7';
      await tester.pumpWidget(
        home.fakeHome([wallet], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      await tester.tap(find.text('File'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export Addresses as CSV…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(picker.suggested, 'Savings-addresses.csv');
      final saved = (await tester.runAsync(
        () => File('${dir.path}/addresses.csv').readAsString(),
      ))!;
      expect(lines(saved), [
        'Index,Payment Address,Derivation,Label,Transactions,Balance (sats)',
        '0,$receiveAddr,0/0/0/0,Paycheck,1,5000',
        '7,$changeAddr,0/0/1/7,"Change, #7",2,900',
      ]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'the toolbar CSV button reports a wallet switch and saves if switched back',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('csv'),
      ))!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final switchedPath = '${dir.path}/switched.csv';
      final returnedPath = '${dir.path}/returned.csv';
      const quiet = TxState(
        txs: [],
        balance: 0,
        untrustedPendingBalance: 0,
        synced: true,
      );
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

      // Switch to another wallet while the picker is open and let the view unmount.
      final switched = Completer<String?>();
      FilePicker.platform = _Picker(null)..pending = switched;
      await tester.tap(find.byTooltip('Export Transactions as CSV…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      wallets.selectedIndex = 1;
      await tester.pump();
      switched.complete(switchedPath);
      await tester.pumpAndSettle();
      expect(
        find.text(
          'The wallet changed while the file was being picked, so nothing was saved.',
        ),
        findsOneWidget,
      );
      expect(
        (await tester.runAsync(() => File(switchedPath).exists()))!,
        isFalse,
      );
      // Let the error snackbar clear before the second export.
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // Switch back to Savings, start export, switch away and back while the picker is open.
      wallets.selectedIndex = 0;
      await tester.pumpAndSettle();
      final returned = Completer<String?>();
      FilePicker.platform = _Picker(null)..pending = returned;
      await tester.tap(find.byTooltip('Export Transactions as CSV…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      wallets.selectedIndex = 1;
      await tester.pump();
      wallets.selectedIndex = 0;
      await tester.pump();
      returned.complete(returnedPath);
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(
        (await tester.runAsync(() => File(returnedPath).exists()))!,
        isTrue,
      );
      expect(find.text('The transactions were saved as CSV.'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'macOS File > Export Coins as CSV works while the search field has focus',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final menu = NativeMenu(tester);
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('csv'),
      ))!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final picker = _Picker('${dir.path}/mac-coins.csv');
      FilePicker.platform = picker;
      await tester.pumpWidget(
        home.fakeHome([
          home.FakeHomeWallet(
            'Savings',
            txState: const TxState(
              txs: [],
              balance: 0,
              untrustedPendingBalance: 0,
              synced: true,
            ),
            coins: [
              Coin(
                outpoint: home.FakeOutPoint('${'ef' * 32}:0'),
                value: 3000,
                address: 'bc1qmac',
                isChange: false,
                derivationIndex: 0,
                confirmationHeight: 100,
                confirmationTime: 1700000000,
                frozen: false,
                label: 'Mac',
              ),
            ],
          ),
        ], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final editable = find.descendant(
        of: find.byType(TableSearchField),
        matching: find.byType(EditableText),
      );
      await tester.tap(editable);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);

      await menu.select(tester, 'Export Coins as CSV…');
      await tester.pumpAndSettle();
      expect(find.text('Export coins as CSV'), findsOneWidget);
      await tester.tap(find.text('Save'));
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(
        (await tester.runAsync(
          () => File('${dir.path}/mac-coins.csv').exists(),
        ))!,
        isTrue,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
