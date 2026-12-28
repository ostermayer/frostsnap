import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:rxdart/rxdart.dart';

const node = 'tcp://192.168.1.50:50001';
const primary = 'ssl://primary.example:50002';
const backup = 'ssl://backup.example:50002';

ElectrumServer serverWith({
  BitcoinNetwork network = BitcoinNetwork.bitcoin,
  ServerMode? mode,
  HeldReason? held,
  String? url,
  ElectrumEnabled enabled = ElectrumEnabled.all,
  BlockExplorer explorer = const BlockExplorer.none(),
  BlockExplorer publicExplorer = const BlockExplorer.mempoolSpace(),
  String? txUrlBase,
}) => ElectrumServer(
  network: network,
  mode: mode,
  held: held,
  url: url ?? (mode == ServerMode.public ? primary : node),
  backupUrl: backup,
  enabled: enabled,
  publicUrl: primary,
  explorer: explorer,
  publicExplorer: publicExplorer,
  txUrlBase: txUrlBase,
);

final publicServer = serverWith(
  mode: ServerMode.public,
  explorer: const BlockExplorer.mempoolSpace(),
  txUrlBase: 'https://mempool.space/tx/',
);
final ownNode = serverWith(
  mode: ServerMode.ownNode,
  enabled: ElectrumEnabled.primaryOnly,
);
final upgradeQuestion = serverWith(held: HeldReason.upgradeQuestion);
final unreadable = serverWith(held: HeldReason.unreadableSettings);

ChainStatus statusOf(
  ElectrumServer server,
  ChainStatusState state, {
  String? problem,
  ProblemKind kind = ProblemKind.unreachable,
  int? syncingAt,
  bool onBackup = false,
}) => ChainStatus(
  mode: server.mode,
  held: server.held,
  primaryUrl: server.held == null ? server.url : '',
  backupUrl: server.mode == ServerMode.public ? server.backupUrl : '',
  onBackup: onBackup,
  state: state,
  problem: problem == null ? null : ConnProblem(kind: kind, text: problem),
  syncingAt: syncingAt,
);

const refused =
    'The node refused the connection. It may be stopped or still doing its '
    'first sync.';

/// Like the one from Rust, which names only the host.
UntrustedCertificate certificateFor(String url) => UntrustedCertificate(
  fingerprint: 'ab' * 32,
  serverUrl: Uri.parse(url).host,
  isChanged: false,
  certificateDer: Uint8List.fromList([1, 2, 3]),
);

/// Settings whose calls are recorded as text and answered by the test.
class FakeSettings implements Settings {
  final calls = <String>[];
  final answers = <Completer<Object?>>[];
  final servers = BehaviorSubject<ElectrumSettings>();
  final status = BehaviorSubject<ChainStatus>();
  final developer = BehaviorSubject.seeded(
    const DeveloperSettings(developerMode: false),
  );

  FakeSettings(ElectrumServer server) {
    show(server);
  }

  void show(ElectrumServer server) =>
      servers.add(ElectrumSettings(electrumServers: [server]));

  Future<T> _call<T>(String call) async {
    calls.add(call);
    answers.add(Completer());
    return await answers.last.future as T;
  }

  @override
  Future<NodeCheck> testOwnNode({
    required BitcoinNetwork network,
    required String url,
  }) => _call('test $url');

  @override
  Future<List<FoundNode>> findOwnNodes({required BitcoinNetwork network}) =>
      _call('find');

  @override
  Future<void> trustElectrumCertificate({
    required BitcoinNetwork network,
    required String serverUrl,
    required List<int> certificate,
  }) => _call('trust $serverUrl $certificate');

  @override
  Future<void> useOwnNode({
    required BitcoinNetwork network,
    required String url,
  }) => _call('use $url');

  @override
  Future<void> usePublicServers({
    required BitcoinNetwork network,
    required String primary,
    required String backup,
  }) => _call('public $primary $backup');

  @override
  Future<void> keepPublicBackup({required BitcoinNetwork network}) =>
      _call('keep');

  @override
  Future<void> setElectrumEnabled({
    required BitcoinNetwork network,
    required ElectrumEnabled enabled,
  }) => _call('enable ${enabled.name}');

  @override
  Future<void> setElectrumServers({
    required BitcoinNetwork network,
    required String primary,
    required String backup,
  }) => _call('servers $primary $backup');

  @override
  Future<void> connectTo({
    required BitcoinNetwork network,
    required bool useBackup,
  }) => _call('connect ${useBackup ? 'backup' : 'primary'}');

  @override
  Future<void> setBlockExplorer({
    required BitcoinNetwork network,
    required BlockExplorer explorer,
  }) => _call('explorer $explorer');

  @override
  Stream<ElectrumSettings> subElectrumSettings() => servers;

  @override
  Stream<DeveloperSettings> subDeveloperSettings() => developer;

  @override
  Stream<DisplaySettings> subDisplaySettings() => const Stream.empty();

  @override
  Stream<ChainStatus> subscribeChainStatus({required BitcoinNetwork network}) =>
      status;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The two shapes of screen that everything must fit.
const phone = Size(390, 844);
const desktop = Size(1280, 800);

/// Shows [child] as a page of the app.
Future<void> pumpPage(
  WidgetTester tester,
  Settings settings,
  Widget child, {
  Size size = phone,
  double textScale = 1,
  ThemeData? theme,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    SettingsContext(
      settings: settings,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        navigatorKey: rootNavKey,
        theme:
            theme ??
            ThemeData(
              colorScheme: ColorScheme.fromSeed(
                brightness: Brightness.dark,
                seedColor: seedColor,
              ),
            ),
        home: Scaffold(
          body: SafeArea(child: SettingsContent(child: child)),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

/// Lets a tap or an answer take effect. `pumpAndSettle` would wait forever
/// for a progress indicator.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 250));
  }
}

extension Tapping on WidgetTester {
  Future<void> tapText(String text) async {
    final target = find.text(text).last;
    await ensureVisible(target);
    await pump();
    await tap(target);
    await settle(this);
  }

  Future<void> answer(Completer<Object?> call, Object? value) async {
    call.complete(value);
    await settle(this);
  }
}

bool isEnabled(WidgetTester tester, String button) => tester
    .widget<ButtonStyleButton>(
      find.ancestor(
        of: find.text(button).last,
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      ),
    )
    .enabled;
