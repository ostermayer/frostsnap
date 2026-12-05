import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/receive_pane.dart';
import 'package:frostsnap/desktop/receive_parts.dart';
import 'package:frostsnap/desktop/send_pane.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart' show ScriptBuf;
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/desktop/wallet_views.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_receive.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/fonts.dart';
import 'support/native_menu.dart';
import 'support/rust_lib.dart';
import 'support/send_fakes.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
final desktops = TargetPlatformVariant({
  TargetPlatform.macOS,
  TargetPlatform.windows,
  TargetPlatform.linux,
});

/// The bridge's test address, #24, which Receive opens on.
final _address24 = SuperWallet.testAddressInfo().address.toString();

/// A fake transaction paying `sats` to the checked script at `seconds`.
class _Payment extends FakeTx {
  final int sats;

  _Payment(super.txid, {required this.sats, required super.seconds})
    : super(delta: sats);

  @override
  int sumOutputsToSpk({required ScriptBuf spk}) => sats;
}

/// The clipboard, as the app last wrote it.
class _Clipboard {
  String? text;

  _Clipboard(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          text = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
  }
}

Future<FakeHomeWallet> _pumpHome(
  WidgetTester tester, {
  Size window = const Size(1280, 800),
  bool backupsUnfinished = false,
  TxState txState = const TxState(
    txs: [],
    balance: 0,
    untrustedPendingBalance: 0,
  ),
  void Function(FakeHomeWallet wallet)? setUp,
}) async {
  tester.view.physicalSize = window;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final wallet = FakeHomeWallet(
    'Savings',
    backupsUnfinished: backupsUnfinished,
    txState: txState,
  );
  setUp?.call(wallet);
  await tester.pumpWidget(
    fakeHome([wallet], theme: appTheme(darkColorScheme())),
  );
  await tester.pumpAndSettle();
  return wallet;
}

Future<void> _openReceive(WidgetTester tester) async {
  await tester.tap(find.text('Receive'));
  await tester.pumpAndSettle();
}

Finder get _label => find.widgetWithText(TextField, 'Label');

ButtonStyleButton _button(WidgetTester tester, String text) =>
    tester.widget<ButtonStyleButton>(
      find.ancestor(
        of: find.text(text),
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      ),
    );

