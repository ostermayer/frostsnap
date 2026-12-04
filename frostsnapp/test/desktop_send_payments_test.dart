import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/desktop/send_payment.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/fonts.dart';
import 'support/rust_lib.dart';
import 'support/send_fakes.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

Future<FakeHomeWallet> _openSend(
  WidgetTester tester, {
  Size window = const Size(1280, 800),
}) async {
  tester.view.physicalSize = window;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final wallet = FakeHomeWallet(
    'Savings',
    txState: TxState(
      txs: [FakeTx('in', delta: 20000, confirmations: 3)],
      balance: 20000,
      untrustedPendingBalance: 0,
    ),
  );
  await tester.pumpWidget(
    fakeHome([wallet], theme: appTheme(darkColorScheme())),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Send'));
  await tester.pumpAndSettle();
  return wallet;
}

/// The field titled `label` of payment `payment`, counted from 0, wherever
/// the pane has scrolled.
Finder _field(String label, int payment) =>
    find.widgetWithText(TextField, label, skipOffstage: false).at(payment);

/// Types `text` into `field`, scrolled into view first, as a user would.
Future<void> _type(WidgetTester tester, Finder field, String text) async {
  await tester.ensureVisible(field);
  await tester.pumpAndSettle();
  await tester.enterText(field, text);
}

/// Taps what `finder` finds, scrolled into view first.
Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _fill(
  WidgetTester tester,
  int payment, {
  String address = fakeSendAddress,
  String? amount,
  String? label,
}) async {
  await _type(tester, _field('Pay to', payment), address);
  if (amount != null) await _type(tester, _field('Amount', payment), amount);
  if (label != null) await _type(tester, _field('Label', payment), label);
  await tester.pumpAndSettle();
}

Future<void> _addPayment(WidgetTester tester) =>
    _tap(tester, find.text('Add payment'));

ButtonStyleButton _sign(WidgetTester tester) =>
    tester.widget<ButtonStyleButton>(
      find.ancestor(
        of: find.text('Sign transaction'),
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      ),
    );

void main() {
  setUpAll(initRustLibForTests);

  testWidgets('Add payment adds a numbered payment, and its X removes it', (
    tester,
  ) async {
    final wallet = await _openSend(tester);
    expect(find.text('Payment'), findsOneWidget);
    expect(find.byTooltip('Remove payment 1'), findsNothing);

    await _addPayment(tester);
    expect(find.text('Payment 1'), findsOneWidget);
    expect(find.text('Payment 2'), findsOneWidget);
    expect(wallet.sendForms.single.recipients, 2);
    final focused = FocusManager.instance.primaryFocus!.context!;
    expect(
      find.descendant(
        of: _field('Pay to', 1),
        matching: find.byWidget(focused.widget),
      ),
      findsOneWidget,
      reason: 'the new payment\'s address has focus',
    );

    await _tap(tester, find.byTooltip('Remove payment 2'));
    expect(find.text('Payment'), findsOneWidget);
    expect(wallet.sendForms.single.recipients, 1);
  }, variant: macOS);

  testWidgets('removing a payment moves the ones after it up', (tester) async {
    final wallet = await _openSend(tester);
    await _addPayment(tester);
    await _addPayment(tester);
    await _fill(tester, 0, amount: '1000', label: 'Rent');
    await _fill(tester, 1, address: fakeOtherAddress, amount: '2000');
    await _fill(tester, 2, address: fakeOwnedAddress, amount: '3000');

    await _tap(tester, find.byTooltip('Remove payment 1'));
    final rows = wallet.sendForms.single.rows;
    expect(
      [for (final row in rows) row.address],
      [fakeOtherAddress, fakeOwnedAddress],
    );
    // Each field still edits the payment it shows.
    await _type(tester, _field('Amount', 1), '3500');
    await tester.pumpAndSettle();
    expect([for (final row in rows) row.typed], [2000, 3500]);
  }, variant: macOS);

  testWidgets(
    'Send Max moves, and the payment it leaves takes its amount back',
    (tester) async {
      final wallet = await _openSend(tester);
      await _addPayment(tester);
      await _fill(tester, 0, amount: '5000');
      await _fill(tester, 1, address: fakeOtherAddress);
      final rows = wallet.sendForms.single.rows;

      await _tap(tester, find.text('Send Max', skipOffstage: false).at(0));
      expect(rows[0].sendMax, isTrue);
      await _tap(tester, find.text('Send Max', skipOffstage: false).at(1));
      expect(rows[1].sendMax, isTrue);
      expect(rows[0].sendMax, isFalse);
      expect(rows[0].typed, 5000, reason: 'the amount its field shows');
    },
    variant: macOS,
  );

  testWidgets('removing a payment twice before a redraw removes it once', (
    tester,
  ) async {
    final wallet = await _openSend(tester);
    await _addPayment(tester);
    await _addPayment(tester);
    await _fill(tester, 2, address: fakeOwnedAddress);
    // A key and a click on the same X, both before the page redraws.
    final remove = tester
        .widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.close_rounded).first,
        )
        .onPressed!;
    remove();
    remove();
    await tester.pumpAndSettle();
    expect(
      [for (final row in wallet.sendForms.single.rows) row.address],
      [null, fakeOwnedAddress],
    );
  }, variant: macOS);

  testWidgets('a second payment to one address holds Sign back', (
    tester,
  ) async {
    await _openSend(tester);
    await _addPayment(tester);
    await _fill(tester, 0, amount: '1000', label: 'Rent');
    await _fill(tester, 1, amount: '2000', label: 'Rent again');

    expect(find.text('Payment 1 pays this address already.'), findsOneWidget);
    expect(find.text('Two payments pay one address.'), findsOneWidget);
    expect(_sign(tester).enabled, isFalse);
  }, variant: macOS);

  testWidgets('every payment needs a label, and Sign commits each one', (
    tester,
  ) async {
    final wallet = await _openSend(tester);
    await _addPayment(tester);
    await _fill(tester, 0, amount: '1000', label: 'Rent');
    await _fill(tester, 1, address: fakeOtherAddress, amount: '2000');
    expect(find.text('Every payment needs a label.'), findsOneWidget);
    expect(_sign(tester).enabled, isFalse);

    await _type(tester, _field('Label', 1), ' Gym ');
    await tester.pumpAndSettle();
    expect(_sign(tester).enabled, isTrue);
    // The transaction is named after its payments, by the wallet's rule.
    expect(find.text('Rent, Gym'), findsOneWidget);
    expect(find.text('Pays 2 payments'), findsOneWidget);
    await _tap(tester, find.text('Sign transaction'));
    await tester.pumpAndSettle();
    expect(wallet.commits, [
      ['Rent', 'Gym'],
    ]);
  }, variant: macOS);

  testWidgets('a payment added and left empty holds Sign back', (tester) async {
    await _openSend(tester);
    await _fill(tester, 0, amount: '1000', label: 'Rent');
    expect(_sign(tester).enabled, isTrue);
    await _addPayment(tester);
    expect(_sign(tester).enabled, isFalse);
  }, variant: macOS);

  testWidgets('two payments that together pass the balance hold Sign back', (
    tester,
  ) async {
    await _openSend(tester);
    await _addPayment(tester);
    await _fill(tester, 0, amount: '15000', label: 'Rent');
    await _fill(
      tester,
      1,
      address: fakeOtherAddress,
      amount: '6000',
      label: 'Gym',
    );
    // Each payment is offered what the other leaves.
    expect(find.textContaining('Exceeds max by'), findsNWidgets(2));
    expect(_sign(tester).enabled, isFalse);
  }, variant: macOS);

  testWidgets('three payments fit the smallest window', (tester) async {
    await loadAppFonts(tester);
    await _openSend(tester, window: desktopMinWindowSize);
    await _addPayment(tester);
    await _addPayment(tester);
    final addresses = [fakeSendAddress, fakeOtherAddress, fakeOwnedAddress];
    for (var i = 0; i < 3; i++) {
      await _fill(
        tester,
        i,
        address: addresses[i],
        amount: '${1000 + i}',
        label: '${'Rent for March ' * 8}$i',
      );
    }
    expect(tester.takeException(), isNull);
    expect(find.byType(PaymentCard), findsNWidgets(3));
    // The summary shows too, with its count and the transaction's name.
    expect(find.text('Pays 3 payments', skipOffstage: false), findsOneWidget);
  }, variant: macOS);

  testWidgets('Esc ends the send with all its payments', (tester) async {
    final wallet = await _openSend(tester);
    await _addPayment(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(PaymentCard), findsNothing);
    expect(wallet.sendForms.single.disposed, isTrue);
  }, variant: macOS);
}
