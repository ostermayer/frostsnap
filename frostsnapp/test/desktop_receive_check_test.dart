import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/receive_pane.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';

import 'support/fake_home.dart';
import 'support/rust_lib.dart';

Future<FakeHomeWallet> _pumpUnplugged(
  WidgetTester tester, {
  void Function(FakeHomeWallet wallet)? setUp,
}) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final wallet = FakeHomeWallet(
    'Savings',
    txState: const TxState(txs: [], balance: 0, untrustedPendingBalance: 0),
  )..devicePlugged = false;
  setUp?.call(wallet);
  addTearDown(() async {
    setFakeDevicePlugged(wallet, false);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  });
  await tester.pumpWidget(
    fakeHome([wallet], theme: appTheme(darkColorScheme())),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Receive'));
  await tester.pumpAndSettle();
  await tester.enterText(find.widgetWithText(TextField, 'Label'), 'Rent');
  await tester.pump();
  return wallet;
}

ButtonStyleButton _button(WidgetTester tester, String text) =>
    tester.widget<ButtonStyleButton>(
      find.ancestor(
        of: find.text(text),
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      ),
    );

/// Lets the device check's prompt settle. Its border animates without end, so
/// pumpAndSettle would time out while the prompt is open.
Future<void> _pumpPrompt(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

/// Plugs or unplugs the fake device and lets GlobalStreams' root-zone
/// BehaviorSubject deliver the update to listeners in this test's zone.
Future<void> _setDevicePlugged(
  WidgetTester tester,
  FakeHomeWallet wallet,
  bool isPlugged,
) async {
  setFakeDevicePlugged(wallet, isPlugged);
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await _pumpPrompt(tester);
}

/// Its own file: the app hears of devices once per run, and this one has
/// none plugged in from the start.
void main() {
  setUpAll(initRustLibForTests);

  testWidgets(
    'with no device plugged in, the check waits and Skip ends it',
    (tester) async {
      final wallet = await _pumpUnplugged(tester);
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
      expect(
        _button(tester, 'Verify on device').enabled,
        isTrue,
        reason: 'the actions are back',
      );
      expect(find.byType(DesktopReceivePane), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'opening a dialog over a waiting check cancels the protocol and blocks '
    'later prompts',
    (tester) async {
      final wallet = await _pumpUnplugged(tester);
      await tester.tap(find.text('Verify on device'));
      await tester.pumpAndSettle();
      expect(wallet.verified, [24]);
      expect(find.text('Skip'), findsOneWidget);

      showDialog<void>(
        context: tester.element(find.byType(DesktopReceivePane)),
        builder: (_) => const AlertDialog(title: Text('Other flow')),
      );
      await tester.pumpAndSettle();
      expect(wallet.protocolCancels, 1);

      // Plugging a device in for the dialog on top must not pop the cancelled
      // Receive prompt over that dialog.
      await _setDevicePlugged(tester, wallet, true);
      expect(find.text('Verify address on device'), findsNothing);
      expect(find.text('Other flow'), findsOneWidget);

      Navigator.of(tester.element(find.text('Other flow'))).pop();
      await tester.pumpAndSettle();
      expect(find.text('Skip'), findsNothing);
      expect(_button(tester, 'Verify on device').enabled, isTrue);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'plugging a device in while waiting shows the prompt without cancelling '
    'the check',
    (tester) async {
      final wallet = await _pumpUnplugged(tester);
      await tester.tap(find.text('Verify on device'));
      await tester.pumpAndSettle();
      expect(find.text('Verify address on device'), findsNothing);

      await _setDevicePlugged(tester, wallet, true);
      expect(find.text('Verify address on device'), findsOneWidget);
      expect(wallet.protocolCancels, 0);

      await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
      await _pumpPrompt(tester);
      expect(find.text('Verify address on device'), findsNothing);
      expect(wallet.protocolCancels, 1);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'opening a dialog while handing out stops the device check from starting '
    'underneath',
    (tester) async {
      final wallet = await _pumpUnplugged(
        tester,
        setUp: (wallet) => wallet.sharing = Completer(),
      );
      await tester.tap(find.text('Verify on device'));
      await tester.pump();

      showDialog<void>(
        context: tester.element(find.byType(DesktopReceivePane)),
        builder: (_) => const AlertDialog(title: Text('Other flow')),
      );
      await tester.pumpAndSettle();
      wallet.sharing!.complete();
      await tester.pumpAndSettle();

      expect(wallet.verified, isEmpty);
      expect(find.text('Other flow'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
