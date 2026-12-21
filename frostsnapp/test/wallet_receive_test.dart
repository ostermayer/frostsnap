import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/init.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/frb_generated.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_receive.dart';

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
  bool revealed;
  @override
  Address address;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A receive keychain: `shareNextAddress` reveals the next index, `pay` marks one used.
class _FakeSuperWallet implements SuperWallet {
  int revealed = 0;
  int shareCalls = 0;
  final paid = <int>{};

  void pay(int index) => paid.add(index);

  _FakeAddressInfo info(int index) => _FakeAddressInfo(
    index: index,
    used: paid.contains(index),
    revealed: index < revealed,
  );

  @override
  AddressInfo shareNextAddress({required MasterAppkey masterAppkey}) {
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

final copy = find.text('Copy');
final qr = find.text('QR Code');
final newAddress = find.text('New address');

void main() {
  setUpAll(() => RustLib.initMock(api: _FakeApi()));

  testWidgets('the Receive button shares a new address with Copy and QR', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 4;
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();

    expect(find.text('Address #4'), findsWidgets);
    expect(copy, findsOneWidget);
    expect(qr, findsOneWidget);
    expect(newAddress, findsNothing);

    // Rebuilds and syncs show the same address; only opening the page reveals one.
    await harness.sync(tester);
    expect(harness.superWallet.shareCalls, 1);
    expect(find.text('Address #4'), findsWidgets);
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

  testWidgets('an address picked from the list has no Copy and no QR', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    harness.superWallet.revealed = 3;
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    expect(copy, findsOneWidget);

    await tester.tap(find.text('Address #3').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('#1'));
    await tester.pumpAndSettle();

    expect(find.text('Address #1'), findsWidgets);
    expect(copy, findsNothing);
    expect(qr, findsNothing);
    expect(newAddress, findsOneWidget);
  });

  testWidgets('getting a new address from an old one shares a fresh one', (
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

    expect(harness.superWallet.shareCalls, 1);
    expect(find.text('Address #5'), findsWidgets);
    expect(copy, findsOneWidget);
    expect(qr, findsOneWidget);
  });

  testWidgets('a payment to the shared address takes away Copy and QR', (
    tester,
  ) async {
    final harness = Harness();
    addTearDown(harness.txStates.close);
    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();
    expect(copy, findsOneWidget);

    harness.superWallet.pay(0);
    await harness.sync(tester);

    expect(copy, findsNothing);
    expect(qr, findsNothing);
    expect(
      find.text(
        'This address received a payment. Frostsnap uses each address once.',
      ),
      findsOneWidget,
    );

    await tester.tap(newAddress);
    await tester.pumpAndSettle();
    expect(harness.superWallet.shareCalls, 2);
    expect(find.text('Address #1'), findsWidgets);
    expect(find.text('Address #0'), findsNothing);
    expect(copy, findsOneWidget);
    expect(qr, findsOneWidget);
  });
}
