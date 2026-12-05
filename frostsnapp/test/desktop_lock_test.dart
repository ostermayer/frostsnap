import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/coins_table.dart';
import 'package:frostsnap/desktop/desktop_wallet_view.dart';
import 'package:frostsnap/desktop/preferences_window.dart';
import 'package:frostsnap/desktop/window_lock.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/fonts.dart';
import 'support/native_menu.dart';
import 'support/rust_lib.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
final desktops = TargetPlatformVariant({
  TargetPlatform.macOS,
  TargetPlatform.windows,
  TargetPlatform.linux,
});
final materialMenus = TargetPlatformVariant({
  TargetPlatform.windows,
  TargetPlatform.linux,
});

const walletName = 'Family savings';

FakeHomeWallet wallet() => FakeHomeWallet(
  walletName,
  txState: TxState(
    txs: [FakeTx('ab' * 32, delta: 5000)],
    balance: 5000,
    untrustedPendingBalance: 0,
  ),
);

Future<void> pumpHome(WidgetTester tester, Size size) async {
  await loadAppFonts(tester);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    fakeHome([wallet()], theme: appTheme(darkColorScheme())),
  );
  await tester.pumpAndSettle();
}

/// Presses Cmd (macOS) or Ctrl with [key].
Future<void> command(WidgetTester tester, LogicalKeyboardKey key) async {
  final modifier = defaultTargetPlatform == TargetPlatform.macOS
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
}

final cover = find.text('Frostsnap is locked');

