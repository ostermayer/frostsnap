import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/electrum_server_settings.dart';
import 'package:frostsnap/servers/chain_status.dart';
import 'package:frostsnap/servers/offline_banner.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:google_fonts/google_fonts.dart';

import 'server_fakes.dart';

const _ready = NodeCheck.ready(software: 'rbitcoin 0.10.5', height: 890123);
const _noIndex =
    'The node runs without an address index. For rbitcoin, restart it with '
    '--sh-index.';
const _local = 'tcp://127.0.0.1:50001';

/// Loads the fonts of the app, so that text has its real size.
Future<ThemeData> loadAppTheme() async {
  GoogleFonts.config.allowRuntimeFetching = false;
  final icons = FontLoader('MaterialIcons')
    ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
  await icons.load();
  final base = ThemeData(
    colorScheme: ColorScheme.fromSeed(
      brightness: Brightness.dark,
      seedColor: seedColor,
    ),
  );
  final text = GoogleFonts.notoSansTextTheme(base.textTheme);
  await GoogleFonts.pendingFonts([GoogleFonts.notoSansMono(), text]);
  return base.copyWith(textTheme: text);
}

/// Everything a scene may do after its page is shown.
typedef Steps = Future<void> Function(WidgetTester, FakeSettings);

class Scene {
  final ElectrumServer server;
  final ChainStatusState state;
  final String? problem;
  final ProblemKind kind;
  final int? syncingAt;
  final Widget? page;
  final Steps? steps;

  const Scene(
    this.server, {
    this.state = ChainStatusState.connected,
    this.problem,
    this.kind = ProblemKind.unreachable,
    this.syncingAt,
    this.page,
    this.steps,
  });

  Future<void> show(
    WidgetTester tester, {
    required Size size,
    required double textScale,
    required ThemeData theme,
  }) async {
    final settings = FakeSettings(server);
    settings.status.add(
      statusOf(
        server,
        state,
        problem: problem,
        kind: kind,
        syncingAt: syncingAt,
      ),
    );
    await pumpPage(
      tester,
      settings,
      page ?? const ElectrumServerSettingsPage(),
      size: size,
      textScale: textScale,
      theme: theme,
    );
    await settle(tester);
    await steps?.call(tester, settings);
    await settle(tester);
  }
}

Steps _setup([String? address, NodeCheck? check, Steps? then]) =>
    (tester, settings) async {
      await tester.tapText('My own node');
      if (address == null) return;
      await tester.enterText(find.byType(TextField), address);
      await tester.tapText('Test connection');
      if (check == null) return;
      await tester.answer(settings.answers.last, check);
      await then?.call(tester, settings);
    };

Steps _tap(String text) =>
    (tester, _) => tester.tapText(text);

Steps _find(List<FoundNode> nodes) => (tester, settings) async {
  await tester.tapText('My own node');
  // Only a desktop can search.
  final button = find.text('Find node on this computer');
  if (button.evaluate().isEmpty) return;
  await tester.tapText('Find node on this computer');
  await tester.answer(settings.answers.last, nodes);
};

const _bitcoin = BitcoinNetwork.bitcoin;
const _banner = Column(children: [OfflineBanner(network: _bitcoin)]);

Widget _sheet(ElectrumServer server) => ServerStatusSheet(
  network: _bitcoin,
  lastStatus: statusOf(server, ChainStatusState.disconnected),
);

/// The states of the server screens, by name.
final serverScenes = <String, Scene>{
  'page-public': Scene(publicServer),
  'page-own-node': Scene(ownNode),
  'page-own-node-away': Scene(
    ownNode,
    state: ChainStatusState.disconnected,
    problem: refused,
  ),
  'page-own-node-syncing': Scene(ownNode, syncingAt: 700000),
  'page-question': Scene(upgradeQuestion, state: ChainStatusState.idle),
  'page-unreadable': Scene(unreadable, state: ChainStatusState.idle),
  'question': Scene(
    upgradeQuestion,
    state: ChainStatusState.idle,
    steps: _tap('Choose'),
  ),
  'setup': Scene(publicServer, steps: _setup()),
  'setup-testing': Scene(publicServer, steps: _setup('localhost:50001')),
  'setup-ready': Scene(
    publicServer,
    steps: _setup('192.168.1.50:50001', _ready),
  ),
  'setup-syncing': Scene(
    publicServer,
    steps: _setup(
      '192.168.1.50:50001',
      const NodeCheck.syncing(height: 700000, tipTime: 1700000000),
    ),
  ),
  'setup-missing-index': Scene(
    publicServer,
    steps: _setup('localhost:50001', const NodeCheck.missingAddressIndex()),
  ),
  'setup-failed': Scene(
    publicServer,
    steps: _setup('localhost:50001', const NodeCheck.failed(refused)),
  ),
  'setup-certificate': Scene(
    publicServer,
    steps: _setup(
      'ssl://umbrel.local:50002',
      NodeCheck.certificatePromptNeeded(
        certificateFor('ssl://umbrel.local:50002'),
      ),
    ),
  ),
  'setup-found': Scene(
    publicServer,
    steps: _find([
      const FoundNode(url: _local, check: _ready),
      const FoundNode(
        url: 'tcp://[::1]:50001',
        check: NodeCheck.missingAddressIndex(),
      ),
      FoundNode(
        url: 'ssl://127.0.0.1:50002',
        check: NodeCheck.certificatePromptNeeded(
          certificateFor('ssl://127.0.0.1:50002'),
        ),
      ),
    ]),
  ),
  'setup-found-nothing': Scene(publicServer, steps: _find([])),
  'unencrypted-home': Scene(
    publicServer,
    steps: _setup('192.168.1.50:50001', _ready, _tap('Use my node')),
  ),
  'unencrypted-internet': Scene(
    publicServer,
    steps: _setup('node.example.com:50001', _ready, _tap('Use my node')),
  ),
  'go-public': Scene(ownNode, steps: _tap('Public servers')),
  'explorer': Scene(ownNode, steps: _tap('Block explorer')),
  'explorer-custom': Scene(
    ownNode,
    steps: (tester, _) async {
      await tester.tapText('Block explorer');
      await tester.tapText('My own explorer');
    },
  ),
  'wallet-own-node-away': Scene(
    ownNode,
    state: ChainStatusState.disconnected,
    problem: refused,
    page: _banner,
  ),
  'wallet-own-node-syncing': Scene(ownNode, syncingAt: 700000, page: _banner),
  'wallet-own-node-not-ready': Scene(
    ownNode,
    state: ChainStatusState.disconnected,
    problem: _noIndex,
    kind: ProblemKind.notReady,
    page: _banner,
  ),
  'wallet-held': Scene(unreadable, state: ChainStatusState.idle, page: _banner),
  'sheet-own-node-away': Scene(
    ownNode,
    state: ChainStatusState.disconnected,
    problem: refused,
    page: _sheet(ownNode),
  ),
  'sheet-public': Scene(publicServer, page: _sheet(publicServer)),
  'sheet-held': Scene(
    upgradeQuestion,
    state: ChainStatusState.idle,
    page: _sheet(upgradeQuestion),
  ),
};

/// Declares a test on each shape of screen, with the platform that goes with
/// it.
void testOnScreens(
  String name,
  Future<void> Function(WidgetTester tester, Size size) body,
) {
  for (final (size, platform) in [
    (phone, TargetPlatform.android),
    (desktop, TargetPlatform.linux),
  ]) {
    testWidgets('$name at ${size.width.toInt()}', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        await body(tester, size);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}
