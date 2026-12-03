import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/rust_lib.dart';

const btc = 100000000;
const _receive0 =
    'bc1pp7w6kxnj7lzgm29pmuhezwl0vjdlcrthqukll5gn9xuqfq5n673smy4m63';
const _receive1 =
    'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr';
const _change0 = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';
final _coinKey = '${'cd' * 32}:0';

/// A wallet with a payment in and a send out, a coin, two receive addresses
/// and one change address, none labelled yet.
FakeHomeWallet labelsWallet({bool backupsUnfinished = false}) => FakeHomeWallet(
  'Family savings',
  backupsUnfinished: backupsUnfinished,
  coins: [
    Coin(
      outpoint: FakeOutPoint(_coinKey),
      value: 2 * btc,
      address: _receive0,
      isChange: false,
      derivationIndex: 0,
      confirmationHeight: 285000,
      confirmationTime: 1700000000,
      frozen: false,
    ),
  ],
  receiveRows: [
    AddressRow(
      index: 0,
      address: _receive0,
      isChange: false,
      used: true,
      txCount: 1,
      balance: 2 * btc,
      isNext: false,
    ),
    AddressRow(
      index: 1,
      address: _receive1,
      isChange: false,
      used: false,
      txCount: 0,
      balance: 0,
      isNext: true,
    ),
  ],
  changeRows: [
    AddressRow(
      index: 0,
      address: _change0,
      isChange: true,
      used: false,
      txCount: 0,
      balance: 0,
      isNext: true,
    ),
  ],
  txState: TxState(
    txs: [
      FakeTx('paid', delta: 2 * btc),
      FakeTx('sent', delta: -btc, outputsMine: [false, true]),
    ],
    balance: btc,
    untrustedPendingBalance: 0,
  ),
);

/// The real home screen at the default window size, with `wallet` selected.
Future<void> pumpWallet(WidgetTester tester, FakeHomeWallet wallet) async {
  tester.view.physicalSize = desktopDefaultWindowSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    fakeHome([wallet], theme: appTheme(darkColorScheme())),
  );
  await settle(tester);
}

/// Lets the fake wallet's streams land.
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 2; i++) {
    await tester.pump(Duration.zero);
  }
}

/// Switches the wallet view with its key, as the user would.
Future<void> press(WidgetTester tester, LogicalKeyboardKey digit) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
  await tester.sendKeyEvent(digit);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  await settle(tester);
}

/// Opens the row menu on `text` and picks `item`.
Future<void> pickFromRowMenu(
  WidgetTester tester,
  Finder text,
  String item,
) async {
  await tester.tap(text, buttons: kSecondaryButton);
  await tester.pumpAndSettle();
  await tester.tap(find.text(item));
  await tester.pumpAndSettle();
}

/// Types `label` into the open label editor and saves it.
Future<void> saveLabel(WidgetTester tester, String label) async {
  await tester.enterText(
    find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    ),
    label,
  );
  await tester.pump();
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
}

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

void main() {
  setUpAll(initRustLibForTests);

  group('Edit label…', () {
    testWidgets('labels an address, and its row shows the label', (
      tester,
    ) async {
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);

      await pickFromRowMenu(tester, find.text(_receive1), 'Edit label…');
      expect(find.text('Address'), findsWidgets, reason: 'the editor\'s title');
      await saveLabel(tester, 'Rent from Sam');

      expect(wallet.labels, {_receive1: 'Rent from Sam'});
      expect(find.text('Rent from Sam'), findsOneWidget);
    }, variant: macOS);

    testWidgets('an address label can change but never go', (tester) async {
      final wallet = labelsWallet()..labels[_receive1] = 'Rent';
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);

      await pickFromRowMenu(tester, find.text(_receive1), 'Edit label…');
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        '  ',
      );
      await tester.pump();
      final save = tester.widget<TextButton>(
        find.widgetWithText(TextButton, 'Save'),
      );
      expect(save.onPressed, isNull);
    }, variant: macOS);

    testWidgets('labels a coin with its own label', (tester) async {
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit2);

      await pickFromRowMenu(tester, find.text('Receive #0'), 'Edit label…');
      await saveLabel(tester, 'Birthday gift');

      expect(wallet.labels, {_coinKey: 'Birthday gift'});
      expect(find.text('Birthday gift'), findsOneWidget, reason: 'the row');
    }, variant: macOS);

    testWidgets('labels a transaction, and a send\'s label stays required', (
      tester,
    ) async {
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);

      await pickFromRowMenu(tester, find.text('Received'), 'Edit label…');
      await saveLabel(tester, 'Salary');
      expect(wallet.labels, {'paid': 'Salary'});
      expect(find.text('Salary'), findsOneWidget);

      await pickFromRowMenu(tester, find.text('Sent'), 'Edit label…');
      final save = tester.widget<TextButton>(
        find.widgetWithText(TextButton, 'Save'),
      );
      expect(save.onPressed, isNull, reason: 'a send keeps its label');
    }, variant: macOS);
  });
}