void main() {
  setUpAll(initRustLibForTests);

  testWidgets('⌘L covers the wallet and the menu offers only Unlock', (
    tester,
  ) async {
    final menu = NativeMenu(tester);
    final semantics = tester.ensureSemantics();
    await pumpHome(tester, const Size(1280, 800));
    expect(find.text(walletName), findsWidgets);
    expect(find.semantics.byLabel(RegExp(walletName)), findsWidgets);
    expect(menu.item('Lock'), isNotNull);

    await command(tester, LogicalKeyboardKey.keyL);
    expect(cover, findsOneWidget);
    // Still built underneath, so nothing the user had open is lost, but
    // neither shown nor read out.
    expect(find.text(walletName), findsNothing);
    expect(find.text(walletName, skipOffstage: false), findsWidgets);
    expect(find.semantics.byLabel(RegExp(walletName)), findsNothing);
    expect(find.byType(SatoshiText), findsNothing);

    expect(menu.item('Unlock'), isNotNull);
    for (final label in [
      'Lock',
      'Send…',
      'Settings…',
      'Hide Amounts',
      'File',
    ]) {
      expect(menu.item(label), isNull, reason: label);
    }
    semantics.dispose();
  }, variant: macOS);

  testWidgets('a locked window ignores the app\'s keys', (tester) async {
    await pumpHome(tester, const Size(1280, 800));
    await command(tester, LogicalKeyboardKey.keyL);

    await command(tester, LogicalKeyboardKey.comma);
    await command(tester, LogicalKeyboardKey.keyS);
    expect(find.byType(PreferencesWindow, skipOffstage: false), findsNothing);
    expect(find.byType(Dialog, skipOffstage: false), findsNothing);
    expect(cover, findsOneWidget);
  }, variant: macOS);

  testWidgets(
    'Unlock, ⌘L and the menu item each unlock, and keys work after',
    (tester) async {
      final menu = NativeMenu(tester);
      await pumpHome(tester, const Size(1280, 800));

      await command(tester, LogicalKeyboardKey.keyL);
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(cover, findsNothing);
      expect(find.text(walletName), findsWidgets);
      expect(menu.item('Send…'), isNotNull);

      await command(tester, LogicalKeyboardKey.keyL);
      expect(cover, findsOneWidget);
      await command(tester, LogicalKeyboardKey.keyL);
      expect(cover, findsNothing);

      await command(tester, LogicalKeyboardKey.keyL);
      await menu.select(tester, 'Unlock');
      await tester.pumpAndSettle();
      expect(cover, findsNothing);

      // The keyboard is back in the app, so its keys work without a click.
      expect(find.byType(CoinsTable), findsNothing);
      await command(tester, LogicalKeyboardKey.digit2);
      expect(find.byType(CoinsTable), findsOneWidget);
      await command(tester, LogicalKeyboardKey.keyL);
      expect(cover, findsOneWidget);
    },
    variant: macOS,
  );

  testWidgets('a locked window covers an open dialog and brings it back', (
    tester,
  ) async {
    await pumpHome(tester, const Size(1280, 800));
    await command(tester, LogicalKeyboardKey.comma);
    await tester.tap(find.text('Privacy'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Lock now'));
    await tester.pumpAndSettle();
    expect(cover, findsOneWidget);
    expect(find.byType(PreferencesWindow), findsNothing);

    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    expect(find.byType(PreferencesWindow), findsOneWidget);
    expect(find.text('Hide amounts'), findsOneWidget);
  }, variant: macOS);

  testWidgets('Windows and Linux show a menu bar with only Unlock', (
    tester,
  ) async {
    await pumpHome(tester, const Size(1280, 800));
    await command(tester, LogicalKeyboardKey.keyL);
    expect(cover, findsOneWidget);
    expect(find.text('View'), findsNothing);
    expect(find.text('Wallet'), findsNothing);

    await tester.tap(find.text('File'));
    await tester.pumpAndSettle();
    expect(find.text('Send…'), findsNothing);
    await tester.tap(find.widgetWithText(MenuItemButton, 'Unlock'));
    await tester.pumpAndSettle();
    expect(cover, findsNothing);
    expect(find.text('View'), findsOneWidget);
  }, variant: materialMenus);

  testWidgets(
    'phones have no lock at 390x844',
    (tester) async {
      await pumpHome(tester, const Size(390, 844));
      final home = tester.element(find.byType(WalletHome));
      expect(WindowLock.maybeOf(home), isNull);

      await command(tester, LogicalKeyboardKey.keyL);
      expect(cover, findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('holding the lock key keeps the window locked', (tester) async {
    await pumpHome(tester, const Size(1280, 800));
    final modifier = defaultTargetPlatform == TargetPlatform.macOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyL);
    await tester.pump();
    expect(cover, findsOneWidget);
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyL);
      await tester.pump();
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyL);
    await tester.sendKeyUpEvent(modifier);
    await tester.pumpAndSettle();
    expect(cover, findsOneWidget);
  }, variant: desktops);

  testWidgets('the lock key and menu item work over a dialog, while typing', (
    tester,
  ) async {
    final menu = NativeMenu(tester);
    await pumpHome(tester, const Size(1280, 800));
    showDialog<void>(
      context: tester.element(find.byType(WalletHome)),
      builder: (_) => const AlertDialog(content: TextField(autofocus: true)),
    );
    await tester.pumpAndSettle();
    final field = find.byType(EditableText);
    bool typing() => tester.widget<EditableText>(field).focusNode.hasFocus;
    expect(typing(), isTrue);
    expect(menu.item('Lock')!['enabled'], isTrue);
    expect(menu.item('Send…')!['enabled'], isFalse);

    await command(tester, LogicalKeyboardKey.keyL);
    expect(cover, findsOneWidget);
    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    expect(typing(), isTrue);

    await menu.select(tester, 'Lock');
    await tester.pumpAndSettle();
    expect(cover, findsOneWidget);
  }, variant: macOS);

  testWidgets('Ctrl+L locks from a dialog on Windows and Linux', (
    tester,
  ) async {
    await pumpHome(tester, const Size(1280, 800));
    showDialog<void>(
      context: tester.element(find.byType(WalletHome)),
      builder: (_) => const AlertDialog(content: TextField(autofocus: true)),
    );
    await tester.pumpAndSettle();
    await command(tester, LogicalKeyboardKey.keyL);
    expect(cover, findsOneWidget);
  }, variant: materialMenus);

  testWidgets('a menu click that lands just after locking runs nothing', (
    tester,
  ) async {
    final menu = NativeMenu(tester);
    await pumpHome(tester, const Size(1280, 800));
    final home = tester.element(find.byType(WalletHome));
    final send = menu.item('Send…')!['id'];

    WindowLock.maybeOf(home, listen: false)!.lock();
    // The OS delivers the click before the menus change.
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      SystemChannels.menu.name,
      SystemChannels.menu.codec.encodeMethodCall(
        MethodCall('Menu.selectedCallback', send),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(cover, findsOneWidget);
    expect(Navigator.of(home).canPop(), isFalse);
  }, variant: macOS);

  testWidgets('a page opened while locked stays covered, then has the keys', (
    tester,
  ) async {
    await pumpHome(tester, const Size(1280, 800));
    await command(tester, LogicalKeyboardKey.keyL);
    showDialog<void>(
      context: tester.element(find.byType(WalletHome, skipOffstage: false)),
      builder: (_) => const AlertDialog(content: Text('opened while locked')),
    );
    await tester.pumpAndSettle();
    expect(find.text('opened while locked'), findsNothing);
    expect(cover, findsOneWidget);

    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    expect(find.text('opened while locked'), findsOneWidget);
    // Esc reaches the new page without a click.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('opened while locked'), findsNothing);
  }, variant: macOS);

  testWidgets(
    'locking from the File menu gives the keys back on unlock',
    (tester) async {
      await pumpHome(tester, const Size(1280, 800));
      await tester.tap(find.text('File'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lock'));
      await tester.pumpAndSettle();
      expect(cover, findsOneWidget);

      await command(tester, LogicalKeyboardKey.keyL);
      expect(cover, findsNothing);
      expect(find.byType(CoinsTable), findsNothing);
      await command(tester, LogicalKeyboardKey.digit2);
      expect(find.byType(CoinsTable), findsOneWidget);
    },
    variant: materialMenus,
  );

  testWidgets('the app can\'t take the keyboard while locked', (tester) async {
    await pumpHome(tester, const Size(1280, 800));
    final appFocus = Focus.of(tester.element(find.byType(DesktopWalletView)));
    await command(tester, LogicalKeyboardKey.keyL);

    appFocus.requestFocus();
    await tester.pump();
    expect(appFocus.hasFocus, isFalse);
    expect(
      FocusManager.instance.primaryFocus!.context!
          .findAncestorWidgetOfExactType<LockCover>(),
      isNotNull,
    );
  }, variant: macOS);

  testWidgets('a native Edit click that lands just after locking copies '
      'nothing', (tester) async {
    final menu = NativeMenu(tester);
    final copied = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') copied.add(call.arguments);
        return null;
      },
    );
    await pumpHome(tester, const Size(1280, 800));
    final home = tester.element(find.byType(WalletHome));
    final note = TextEditingController(text: 'secret wallet note');
    addTearDown(note.dispose);
    showDialog<void>(
      context: home,
      builder: (_) =>
          AlertDialog(content: TextField(controller: note, autofocus: true)),
    );
    await tester.pumpAndSettle();
    note.selection = TextSelection(
      baseOffset: 0,
      extentOffset: note.text.length,
    );
    await tester.pump();
    final copy = menu.item('Copy')!['id'];

    WindowLock.maybeOf(home, listen: false)!.lock();
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      SystemChannels.menu.name,
      SystemChannels.menu.codec.encodeMethodCall(
        MethodCall('Menu.selectedCallback', copy),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(copied, isEmpty);
  }, variant: macOS);

  testWidgets('the native menu leaves the toggle keys to the app', (
    tester,
  ) async {
    final menu = NativeMenu(tester);
    await pumpHome(tester, const Size(1280, 800));
    // The OS repeats a held menu key, which would flip a toggle back and forth.
    expect(menu.item('Lock')!['shortcutTrigger'], isNull);
    expect(menu.item('Hide Amounts')!['shortcutTrigger'], isNull);
    expect(menu.item('Send…')!['shortcutTrigger'], isNotNull);
  }, variant: macOS);
}