/// Lets the device check's prompt come up. Its border animates without
/// end, so the page never settles.
Future<void> _settlePrompt(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

void main() {
  setUpAll(initRustLibForTests);

  testWidgets(
    'Receive opens a pane in place of the wallet view, with no route over it',
    (tester) async {
      await _pumpHome(tester);
      await _openReceive(tester);
      expect(find.byType(DesktopReceivePane), findsOneWidget);
      expect(find.byType(TxTable), findsNothing);
      final navigator = tester.state<NavigatorState>(
        find.byType(Navigator).first,
      );
      expect(navigator.canPop(), isFalse, reason: 'the pane is no route');
      expect(find.text('Receive address #24'), findsOneWidget);
    },
    variant: desktops,
  );

  testWidgets('Esc and Cancel go back to the wallet view', (tester) async {
    await _pumpHome(tester);
    await _openReceive(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(DesktopReceivePane), findsNothing);
    await _openReceive(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(DesktopReceivePane), findsNothing);
    expect(find.byType(TxTable), findsOneWidget);
  }, variant: macOS);

  testWidgets('the offer to finish the backup comes first, as on phones', (
    tester,
  ) async {
    await _pumpHome(tester, backupsUnfinished: true);
    await _openReceive(tester);
    expect(find.text('Secure your wallet'), findsOneWidget);
    expect(find.byType(DesktopReceivePane), findsNothing);
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(find.byType(DesktopReceivePane), findsOneWidget);
  }, variant: macOS);

  testWidgets('Receive does not replace Send opened in the same frame', (
    tester,
  ) async {
    await _pumpHome(tester);
    _button(tester, 'Receive').onPressed!();
    _button(tester, 'Send').onPressed!();
    await tester.pumpAndSettle();
    expect(find.byType(DesktopSendPane), findsOneWidget);
    expect(find.byType(DesktopReceivePane), findsNothing);
  }, variant: macOS);

  testWidgets(
    'Receive stays closed when another wallet is selected during the backup '
    'prompt',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const empty = TxState(txs: [], balance: 0, untrustedPendingBalance: 0);
      final savings = FakeHomeWallet(
        'Savings',
        backupsUnfinished: true,
        txState: empty,
      );
      final spending = FakeHomeWallet('Spending', txState: empty);
      await tester.pumpWidget(
        fakeHome([savings, spending], theme: appTheme(darkColorScheme())),
      );
      await tester.pumpAndSettle();

      await _openReceive(tester);
      expect(find.text('Secure your wallet'), findsOneWidget);

      final home = HomeContext.of(tester.element(find.byType(WalletHome)))!;
      home.walletListController.selectWallet(spending.keyId);
      await tester.pump();

      await tester.tap(find.text('Later'));
      await tester.pumpAndSettle();
      expect(find.byType(DesktopReceivePane), findsNothing);
      expect(home.walletViews.taskOf(savings.keyId), isNull);
      expect(home.walletViews.taskOf(spending.keyId), isNull);
    },
    variant: macOS,
  );

  testWidgets('a failed clipboard write does not start the device check', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'unavailable');
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final wallet = await _pumpHome(tester);
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Copy'));
    await _settlePrompt(tester);
    expect(wallet.labels[_address24], 'Rent');
    expect(wallet.shared, [24]);
    expect(wallet.verified, isEmpty);
    expect(find.text('Verify address on device'), findsNothing);
  }, variant: macOS);

  testWidgets('Copy waits for a label, then hands the address out', (
    tester,
  ) async {
    final clipboard = _Clipboard(tester);
    final wallet = await _pumpHome(tester);
    await _openReceive(tester);
    expect(_button(tester, 'Copy').enabled, isFalse);
    expect(_button(tester, 'Verify on device').enabled, isFalse);

    await tester.enterText(_label, ' Rent ');
    await tester.pump();
    await tester.tap(find.text('Copy'));
    await _settlePrompt(tester);
    expect(wallet.labels[_address24], 'Rent');
    expect(wallet.shared, [24]);
    expect(clipboard.text, _address24);
    // Then the device checks it, as after Copy on phones, in a prompt over
    // everything.
    expect(wallet.verified, [24]);
    expect(find.text('Verify address on device'), findsOneWidget);
    expect(
      ModalRoute.of(tester.element(find.byType(DesktopReceivePane)))!.isCurrent,
      isFalse,
    );
  }, variant: macOS);

  testWidgets('the QR code shows once the address is handed out', (
    tester,
  ) async {
    final wallet = await _pumpHome(tester);
    await _openReceive(tester);
    expect(find.byType(PrettyQrView), findsNothing);
    expect(_button(tester, 'Show QR code').enabled, isFalse);

    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Show QR code'));
    await tester.pumpAndSettle();
    expect(wallet.labels[_address24], 'Rent');
    expect(wallet.shared, [24]);
    expect(find.byType(PrettyQrView), findsOneWidget);
  }, variant: macOS);

  testWidgets(
    'editing or clearing the label hides the QR code until the change is saved',
    (tester) async {
      final wallet = await _pumpHome(tester);
      await _openReceive(tester);
      await tester.enterText(_label, 'Rent');
      await tester.pump();
      await tester.tap(find.text('Show QR code'));
      await tester.pumpAndSettle();
      expect(find.byType(PrettyQrView), findsOneWidget);

      // Editing hides the QR code so the updated label is saved before scanning.
      await tester.enterText(_label, 'Invoice #42');
      await tester.pump();
      expect(find.byType(PrettyQrView), findsNothing);
      expect(_button(tester, 'Show QR code').enabled, isTrue);

      await tester.tap(find.text('Show QR code'));
      await tester.pumpAndSettle();
      expect(wallet.labels[_address24], 'Invoice #42');
      expect(find.byType(PrettyQrView), findsOneWidget);

      // Clearing hides the QR code too, matching the status line below.
      await tester.enterText(_label, '');
      await tester.pump();
      expect(find.byType(PrettyQrView), findsNothing);
      expect(_button(tester, 'Show QR code').enabled, isFalse);
      expect(
        find.text('Copy, the QR code and Verify on device wait for a label.'),
        findsOneWidget,
      );
    },
    variant: macOS,
  );

  testWidgets(
    'a wallet update refreshes an unedited label and keeps an unsaved edit',
    (tester) async {
      final wallet = await _pumpHome(tester);
      await _openReceive(tester);
      expect(tester.widget<TextField>(_label).controller!.text, isEmpty);

      // Importing a label for an unlabelled address fills the empty field.
      wallet.labels[_address24] = 'Alice';
      wallet.pushUpdate();
      await tester.pump();
      expect(tester.widget<TextField>(_label).controller!.text, 'Alice');

      // Updating that label in the wallet updates the unedited field as well.
      wallet.labels[_address24] = 'Acme';
      wallet.pushUpdate();
      await tester.pump();
      expect(tester.widget<TextField>(_label).controller!.text, 'Acme');

      // An in-progress edit survives an external update, and handing out still
      // writes the displayed label back even if it matches the pre-import text.
      await tester.enterText(_label, 'Rent');
      await tester.pump();
      wallet.labels[_address24] = 'Other';
      wallet.pushUpdate();
      await tester.pump();
      expect(tester.widget<TextField>(_label).controller!.text, 'Rent');

      await tester.enterText(_label, 'Acme');
      await tester.pump();
      await tester.tap(find.text('Show QR code'));
      await tester.pumpAndSettle();
      expect(wallet.labels[_address24], 'Acme');
    },
    variant: macOS,
  );

  testWidgets('an address the wallet can\'t mark shared shows no QR code', (
    tester,
  ) async {
    final wallet = await _pumpHome(
      tester,
      setUp: (wallet) =>
          wallet.sharingFails = StateError('the database is locked'),
    );
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Show QR code'));
    await tester.pumpAndSettle();
    expect(wallet.shared, isEmpty);
    expect(find.byType(PrettyQrView), findsNothing);
    expect(
      find.textContaining('Handing out the address failed.'),
      findsOneWidget,
    );
  }, variant: macOS);

  testWidgets('Verify on device asks the devices for the address showing', (
    tester,
  ) async {
    final wallet = await _pumpHome(tester);
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Verify on device'));
    await _settlePrompt(tester);
    expect(wallet.labels[_address24], 'Rent');
    expect(wallet.shared, [24]);
    expect(wallet.verified, [24]);
    await tester.tap(find.text('Sender has correct address'));
    await _settlePrompt(tester);
    expect(find.text('You checked this address on a device.'), findsOneWidget);
  }, variant: macOS);

  testWidgets('Next address moves past the address showing', (tester) async {
    final next = FakeReceiveAddress(25, fakeOtherAddress);
    await _pumpHome(tester, setUp: (wallet) => wallet.receiveInfos[25] = next);
    await _openReceive(tester);
    await tester.enterText(_label, 'Typed for #24');
    await tester.pump();
    await tester.tap(find.text('Next address'));
    await tester.pumpAndSettle();
    expect(find.text('Receive address #25'), findsOneWidget);
    expect(
      find.textContaining('0/0/25', findRichText: true),
      findsOneWidget,
      reason: 'its derivation path',
    );
    expect(
      tester.widget<TextField>(_label).controller!.text,
      isEmpty,
      reason: 'a label typed and never saved went with #24',
    );
  }, variant: macOS);

  testWidgets('a used address warns and points at Next address', (
    tester,
  ) async {
    await _pumpHome(
      tester,
      setUp: (wallet) => wallet.receiveInfos[24] = FakeReceiveAddress(
        24,
        fakeSendAddress,
        used: true,
      ),
    );
    await _openReceive(tester);
    expect(find.text('This address was paid already.'), findsOneWidget);
    expect(find.textContaining('Next address gives'), findsOneWidget);
  }, variant: macOS);

  testWidgets('a used address with a payment shows when it was paid', (
    tester,
  ) async {
    final twoHoursAgo =
        DateTime.now()
            .subtract(const Duration(hours: 2))
            .millisecondsSinceEpoch ~/
        1000;
    await _pumpHome(
      tester,
      txState: TxState(
        txs: [_Payment('paid', sats: 5000, seconds: twoHoursAgo)],
        balance: 5000,
        untrustedPendingBalance: 0,
      ),
      setUp: (wallet) => wallet.receiveInfos[24] = FakeReceiveAddress(
        24,
        fakeSendAddress,
        used: true,
      ),
    );
    await _openReceive(tester);
    expect(find.text('This address was paid 2 hours ago.'), findsOneWidget);
    expect(find.text('This address was paid already.'), findsNothing);
  }, variant: macOS);

  testWidgets('nothing moves the pane while a copy is written, and the '
      'check is of the address copied', (tester) async {
    final copied = Completer<void>();
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = (call.arguments as Map)['text'] as String?;
          await copied.future;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final wallet = await _pumpHome(
      tester,
      setUp: (wallet) => wallet
        ..sharing = Completer()
        ..receiveInfos[25] = FakeReceiveAddress(25, fakeOtherAddress),
    );
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Copy'));
    await tester.pump();
    // Next address stays off both while marking shared and while writing the
    // clipboard.
    expect(_button(tester, 'Next address').enabled, isFalse);
    wallet.sharing!.complete();
    await tester.pump();
    expect(_button(tester, 'Next address').enabled, isFalse);
    copied.complete();
    await _settlePrompt(tester);
    expect(clipboard, _address24);
    expect(wallet.shared, [24]);
    expect(wallet.verified, [24]);
  }, variant: macOS);

  testWidgets('closing the pane mid-copy skips the device check', (
    tester,
  ) async {
    final copied = Completer<void>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') await copied.future;
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final wallet = await _pumpHome(tester);
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Copy'));
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(DesktopReceivePane), findsNothing);

    copied.complete();
    await tester.pumpAndSettle();
    expect(wallet.verified, isEmpty);
    expect(tester.takeException(), isNull);
  }, variant: macOS);

  testWidgets('replacing the Receive task mid-copy skips the device check', (
    tester,
  ) async {
    final copied = Completer<void>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') await copied.future;
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final wallet = await _pumpHome(
      tester,
      setUp: (wallet) =>
          wallet.receiveInfos[25] = FakeReceiveAddress(25, fakeOtherAddress),
    );
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Copy'));
    await tester.pump();

    HomeContext.of(
      tester.element(find.byType(DesktopReceivePane)),
    )!.walletViews.open(wallet.keyId, const ReceiveTask(index: 25));
    await tester.pumpAndSettle();
    expect(find.text('Receive address #25'), findsOneWidget);

    copied.complete();
    await tester.pumpAndSettle();
    expect(wallet.verified, isEmpty);
    expect(tester.takeException(), isNull);
  }, variant: macOS);

  testWidgets('two quick taps on Verify start one check', (tester) async {
    final wallet = await _pumpHome(
      tester,
      setUp: (wallet) => wallet.sharing = Completer(),
    );
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Verify on device'));
    await tester.tap(find.text('Verify on device'));
    wallet.sharing!.complete();
    await _settlePrompt(tester);
    expect(wallet.verified, [24]);
  }, variant: macOS);

  testWidgets('closing the pane takes the device prompt down and stops the '
      'check', (tester) async {
    final wallet = await _pumpHome(tester);
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Verify on device'));
    await _settlePrompt(tester);
    expect(find.text('Verify address on device'), findsOneWidget);

    // The pane goes from under the prompt, as when the wallet is deleted.
    HomeContext.of(
      tester.element(find.byType(DesktopReceivePane)),
    )!.walletViews.close(wallet.keyId);
    await _settlePrompt(tester);
    expect(find.byType(DesktopReceivePane), findsNothing);
    expect(find.text('Verify address on device'), findsNothing);
    expect(wallet.protocolCancels, 1);
  }, variant: macOS);

  testWidgets('lastPaidAt picks the latest payment to the address', (
    tester,
  ) async {
    final address = FakeReceiveAddress(24, fakeSendAddress, used: true);
    expect(
      lastPaidAt([_Payment('other', sats: 0, seconds: 9000)], address),
      isNull,
    );
    final paid = lastPaidAt([
      _Payment('other', sats: 0, seconds: 9000),
      _Payment('latest', sats: 5000, seconds: 3000),
      _Payment('earlier', sats: 5000, seconds: 1000),
      _Payment('unseen', sats: 5000, seconds: null),
    ], address);
    expect(paid, DateTime.fromMillisecondsSinceEpoch(3000 * 1000));
  });

  testWidgets('nothing is copied until the address is marked shared', (
    tester,
  ) async {
    final clipboard = _Clipboard(tester);
    final wallet = await _pumpHome(
      tester,
      setUp: (wallet) => wallet.sharing = Completer(),
    );
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent');
    await tester.pump();
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(wallet.labels[_address24], 'Rent', reason: 'saved first');
    expect(clipboard.text, isNull);
    expect(wallet.verified, isEmpty);
    wallet.sharing!.complete();
    await _settlePrompt(tester);
    expect(clipboard.text, _address24);
    expect(wallet.verified, [24]);
  }, variant: macOS);

  testWidgets('Next address goes to the next address the wallet hands out', (
    tester,
  ) async {
    final wallet = await _pumpHome(
      tester,
      setUp: (wallet) => wallet
        ..receiveInfos[30] = FakeReceiveAddress(30, fakeOtherAddress)
        ..nextReceive = 30,
    );
    HomeContext.of(
      tester.element(find.byType(TxTable)),
    )!.walletViews.open(wallet.keyId, const ReceiveTask(index: 24));
    await tester.pumpAndSettle();
    expect(find.text('Receive address #24'), findsOneWidget);
    await tester.tap(find.text('Next address'));
    await tester.pumpAndSettle();
    expect(find.text('Receive address #30'), findsOneWidget);
  }, variant: macOS);

  testWidgets('Next address stops before the wallet gap limit', (tester) async {
    final wallet = await _pumpHome(
      tester,
      setUp: (wallet) {
        for (var i = 25; i <= 45; i++) {
          wallet.receiveInfos[i] = FakeReceiveAddress(i, fakeOtherAddress);
        }
      },
    );
    await _openReceive(tester);
    for (var i = 0; i < 19; i++) {
      await tester.tap(find.text('Next address'));
      await tester.pump();
    }
    expect(find.text('Receive address #43'), findsOneWidget);
    expect(_button(tester, 'Next address').enabled, isFalse);

    // Once the wallet advances nextAddress past #43, Next address enables again.
    wallet.nextReceive = 44;
    wallet.pushUpdate();
    await tester.pump();
    expect(_button(tester, 'Next address').enabled, isTrue);
    await tester.tap(find.text('Next address'));
    await tester.pumpAndSettle();
    expect(find.text('Receive address #44'), findsOneWidget);
  }, variant: macOS);

  testWidgets('an address the wallet can\'t derive opens no pane', (
    tester,
  ) async {
    final wallet = await _pumpHome(tester);
    HomeContext.of(tester.element(find.byType(TxTable)))!.walletViews.open(
      wallet.keyId,
      const ReceiveTask(index: 99, verify: true),
    );
    await tester.pump();
    // Not even for the frame before the pane closes.
    expect(find.text('Receive address #24'), findsNothing);
    await tester.pumpAndSettle();
    expect(find.byType(DesktopReceivePane), findsNothing);
    expect(wallet.shared, isEmpty);
    expect(wallet.verified, isEmpty);
  }, variant: macOS);

  testWidgets('Receive greys out while Receive is open', (tester) async {
    final menu = NativeMenu(tester);
    await _pumpHome(tester);
    await _openReceive(tester);
    expect(menu.item('Receive…')!['enabled'], isFalse);
  }, variant: macOS);

  testWidgets('Receive greys out while Send is open', (tester) async {
    final menu = NativeMenu(tester);
    await _pumpHome(tester);
    expect(menu.item('Receive…')!['enabled'], isTrue);
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    expect(menu.item('Receive…')!['enabled'], isFalse);
  }, variant: macOS);

  testWidgets('the pane fits the smallest window', (tester) async {
    await loadAppFonts(tester);
    final wallet = await _pumpHome(
      tester,
      window: desktopMinWindowSize,
      setUp: (wallet) => wallet.receiveInfos[24] = FakeReceiveAddress(
        24,
        fakeOwnedAddress,
        used: true,
      ),
    );
    await _openReceive(tester);
    await tester.enterText(_label, 'Rent for March ' * 10);
    await tester.pump();
    await tester.tap(find.text('Show QR code'));
    await tester.pumpAndSettle();
    expect(wallet.shared, [24]);
    expect(find.byType(PrettyQrView), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: desktops);

  testWidgets(
    'phones still receive from the sheet',
    (tester) async {
      await _pumpHome(tester, window: const Size(390, 844));
      await _openReceive(tester);
      expect(find.byType(ReceivePage), findsOneWidget);
      expect(find.byType(DesktopReceivePane), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}
