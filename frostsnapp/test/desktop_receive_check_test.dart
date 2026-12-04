import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/receive_pane.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';

import 'support/fake_home.dart';
import 'support/rust_lib.dart';

/// Its own file: the app hears of devices once per run, and this one has
/// none plugged in from the start.
void main() {
  setUpAll(initRustLibForTests);

  testWidgets(
    'with no device plugged in, the check waits and Skip ends it',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final wallet = FakeHomeWallet(
        'Savings',
        txState: const TxState(txs: [], balance: 0, untrustedPendingBalance: 0),
      )..devicePlugged = false;
      await tester.pumpWidget(
        fakeHome([wallet], theme: appTheme(darkColorScheme())),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Receive'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Label'), 'Rent');
      await tester.pump();
      await tester.tap(find.text('Verify on device'));
      await tester.pumpAndSettle();

      expect(wallet.verified, [24]);
      expect(find.text('Verify address on device'), findsNothing);
      expect(
        find.text('Plug in a device to verify the address on a device screen.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
      expect(wallet.protocolCancels, 1);
      expect(find.text('Skip'), findsNothing);
      final verify = tester.widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text('Verify on device'),
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        ),
      );
      expect(verify.enabled, isTrue, reason: 'the actions are back');
      expect(find.byType(DesktopReceivePane), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
