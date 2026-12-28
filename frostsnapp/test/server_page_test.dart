import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/electrum_server_settings.dart';
import 'package:frostsnap/servers/own_node_setup.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

import 'support/rust_lib.dart';
import 'support/server_fakes.dart';

Future<FakeSettings> openPage(
  WidgetTester tester,
  ElectrumServer server, {
  ChainStatusState state = ChainStatusState.idle,
  String? problem,
}) async {
  final settings = FakeSettings(server);
  settings.status.add(statusOf(server, state, problem: problem));
  await pumpPage(tester, settings, const ElectrumServerSettingsPage());
  return settings;
}

ServerMode? shownMode(WidgetTester tester) => tester
    .widget<RadioGroup<ServerMode>>(find.byType(RadioGroup<ServerMode>))
    .groupValue;

void main() {
  setUpAll(initRustLibForTests);

  testWidgets('public mode shows both servers and can swap them', (
    tester,
  ) async {
    final settings = await openPage(tester, publicServer);
    expect(shownMode(tester), ServerMode.public);
    expect(find.text(primary), findsOneWidget);
    expect(find.text(backup), findsOneWidget);
    await tester.tap(find.byTooltip('Swap primary and backup'));
    await tester.tap(find.byType(Switch).last);
    await tester.tap(find.byType(Switch).first);
    await settle(tester);
    expect(settings.calls, [
      'servers $backup $primary',
      'enable primaryOnly',
      'enable none',
    ]);
  });

  testWidgets('own-node mode has one node and nothing public to press', (
    tester,
  ) async {
    final settings = await openPage(
      tester,
      ownNode,
      state: ChainStatusState.connected,
    );
    expect(shownMode(tester), ServerMode.ownNode);
    expect(find.textContaining(node), findsOneWidget);
    expect(find.textContaining('Connected'), findsOneWidget);
    expect(find.textContaining(backup), findsNothing);
    expect(find.text('Backup Server'), findsNothing);
    expect(find.byTooltip('Swap primary and backup'), findsNothing);
    expect(find.text('Links to a block explorer are off.'), findsOneWidget);

    await tester.tap(find.byType(Switch));
    await settle(tester);
    settings.show(
      serverWith(mode: ServerMode.ownNode, enabled: ElectrumEnabled.none),
    );
    await settle(tester);
    expect(find.textContaining('Turned off'), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await settle(tester);
    expect(settings.calls, ['enable none', 'enable primaryOnly']);
  });

  testWidgets('a node that is away is explained without blinking', (
    tester,
  ) async {
    final settings = await openPage(
      tester,
      ownNode,
      state: ChainStatusState.disconnected,
      problem: refused,
    );
    void expectAway() {
      expect(find.textContaining('Not using public servers'), findsOneWidget);
      expect(find.textContaining(refused), findsOneWidget);
    }

    expectAway();
    settings.status.add(statusOf(ownNode, ChainStatusState.connecting));
    await settle(tester);
    expectAway();
    await tester.tapText('Try again');
    expect(settings.calls, ['connect primary']);
    settings.status.add(statusOf(ownNode, ChainStatusState.connected));
    await settle(tester);
    expect(find.textContaining(refused), findsNothing);
  });

  testWidgets('a call that fails is shown', (tester) async {
    final settings = await openPage(tester, ownNode);
    await tester.tap(find.byType(Switch));
    settings.answers.last.completeError('disk full');
    await settle(tester);
    expect(find.text('disk full'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await settle(tester);
  });

  testWidgets('going back to public servers asks once', (tester) async {
    final settings = await openPage(tester, ownNode);
    await tester.tapText('Public servers');
    expect(find.textContaining('can see the addresses'), findsWidgets);
    expect(find.textContaining(primary), findsOneWidget);
    expect(find.textContaining(backup), findsOneWidget);
    expect(
      find.text(
        'Links to a block explorer will be on. They open mempool.space, which '
        'then sees the transaction you look at.',
      ),
      findsOneWidget,
    );
    await tester.tapText('Cancel');
    expect(settings.calls, isEmpty);
    expect(shownMode(tester), ServerMode.ownNode);

    await tester.tapText('Public servers');
    final agree = find.text('Use public servers');
    await tester.tap(agree);
    await tester.tap(agree);
    await settle(tester);
    expect(settings.calls, ['public $primary $backup']);
    await tester.answer(settings.answers.last, null);
    expect(agree, findsNothing);
  });

  testWidgets('the question about the backup can be answered either way', (
    tester,
  ) async {
    for (final (answer, call) in [
      ('Only my node', 'use $node'),
      ('Keep the backup', 'keep'),
    ]) {
      final settings = await openPage(tester, upgradeQuestion);
      expect(shownMode(tester), isNull);
      expect(find.text('Offline until you choose a server'), findsOneWidget);
      await tester.tapText('Choose');
      expect(
        find.textContaining(
          'You use your own server $node. If it does not answer, may '
          'Frostsnap use the public server $backup?',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'If you keep the backup: Links to a block explorer will be on. They '
          'open mempool.space, which then sees the transaction you look at.',
        ),
        findsOneWidget,
      );
      await tester.tapText(answer);
      expect(settings.calls, [call]);
      settings.answers.last.completeError('disk full');
      await settle(tester);
      expect(find.text('disk full'), findsOneWidget);
      await tester.tapText(answer);
      await tester.answer(settings.answers.last, null);
      expect(find.text(answer), findsNothing);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('the explorer text says what holds now and after the answer', (
    tester,
  ) async {
    const untilChosen =
        'Links to a block explorer are off until you choose a server.';
    const off = 'Links to a block explorer are off.';
    for (final held in HeldReason.values) {
      await openPage(tester, serverWith(held: held));
      expect(find.text(untilChosen), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await openPage(
        tester,
        serverWith(held: held, publicExplorer: const BlockExplorer.none()),
      );
      expect(find.text(off), findsOneWidget);
      await tester.tapText('Public servers');
      expect(find.text(off), findsNWidgets(2), reason: 'page and dialog');
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a held network can also turn to another node', (tester) async {
    await openPage(tester, upgradeQuestion);
    await tester.tapText('My own node');
    expect(find.byType(OwnNodeSetup), findsOneWidget);
    expect(find.text('192.168.1.50:50001'), findsWidgets);
  });

  testWidgets('unreadable settings say so and offer both', (tester) async {
    final settings = await openPage(tester, unreadable);
    expect(find.text('Your server settings can\'t be read'), findsOneWidget);
    expect(find.textContaining(node), findsNothing, reason: 'may be damaged');
    await tester.tapText('My own node');
    expect(find.byType(OwnNodeSetup), findsOneWidget);
    await tester.tapAt(const Offset(200, 5));
    await settle(tester);
    await tester.tapText('Public servers');
    await tester.tapText('Use public servers');
    expect(settings.calls, ['public $primary $backup']);
  });

  testWidgets('test networks need developer mode', (tester) async {
    final settings = await openPage(
      tester,
      serverWith(network: BitcoinNetwork.signet, mode: ServerMode.public),
    );
    expect(find.text('Signet'), findsNothing);
    settings.developer.add(const DeveloperSettings(developerMode: true));
    await settle(tester);
    expect(find.text('Signet'), findsOneWidget);
  });
}
