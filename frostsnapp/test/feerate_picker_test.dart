import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/fee_rates.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/wallet_send_feerate_picker.dart';

import 'support/fee_fakes.dart';
import 'support/server_fakes.dart';

const _late = 'Can\'t get fee rates: the server did not answer in time.';

void main() {
  late FakeBuildTxState state;
  late FeeRates rates;

  setUp(() {
    state = FakeBuildTxState();
    rates = FeeRates(state);
  });

  Future<void> open(WidgetTester tester) async {
    await pumpPage(
      tester,
      FakeSettings(publicServer),
      Builder(
        builder: (context) => TextButton(
          onPressed: () => showDialog(
            context: context,
            builder: (_) => FeeRatePickerDialog(rates: rates),
          ),
          child: const Text('open'),
        ),
      ),
    );
    await tester.tapText('open');
  }

  Future<void> fail(WidgetTester tester) async {
    state.requests.last.completeError('The server did not answer in time');
    await settle(tester);
  }

  testWidgets(
    'a failure is explained in place, and a custom rate still works',
    (tester) async {
      // The page asked before the picker was open.
      rates.refresh();
      await fail(tester);
      await open(tester);
      expect(find.text(_late), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      await tester.tapText('Custom');
      await tester.enterText(find.byType(TextField), '2.5');
      await tester.tapText('Confirm');
      expect(state.target, const ConfirmationTarget.custom(2.5));
      expect(find.byType(FeeRatePickerDialog), findsNothing);
    },
  );

  testWidgets('asking again can fail and then succeed', (tester) async {
    await open(tester);
    expect(find.text(_late), findsNothing);
    final refresh = find.text('Pull down or tap to refresh.');
    await tester.tap(refresh);
    await fail(tester);
    expect(find.text(_late), findsOneWidget);

    await tester.tap(refresh);
    expect(state.requests, hasLength(2), reason: 'a failure must not block');
    state.estimates = const ConfirmationEstimates(
      lastRefresh: 0,
      low: 1,
      medium: 2,
      high: 3,
    );
    await tester.answer(state.requests.last, null);
    expect(find.text(_late), findsNothing);
    expect(find.textContaining('3.0'), findsOneWidget);
  });

  testWidgets('an answer after the page is closed is dropped', (tester) async {
    final refresh = rates.refresh();
    rates.dispose();
    await fail(tester);
    await refresh;
  });
}
