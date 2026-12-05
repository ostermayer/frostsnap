import 'dart:async';

import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

/// Settings with fixed streams, so widgets that read [SettingsContext] can be
/// pumped without the Rust library.
class FakeSettings implements Settings {
  final Stream<ChainStatus> Function(BitcoinNetwork)? chainStatus;
  final Stream<DisplaySettings>? displaySettings;

  FakeSettings({this.chainStatus, this.displaySettings});

  @override
  Stream<DisplaySettings> subDisplaySettings() =>
      displaySettings ??
      Stream.value(const DisplaySettings(hideBalance: false));

  @override
  Stream<DeveloperSettings> subDeveloperSettings() =>
      Stream.value(const DeveloperSettings(developerMode: false));

  @override
  Stream<ElectrumSettings> subElectrumSettings() =>
      Stream.value(const ElectrumSettings(electrumServers: []));

  final _notificationSettings =
      StreamController<DesktopNotificationSettings>.broadcast();

  void _emitNotifications() {
    if (!_notificationSettings.isClosed) {
      _notificationSettings.add(
        DesktopNotificationSettings(
          desktopNotifications: _notifications,
          notificationAmounts: _notificationAmounts,
        ),
      );
    }
  }

  @override
  Stream<DesktopNotificationSettings> subNotificationSettings() async* {
    yield DesktopNotificationSettings(
      desktopNotifications: _notifications,
      notificationAmounts: _notificationAmounts,
    );
    yield* _notificationSettings.stream;
  }

  @override
  Stream<ChainStatus> subscribeChainStatus({required BitcoinNetwork network}) =>
      chainStatus!(network);

  @override
  Appearance? appearance() => null;

  @override
  bool hideBalance() => balanceHidden;

  @override
  Future<void> setHideBalance({required bool value}) async =>
      balanceHidden = value;

  bool balanceHidden = false;

  /// The notification settings, off as the app starts them.
  bool _notifications = false;
  bool _notificationAmounts = false;

  bool get notifications => _notifications;
  set notifications(bool value) {
    _notifications = value;
    _emitNotifications();
  }

  /// Changes the stored flag without emitting on [subNotificationSettings], to
  /// simulate the async gap before a stream listener hears an opt-out.
  void setNotificationsWithoutStream(bool value) {
    _notifications = value;
  }

  bool get notificationAmounts_ => _notificationAmounts;
  set notificationAmounts_(bool value) {
    _notificationAmounts = value;
    _emitNotifications();
  }

  @override
  bool desktopNotifications() => _notifications;

  @override
  Future<void> setDesktopNotifications({required bool value}) async {
    _notifications = value;
    if (!value) _notificationAmounts = false;
    _emitNotifications();
  }

  @override
  bool notificationAmounts() => _notificationAmounts;

  @override
  Future<void> setNotificationAmounts({required bool value}) async {
    _notificationAmounts = value;
    _emitNotifications();
  }

  /// Table layouts by wallet and table, as the settings store keeps them.
  final tableLayouts = <(KeyId, DesktopTable), TableLayout>{};

  @override
  TableLayout? tableLayout({
    required KeyId wallet,
    required DesktopTable table,
  }) => tableLayouts[(wallet, table)];

  @override
  Future<void> setTableLayout({
    required KeyId wallet,
    required DesktopTable table,
    required TableLayout layout,
  }) async => tableLayouts[(wallet, table)] = layout;

  @override
  bool isInDeveloperMode() => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeOutput implements TxOutInfo {
  @override
  final bool isMine;

  FakeOutput({required this.isMine});

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A transaction as the table sees it: its effect on our balance and where it
/// is on chain.
class FakeTx implements Transaction {
  @override
  final String txid;
  final int? delta;
  @override
  final int confirmations;
  final bool untrusted;
  final int? seconds;
  final List<bool> outputsMine;

  /// What the transaction paid in fees, when every coin it spends is known.
  final int? paidFee;

  FakeTx(
    this.txid, {
    required this.delta,
    this.confirmations = 1,
    this.untrusted = false,
    this.seconds = 1700000000,
    this.outputsMine = const [true],
    this.paidFee,
  });

  @override
  int? fee() => paidFee;

  @override
  int? balanceDelta() => delta;

  @override
  bool isUntrustedPending() => untrusted;

  @override
  int? timestamp() => seconds;

  /// Pays no one address the tests look at.
  @override
  int? sumInputsSpendingSpk({required ScriptBuf spk}) => null;

  @override
  int sumOutputsToSpk({required ScriptBuf spk}) => 0;

  @override
  List<TxOutInfo> recipients() => [
    for (final mine in outputsMine) FakeOutput(isMine: mine),
  ];

  /// A send spends the wallet's coins, which a lower balance stands in for.
  @override
  bool spendsOurs() => (delta ?? 0) < 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeKey implements FrostKey {
  final String name;

  FakeKey(this.name);

  @override
  String keyName() => name;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
