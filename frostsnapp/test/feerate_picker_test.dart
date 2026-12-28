import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/fee_rates.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/wallet_send_feerate_picker.dart';

import 'support/fee_fakes.dart';
import 'support/server_fakes.dart';
import 'support/server_scenes.dart';

const _late = 'Can\'t get fee rates: the server did not answer in time.';

void main() {
  late final ThemeData theme;
  late FakeBuildTxState state;
  late FeeRates rates;

  setUpAll(() async {
    theme = await loadAppTheme();
  });

  setUp(() {
    state = FakeBuildTxState();
    rates = FeeRates(state);
  });

  Future<void> open(
    WidgetTester tester, {
    Size size = phone,
    double textScale = 1.0,
    ThemeData? dialogTheme,
  }) async {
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
      size: size,
      textScale: textScale,
      theme: dialogTheme,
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

  testWidgets(
    'unselected custom ring matches unselected ListTile ring colour',
    (tester) async {
      state.estimates = const ConfirmationEstimates(
        lastRefresh: 0,
        low: 1.5,
        medium: 12.5,
        high: 125.0,
      );
      await open(tester, dialogTheme: theme);

      Color? effectiveIconColor(Finder icon) {
        final widget = tester.widget<Icon>(icon);
        return widget.color ?? IconTheme.of(tester.element(icon)).color;
      }

      final rings = find.byIcon(Icons.radio_button_off);
      expect(rings, findsNWidgets(3));
      expect(
        effectiveIconColor(rings.last),
        equals(effectiveIconColor(rings.first)),
      );
    },
  );

  testWidgets('custom field keeps keyboard submission across layout switch', (
    tester,
  ) async {
    await open(tester, size: phone, textScale: 1.0, dialogTheme: theme);
    await tester.tapText('Custom');
    final fieldFinder = find.byType(TextField);
    await tester.enterText(fieldFinder, '12.5');
    await settle(tester);

    final elementBefore = tester.element(fieldFinder);
    expect(
      tester.getRect(find.text('Custom')).right,
      lessThanOrEqualTo(tester.getRect(fieldFinder).left),
    );

    // Resize narrow enough to switch Custom from row to column, then back.
    tester.view.physicalSize = const Size(320, 844);
    await settle(tester);
    expect(identical(tester.element(fieldFinder), elementBefore), isTrue);
    expect(
      tester.getRect(fieldFinder).top,
      greaterThanOrEqualTo(tester.getRect(find.text('Custom')).bottom),
    );

    tester.view.physicalSize = phone;
    await settle(tester);
    expect(identical(tester.element(fieldFinder), elementBefore), isTrue);

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(state.target, const ConfirmationTarget.custom(12.5));
    expect(find.byType(FeeRatePickerDialog), findsNothing);
  });

  for (final size in const [Size(360, 800), Size(390, 844), Size(1280, 800)]) {
    for (final textScale in const [1.0, 1.3, 2.0]) {
      testWidgets(
        'fits at width ${size.width.toInt()} and text scale $textScale',
        (tester) async {
          state.estimates = const ConfirmationEstimates(
            lastRefresh: 0,
            low: 1.5,
            medium: 12.5,
            high: 125.0,
          );
          await open(
            tester,
            size: size,
            textScale: textScale,
            dialogTheme: theme,
          );
          expect(tester.takeException(), isNull);

          final contentRect = tester.getRect(
            find.descendant(
              of: find.byType(Dialog),
              matching: find.byType(SingleChildScrollView),
            ),
          );

          // The refresh hint must not be clipped by a fixed-height box.
          final refreshFinder = find.text('Pull down or tap to refresh.');
          final refreshRect = tester.getRect(refreshFinder);
          final crossFadeRect = tester.getRect(find.byType(AnimatedCrossFade));
          expect(
            refreshRect.bottom,
            lessThanOrEqualTo(crossFadeRect.bottom + 0.5),
          );
          expect(refreshRect.left, greaterThanOrEqualTo(contentRect.left));
          expect(refreshRect.right, lessThanOrEqualTo(contentRect.right));

          // All three estimated rates and their units must remain visible.
          for (final rate in const [
            '125.0  sat/vB',
            '12.5  sat/vB',
            '1.5  sat/vB',
          ]) {
            final rateFinder = find.text(rate);
            expect(rateFinder, findsOneWidget);
            final rateRect = tester.getRect(rateFinder);
            expect(rateRect.left, greaterThanOrEqualTo(contentRect.left));
            expect(rateRect.right, lessThanOrEqualTo(contentRect.right));
          }

          // The custom label and field must fit inside the visible content
          // area without squeezing labels into broken words or vertical towers.
          final customFinder = find.text('Custom');
          final fieldFinder = find.byType(TextField);
          final customRect = tester.getRect(customFinder);
          final fieldRect = tester.getRect(fieldFinder);
          expect(customRect.left, greaterThanOrEqualTo(contentRect.left));
          expect(customRect.right, lessThanOrEqualTo(contentRect.right));
          expect(customRect.height, lessThan(40 * textScale));
          expect(fieldRect.left, greaterThanOrEqualTo(contentRect.left));
          expect(fieldRect.right, lessThanOrEqualTo(contentRect.right));

          final etaRect = tester.getRect(find.text('10 min ETA'));
          expect(etaRect.left, greaterThanOrEqualTo(contentRect.left));
          expect(etaRect.right, lessThanOrEqualTo(contentRect.right));
          expect(etaRect.height, lessThan(60 * textScale));

          if (textScale == 1.0) {
            // At normal text size, the Custom label stays beside the field.
            expect(customRect.right, lessThanOrEqualTo(fieldRect.left));
            expect(customRect.top, lessThan(fieldRect.bottom));
            expect(customRect.bottom, greaterThan(fieldRect.top));
          }

          // Select Custom, check 125.0 and its unit are fully visible inside
          // the field without horizontal clipping.
          await tester.tapText('Custom');
          expect(tester.takeException(), isNull);
          await tester.enterText(fieldFinder, '125.0');
          await settle(tester);
          expect(tester.takeException(), isNull);

          final selectedFieldRect = tester.getRect(fieldFinder);
          expect(
            selectedFieldRect.left,
            greaterThanOrEqualTo(contentRect.left),
          );
          expect(selectedFieldRect.right, lessThanOrEqualTo(contentRect.right));
          final editable = tester
              .state<EditableTextState>(
                find.descendant(
                  of: fieldFinder,
                  matching: find.byType(EditableText),
                ),
              )
              .renderEditable;
          final startCaret = editable.getLocalRectForCaret(
            const TextPosition(offset: 0),
          );
          final endCaret = editable.getLocalRectForCaret(
            TextPosition(offset: '125.0'.length),
          );
          expect(editable.offset.pixels, equals(0.0));
          expect(startCaret.left, greaterThanOrEqualTo(0));
          expect(endCaret.right, lessThanOrEqualTo(editable.size.width + 0.5));
          final suffixFinder = find.descendant(
            of: fieldFinder,
            matching: find.text(' sat/vB'),
          );
          expect(suffixFinder, findsOneWidget);
          final suffixRect = tester.getRect(suffixFinder);
          expect(suffixRect.right, lessThanOrEqualTo(selectedFieldRect.right));

          final confirmRect = tester.getRect(find.text('Confirm'));
          expect(confirmRect.left, greaterThanOrEqualTo(contentRect.left));
          expect(confirmRect.right, lessThanOrEqualTo(contentRect.right));

          // Check invalid input error fits inside the content area.
          await tester.enterText(fieldFinder, '1.2.3');
          await tester.tapText('Confirm');
          expect(tester.takeException(), isNull);
          expect(find.text('Invalid feerate'), findsOneWidget);
          final errorRect = tester.getRect(find.text('Invalid feerate'));
          expect(errorRect.left, greaterThanOrEqualTo(contentRect.left));
          expect(errorRect.right, lessThanOrEqualTo(contentRect.right));

          // Valid custom rate still submits cleanly.
          await tester.enterText(fieldFinder, '2.5');
          await tester.tapText('Confirm');
          expect(tester.takeException(), isNull);
          expect(state.target, const ConfirmationTarget.custom(2.5));
          expect(find.byType(FeeRatePickerDialog), findsNothing);
        },
      );
    }
  }
}
