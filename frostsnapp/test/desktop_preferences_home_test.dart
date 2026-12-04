import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/preferences_window.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';

import 'support/fake_home.dart';
import 'support/fonts.dart';
import 'support/native_menu.dart';
import 'support/rust_lib.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

Future<void> setWindow(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

FakeHomeWallet wallet() => FakeHomeWallet(
  'Family savings',
  txState: const TxState(txs: [], balance: 0, untrustedPendingBalance: 0),
);

void main() {
  setUpAll(initRustLibForTests);

  testWidgets('⌘, and the Settings menu item open the preferences window', (
    tester,
  ) async {
    await loadAppFonts(tester);
    await setWindow(tester, const Size(1280, 800));
    final menu = NativeMenu(tester);
    await tester.pumpWidget(
      fakeHome([wallet()], theme: appTheme(darkColorScheme())),
    );
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.comma);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(find.byType(PreferencesWindow), findsOneWidget);
    expect(find.byType(SettingsPage), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(PreferencesWindow), findsNothing);

    await menu.select(tester, 'Settings…');
    await tester.pumpAndSettle();
    expect(find.byType(PreferencesWindow), findsOneWidget);
  }, variant: macOS);

  testWidgets('the sidebar\'s Settings opens the preferences window', (
    tester,
  ) async {
    await loadAppFonts(tester);
    await setWindow(tester, const Size(1280, 800));
    await tester.pumpWidget(
      fakeHome([wallet()], theme: appTheme(darkColorScheme())),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.byType(PreferencesWindow), findsOneWidget);
    expect(find.byType(SettingsPage), findsNothing);
  }, variant: macOS);

  testWidgets(
    'Ctrl+, and File → Settings… open it on Windows and Linux',
    (tester) async {
      await loadAppFonts(tester);
      await setWindow(tester, const Size(1280, 800));
      await tester.pumpWidget(
        fakeHome([wallet()], theme: appTheme(darkColorScheme())),
      );
      await tester.pumpAndSettle();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byType(PreferencesWindow), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      await tester.tap(find.text('File'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings…'));
      await tester.pumpAndSettle();
      expect(find.byType(PreferencesWindow), findsOneWidget);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );
}
