import 'dart:async';
import 'dart:typed_data';

import 'package:confetti/confetti.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/wallet_views.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/id_ext.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/backup_run.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/device_list.dart';
import 'package:frostsnap/src/rust/api/firmware.dart';
import 'package:frostsnap/src/rust/api/init.dart';
import 'package:frostsnap/src/rust/api/labels.dart';
import 'package:frostsnap/src/rust/api/psbt_manager.dart';
import 'package:frostsnap/src/rust/api/send.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/signing.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_list_controller.dart';

import 'fakes.dart';
import 'send_fakes.dart';

/// One wallet as the home screen sees it, for pumping the real [WalletHome]
/// without a coordinator. Needs the Rust library for ids and network names.
class FakeHomeWallet {
  final String name;
  final TxState txState;
  final bool backupsUnfinished;
  final int strandedCoins;

  /// Signed but not broadcast, shown above the history.
  final List<Transaction> unbroadcasted;

  final List<Coin> coins;

  /// Coins whose freeze the wallet refuses, by `txid:vout`.
  final Set<String> refuseFreezing;

  /// Every freeze the app asked for, as `txid:vout frozen: bool`.
  final frozenCalls = <String>[];

  /// Receive indices the app marked as handed out.
  final shared = <int>[];

  /// Change indices the app marked as handed out.
  final sharedChange = <int>[];

  /// What marking an address handed out throws, if anything.
  Object? sharingFails;

  /// When set, marking an address handed out waits for this, as a database
  /// write does.
  Completer<void>? sharing;

  /// Labels by what they name: a txid, an address or a `txid:vout`.
  final labels = <String, String>{};

  /// Each label file the app imported, with the wallet it went to. Every
  /// wallet here shares the first one's [SuperWallet], as the app's wallets
  /// of one network share theirs.
  final imported = <(MasterAppkey, String)>[];

  /// Wallet updates after the first, which the wallet pushes when something
  /// it lists changes without a transaction.
  final _updates = StreamController<TxState>.broadcast();

  /// Pushes a wallet update, like a label import or a chain sync.
  void pushUpdate([TxState? state]) => _updates.add(state ?? txState);

  /// Signing sessions starting or ending, as the coordinator signals them.
  final signingSignals = StreamController<void>.broadcast();

  /// How often the address list was read.
  var addressReads = 0;

  /// Receive indices the app asked a device to show.
  final verified = <int>[];

  /// How often the app stopped a device protocol.
  var protocolCancels = 0;

  /// Whether the one device is plugged in.
  bool devicePlugged = true;

  /// Receive addresses the wallet derives beyond the bridge's test address,
  /// #24, by index.
  final receiveInfos = <int, AddressInfo>{};

  /// The receive address the wallet hands out next.
  int nextReceive = 24;

  /// Each send form the app opened, the latest last.
  final sendForms = <FakeSendForm>[];

  /// The labels each send was committed with.
  final committedLabels = <String>[];

  /// The devices a send of this wallet signs with.
  final signers = FakeSignerSelection();
  final List<AddressRow> receiveRows;
  final List<AddressRow> changeRows;

  late final masterAppkey = MasterAppkey(
    field0: U8Array65(Uint8List(65)..[1] = name.hashCode & 0xff),
  );
  late final KeyId keyId = masterAppkey.keyId();
  late final frostKey = _FakeFrostKey(this);
  late final superWallet = _FakeSuperWallet(this);

  FakeHomeWallet(
    this.name, {
    required this.txState,
    this.backupsUnfinished = false,
    this.strandedCoins = 0,
    this.unbroadcasted = const [],
    this.coins = const [],
    this.refuseFreezing = const {},
    this.receiveRows = const [],
    this.changeRows = const [],
  });

  BackupRun get backupRun => BackupRun(
    devices: [
      BackupDevice(
        deviceId: DeviceId(field0: U8Array33(Uint8List(33))),
        shareIndex: 1,
        complete: !backupsUnfinished,
      ),
    ],
  );
}

class _FakeFrostKey implements FrostKey {
  final FakeHomeWallet wallet;

  _FakeFrostKey(this.wallet);

  @override
  String keyName() => wallet.name;

  @override
  KeyId keyId() => wallet.keyId;

  @override
  MasterAppkey masterAppkey() => wallet.masterAppkey;

  @override
  BitcoinNetwork? bitcoinNetwork() => BitcoinNetwork.bitcoin;

