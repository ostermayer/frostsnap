import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/wallet_send_amount.dart';
import 'package:frostsnap/wallet_send_controllers.dart';
import 'package:google_fonts/google_fonts.dart';

import 'support/display_settings.dart';
import 'support/fake_send_form.dart';
import 'support/rust_lib.dart';

const _address =
    'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr';

void main() {
  setUpAll(() async {
    GoogleFonts.config.allowRuntimeFetching = false;
    await initRustLibForTests();
  });

  late FakeSendForm form;
  late AmountInputController amount;
  late int confirms;

  setUp(() {
    form = FakeSendForm()..setRecipientWithUri(recipient: 0, uri: _address);
    // As the send page wires it.
    amount = AmountInputController(
      onAmountChanged: (sats) => sats == null
          ? form.clearAmount(recipient: 0)
          : form.setAmount(recipient: 0, amount: sats),
    );
    confirms = 0;
  });

  tearDown(() => amount.dispose());

  /// Pumps the card the way the send page shows it: rebuilt whenever the
  /// form reports a change.
  Future<void> pumpCard(WidgetTester tester) => tester.pumpWidget(
    SettingsContext(
      settings: DisplaySettingsOnly(),
      child: MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: form,
            builder: (context, _) => SendAmountCard(
              form: form,
              amount: amount,
              onConfirm: () => confirms++,
            ),
          ),
        ),
      ),
    ),
  );

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump();
  }

  Future<void> switchToBitcoin(WidgetTester tester) async {
    await tester.tap(find.text('sat'));
    await tester.pump();
  }

  bool isDoneEnabled(WidgetTester tester) =>
      tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.done))
          .onPressed !=
      null;

  Future<void> pressDoneAndEnter(WidgetTester tester) async {
    await tester.tap(find.widgetWithIcon(IconButton, Icons.done));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
  }

  // The last good amount is still in the form, unchanged, so the form has
  // nothing to report; the field's error must still turn Done off.
  testWidgets('Done turns off as soon as the field shows an error', (
    tester,
  ) async {
    await pumpCard(tester);
    await switchToBitcoin(tester);
    await type(tester, '0.0002');
    expect(isDoneEnabled(tester), isTrue);

    await type(tester, '0.000200001');

    expect(find.text('Too many decimal places.'), findsOneWidget);
    expect(isDoneEnabled(tester), isFalse);
  });

  testWidgets('neither Done nor Enter continues past a field error', (
    tester,
  ) async {
    await pumpCard(tester);
    await switchToBitcoin(tester);
    await type(tester, '0.0002');
    await type(tester, '0.000200001');

    await pressDoneAndEnter(tester);

    expect(confirms, 0);
  });

  // The field parses 329 fine; only the form knows it is dust.
  testWidgets('neither Done nor Enter continues below the dust limit', (
    tester,
  ) async {
    await pumpCard(tester);
    await type(tester, '329');

    await pressDoneAndEnter(tester);

    expect(find.textContaining('Minimum amount is'), findsOneWidget);
    expect(isDoneEnabled(tester), isFalse);
    expect(confirms, 0);
  });

  // Send Max off restores the field's amount; a field showing an error has
  // none to restore, only the kept last good one.
  testWidgets('Send Max off brings back no amount over a field error', (
    tester,
  ) async {
    await pumpCard(tester);
    await switchToBitcoin(tester);
    await type(tester, '0.0002');
    await type(tester, '0.000200001');

    await tester.tap(find.text('Send Max'));
    await tester.pump();
    await tester.tap(find.text('Send Max'));
    await tester.pump();

    expect(form.amountType, isNull);
    expect(find.text('Too many decimal places.'), findsOneWidget);
  });

  testWidgets('a valid amount continues by Done and by Enter', (tester) async {
    await pumpCard(tester);
    await type(tester, '25000');

    await pressDoneAndEnter(tester);

    expect(confirms, 2);
  });
}
