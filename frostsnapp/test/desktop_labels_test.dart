import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/id_ext.dart';
import 'package:frostsnap/labels_file.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_receive.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/native_menu.dart';
import 'support/rust_lib.dart';

const btc = 100000000;
const _receive0 =
    'bc1pp7w6kxnj7lzgm29pmuhezwl0vjdlcrthqukll5gn9xuqfq5n673smy4m63';
const _receive1 =
    'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr';
const _receive2 = 'bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq';
const _change0 = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';
final _coinKey = '${'cd' * 32}:0';

/// A wallet with a payment in and a send out, a coin, three receive
/// addresses and one change address, none labelled yet.
FakeHomeWallet labelsWallet({bool backupsUnfinished = false}) => FakeHomeWallet(
  'Family savings',
  backupsUnfinished: backupsUnfinished,
  coins: [
    Coin(
      outpoint: FakeOutPoint(_coinKey),
      value: 2 * btc,
      address: _receive0,
      isChange: false,
      derivationIndex: 24,
      confirmationHeight: 285000,
      confirmationTime: 1700000000,
      frozen: false,
    ),
  ],
  receiveRows: [
    AddressRow(
      index: 23,
      address: _receive1,
      isChange: false,
      used: true,
      txCount: 1,
      balance: 0,
      isNext: false,
    ),
    // The bridge's test address, the one receive address the fake derives.
    AddressRow(
      index: 24,
      address: _receive0,
      isChange: false,
      used: true,
      txCount: 1,
      balance: 2 * btc,
      isNext: false,
    ),
    AddressRow(
      index: 25,
      address: _receive2,
      isChange: false,
      used: false,
      txCount: 0,
      balance: 0,
      isNext: true,
    ),
  ],
  changeRows: [
    AddressRow(
      index: 0,
      address: _change0,
      isChange: true,
      used: false,
      txCount: 0,
      balance: 0,
      isNext: true,
    ),
  ],
  txState: TxState(
    txs: [
      FakeTx('paid', delta: 2 * btc),
      FakeTx('sent', delta: -btc, outputsMine: [false, true]),
    ],
    balance: btc,
    untrustedPendingBalance: 0,
  ),
);

/// The real home screen at the default window size, with `wallet` selected
/// above `others`.
Future<void> pumpWallet(
  WidgetTester tester,
  FakeHomeWallet wallet, {
  List<FakeHomeWallet> others = const [],
}) async {
  tester.view.physicalSize = desktopDefaultWindowSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    fakeHome([wallet, ...others], theme: appTheme(darkColorScheme())),
  );
  await settle(tester);
}

/// A desktop file picker, which names a path and leaves the app usable while
/// its dialog is open.
class _Picker extends FilePicker {
  /// Where the user saves. The picker answers when this completes.
  final Future<String?>? saveTo;

  /// The file the user opens. The picker answers when this completes.
  final Future<String?>? picked;

  _Picker({this.saveTo, this.picked});

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async => await saveTo;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    final path = await picked;
    if (path == null) return null;
    return FilePickerResult([
      PlatformFile(path: path, name: 'labels.jsonl', size: 0),
    ]);
  }
}

/// Lets a flow's file IO run until `done`, drawing frames as it goes: the
/// flow moves in the test's clock, while the files need real time.
Future<void> settleFiles(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await tester.runAsync(
      () => Future.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
  expect(done(), isTrue);
}

/// Lets the fake wallet's streams land.
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 2; i++) {
    await tester.pump(Duration.zero);
  }
}

/// Switches the wallet view with its key, as the user would.
Future<void> press(WidgetTester tester, LogicalKeyboardKey digit) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
  await tester.sendKeyEvent(digit);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  await settle(tester);
}

/// Opens the row menu on `text` and picks `item`.
Future<void> pickFromRowMenu(
  WidgetTester tester,
  Finder text,
  String item,
) async {
  await tester.tap(text, buttons: kSecondaryButton);
  await tester.pumpAndSettle();
  await tester.tap(find.text(item));
  await tester.pumpAndSettle();
}