  @override
  List<AccessStructure> accessStructures() => [_FakeAccessStructure()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSuperWallet implements SuperWallet {
  final FakeHomeWallet wallet;

  _FakeSuperWallet(this.wallet);

  @override
  BitcoinNetwork get network => BitcoinNetwork.bitcoin;

  @override
  Stream<TxState> subTxState({required MasterAppkey masterAppkey}) async* {
    yield wallet.txState;
    yield* wallet._updates.stream;
  }

  @override
  int height() => 285123;

  /// Each coin with the label the wallet shows for it: its own, else its
  /// address's, else the one it was made with.
  @override
  List<Coin> listCoins({required MasterAppkey masterAppkey}) => [
    for (final coin in wallet.coins)
      Coin(
        outpoint: coin.outpoint,
        value: coin.value,
        address: coin.address,
        isChange: coin.isChange,
        derivationIndex: coin.derivationIndex,
        confirmationHeight: coin.confirmationHeight,
        confirmationTime: coin.confirmationTime,
        frozen: coin.frozen,
        label:
            wallet.labels['${coin.outpoint}'] ??
            wallet.labels[coin.address] ??
            coin.label,
      ),
  ];

  @override
  List<AddressRow> addressRows({
    required Coordinator coord,
    required MasterAppkey masterAppkey,
    required bool change,
  }) {
    wallet.addressReads++;
    if (change) return [for (final row in wallet.changeRows) _labelled(row)];
    final rows = [for (final row in wallet.receiveRows) _labelled(row)];
    final next = rows.lastOrNull;
    if (next == null || !wallet.shared.contains(next.index)) return rows;
    // Handing out the next address reveals the one after it, as the wallet does.
    AddressRow at(AddressRow row, int index, bool isNext) => AddressRow(
      index: index,
      address: row.address,
      isChange: row.isChange,
      used: index == row.index && row.used,
      txCount: index == row.index ? row.txCount : 0,
      balance: index == row.index ? row.balance : 0,
      isNext: isNext,
      label: row.label,
    );
    return [
      for (final row in rows.take(rows.length - 1)) row,
      at(next, next.index, false),
      at(next, next.index + 1, true),
    ];
  }

  @override
  Future<bool> markAddressShared({
    required MasterAppkey masterAppkey,
    required int derivationIndex,
    required bool receive,
  }) async {
    await wallet.sharing?.future;
    if (wallet.sharingFails case final error?) throw error;
    // As the wallet does, a newly shared address pushes a wallet update, and
    // a change address handed out moves the change row marked next.
    final shared = receive ? wallet.shared : wallet.sharedChange;
    final alreadyShared = shared.contains(derivationIndex);
    if (!alreadyShared) shared.add(derivationIndex);
    if (!alreadyShared || !receive) wallet._updates.add(wallet.txState);
    return alreadyShared;
  }

  static String _key(LabelRefFfi r) => switch (r) {
    LabelRefFfi_Tx(:final field0) => field0,
    LabelRefFfi_Addr(:final field0) => field0,
    LabelRefFfi_Output(:final field0) => field0,
  };

  @override
  String? label({required MasterAppkey masterAppkey, required LabelRefFfi r}) =>
      wallet.labels[_key(r)];

  @override
  String? txLabel({required MasterAppkey masterAppkey, required String txid}) =>
      wallet.labels[txid];

  /// As the wallet does, a blank label clears, and every change pushes an
  /// update so the rows redraw.
  @override
  void setLabel({
    required MasterAppkey masterAppkey,
    required LabelRefFfi r,
    required String label,
  }) {
    final key = _key(r);
    final trimmed = label.trim();
    if (trimmed.isEmpty) {
      wallet.labels.remove(key);
    } else {
      wallet.labels[key] = trimmed;
    }
    wallet._updates.add(wallet.txState);
  }

  @override
  void setTxLabel({
    required MasterAppkey masterAppkey,
    required Transaction tx,
    required String label,
  }) => setLabel(
    masterAppkey: masterAppkey,
    r: LabelRefFfi.tx(tx.txid),
    label: label,
  );

  /// The wallet's labels as one line, named for the wallet they came from.
  @override
  Future<String> exportLabels({
    required Coordinator coord,
    required MasterAppkey masterAppkey,
  }) async => '{"type":"tx","ref":"${masterAppkey.keyId().toHex()}"}\n';

  @override
  Future<ImportSummaryFfi> importLabels({
    required Coordinator coord,
    required MasterAppkey masterAppkey,
    required String text,
  }) async {
    wallet.imported.add((masterAppkey, text));
    return const ImportSummaryFfi(
      labelsSet: 1,
      freezesChanged: 0,
      skippedMalformed: 0,
      skippedNotStored: 0,
      skippedUnknownType: 0,
      skippedNotInWallet: 0,
      skippedOtherWallet: 0,
      labelsTruncated: 0,
      addressesRevealed: 0,
      skippedAmbiguous: 0,
      keptSendLabels: 0,
    );
  }

  /// The row of the wallet's own `address`, receive or change, as Receive
  /// opens it.
  @override
  AddressInfo? ownedAddressInfo({
    required MasterAppkey masterAppkey,
    required Address address,
  }) {
    final text = address.toString();
    for (final row in [...wallet.receiveRows, ...wallet.changeRows]) {
      if (row.address == text) {
        return _FakeAddressInfo(row.index, address, external: !row.isChange);
      }
    }
    return null;
  }

  /// `row` with the label the wallet keeps on its address.
  AddressRow _labelled(AddressRow row) => AddressRow(
    index: row.index,
    address: row.address,
    isChange: row.isChange,
    used: row.used,
    txCount: row.txCount,
    balance: row.balance,
    isNext: row.isNext,
    label: wallet.labels[row.address],
  );

  @override
  int addressScanAhead() => 50;

  @override
  int addressGapLimit() => 20;

  @override
  BuildTxState? buildTx({
    required Coordinator coord,
    required MasterAppkey masterAppkey,
  }) {
    final form = FakeSendForm();
    wallet.sendForms.add(form);
    return form;
  }

  /// The fake wallet owns [fakeOwnedAddress], and calls it by its name.
  @override
  String? ownedAddressLabel({
    required MasterAppkey masterAppkey,
    required String addressStr,
  }) => addressStr == fakeOwnedAddress ? wallet.name : null;

  /// Records the label, then refuses, which ends a send before signing the
  /// way a coin spent mid-send ends one.
  @override
  UnsignedTx commitSend({
    required Coordinator coord,
    required SendPlan plan,
    required String label,
  }) {
    wallet.committedLabels.add(label);
    throw StateError('stop before signing');
  }

  /// The bridge's test address, #24, and any address a test adds.
  @override
  AddressInfo? getAddressInfo({
    required MasterAppkey masterAppkey,
    required int index,
  }) =>
      wallet.receiveInfos[index] ??
      (index == 24 ? SuperWallet.testAddressInfo() : null);

  @override
  AddressInfo nextAddress({required MasterAppkey masterAppkey}) =>
      getAddressInfo(masterAppkey: masterAppkey, index: wallet.nextReceive)!;

  @override
  void setCoinFrozen({
    required MasterAppkey masterAppkey,
    required OutPoint outpoint,
    required bool frozen,
  }) {
    if (wallet.refuseFreezing.contains('$outpoint')) {
      throw StateError('that coin was just spent');
    }
    wallet.frozenCalls.add('$outpoint frozen: $frozen');
    // As the wallet does, the coin list changes and an update says so.
    final coins = wallet.coins;
    final at = coins.indexWhere((coin) => '${coin.outpoint}' == '$outpoint');
    if (at < 0) return;
    final coin = coins[at];
    coins[at] = Coin(
      outpoint: coin.outpoint,
      value: coin.value,
      address: coin.address,
      isChange: coin.isChange,
      derivationIndex: coin.derivationIndex,
      confirmationHeight: coin.confirmationHeight,
      confirmationTime: coin.confirmationTime,
      frozen: frozen,
      label: coin.label,
    );
    wallet._updates.add(wallet.txState);
  }

  @override
  Future<(int, int)> gapStrandedValue({
    required MasterAppkey masterAppkey,
    required double feerate,
  }) async => (wallet.strandedCoins, wallet.strandedCoins * 15000);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCoordinator implements Coordinator {
  final List<FakeHomeWallet> wallets;

  _FakeCoordinator(this.wallets);

  FakeHomeWallet? _wallet(KeyId keyId) =>
      wallets.where((w) => w.keyId == keyId).firstOrNull;

  @override
  FrostKey? getFrostKey({required KeyId keyId}) => _wallet(keyId)?.frostKey;

  @override
  Stream<BackupRun> backupStream({required KeyId keyId}) =>
      Stream.value(_wallet(keyId)!.backupRun);

  @override
  BackupRun getBackupRun({required KeyId keyId}) => _wallet(keyId)!.backupRun;

  @override
  Stream<void> subSigningSessionSignals({required KeyId keyId}) async* {
    yield null;
    yield* _wallet(keyId)!.signingSignals.stream;
  }

  @override
  Stream<VerifyAddressProtocolState> verifyAddress({
    required KeyId keyId,
    required int addressIndex,
  }) {
    _wallet(keyId)!.verified.add(addressIndex);
    return const Stream.empty();
  }

  @override
  Future<void> cancelProtocol() async => wallets.first.protocolCancels++;

  @override
  SignerSelection signerSelection({required AccessStructure accessStructure}) =>
      wallets.first.signers;

  @override
  List<UnbroadcastedTx> unbroadcastedTxs({
    required SuperWallet sWallet,
    required MasterAppkey masterAppkey,
  }) => [
    for (final tx in wallets.first.unbroadcasted) _FakeUnbroadcastedTx(tx),
  ];

  @override
  DeviceListState deviceListState() => DeviceListState(
    devices: [if (wallets.first.devicePlugged) plugged],
    unlisted: const [],
    stateId: 0,
  );

  @override
  Stream<DeviceListUpdate> subDeviceEvents() => _deviceEvents.stream;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A receive address of the fake wallet at `index`, paying `address`.
class FakeReceiveAddress implements AddressInfo {
  @override
  final int index;
  @override
  final Address address;
  @override
  final bool used;
  @override
  final bool revealed;

  FakeReceiveAddress(
    this.index,
    String address, {
    this.used = false,
    this.revealed = false,
  }) : address = Address.fromString(
         s: address,
         network: BitcoinNetwork.bitcoin,
       )!;

  @override
  bool get external => true;

  @override
  Uint32List get derivationPath => Uint32List.fromList([0, 0, index]);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// One of the wallet's addresses, as Receive reads it.
class _FakeAddressInfo implements AddressInfo {
  @override
  final int index;
  @override
  final Address address;
  @override
  final bool external;

  _FakeAddressInfo(this.index, this.address, {required this.external});

  @override
  bool get used => false;

  @override
  bool get revealed => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Held by the one device plugged in.
class _FakeAccessStructure implements AccessStructure {
  @override
  List<DeviceId> devices() => [plugged.id];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The one device plugged in.
final plugged = ConnectedDevice(
  name: 'Frosty',
  firmware: FirmwareVersion(
    digest: Sha256Digest(field0: U8Array32(Uint8List(32))),
  ),
  id: DeviceId(field0: U8Array33(Uint8List(33)..[0] = 2)),
  recoveryMode: const RecoveryMode.off(),
  genuine: const GenuineStatus.unverified(firmwareSupportsCheck: true),
);

final _deviceEvents = StreamController<DeviceListUpdate>.broadcast(sync: true);
var _deviceStateId = 0;

/// Plugs or unplugs the fake device and notifies every active device prompt.
void setFakeDevicePlugged(FakeHomeWallet wallet, bool isPlugged) {
  wallet.devicePlugged = isPlugged;
  _deviceEvents.add(
    DeviceListUpdate(
      changes: const [],
      state: DeviceListState(
        devices: [if (isPlugged) plugged],
        unlisted: const [],
        stateId: ++_deviceStateId,
      ),
    ),
  );
}

/// An outpoint the app keys by its `txid:vout` text, which is all it reads.
class FakeOutPoint implements OutPoint {
  final String key;

  FakeOutPoint(this.key);

  @override
  String toString() => key;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUnbroadcastedTx implements UnbroadcastedTx {
  @override
  final Transaction tx;

  _FakeUnbroadcastedTx(this.tx);

  @override
  ActiveSignSession? get activeSession => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakePsbtManager implements PsbtManager {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HomeSettings extends FakeSettings {
  final List<FakeHomeWallet> wallets;

  _HomeSettings(this.wallets, {super.displaySettings})
    : super(
        chainStatus: (_) => Stream.value(
          const ChainStatus(
            // The longest default server.
            primaryUrl: 'ssl://bitcoin-mainnet.blockstream.info:50002',
            backupUrl: 'ssl://electrum.acinq.co:50002',
            onBackup: false,
            state: ChainStatusState.connected,
          ),
        ),
      );

  @override
  SuperWallet getSuperWallet({required BitcoinNetwork network}) =>
      wallets.first.superWallet;
}

/// The real home screen over [wallets], with the first one selected.
///
/// Installs a fake [coord]; call once per test file, since [GlobalStreams]
/// reads it once.
Widget fakeHome(
  List<FakeHomeWallet> wallets, {
  ThemeData? theme,
  Stream<DisplaySettings>? displaySettings,
}) {
  coord = _FakeCoordinator(wallets);
  // GlobalStreams subscribes once per test file. Running that subscription in
  // the root zone keeps it alive after the first test's FakeAsync zone ends,
  // so later tests in the same file can plug and unplug devices.
  Zone.root.run(() => GlobalStreams.deviceListSubject);
  setFakeDevicePlugged(wallets.first, wallets.first.devicePlugged);
  final settings = _HomeSettings(wallets, displaySettings: displaySettings);
  final appCtx = AppCtx(settings: settings, psbtManager: _FakePsbtManager());
  final controller = WalletListController(
    keyStream: Stream.value(
      KeyState(keys: [for (final w in wallets) w.frostKey], restoring: []),
    ),
  );
  return FrostsnapContext(
    logStream: const Stream.empty(),
    appCtx: appCtx,
    child: SettingsContext(
      settings: settings,
      child: SuperWalletContext(
        appCtx: appCtx,
        child: MaterialApp(
          navigatorKey: rootNavKey,
          theme: theme,
          home: HomeContext(
            scaffoldKey: GlobalKey(),
            walletListController: controller,
            confettiController: ConfettiController(),
            walletViews: WalletViews(),
            child: const WalletHome(),
          ),
        ),
      ),
    ),
  );
}
