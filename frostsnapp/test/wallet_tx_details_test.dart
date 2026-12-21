import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/copy_feedback.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/broadcast.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/device_list.dart';
import 'package:frostsnap/src/rust/api/psbt_manager.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/signing.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/frb_generated.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_tx_details.dart';

final _keyId = KeyId(field0: U8Array32(Uint8List(32)));
final _session = SignSessionId(field0: U8Array32(Uint8List(32)));
final _device = DeviceId(field0: U8Array33(Uint8List(33)));

class _FakeApi implements RustLibApi {
  /// How many times a PSBT export began: the export dialog names the transaction first.
  int exportsOpened = 0;

  @override
  KeyId crateApiMasterAppkeyKeyId({required MasterAppkey that}) => _keyId;

  @override
  Txid crateApiBitcoinComputeTxidOfPsbt({required Psbt psbt}) {
    exportsOpened += 1;
    return _FakeTxid();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAddress implements Address {
  @override
  String toString() =>
      'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeOwnOutput implements TxOutInfo {
  @override
  bool get isMine => true;

  @override
  int get vout => 0;

  @override
  int? get derivationIndex => 3;

  @override
  int get amount => 10000;

  @override
  Address? address({required BitcoinNetwork network}) => _FakeAddress();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeScriptBuf implements ScriptBuf {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A payment this wallet sent, to [scriptPubkey].
class _FakeSentOutput implements TxOutInfo {
  _FakeSentOutput(this.vout);

  @override
  final int vout;

  @override
  final ScriptBuf scriptPubkey = _FakeScriptBuf();

  @override
  bool get isMine => false;

  @override
  int get amount => 10000;

  @override
  Address? address({required BitcoinNetwork network}) => _FakeAddress();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSentTx extends _FakeTx {
  _FakeSentTx(this.outputs) : super(confirmations: 1);

  final List<TxOutInfo> outputs;

  @override
  List<TxOutInfo> recipients() => outputs;
}

class _FakeReceivedTx extends _FakeTx {
  _FakeReceivedTx() : super(confirmations: 1);

  @override
  int? balanceDelta() => 10000;

  @override
  List<TxOutInfo> recipients() => [_FakeOwnOutput()];
}

class _FakeTxid implements Txid {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeTx implements Transaction {
  _FakeTx({required this.confirmations, this.timestampSecs});

  @override
  int confirmations;
  final int? timestampSecs;

  @override
  String get txid => 'ab' * 32;

  @override
  Txid rawTxid() => _FakeTxid();

  @override
  int? timestamp() => timestampSecs;

  @override
  int? balanceDelta() => -10000;

  @override
  int? fee() => 200;

  @override
  double? get feerate => null;

  @override
  List<TxOutInfo> recipients() => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUnsignedTx implements UnsignedTx {
  @override
  bool canBroadcast() => true;

  @override
  Future<RTransaction> withSignatures({
    required List<EncodedSignature> signatures,
  }) async => _FakeRTransaction();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeFinishedSigning implements FinishedSigning {
  @override
  List<EncodedSignature> get signatures => [
    EncodedSignature(field0: U8Array64(Uint8List(64))),
  ];

  @override
  UnsignedTx get unsignedTx => _FakeUnsignedTx();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRTransaction implements RTransaction {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSigningBroadcast implements BehaviorBroadcastSigningState {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSigningBcast extends SigningStateBcast {
  _FakeSigningBcast(this.states) : super(field0: _FakeSigningBroadcast());

  final Stream<SigningState> states;

  @override
  Stream<SigningState> watch() => states;
}

/// A signing session this page starts; its states are what the test sends.
class _FakeHandle implements SigningSessionHandle {
  final states = StreamController<SigningState>.broadcast();

  @override
  SigningStateBcast subState() => _FakeSigningBcast(states.stream);

  @override
  SignSessionId sessionId() => _session;

  @override
  void cancel() {}

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCoordinator implements Coordinator {
  final handle = _FakeHandle();
  final forgotten = <SignSessionId>[];

  @override
  Future<SigningSessionHandle> startSigningTx({
    required AccessStructureRef accessStructureRef,
    required UnsignedTx unsignedTx,
    required List<DeviceId> devices,
    required SuperWallet superWallet,
  }) async => handle;

  @override
  Future<void> forgetFinishedSignSession({
    required SignSessionId ssid,
    required SuperWallet superWallet,
  }) async => forgotten.add(ssid);

  @override
  AccessStructure? getAccessStructure({required AccessStructureRef asRef}) =>
      null;

  @override
  String? getDeviceName({required DeviceId id}) => 'Frosty';

  @override
  DeviceListState deviceListState() =>
      const DeviceListState(devices: [], unlisted: [], stateId: 0);

  @override
  Stream<DeviceListUpdate> subDeviceEvents() => Stream.value(
    const DeviceListUpdate(
      changes: [],
      state: DeviceListState(devices: [], unlisted: [], stateId: 0),
    ),
  );

  @override
  FinishedSigning? finishedSigningForSession({
    required SignSessionId sessionId,
    required MasterAppkey masterAppkey,
  }) => _FakeFinishedSigning();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakePsbt implements Psbt {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakePsbtManager implements PsbtManager {
  _FakePsbtManager([this.psbt]);

  /// The PSBT saved for the signing session.
  final Psbt? psbt;

  @override
  Psbt? withSsid({required SignSessionId ssid}) => psbt;

  @override
  Psbt? withTxid({required Txid txid}) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSettings implements Settings {
  @override
  Stream<DeveloperSettings> subDeveloperSettings() => const Stream.empty();

  @override
  Stream<ElectrumSettings> subElectrumSettings() => const Stream.empty();

  @override
  Stream<DisplaySettings> subDisplaySettings() => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSuperWallet implements SuperWallet {
  /// Scripts another wallet of this app owns.
  final ours = <ScriptBuf>{};

  /// How many transactions went to the network.
  int broadcasts = 0;

  /// Why a PSBT may not leave the app, if it may not.
  Object? psbtRefusal;
  int psbtChecks = 0;

  @override
  void checkPsbtPaysNoUsedAddress({
    required Psbt psbt,
    required MasterAppkey masterAppkey,
  }) {
    psbtChecks += 1;
    if (psbtRefusal case final refusal?) throw refusal;
  }

  @override
  BitcoinNetwork get network => BitcoinNetwork.bitcoin;

  @override
  Future<void> broadcastTx({required RTransaction tx}) async => broadcasts++;

  @override
  TxState txState({required MasterAppkey masterAppkey}) =>
      TxState(txs: const [], balance: 0, untrustedPendingBalance: 0);

  @override
  bool isOwnAddress({required ScriptBuf spk}) => ours.contains(spk);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _api = _FakeApi();
final _coordinator = _FakeCoordinator();

void main() {
  setUpAll(() {
    RustLib.initMock(api: _api);
    coord = _coordinator;
  });

  testWidgets(
    'a reopened broadcastable transaction confirmed elsewhere offers no cancel or broadcast',
    (tester) async {
      final masterAppkey = MasterAppkey(field0: U8Array65(Uint8List(65)));
      final txStates = StreamController<TxState>.broadcast();
      addTearDown(txStates.close);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsContext(
              settings: _FakeSettings(),
              child: WalletContext(
                wallet: Wallet(
                  superWallet: _FakeSuperWallet(),
                  masterAppkey: masterAppkey,
                ),
                txStream: const Stream.empty(),
                backupStream: const Stream.empty(),
                signingSessionSignals: const Stream.empty(),
                child: TxDetailsPage.needsBroadcast(
                  txStates: txStates.stream,
                  txDetails: TxDetailsModel(
                    tx: _FakeTx(confirmations: 0),
                    now: DateTime.now(),
                  ),
                  psbtMan: _FakePsbtManager(),
                  signingParams: SigningFinished.of(
                    sessionId: _session,
                    masterAppkey: masterAppkey,
                  )!,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Signed'), findsOneWidget);
      expect(find.text('Cancel').hitTestable(), findsOneWidget);
      expect(find.text('Broadcast').hitTestable(), findsOneWidget);

      final nowSecs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      txStates.add(
        TxState(
          txs: [_FakeTx(confirmations: 1, timestampSecs: nowSecs)],
          balance: 0,
          untrustedPendingBalance: 0,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Sent'), findsOneWidget);
      expect(find.text('Cancel').hitTestable(), findsNothing);
      expect(find.text('Broadcast').hitTestable(), findsNothing);
    },
  );

  testWidgets('the address a payment was received at cannot be copied', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsContext(
            settings: _FakeSettings(),
            child: WalletContext(
              wallet: Wallet(
                superWallet: _FakeSuperWallet(),
                masterAppkey: MasterAppkey(field0: U8Array65(Uint8List(65))),
              ),
              txStream: const Stream.empty(),
              backupStream: const Stream.empty(),
              signingSessionSignals: const Stream.empty(),
              child: Builder(
                builder: (context) => buildDetailsColumn(
                  context,
                  txDetails: TxDetailsModel(
                    tx: _FakeReceivedTx(),
                    now: DateTime.now(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final receivedAt = find.text('Received at #3');
    expect(receivedAt, findsOneWidget);
    expect(
      find.ancestor(of: receivedAt, matching: find.byType(CopyListTile)),
      findsNothing,
    );
  });

  testWidgets('a payment to another wallet of ours cannot be copied from the '
      'sender\'s history', (tester) async {
    final toOtherWallet = _FakeSentOutput(0);
    final toSomeoneElse = _FakeSentOutput(1);
    final superWallet = _FakeSuperWallet()
      ..ours.add(toOtherWallet.scriptPubkey);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsContext(
            settings: _FakeSettings(),
            child: WalletContext(
              wallet: Wallet(
                superWallet: superWallet,
                masterAppkey: MasterAppkey(field0: U8Array65(Uint8List(65))),
              ),
              txStream: const Stream.empty(),
              backupStream: const Stream.empty(),
              signingSessionSignals: const Stream.empty(),
              child: Builder(
                builder: (context) => buildDetailsColumn(
                  context,
                  txDetails: TxDetailsModel(
                    tx: _FakeSentTx([toOtherWallet, toSomeoneElse]),
                    now: DateTime.now(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    ListTile row(String label) => tester.widget<ListTile>(
      find.ancestor(of: find.text(label), matching: find.byType(ListTile)),
    );
    expect(row('Recipient #0').onTap, isNull);
    expect(row('Recipient #1').onTap, isNotNull);
  });

  testWidgets('a signed PSBT that would pay an address twice is not exported', (
    tester,
  ) async {
    const refusal = 'Another transaction pays this address.';
    final masterAppkey = MasterAppkey(field0: U8Array65(Uint8List(65)));
    final superWallet = _FakeSuperWallet()..psbtRefusal = refusal;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: rootNavKey,
        home: Scaffold(
          body: SettingsContext(
            settings: _FakeSettings(),
            child: WalletContext(
              wallet: Wallet(
                superWallet: superWallet,
                masterAppkey: masterAppkey,
              ),
              txStream: const Stream.empty(),
              backupStream: const Stream.empty(),
              signingSessionSignals: const Stream.empty(),
              child: TxDetailsPage.needsBroadcast(
                txStates: const Stream.empty(),
                txDetails: TxDetailsModel(
                  tx: _FakeTx(confirmations: 0),
                  now: DateTime.now(),
                ),
                psbtMan: _FakePsbtManager(_FakePsbt()),
                signingParams: SigningFinished.of(
                  sessionId: _session,
                  masterAppkey: masterAppkey,
                )!,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('PSBT').hitTestable());
    await tester.pump();

    expect(superWallet.psbtChecks, 1);
    expect(_api.exportsOpened, 0);
    expect(find.text('Cannot export: $refusal'), findsOneWidget);
    // The snackbar times out on its own.
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  /// If the network later drops the transaction, its kept session is how it comes back,
  /// signed, with its Broadcast button.
  testWidgets('a transaction signed and broadcast from the page that started '
      'signing it keeps its session', (tester) async {
    final masterAppkey = MasterAppkey(field0: U8Array65(Uint8List(65)));
    final superWallet = _FakeSuperWallet();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsContext(
            settings: _FakeSettings(),
            child: WalletContext(
              wallet: Wallet(
                superWallet: superWallet,
                masterAppkey: masterAppkey,
              ),
              txStream: const Stream.empty(),
              backupStream: const Stream.empty(),
              signingSessionSignals: const Stream.empty(),
              child: TxDetailsPage(
                txStates: const Stream.empty(),
                txDetails: TxDetailsModel(
                  tx: _FakeTx(confirmations: 0),
                  now: DateTime.now(),
                ),
                psbtMan: _FakePsbtManager(),
                signingParams: StartSigning(
                  accessStructureRef: AccessStructureRef(
                    keyId: _keyId,
                    accessStructureId: AccessStructureId(
                      field0: U8Array32(Uint8List(32)),
                    ),
                  ),
                  devices: [_device],
                  unsignedTx: _FakeUnsignedTx(),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    _coordinator.handle.states.add(
      SigningState(
        sessionId: _session,
        gotShares: [_device],
        neededFrom: [_device],
        finishedSignatures: [
          EncodedSignature(field0: U8Array64(Uint8List(64))),
        ],
        connectedButNeedRequest: const [],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Broadcast').hitTestable());
    await tester.pumpAndSettle();

    expect(superWallet.broadcasts, 1);
    expect(_coordinator.forgotten, isEmpty);
  });
}