/// Types `label` into the open label editor and saves it.
Future<void> saveLabel(WidgetTester tester, String label) async {
  await tester.enterText(
    find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    ),
    label,
  );
  await tester.pump();
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
}

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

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

void main() {
  setUpAll(initRustLibForTests);

  group('the File menu', () {
    late Directory folder;
    setUp(() => folder = Directory.systemTemp.createTempSync('labels_menu'));
    tearDown(() => folder.deleteSync(recursive: true));

    const file = '{"type":"addr","ref":"bc1q","label":"Rent"}\n';
    final spending = FakeHomeWallet(
      'Spending',
      txState: TxState(txs: const [], balance: 0, untrustedPendingBalance: 0),
    );

    testWidgets('exports the selected wallet\'s labels', (tester) async {
      final menu = NativeMenu(tester);
      final wallet = labelsWallet();
      final saved = File('${folder.path}/saved.jsonl');
      FilePicker.platform = _Picker(saveTo: Future.value(saved.path));
      await pumpWallet(tester, wallet, others: [spending]);

      await menu.select(tester, 'Export Labels…');
      await tester.pumpAndSettle();
      expect(find.text(exportWarning), findsOneWidget);
      await tester.tap(find.text('Save'));
      await settleFiles(
        tester,
        () => find.text('The labels were saved.').evaluate().isNotEmpty,
      );

      expect(
        await tester.runAsync(saved.readAsString),
        '{"type":"tx","ref":"${wallet.keyId.toHex()}"}\n',
      );
    }, variant: macOS);

    testWidgets('exports nothing once another wallet is selected', (
      tester,
    ) async {
      final menu = NativeMenu(tester);
      final saved = File('${folder.path}/saved.jsonl');
      final choice = Completer<String?>();
      FilePicker.platform = _Picker(saveTo: choice.future);
      await pumpWallet(tester, labelsWallet(), others: [spending]);

      await menu.select(tester, 'Export Labels…');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pump();
      // A desktop picker leaves the sidebar usable.
      await tester.tap(find.text('Spending'));
      await settle(tester);
      choice.complete(saved.path);
      const refused =
          'The wallet changed while the file was being picked, so nothing '
          'was saved.';
      await settleFiles(tester, () => find.text(refused).evaluate().isNotEmpty);

      expect(saved.existsSync(), isFalse);
    }, variant: macOS);

    testWidgets('imports into the selected wallet and says what changed', (
      tester,
    ) async {
      final menu = NativeMenu(tester);
      final wallet = labelsWallet();
      final picked = File('${folder.path}/picked.jsonl')
        ..writeAsStringSync(file);
      FilePicker.platform = _Picker(picked: Future.value(picked.path));
      await pumpWallet(tester, wallet, others: [spending]);

      await menu.select(tester, 'Import Labels…');
      await settleFiles(tester, () => find.text('Done').evaluate().isNotEmpty);

      expect(wallet.imported, [(wallet.masterAppkey, file)]);
      expect(find.text('The file updated 1 label.'), findsOneWidget);
    }, variant: macOS);

    testWidgets('imports nothing once another wallet is selected', (
      tester,
    ) async {
      final menu = NativeMenu(tester);
      final wallet = labelsWallet();
      final picked = File('${folder.path}/picked.jsonl')
        ..writeAsStringSync(file);
      final choice = Completer<String?>();
      FilePicker.platform = _Picker(picked: choice.future);
      await pumpWallet(tester, wallet, others: [spending]);

      await menu.select(tester, 'Import Labels…');
      // A desktop picker leaves the sidebar usable.
      await tester.tap(find.text('Spending'));
      await settle(tester);
      choice.complete(picked.path);
      await settleFiles(tester, () => find.text('Done').evaluate().isNotEmpty);

      expect(wallet.imported, isEmpty);
      expect(find.text(walletChanged), findsOneWidget);
    }, variant: macOS);
  });

  group('handing out an address', () {
    testWidgets('copying a receive address without a label opens Receive '
        'and copies nothing', (tester) async {
      final clipboard = _Clipboard(tester);
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);

      await pickFromRowMenu(tester, find.text(_receive0), 'Copy address');
      expect(find.byType(ReceivePage), findsOneWidget);
      expect(clipboard.text, isNull);
      expect(wallet.shared, isEmpty);
    }, variant: macOS);

    testWidgets('copying a receive address with a label marks it shared, '
        'then copies it', (tester) async {
      final clipboard = _Clipboard(tester);
      final wallet = labelsWallet()..labels[_receive0] = 'Rent';
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);

      await tester.tap(find.text(_receive0), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy address'));
      // The device check that follows animates without end, so the page
      // never settles.
      await settle(tester);
      expect(wallet.shared, [24]);
      expect(clipboard.text, _receive0);
      // Then the device checks it, as after Copy in Receive.
      await tester.pump(const Duration(seconds: 1));
      expect(wallet.verified, [24]);
    }, variant: macOS);

    testWidgets('copying a change address without a label opens Receive '
        'and copies nothing', (tester) async {
      final clipboard = _Clipboard(tester);
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();

      await pickFromRowMenu(
        tester,
        find.text(_change0),
        'Copy change address…',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Copy'));
      await tester.pumpAndSettle();
      expect(find.byType(ReceivePage), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ReceivePage),
          matching: find.text('Change #0'),
        ),
        findsWidgets,
        reason: 'the change address, not some other',
      );
      expect(clipboard.text, isNull);
      expect(wallet.sharedChange, isEmpty);

      // Receive hands the change address out once it has a label.
      await tester.enterText(find.widgetWithText(TextField, 'Label'), 'Kim');
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(ReceivePage),
          matching: find.text('Copy'),
        ),
      );
      await settle(tester);
      expect(wallet.labels[_change0], 'Kim');
      expect(wallet.sharedChange, [0]);
      expect(clipboard.text, _change0);
      await tester.pump(const Duration(seconds: 1));
    }, variant: macOS);

    testWidgets('copying a change address with a label marks it used, then '
        'copies it', (tester) async {
      final clipboard = _Clipboard(tester);
      final wallet = labelsWallet()..labels[_change0] = 'Refund to Kim';
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();

      await pickFromRowMenu(
        tester,
        find.text(_change0),
        'Copy change address…',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Copy'));
      await tester.pumpAndSettle();
      expect(wallet.sharedChange, [0]);
      expect(clipboard.text, _change0);
      expect(find.byType(ReceivePage), findsNothing);
    }, variant: macOS);

    testWidgets('copying a coin\'s address without a label opens Receive', (
      tester,
    ) async {
      final clipboard = _Clipboard(tester);
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit2);

      await pickFromRowMenu(tester, find.text('Receive #24'), 'Copy address');
      expect(find.byType(ReceivePage), findsOneWidget);
      expect(clipboard.text, isNull);
      expect(wallet.shared, isEmpty);
    }, variant: macOS);

    testWidgets('copying a coin\'s address with a label copies it', (
      tester,
    ) async {
      final clipboard = _Clipboard(tester);
      final wallet = labelsWallet()..labels[_receive0] = 'Rent';
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit2);

      await pickFromRowMenu(tester, find.text('Receive #24'), 'Copy address');
      expect(wallet.shared, [24]);
      expect(clipboard.text, _receive0);
      expect(find.byType(ReceivePage), findsNothing);
    }, variant: macOS);

    testWidgets('nothing is copied once another wallet is selected', (
      tester,
    ) async {
      final clipboard = _Clipboard(tester);
      final wallet = labelsWallet()
        ..labels[_receive0] = 'Rent'
        ..sharing = Completer();
      final spending = FakeHomeWallet(
        'Spending',
        txState: TxState(txs: const [], balance: 0, untrustedPendingBalance: 0),
      );
      await pumpWallet(tester, wallet, others: [spending]);
      await press(tester, LogicalKeyboardKey.digit3);

      await pickFromRowMenu(tester, find.text(_receive0), 'Copy address');
      // The user picks another wallet while the mark is being written.
      await tester.tap(find.text('Spending'));
      await settle(tester);
      wallet.sharing!.complete();
      await settle(tester);

      expect(wallet.shared, [24]);
      expect(clipboard.text, isNull);
      expect(find.byType(ReceivePage), findsNothing);
    }, variant: macOS);

    testWidgets('an address the wallet can\'t mark shared is never copied', (
      tester,
    ) async {
      final clipboard = _Clipboard(tester);
      final wallet = labelsWallet()
        ..labels[_receive0] = 'Rent'
        ..sharingFails = StateError('the database is locked');
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);

      await pickFromRowMenu(tester, find.text(_receive0), 'Copy address');
      expect(clipboard.text, isNull);
      expect(find.byType(ReceivePage), findsNothing);
      expect(
        find.textContaining('Handing out the address failed.'),
        findsOneWidget,
      );
    }, variant: macOS);

    testWidgets(
      'copying a coin\'s address asks about unfinished backups first',
      (tester) async {
        final clipboard = _Clipboard(tester);
        final wallet = labelsWallet(backupsUnfinished: true)
          ..labels[_receive0] = 'Rent';
        await pumpWallet(tester, wallet);
        await press(tester, LogicalKeyboardKey.digit2);

        await pickFromRowMenu(tester, find.text('Receive #24'), 'Copy address');
        expect(find.text('Secure your wallet'), findsOneWidget);
        expect(clipboard.text, isNull);
        expect(wallet.shared, isEmpty);
        expect(find.byType(ReceivePage), findsNothing);

        // Backing out of the reminder leaves the address unshared and uncopied.
        Navigator.of(tester.element(find.text('Secure your wallet'))).pop();
        await tester.pumpAndSettle();
        expect(clipboard.text, isNull);
        expect(wallet.shared, isEmpty);

        // Choosing Later goes ahead and copies the labelled coin's address.
        await pickFromRowMenu(tester, find.text('Receive #24'), 'Copy address');
        await tester.tap(find.text('Later'));
        await tester.pumpAndSettle();
        expect(wallet.shared, [24]);
        expect(clipboard.text, _receive0);
      },
      variant: macOS,
    );

    testWidgets(
      'copying a change address asks about unfinished backups first',
      (tester) async {
        final clipboard = _Clipboard(tester);
        final wallet = labelsWallet(backupsUnfinished: true)
          ..labels[_change0] = 'Refund to Kim';
        await pumpWallet(tester, wallet);
        await press(tester, LogicalKeyboardKey.digit3);
        await tester.tap(find.text('Change'));
        await tester.pumpAndSettle();

        await pickFromRowMenu(
          tester,
          find.text(_change0),
          'Copy change address…',
        );
        await tester.tap(find.widgetWithText(FilledButton, 'Copy'));
        await tester.pumpAndSettle();
        expect(find.text('Secure your wallet'), findsOneWidget);
        expect(clipboard.text, isNull);
        expect(wallet.sharedChange, isEmpty);

        // Backing out keeps the change address unused and uncopied.
        Navigator.of(tester.element(find.text('Secure your wallet'))).pop();
        await tester.pumpAndSettle();
        expect(clipboard.text, isNull);
        expect(wallet.sharedChange, isEmpty);

        // Choosing Later marks the change address used and copies the text.
        await pickFromRowMenu(
          tester,
          find.text(_change0),
          'Copy change address…',
        );
        await tester.tap(find.widgetWithText(FilledButton, 'Copy'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Later'));
        await tester.pumpAndSettle();
        expect(wallet.sharedChange, [0]);
        expect(clipboard.text, _change0);
      },
      variant: macOS,
    );

    testWidgets('Verify on device waits for a label', (tester) async {
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);

      await pickFromRowMenu(tester, find.text(_receive0), 'Verify on device');
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(ReceivePage), findsOneWidget);
      expect(wallet.verified, isEmpty);
      expect(wallet.shared, isEmpty);
    }, variant: macOS);
  });

  group('Edit label…', () {
    testWidgets('labels an address, and its row shows the label', (
      tester,
    ) async {
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);

      await pickFromRowMenu(tester, find.text(_receive1), 'Edit label…');
      expect(find.text('Address'), findsWidgets, reason: 'the editor\'s title');
      await saveLabel(tester, 'Rent from Sam');

      expect(wallet.labels, {_receive1: 'Rent from Sam'});
      expect(find.text('Rent from Sam'), findsOneWidget);
    }, variant: macOS);

    testWidgets('an address label can change but never go', (tester) async {
      final wallet = labelsWallet()..labels[_receive1] = 'Rent';
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);

      await pickFromRowMenu(tester, find.text(_receive1), 'Edit label…');
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        '  ',
      );
      await tester.pump();
      final save = tester.widget<TextButton>(
        find.widgetWithText(TextButton, 'Save'),
      );
      expect(save.onPressed, isNull);
    }, variant: macOS);

    testWidgets('labels a coin with its own label', (tester) async {
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit2);

      await pickFromRowMenu(tester, find.text('Receive #24'), 'Edit label…');
      await saveLabel(tester, 'Birthday gift');

      expect(wallet.labels, {_coinKey: 'Birthday gift'});
      expect(find.text('Birthday gift'), findsOneWidget, reason: 'the row');
    }, variant: macOS);

    testWidgets('labels a transaction, and a send\'s label stays required', (
      tester,
    ) async {
      final wallet = labelsWallet();
      await pumpWallet(tester, wallet);

      await pickFromRowMenu(tester, find.text('Received'), 'Edit label…');
      await saveLabel(tester, 'Salary');
      expect(wallet.labels, {'paid': 'Salary'});
      expect(find.text('Salary'), findsOneWidget);

      await pickFromRowMenu(tester, find.text('Sent'), 'Edit label…');
      final save = tester.widget<TextButton>(
        find.widgetWithText(TextButton, 'Save'),
      );
      expect(save.onPressed, isNull, reason: 'a send keeps its label');
    }, variant: macOS);

    testWidgets(
      'labelling the next receive address marks the address shared before saving',
      (tester) async {
        final wallet = labelsWallet();
        await pumpWallet(tester, wallet);
        await press(tester, LogicalKeyboardKey.digit3);

        await pickFromRowMenu(tester, find.text(_receive2), 'Edit label…');
        await saveLabel(tester, 'Invoice from Sam');

        expect(wallet.shared, [25]);
        expect(wallet.labels, {_receive2: 'Invoice from Sam'});
      },
      variant: macOS,
    );

    testWidgets(
      'labelling an unused change address marks the address used before saving',
      (tester) async {
        final wallet = labelsWallet();
        await pumpWallet(tester, wallet);
        await press(tester, LogicalKeyboardKey.digit3);
        await tester.tap(find.text('Change'));
        await tester.pumpAndSettle();

        await pickFromRowMenu(tester, find.text(_change0), 'Edit label…');
        await saveLabel(tester, 'Refund to Kim');

        expect(wallet.sharedChange, [0]);
        expect(wallet.labels, {_change0: 'Refund to Kim'});
      },
      variant: macOS,
    );

    testWidgets('an unshared address whose hand-out fails saves no label', (
      tester,
    ) async {
      final wallet = labelsWallet()
        ..sharingFails = StateError('the database is locked');
      await pumpWallet(tester, wallet);
      await press(tester, LogicalKeyboardKey.digit3);

      await pickFromRowMenu(tester, find.text(_receive2), 'Edit label…');
      await saveLabel(tester, 'Invoice from Sam');

      expect(wallet.labels, isEmpty);
      expect(
        find.textContaining('Handing out the address failed.'),
        findsOneWidget,
      );
    }, variant: macOS);
  });
}
