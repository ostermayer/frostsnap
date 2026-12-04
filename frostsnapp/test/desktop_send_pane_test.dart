import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/coins_table.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/desktop/send_pane.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart' show Transaction;
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_send.dart';

import 'support/coin_fakes.dart' show fakeCoin;
import 'support/fonts.dart';
import 'support/native_menu.dart';
import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/rust_lib.dart';
import 'support/send_fakes.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
final desktops = TargetPlatformVariant({
  TargetPlatform.macOS,
  TargetPlatform.windows,
  TargetPlatform.linux,
});

/// A wallet with coins and nothing waiting to be signed, so Send starts a new
/// send.
FakeHomeWallet _wallet({List<Transaction>? unbroadcasted}) => FakeHomeWallet(
  'Savings',
  unbroadcasted: unbroadcasted ?? const [],
  txState: TxState(
    txs: [FakeTx('in', delta: 30000, confirmations: 3)],
    balance: 30000,
    untrustedPendingBalance: 0,
  ),
  coins: [fakeCoin('${'cd' * 32}:0', value: 30000, height: 285000)],
);

Future<FakeHomeWallet> _pumpHome(
  WidgetTester tester, {
  Size window = const Size(1280, 800),
  FakeHomeWallet? wallet,
}) async {
  tester.view.physicalSize = window;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  wallet ??= _wallet();
  await tester.pumpWidget(
    fakeHome([wallet], theme: appTheme(darkColorScheme())),
  );
  for (var i = 0; i < 3; i++) {
    await tester.pump(Duration.zero);
  }
  return wallet;
}

Future<void> _openSend(WidgetTester tester) async {
  await tester.tap(find.text('Send'));
  await tester.pumpAndSettle();
}

Finder _field(String label) => find.widgetWithText(TextField, label);

ButtonStyleButton _sign(WidgetTester tester) =>
    tester.widget<ButtonStyleButton>(
      find.ancestor(
        of: find.text('Sign transaction'),
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      ),
    );

