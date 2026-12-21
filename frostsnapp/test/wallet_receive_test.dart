import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/device_list.dart';
import 'package:frostsnap/src/rust/api/init.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/frb_generated.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_receive.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';

final _keyId = KeyId(field0: U8Array32(Uint8List(32)));

class _FakeApi implements RustLibApi {
  @override
  KeyId crateApiMasterAppkeyKeyId({required MasterAppkey that}) => _keyId;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAppCtx implements AppCtx {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeScriptBuf implements ScriptBuf {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAddress implements Address {
  _FakeAddress(this.text);
  final String text;

  @override
  String toString() => text;

  @override
  ScriptBuf spk() => _FakeScriptBuf();

  @override
  String bip21Uri({int? amount, String? label}) => 'bitcoin:$text';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAddressInfo implements AddressInfo {
  _FakeAddressInfo({
    required this.index,
    this.external = true,
    this.used = false,
    this.taken = false,
    this.revealed = true,
  }) : address = _FakeAddress(
         '${external ? 'bc1preceive' : 'bc1pchange'}${index.toString().padLeft(4, '0')}',
       );

  @override
  int index;
  @override
  bool external;
  @override
  bool used;
  @override
  bool taken;
  @override
  bool revealed;
  @override
  Address address;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A receive keychain: `peekNextAddress` names the next index, `shareNextAddress` reveals it,
/// `pay` marks one used, `inFlight` ones a signing session pays.
class _FakeSuperWallet implements SuperWallet {
  int revealed = 0;
  int shareCalls = 0;
  final paid = <int>{};
  final inFlight = <int>{};

  /// What the next share or peek throws, as when the database cannot be written.
  Object? failure;

  void pay(int index) => paid.add(index);

  _FakeAddressInfo info(int index) => _FakeAddressInfo(
    index: index,
    used: paid.contains(index),
    taken: paid.contains(index) || inFlight.contains(index),
    revealed: index < revealed,
  );

  @override
  AddressInfo peekNextAddress({required MasterAppkey masterAppkey}) {
    if (failure case final failure?) throw failure;
    return info(revealed);
  }

  @override
  AddressInfo shareNextAddress({required MasterAppkey masterAppkey}) {
    if (failure case final failure?) throw failure;
    shareCalls += 1;
    return info(revealed++);
  }

  @override
  AddressInfo? getAddressInfo({
    required MasterAppkey masterAppkey,
    required int index,
  }) => info(index);

  @override
  List<AddressInfo> addressesState({required MasterAppkey masterAppkey}) => [
    for (var i = revealed - 1; i >= 0; i--) info(i),
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAccessStructure implements AccessStructure {
  @override
  List<DeviceId> devices() => [DeviceId(field0: U8Array33(Uint8List(33)))];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeFrostKey implements FrostKey {
  @override
  List<AccessStructure> accessStructures() => [_FakeAccessStructure()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Enough of the coordinator for device verification, with its one device unplugged.
class _FakeCoordinator implements Coordinator {
  final verified = <int>[];
  int cancels = 0;

  @override
  FrostKey? getFrostKey({required KeyId keyId}) => _FakeFrostKey();

  @override
  DeviceListState deviceListState() =>
      const DeviceListState(devices: [], unlisted: [], stateId: 0);

  @override
  Stream<DeviceListUpdate> subDeviceEvents() => const Stream.empty();

  @override
  Stream<VerifyAddressProtocolState> verifyAddress({
    required KeyId keyId,
    required int addressIndex,
  }) {
    verified.add(addressIndex);
    return StreamController<VerifyAddressProtocolState>().stream;
  }

  @override
  Future<void> cancelProtocol() async => cancels += 1;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class Harness {
  final superWallet = _FakeSuperWallet();
  final txStates = StreamController<TxState>.broadcast();
  late final wallet = Wallet(
    superWallet: superWallet,
    masterAppkey: MasterAppkey(field0: U8Array65(Uint8List(65))),
  );

  Widget build({AddressInfo? address}) => MaterialApp(
    home: Scaffold(
      body: FrostsnapContext(
        appCtx: _FakeAppCtx(),
        logStream: const Stream.empty(),
        child: WalletContext(
          wallet: wallet,
          txStream: txStates.stream,
          backupStream: const Stream.empty(),
          signingSessionSignals: const Stream.empty(),
          child: ReceivePage(
            wallet: wallet,
            txStream: txStates.stream,
            address: address,
          ),
        ),
      ),
    ),
  );

  /// What a sync delivers after a payment: the page re-reads its address.
  Future<void> sync(WidgetTester tester) async {
    txStates.add(
      TxState(txs: const [], balance: 0, untrustedPendingBalance: 0),
    );
    await tester.pumpAndSettle();
  }
}

/// How the page shows receive address [index] once it is visible.
Finder shownAddress(int index) =>
    find.text(spacedHex('bc1preceive${index.toString().padLeft(4, '0')}'));

final copy = find.text('Copy');
final qr = find.text('QR Code');
final showAddress = find.text('Show address');
final newAddress = find.text('New address');
final verifyHint = find.text(
  'Plug in a device to verify the address on a device screen.',
);

/// Tall enough for the QR dialog's Done button.
void useTallScreen(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// The verify card's border animates forever, so a settle never comes.
Future<void> pumpVerify(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

/// A clipboard that finishes writing only when the returned completer completes.
Completer<void> slowClipboard(WidgetTester tester) {
  final written = Completer<void>();
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') await written.future;
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return written;
}

/// Past Copy's pause before it goes on to verify.
Future<void> pumpPastCopy(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

const paidNote =
    'This address received a payment. Frostsnap uses each address once.';
const takenNote =
    'Another transaction pays this address. Frostsnap uses each address once.';

/// Whether the button that opens the address list, which names the address shown, is
/// enabled. Each of the page's cards has one.
bool addressPickerEnabled(WidgetTester tester, int index) {
  final buttons = tester.widgetList<TextButton>(
    find.ancestor(
      of: find.text('Address #$index'),
      matching: find.byWidgetPredicate((widget) => widget is TextButton),
    ),
  );
  expect(buttons, isNotEmpty);
  return buttons.any((button) => button.onPressed != null);
}

void main() {
  late _FakeCoordinator fakeCoord;
  setUpAll(() => RustLib.initMock(api: _FakeApi()));
  setUp(() => coord = fakeCoord = _FakeCoordinator());

  testWidgets('opening Receive hands out nothing until the address is shared', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 4;
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();

    expect(find.text('Address #4'), findsWidgets);
    expect(shownAddress(4), findsNothing, reason: 'hidden until shared');
    expect(copy, findsOneWidget);
    expect(qr, findsOneWidget);
    expect(showAddress, findsOneWidget);
    expect(newAddress, findsNothing);
    await harness.sync(tester);
    expect(harness.superWallet.shareCalls, 0);

    await tester.tap(showAddress);
    await tester.pumpAndSettle();
    expect(harness.superWallet.shareCalls, 1);
    expect(shownAddress(4), findsOneWidget);
    expect(showAddress, findsNothing);
    expect(copy, findsOneWidget);
    expect(qr, findsOneWidget);

    // Opening the page again offers the next address, still hidden.
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    expect(find.text('Address #5'), findsWidgets);
    expect(shownAddress(5), findsNothing);
    expect(harness.superWallet.shareCalls, 1);
  });

  testWidgets('sharing an address another screen handed out meanwhile shares '
      'the next one instead', (tester) async {
    useTallScreen(tester);
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 4;
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    expect(find.text('Address #4'), findsWidgets);

    harness.superWallet.revealed = 5;
    await tester.tap(qr);
    await tester.pumpAndSettle();

    expect(find.byType(PrettyQrView), findsOneWidget);
    await tester.tap(find.text('Done'));
    await pumpVerify(tester);
    expect(find.text('Address #5'), findsWidgets);
    expect(find.text('Address #4'), findsNothing);
    expect(shownAddress(5), findsOneWidget);
    expect(fakeCoord.verified, [5], reason: 'Done goes on to verify it');
  });

  testWidgets('Verify on device hands the address out first', (tester) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 2;
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();

    await tester.tap(find.text('Verify Address'));
    await pumpVerify(tester);

    expect(harness.superWallet.shareCalls, 1);
    expect(fakeCoord.verified, [2]);
    expect(verifyHint, findsOneWidget);
  });

  testWidgets('an old address from the lookup has no Copy and no QR', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet
      ..revealed = 5
      ..pay(3);
    await tester.pumpWidget(
      harness.build(address: harness.superWallet.info(3)),
    );
    await tester.pumpAndSettle();

    expect(copy, findsNothing);
    expect(qr, findsNothing);
    expect(find.text('Used'), findsOneWidget);
    expect(find.text('Verify Address'), findsOneWidget);
    expect(newAddress, findsOneWidget);
    expect(harness.superWallet.shareCalls, 0);
  });

  /// Unused but already handed out once: still not shareable a second time.
  testWidgets('an unused old address has no Copy and no QR either', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 5;
    await tester.pumpWidget(
      harness.build(address: harness.superWallet.info(2)),
    );
    await tester.pumpAndSettle();

    expect(copy, findsNothing);
    expect(qr, findsNothing);
    expect(find.text('Unused'), findsOneWidget);
    expect(newAddress, findsOneWidget);
  });

  testWidgets('a change address is never shareable', (tester) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    await tester.pumpWidget(
      harness.build(address: _FakeAddressInfo(index: 2, external: false)),
    );
    await tester.pumpAndSettle();

    expect(copy, findsNothing);
    expect(qr, findsNothing);
    expect(find.text('Change address'), findsOneWidget);
    expect(newAddress, findsNothing);
  });

  /// Going back to this page's own unpaid address brings Copy back: it is the address this
  /// page handed out.
  testWidgets('the address list is read-only, and the page\'s own address '
      'stays shareable', (tester) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 3;
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    await tester.tap(showAddress);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Address #3').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('#1'));
    await tester.pumpAndSettle();

    expect(find.text('Address #1'), findsWidgets);
    expect(copy, findsNothing);
    expect(qr, findsNothing);
    expect(newAddress, findsOneWidget);

    await tester.tap(find.text('Address #1').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('#3'));
    await tester.pumpAndSettle();

    expect(find.text('Address #3'), findsWidgets);
    expect(shownAddress(3), findsOneWidget);
    expect(copy, findsOneWidget);
    expect(qr, findsOneWidget);
    expect(harness.superWallet.shareCalls, 1);
  });

  testWidgets('picking another address stops verifying the old one', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 3;
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Verify Address'));
    await pumpVerify(tester);
    expect(fakeCoord.verified, [3]);
    expect(fakeCoord.cancels, 0);

    await tester.tap(find.text('Address #3').hitTestable());
    await pumpVerify(tester);
    await tester.tap(find.text('#1'));
    await tester.pumpAndSettle();

    expect(fakeCoord.cancels, 1);
    expect(verifyHint, findsNothing);
  });

  testWidgets('getting a new address from an old one offers a fresh one', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 5;
    await tester.pumpWidget(
      harness.build(address: harness.superWallet.info(2)),
    );
    await tester.pumpAndSettle();

    await tester.tap(newAddress);
    await tester.pumpAndSettle();

    expect(find.text('Address #5'), findsWidgets);
    expect(copy, findsOneWidget);
    expect(qr, findsOneWidget);
    expect(harness.superWallet.shareCalls, 0, reason: 'nothing shared yet');
    await tester.tap(showAddress);
    await tester.pumpAndSettle();
    expect(harness.superWallet.shareCalls, 1);
    expect(shownAddress(5), findsOneWidget);
  });

  testWidgets('a failed New address says so while the old address is shown', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 5;
    await tester.pumpWidget(
      harness.build(address: harness.superWallet.info(2)),
    );
    await tester.pumpAndSettle();

    harness.superWallet.failure = 'disk full';
    await tester.tap(newAddress);
    await tester.pump();

    expect(find.textContaining("Couldn't get a new address"), findsOneWidget);
    expect(find.text('Address #2'), findsWidgets);
  });

  testWidgets('a payment to the shared address takes away Copy and QR', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    await tester.tap(showAddress);
    await tester.pumpAndSettle();
    expect(copy, findsOneWidget);

    harness.superWallet.pay(0);
    await harness.sync(tester);

    expect(copy, findsNothing);
    expect(qr, findsNothing);
    expect(find.text(paidNote), findsOneWidget);

    await tester.tap(newAddress);
    await tester.pumpAndSettle();
    expect(find.text('Address #1'), findsWidgets);
    expect(find.text('Address #0'), findsNothing);
    expect(copy, findsOneWidget);
    expect(qr, findsOneWidget);
  });

  testWidgets('an open QR code gives way to the notice once the address is '
      'paid, and Done does not go on to verify it', (tester) async {
    useTallScreen(tester);
    final harness = Harness();
    addTearDown(harness.txStates.close);
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    await tester.tap(qr);
    await tester.pumpAndSettle();
    expect(find.byType(PrettyQrView), findsOneWidget);

    harness.superWallet.pay(0);
    await harness.sync(tester);

    expect(find.byType(PrettyQrView), findsNothing);
    expect(find.text(paidNote), findsWidgets);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(fakeCoord.verified, isEmpty);
    expect(verifyHint, findsNothing);
  });

  testWidgets(
    'a payment before Copy goes on to verify stops the verification',
    (tester) async {
      final harness = Harness();
      addTearDown(harness.txStates.close);
      final clipboard = slowClipboard(tester);
      await tester.pumpWidget(harness.build());
      await tester.pumpAndSettle();
      await tester.tap(copy);
      await tester.pump();
      expect(harness.superWallet.shareCalls, 1);

      // No sync: the page must not rely on hearing of it.
      harness.superWallet.pay(0);
      clipboard.complete();
      await pumpPastCopy(tester);

      expect(fakeCoord.verified, isEmpty);
      expect(verifyHint, findsNothing);
      expect(find.text(paidNote), findsOneWidget);
    },
  );

  testWidgets('a payment while the device verifies the address cancels it', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Verify Address'));
    await pumpVerify(tester);
    expect(fakeCoord.verified, [0]);

    harness.superWallet.pay(0);
    harness.txStates.add(
      TxState(txs: const [], balance: 0, untrustedPendingBalance: 0),
    );
    await pumpVerify(tester);

    expect(fakeCoord.cancels, 1);
    expect(verifyHint, findsNothing);
  });

  testWidgets(
    'QR Code refuses a shared address paid without the page hearing',
    (tester) async {
      useTallScreen(tester);
      final harness = Harness();
      addTearDown(harness.txStates.close);
      await tester.pumpWidget(harness.build());
      await tester.pumpAndSettle();
      await tester.tap(showAddress);
      await tester.pumpAndSettle();

      harness.superWallet.pay(0);
      await tester.tap(qr);
      await tester.pumpAndSettle();

      expect(find.byType(PrettyQrView), findsNothing);
      expect(find.text(paidNote), findsOneWidget);
      expect(fakeCoord.verified, isEmpty);
    },
  );

  testWidgets('an address a signing session pays is not shared again', (
    tester,
  ) async {
    useTallScreen(tester);
    final harness = Harness();
    addTearDown(harness.txStates.close);
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    await tester.tap(showAddress);
    await tester.pumpAndSettle();

    harness.superWallet.inFlight.add(0);
    await tester.tap(copy);
    await pumpPastCopy(tester);

    expect(find.text('In use'), findsOneWidget);
    expect(copy, findsNothing);
    expect(qr, findsNothing);
    expect(fakeCoord.verified, isEmpty);
  });

  testWidgets('a slow Copy finishing after New address neither hands out nor '
      'verifies the new address', (tester) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    final clipboard = slowClipboard(tester);
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    await tester.tap(copy);
    await tester.pump();
    expect(harness.superWallet.shareCalls, 1);

    harness.superWallet.pay(0);
    await harness.sync(tester);
    await tester.tap(newAddress);
    await tester.pumpAndSettle();
    expect(find.text('Address #1'), findsWidgets);

    clipboard.complete();
    await pumpPastCopy(tester);

    expect(harness.superWallet.shareCalls, 1, reason: '#1 is still hidden');
    expect(shownAddress(1), findsNothing);
    expect(fakeCoord.verified, isEmpty);
  });

  testWidgets('a new wallet has no address list to open', (tester) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    expect(addressPickerEnabled(tester, 0), isFalse);

    await tester.tap(showAddress);
    await tester.pumpAndSettle();
    expect(addressPickerEnabled(tester, 0), isTrue);
  });

  testWidgets('an open QR code gives way to the notice once a signing session '
      'pays the address, and Done does not go on to verify it', (tester) async {
    useTallScreen(tester);
    final harness = Harness();
    addTearDown(harness.txStates.close);
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    await tester.tap(qr);
    await tester.pumpAndSettle();
    expect(find.byType(PrettyQrView), findsOneWidget);

    harness.superWallet.inFlight.add(0);
    await harness.sync(tester);

    expect(find.byType(PrettyQrView), findsNothing);
    expect(find.text(takenNote), findsWidgets);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(fakeCoord.verified, isEmpty);
  });

  testWidgets('a signing session paying the address the device verifies '
      'cancels it', (tester) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Verify Address'));
    await pumpVerify(tester);
    expect(fakeCoord.verified, [0]);

    harness.superWallet.inFlight.add(0);
    harness.txStates.add(
      TxState(txs: const [], balance: 0, untrustedPendingBalance: 0),
    );
    await pumpVerify(tester);

    expect(fakeCoord.cancels, 1);
    expect(verifyHint, findsNothing);
  });
}
