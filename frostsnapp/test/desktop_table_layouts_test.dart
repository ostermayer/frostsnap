import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/table_keyboard.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/rust_lib.dart';

TxState history(String prefix) => TxState(
  txs: [
    for (var i = 0; i < 3; i++)
      FakeTx(
        '$prefix$i',
        delta: 1000 * (i + 1),
        seconds: 1700000000 - i * 3600,
      ),
  ],
  balance: 6000,
  untrustedPendingBalance: 0,
  synced: true,
);

final savings = FakeHomeWallet(
  'Savings',
  txState: history('s'),
  changeRows: const [
    AddressRow(
      index: 0,
      address: 'bc1qchangechangechangechangechangechangechange',
      isChange: true,
      used: true,
      txCount: 1,
      balance: 1000,
      isNext: false,
    ),
  ],
);
final spending = FakeHomeWallet('Spending', txState: history('p'));

Future<void> pumpHome(WidgetTester tester, Size window) async {
  tester.view.physicalSize = window;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    fakeHome([savings, spending], theme: appTheme(darkColorScheme())),
  );
  for (var i = 0; i < 3; i++) {
    await tester.pump(Duration.zero);
  }
}

void main() {
  setUpAll(initRustLibForTests);

  testWidgets(
    'each wallet keeps its own column widths in the settings',
    (tester) async {
      await pumpHome(tester, const Size(1280, 800));
      final date = find.byKey(const ValueKey('column date'));
      final standard = tester.getSize(date).width;

      await tester.dragFrom(
        tester.getTopRight(date) + const Offset(-2, 10),
        const Offset(80, 0),
      );
      await tester.pump(kDoubleTapTimeout);
      expect(tester.getSize(date).width, closeTo(standard + 80, 1));

      final settings =
          SettingsContext.of(tester.element(date))!.settings as FakeSettings;
      // The bridge writes on its own time.
      await tester.pump();
      expect(settings.tableLayouts.keys, [
        (savings.keyId, DesktopTable.transactions),
      ]);

      await tester.tap(find.text('Spending').first);
      await tester.pumpAndSettle();
      expect(tester.getSize(date).width, closeTo(standard, 1));

      await tester.tap(find.text('Savings').first);
      await tester.pumpAndSettle();
      expect(tester.getSize(date).width, closeTo(standard + 80, 1));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    '⌘C on a change address asks first, as the row menu\'s Copy does',
    (tester) async {
      await pumpHome(tester, const Size(1280, 800));
      await tester.tap(find.text('Addresses'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      const address = 'bc1qchangechangechangechangechangechangechange';
      Focus.of(tester.element(find.text(address))).requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      expect(find.text('Copy a change address?'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'phones keep their list at 390x844, with no desktop table',
    (tester) async {
      await pumpHome(tester, const Size(390, 844));
      expect(find.byType(TableRows), findsNothing);
      expect(find.byKey(const ValueKey('column date')), findsNothing);
      expect(find.byType(TxList), findsOneWidget);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}
