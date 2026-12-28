import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/servers/chain_status.dart';
import 'package:frostsnap/servers/offline_banner.dart';
import 'package:frostsnap/servers/own_node_setup.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

import 'support/rust_lib.dart';
import 'support/server_fakes.dart';

const _syncing =
    'Your node is still syncing (block 700,000), so your balance may be out '
    'of date.';
const _question = 'May Frostsnap use a public server?';

void main() {
  setUpAll(initRustLibForTests);

  group('the status sheet', () {
    Future<FakeSettings> open(
      WidgetTester tester,
      ElectrumServer server,
      ChainStatus status,
    ) async {
      final settings = FakeSettings(server);
      settings.status.add(status);
      await pumpPage(
        tester,
        settings,
        ServerStatusSheet(network: BitcoinNetwork.bitcoin, lastStatus: status),
      );
      return settings;
    }

    testWidgets('has one row for my node', (tester) async {
      final settings = await open(
        tester,
        ownNode,
        statusOf(ownNode, ChainStatusState.disconnected, problem: refused),
      );
      expect(find.text('My node'), findsOneWidget);
      expect(find.text('Backup Server'), findsNothing);
      expect(find.textContaining('Not using public servers'), findsOneWidget);
      expect(find.textContaining(refused), findsOneWidget);
      await tester.tap(find.byType(Switch));
      await tester.tapText('Try again');
      expect(settings.calls, ['enable none', 'connect primary']);
    });

    testWidgets('says that my node is still syncing', (tester) async {
      final status = statusOf(
        ownNode,
        ChainStatusState.connected,
        syncingAt: 700000,
      );
      await open(tester, ownNode, status);
      expect(find.textContaining('Connected. $_syncing'), findsOneWidget);
    });

    testWidgets('has both servers in public mode', (tester) async {
      final settings = await open(
        tester,
        publicServer,
        statusOf(publicServer, ChainStatusState.connected, onBackup: true),
      );
      final dots = find.bySemanticsLabel(RegExp('Connected|Not in use'));
      expect(dots, findsNWidgets(2));
      await tester.tap(find.byType(Switch).last);
      expect(settings.calls, ['enable primaryOnly']);
    });

    testWidgets('a server that is off can\'t be connected to', (tester) async {
      final server = serverWith(
        mode: ServerMode.public,
        enabled: ElectrumEnabled.primaryOnly,
      );
      final settings = await open(
        tester,
        server,
        statusOf(server, ChainStatusState.connected),
      );
      await tester.tap(find.text(backup));
      await settle(tester);
      expect(settings.calls, isEmpty);
      await tester.tap(find.text(primary));
      expect(settings.calls, ['connect primary']);
    });

    testWidgets('leads to the question while held', (tester) async {
      await open(
        tester,
        upgradeQuestion,
        statusOf(upgradeQuestion, ChainStatusState.idle),
      );
      expect(find.byType(Switch), findsNothing);
      await tester.tapText('Choose');
      expect(find.text(_question), findsOneWidget);
    });
  });

  testWidgets('the icon says why there is no connection', (tester) async {
    for (final (status, words) in [
      (
        statusOf(ownNode, ChainStatusState.disconnected),
        'My node, Disconnected: $node. Not using public servers.',
      ),
      (
        statusOf(ownNode, ChainStatusState.connected, syncingAt: 700000),
        'My node, Connected: $node. $_syncing',
      ),
      (
        statusOf(upgradeQuestion, ChainStatusState.idle),
        'Offline until you choose a server',
      ),
      (
        statusOf(unreadable, ChainStatusState.idle),
        'Your server settings can\'t be read',
      ),
      (
        statusOf(publicServer, ChainStatusState.connected, onBackup: true),
        'Connected: $backup',
      ),
    ]) {
      await pumpPage(
        tester,
        FakeSettings(publicServer),
        ChainStatusIcon(chainStatus: status),
      );
      expect(find.byTooltip(words), findsOneWidget);
    }
  });

  group('under the balance', () {
    Future<FakeSettings> open(
      WidgetTester tester,
      ElectrumServer server,
    ) async {
      final settings = FakeSettings(server);
      await pumpPage(
        tester,
        settings,
        const OfflineBanner(network: BitcoinNetwork.bitcoin),
      );
      await settle(tester);
      return settings;
    }

    testWidgets('the question comes once and stays within reach', (
      tester,
    ) async {
      final settings = await open(tester, upgradeQuestion);
      expect(find.text(_question), findsOneWidget);
      await tester.tapAt(const Offset(200, 5));
      await settle(tester);
      expect(find.text(_question), findsNothing);
      expect(settings.calls, isEmpty, reason: 'closing answers nothing');
      expect(find.textContaining('may be out of date'), findsOneWidget);

      // Another wallet and back.
      settings.show(ownNode);
      await settle(tester);
      settings.show(upgradeQuestion);
      await settle(tester);
      expect(find.text(_question), findsNothing);
      await tester.tapText('Choose');
      expect(find.text(_question), findsOneWidget);
    });

    testWidgets('unreadable settings offer both ways', (tester) async {
      await open(tester, unreadable);
      expect(find.textContaining('stays offline'), findsOneWidget);
      expect(find.text('Public servers'), findsOneWidget);
      await tester.tapText('My own node');
      expect(find.byType(OwnNodeSetup), findsOneWidget);
    });

    testWidgets('my node being away is said until it is back', (tester) async {
      final settings = await open(tester, ownNode);
      const words = 'Not using public servers. Your balance may be out of date';
      expect(find.textContaining(words), findsNothing);
      settings.status.add(statusOf(ownNode, ChainStatusState.disconnected));
      await settle(tester);
      expect(find.textContaining(words), findsOneWidget);
      expect(find.textContaining('VPN'), findsOneWidget, reason: 'on a phone');
      settings.status.add(statusOf(ownNode, ChainStatusState.connecting));
      await settle(tester);
      expect(find.textContaining(words), findsOneWidget);
      settings.status.add(statusOf(ownNode, ChainStatusState.connected));
      await settle(tester);
      expect(find.textContaining(words), findsNothing);
    });

    testWidgets('my node still syncing is said until it is done', (
      tester,
    ) async {
      final settings = await open(tester, ownNode);
      settings.status.add(
        statusOf(ownNode, ChainStatusState.connected, syncingAt: 700000),
      );
      await settle(tester);
      expect(find.text('Connected. $_syncing'), findsOneWidget);
      settings.status.add(statusOf(ownNode, ChainStatusState.connected));
      await settle(tester);
      expect(find.byType(Card), findsNothing);
    });

    testWidgets('says what is wrong, and advises a VPN only for a way there', (
      tester,
    ) async {
      final settings = await open(tester, ownNode);
      for (final (kind, title, advice) in [
        (ProblemKind.unreachable, 'Can\'t reach your node', findsOneWidget),
        (ProblemKind.notReady, 'Your node isn\'t ready', findsNothing),
        (ProblemKind.unusable, 'Can\'t use your node', findsNothing),
      ]) {
        settings.status.add(
          statusOf(
            ownNode,
            ChainStatusState.disconnected,
            problem: 'why $kind',
            kind: kind,
          ),
        );
        await settle(tester);
        expect(find.text(title), findsOneWidget);
        expect(find.textContaining('why $kind'), findsOneWidget);
        expect(find.textContaining('VPN'), advice);
      }
    });

    testWidgets('public servers being away looks as before', (tester) async {
      final settings = await open(tester, publicServer);
      settings.status.add(
        statusOf(publicServer, ChainStatusState.disconnected),
      );
      await settle(tester);
      expect(find.byType(Card), findsNothing);
    });

    testWidgets('a desktop is not told to go home', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        final settings = await open(tester, ownNode);
        settings.status.add(statusOf(ownNode, ChainStatusState.disconnected));
        await settle(tester);
        expect(find.textContaining('VPN'), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}
