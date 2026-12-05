import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

import 'explorers.dart';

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

  @override
  Stream<ChainStatus> subscribeChainStatus({required BitcoinNetwork network}) =>
      chainStatus!(network);

  @override
  bool hideBalance() => false;

  @override
  Appearance? appearance() => null;

  @override
  ElectrumServerCheck electrumServerCheck() => FakeServerCheck();

  @override
  ExplorerSettings explorerSettings() => mempoolExplorers;

  @override
  Stream<ExplorerSettings> subExplorerSettings() =>
      Stream.value(explorerSettings());

  @override
  bool isInDeveloperMode() => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Server tests and trust without a network: every server answers, and
/// every certificate is checked against the public authorities.
class FakeServerCheck implements ElectrumServerCheck {
  @override
  Future<ConnectionResult> test({
    required BitcoinNetwork network,
    required String url,
  }) async => const ConnectionResult.success();

  @override
  Future<ServerTrust> trust({
    required BitcoinNetwork network,
    required String url,
  }) async => const ServerTrust.publicAuthorities();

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

  FakeTx(
    this.txid, {
    required this.delta,
    this.confirmations = 1,
    this.untrusted = false,
    this.seconds = 1700000000,
    this.outputsMine = const [true],
  });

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