/// Fills in a payment the fake form can plan.
Future<void> _fillPayment(WidgetTester tester, {String? label}) async {
  await tester.enterText(_field('Pay to'), fakeSendAddress);
  await tester.enterText(_field('Amount'), '10000');
  if (label != null) await tester.enterText(_field('Label'), label);
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(initRustLibForTests);

  testWidgets(
    'Send opens a pane in place of the wallet view, with no route over it',
    (tester) async {
      await _pumpHome(tester);
      await _openSend(tester);

      expect(find.byType(DesktopSendPane), findsOneWidget);
      expect(find.byType(TxTable), findsNothing);
      final navigator = tester.state<NavigatorState>(
        find.byType(Navigator).first,
      );
      expect(navigator.canPop(), isFalse, reason: 'the pane is no route');
      expect(find.byType(Dialog), findsNothing);
      // The sidebar stays, so another wallet is one click away.
      expect(find.text('Savings'), findsWidgets);
    },
    variant: desktops,
  );

  testWidgets('Esc and Cancel go back to the wallet view', (tester) async {
    final wallet = await _pumpHome(tester);
    await _openSend(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(DesktopSendPane), findsNothing);
    expect(find.byType(TxTable), findsOneWidget);
    expect(wallet.sendForms.single.disposed, isTrue);

    await _openSend(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(DesktopSendPane), findsNothing);
    expect(find.byType(TxTable), findsOneWidget);
  }, variant: desktops);

  testWidgets('a view command ends the task and shows the view', (
    tester,
  ) async {
    await _pumpHome(tester);
    await _openSend(tester);
    // Commands wait while a field has focus, so leave the address first.
    await tester.tap(find.text('Spending'));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(find.byType(DesktopSendPane), findsNothing);
    expect(find.byType(TxTable), findsOneWidget);
  }, variant: macOS);

  testWidgets('Spend selected opens the pane on those coins', (tester) async {
    final wallet = await _pumpHome(tester);
    await tester.tap(find.text('Coins'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('coin ${'cd' * 32}:0')));
    await tester.pump();
    await tester.tap(find.text('Spend selected'));
    await tester.pumpAndSettle();

    expect(find.byType(DesktopSendPane), findsOneWidget);
    expect(find.byType(CoinsTable), findsNothing);
    expect(wallet.sendForms.single.coins?.map((c) => '$c'), ['${'cd' * 32}:0']);
    expect(find.text('1 selected'), findsOneWidget);
  }, variant: macOS);

  testWidgets('Sign waits for a label and commits with it', (tester) async {
    final wallet = await _pumpHome(tester);
    await _openSend(tester);
    await _fillPayment(tester);
    expect(_sign(tester).enabled, isFalse);
    expect(find.text('Add a label to sign.'), findsOneWidget);

    await tester.enterText(_field('Label'), '  Rent for March ');
    await tester.pumpAndSettle();
    expect(_sign(tester).enabled, isTrue);
    await tester.tap(find.text('Sign transaction'));
    await tester.pumpAndSettle();
    expect(wallet.committedLabels, ['Rent for March']);
    // The fake wallet refuses the commit, as when a coin went mid-send, and
    // the form stays for another try.
    expect(find.byType(DesktopSendPane), findsOneWidget);
  }, variant: macOS);

  testWidgets('an address typed after the amount keeps the amount', (
    tester,
  ) async {
    await _pumpHome(tester);
    await _openSend(tester);
    await tester.enterText(_field('Amount'), '10000');
    await tester.enterText(_field('Pay to'), fakeSendAddress);
    await tester.enterText(_field('Label'), 'Rent');
    await tester.pumpAndSettle();
    expect(find.text('Summary'), findsOneWidget);
    expect(_sign(tester).enabled, isTrue);
  }, variant: macOS);

  testWidgets('a half-typed address shows its error once the field is left', (
    tester,
  ) async {
    await _pumpHome(tester);
    await _openSend(tester);
    await tester.enterText(_field('Pay to'), 'bc1qw508');
    await tester.pump();
    expect(find.text('Invalid address'), findsNothing);

    await tester.tap(_field('Label'));
    await tester.pump();
    expect(find.text('Invalid address'), findsOneWidget);
  }, variant: macOS);

  testWidgets('the devices hear of a new input count, not of each keystroke', (
    tester,
  ) async {
    final wallet = await _pumpHome(tester);
    await _openSend(tester);
    await _fillPayment(tester, label: 'Rent');
    await tester.enterText(_field('Amount'), '10001');
    await tester.pumpAndSettle();
    expect(wallet.signers.nonceRequests, [1]);
  }, variant: macOS);

  testWidgets('Sign checks the signers again after planning anew', (
    tester,
  ) async {
    final wallet = await _pumpHome(tester);
    await _openSend(tester);
    await _fillPayment(tester, label: 'Rent');
    expect(_sign(tester).enabled, isTrue);

    // A wallet update the form has yet to hear about makes the payment take
    // two coins, and the selected device holds nonces for one.
    wallet.sendForms.single.inputs = 2;
    wallet.signers.noncesHeld = 1;
    await tester.tap(find.text('Sign transaction'));
    await tester.pumpAndSettle();
    expect(wallet.committedLabels, isEmpty);
    expect(find.text('Select 1 more'), findsOneWidget);
  }, variant: macOS);

  testWidgets('leaving the wallet ends its Send task', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final other = FakeHomeWallet(
      'Checking',
      txState: const TxState(txs: [], balance: 0, untrustedPendingBalance: 0),
    );
    await tester.pumpWidget(
      fakeHome([_wallet(), other], theme: appTheme(darkColorScheme())),
    );
    await tester.pumpAndSettle();
    await _openSend(tester);
    await tester.tap(find.text('Checking'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Savings').first);
    await tester.pumpAndSettle();

    expect(find.byType(DesktopSendPane), findsNothing);
    expect(find.byType(TxTable), findsOneWidget);
  }, variant: macOS);

  testWidgets('a link\'s amount replaces Send Max, even the amount shown', (
    tester,
  ) async {
    final wallet = await _pumpHome(tester);
    await _openSend(tester);
    await tester.enterText(
      _field('Pay to'),
      'bitcoin:$fakeSendAddress?amount=0.0001',
    );
    await tester.pumpAndSettle();
    final form = wallet.sendForms.single;
    expect(form.typed, 10000);
    await tester.tap(find.text('Send Max'));
    await tester.pumpAndSettle();
    expect(form.sendMax, isTrue);

    await tester.enterText(
      _field('Pay to'),
      'bitcoin:$fakeOtherAddress?amount=0.0001',
    );
    await tester.pumpAndSettle();
    expect(form.sendMax, isFalse);
    expect(form.typed, 10000);
  }, variant: macOS);

  testWidgets('a link to one of the wallet\'s own addresses says so', (
    tester,
  ) async {
    await _pumpHome(tester);
    await _openSend(tester);
    await tester.enterText(
      _field('Pay to'),
      'bitcoin:$fakeOwnedAddress?amount=0.0001',
    );
    await tester.pumpAndSettle();
    expect(find.text('To self: Savings'), findsOneWidget);
  }, variant: macOS);

  testWidgets('Sign stays off until every field makes a payment to sign', (
    tester,
  ) async {
    final wallet = await _pumpHome(tester);
    await _openSend(tester);
    expect(wallet.sendForms.single.recipients, 1, reason: 'one from the start');
    expect(_sign(tester).enabled, isFalse, reason: 'empty');
    await tester.enterText(_field('Label'), 'Rent');
    await tester.pump();
    expect(_sign(tester).enabled, isFalse, reason: 'only a label');
    await tester.enterText(_field('Pay to'), fakeSendAddress);
    await tester.pump();
    expect(_sign(tester).enabled, isFalse, reason: 'no amount');
    await tester.enterText(_field('Amount'), '10000');
    await tester.pumpAndSettle();
    expect(_sign(tester).enabled, isTrue);
  }, variant: macOS);

  testWidgets('an amount the field can\'t read holds Sign back', (
    tester,
  ) async {
    await _pumpHome(tester);
    await _openSend(tester);
    await _fillPayment(tester, label: 'Rent');
    expect(_sign(tester).enabled, isTrue);
    // The field keeps the last amount it could read, which the form would
    // otherwise pay.
    await tester.enterText(_field('Amount'), '99999999999999999999');
    await tester.pumpAndSettle();
    expect(find.text('Amount is too large.'), findsOneWidget);
    expect(_sign(tester).enabled, isFalse);
  }, variant: macOS);

  testWidgets('an amount below the minimum holds Sign back', (tester) async {
    await _pumpHome(tester);
    await _openSend(tester);
    await tester.enterText(_field('Pay to'), fakeSendAddress);
    await tester.enterText(_field('Amount'), '100');
    await tester.enterText(_field('Label'), 'Rent');
    await tester.pumpAndSettle();
    expect(find.textContaining('Minimum amount is'), findsOneWidget);
    expect(_sign(tester).enabled, isFalse);
  }, variant: macOS);

  testWidgets(
    'a plan that changed since it was shown waits for another look',
    (tester) async {
      final wallet = await _pumpHome(tester);
      await _openSend(tester);
      await _fillPayment(tester, label: 'Rent');
      // The form moved on without the pane hearing of it yet.
      wallet.sendForms.single.typed = 12000;
      await tester.tap(find.text('Sign transaction'));
      await tester.pumpAndSettle();
      expect(wallet.committedLabels, isEmpty);

      await tester.tap(find.text('Sign transaction'));
      await tester.pumpAndSettle();
      expect(wallet.committedLabels, ['Rent']);
    },
    variant: macOS,
  );

  testWidgets('Sign won\'t start a send over an unfinished one', (
    tester,
  ) async {
    final unbroadcasted = <Transaction>[];
    final wallet = await _pumpHome(
      tester,
      wallet: _wallet(unbroadcasted: unbroadcasted),
    );
    await _openSend(tester);
    await _fillPayment(tester, label: 'Rent');
    unbroadcasted.add(FakeTx('unsent', delta: -5000, seconds: null));
    await tester.tap(find.text('Sign transaction'));
    await tester.pumpAndSettle();
    expect(wallet.committedLabels, isEmpty);
    expect(
      find.text('Finish or cancel the send you started first.'),
      findsOneWidget,
    );
  }, variant: macOS);

  testWidgets('Send and Open PSBT grey out while Send is open', (tester) async {
    final menu = NativeMenu(tester);
    final wallet = await _pumpHome(tester);
    expect(menu.item('Send…')!['enabled'], isTrue);
    await _openSend(tester);
    expect(menu.item('Send…')!['enabled'], isFalse);
    expect(menu.item('Open PSBT…')!['enabled'], isFalse);

    await tester.enterText(_field('Pay to'), fakeSendAddress);
    await tester.tap(find.text('Spending'));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(wallet.sendForms, hasLength(1), reason: 'the form stays');
    expect(find.text(fakeSendAddress), findsOneWidget);
  }, variant: macOS);

  testWidgets('the address field has focus as the pane opens', (tester) async {
    await _pumpHome(tester);
    await _openSend(tester);
    final focused = FocusManager.instance.primaryFocus!.context!;
    expect(
      find.descendant(
        of: _field('Pay to'),
        matching: find.byWidget(focused.widget),
      ),
      findsOneWidget,
    );
  }, variant: desktops);

  testWidgets('a paste that lands after the pane closed does nothing', (
    tester,
  ) async {
    final clipboard = Completer<Object?>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async =>
          call.method == 'Clipboard.getData' ? clipboard.future : null,
    );
    await _pumpHome(tester);
    await _openSend(tester);
    await tester.tap(find.text('Paste'));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    clipboard.complete({'text': fakeSendAddress});
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }, variant: macOS);

  testWidgets('the devices hear of each new input count', (tester) async {
    final wallet = await _pumpHome(tester);
    await _openSend(tester);
    await _fillPayment(tester, label: 'Rent');
    wallet.sendForms.single.inputs = 2;
    await tester.enterText(_field('Amount'), '10002');
    await tester.pumpAndSettle();
    expect(wallet.signers.nonceRequests, [1, 2]);
  }, variant: macOS);

  testWidgets('the pane fits the smallest window, filled in', (tester) async {
    await loadAppFonts(tester);
    await _pumpHome(tester, window: desktopMinWindowSize);
    await _openSend(tester);
    await _fillPayment(tester, label: 'Rent for March ' * 10);
    expect(tester.takeException(), isNull, reason: 'nothing overflows');
    expect(find.text('Sign transaction'), findsOneWidget);
  }, variant: desktops);

  testWidgets(
    'phones still send from the sheet',
    (tester) async {
      await _pumpHome(tester, window: const Size(390, 844));
      await _openSend(tester);
      expect(find.byType(WalletSendPage), findsOneWidget);
      expect(find.byType(DesktopSendPane), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}
