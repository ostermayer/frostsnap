import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/servers/network_server_card.dart';
import 'package:frostsnap/servers/own_node_setup.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/tofu_certificate_dialog.dart';

import 'support/rust_lib.dart';
import 'support/server_fakes.dart';

const ready = NodeCheck.ready(software: 'rbitcoin 0.10.5', height: 890123);
const syncing = NodeCheck.syncing(height: 100, tipTime: 1700000000);

/// Opens the setup the way a user does.
Future<FakeSettings> openSetup(
  WidgetTester tester, {
  ElectrumServer? server,
  Size size = phone,
}) async {
  server ??= publicServer;
  final settings = FakeSettings(server);
  await pumpPage(
    tester,
    settings,
    SingleChildScrollView(child: NetworkServerCard(server: server)),
    size: size,
  );
  await tester.tapText(
    server.mode == ServerMode.ownNode ? 'Change my node' : 'My own node',
  );
  expect(find.byType(OwnNodeSetup), findsOneWidget);
  return settings;
}

Future<void> type(WidgetTester tester, String address) async {
  await tester.enterText(find.byType(TextField), address);
  await tester.pump();
}

/// Types [address], tests it and answers with [check].
Future<void> testAddress(
  WidgetTester tester,
  FakeSettings settings,
  String address,
  NodeCheck check,
) async {
  await type(tester, address);
  await tester.tapText('Test connection');
  await tester.answer(settings.answers.last, check);
}

void main() {
  setUpAll(initRustLibForTests);

  testWidgets('a node on this computer is used after a test, not before', (
    tester,
  ) async {
    final settings = await openSetup(tester);
    expect(settings.calls, isEmpty);
    expect(isEnabled(tester, 'Use my node'), isFalse);

    await testAddress(tester, settings, '127.0.0.1:50001', ready);
    expect(settings.calls, ['test tcp://127.0.0.1:50001']);
    expect(find.text('Your node is ready'), findsOneWidget);
    expect(find.text('rbitcoin 0.10.5 · block 890,123'), findsOneWidget);

    await tester.tapText('Use my node');
    expect(settings.calls.last, 'use tcp://127.0.0.1:50001');
    expect(find.byType(OwnNodeSetup), findsOneWidget, reason: 'still saving');
    await tester.answer(settings.answers.last, null);
    expect(find.byType(OwnNodeSetup), findsNothing);
    expect(find.byType(NetworkServerCard), findsOneWidget);
  });

  testWidgets('says what is wrong for each result', (tester) async {
    final settings = await openSetup(tester);
    final results = <NodeCheck, (String, bool)>{
      ready: ('block 890,123', true),
      syncing: ('Your balance comes later', true),
      const NodeCheck.indexBusy(): ('Your balance comes later', true),
      const NodeCheck.missingAddressIndex(): ('--sh-index', false),
      const NodeCheck.wrongNetwork(): ('needs a Bitcoin node', false),
      const NodeCheck.failed(refused): ('until its first sync is done', false),
    };
    for (final MapEntry(key: check, value: (words, usable))
        in results.entries) {
      await testAddress(tester, settings, 'localhost:50001', check);
      expect(find.textContaining(words), findsOneWidget, reason: '$check');
      expect(isEnabled(tester, 'Use my node'), usable, reason: '$check');
      await type(tester, 'localhost:1');
      expect(find.textContaining(words), findsNothing);
      expect(isEnabled(tester, 'Use my node'), isFalse);
    }
    expect(settings.calls, everyElement('test tcp://localhost:50001'));
  });

  testWidgets('a bad or public address is refused without a test', (
    tester,
  ) async {
    final settings = await openSetup(tester);
    for (final (address, words) in [
      ('', 'port'),
      ('192.168.1.50', 'port'),
      ('http://192.168.1.50:80', 'scheme'),
      ('electrum.blockstream.info:50002', 'public server'),
    ]) {
      await type(tester, address);
      await tester.tapText('Test connection');
      expect(find.textContaining(words), findsWidgets, reason: address);
      expect(find.text('This address can\'t be used'), findsOneWidget);
      expect(isEnabled(tester, 'Use my node'), isFalse);
    }
    expect(settings.calls, isEmpty);
  });

  testWidgets('an answer for an address that was edited since is dropped', (
    tester,
  ) async {
    final settings = await openSetup(tester);
    await type(tester, 'localhost:50001');
    await tester.tapText('Test connection');
    await type(tester, 'localhost:50009');
    await tester.answer(settings.answers.last, ready);
    expect(find.text('Your node is ready'), findsNothing);
    expect(isEnabled(tester, 'Use my node'), isFalse);

    // Also when encryption is what changed.
    await tester.tapText('Test connection');
    await tester.tapText('TLS');
    await tester.answer(settings.answers.last, ready);
    expect(isEnabled(tester, 'Use my node'), isFalse);
    await tester.tapText('Test connection');
    expect(settings.calls.last, 'test ssl://localhost:50009');
  });

  testWidgets('answers that come after closing change nothing', (tester) async {
    final settings = await openSetup(tester);
    await type(tester, 'localhost:50001');
    await tester.tapText('Test connection');
    await tester.tapAt(const Offset(200, 5));
    await settle(tester);
    expect(find.byType(OwnNodeSetup), findsNothing);
    await tester.answer(settings.answers.last, ready);
    expect(settings.calls, ['test tcp://localhost:50001']);
  });

  testWidgets('double taps test once and save once', (tester) async {
    final settings = await openSetup(tester);
    await type(tester, 'localhost:50001');
    final test = find.text('Test connection');
    await tester.tap(test);
    await tester.tap(test);
    await tester.answer(settings.answers.last, ready);
    final use = find.text('Use my node');
    await tester.tap(use);
    await tester.tap(use);
    await settle(tester);
    expect(settings.calls, [
      'test tcp://localhost:50001',
      'use tcp://localhost:50001',
    ]);
  });

  testWidgets('a failed save is shown and can be tried again', (tester) async {
    final settings = await openSetup(tester);
    await testAddress(tester, settings, 'localhost:50001', ready);
    await tester.tapText('Use my node');
    settings.answers.last.completeError('disk full');
    await settle(tester);
    expect(find.text('disk full'), findsOneWidget);
    expect(isEnabled(tester, 'Use my node'), isTrue);
    await tester.pump(const Duration(seconds: 5));
    await settle(tester);
  });

  testWidgets('an address edited in the instant of the tap is not used', (
    tester,
  ) async {
    final settings = await openSetup(tester);
    await testAddress(tester, settings, 'localhost:50001', ready);
    final use = tester.getCenter(find.text('Use my node'));
    await tester.enterText(find.byType(TextField), 'localhost:50009');
    await tester.tapAt(use);
    await settle(tester);
    expect(settings.calls, ['test tcp://localhost:50001']);
  });

  testWidgets('an unencrypted node elsewhere asks once before saving', (
    tester,
  ) async {
    final settings = await openSetup(tester);
    await testAddress(tester, settings, 'umbrel.local:50001', ready);
    await tester.tapText('Use my node');
    expect(find.text('This connection is not encrypted'), findsOneWidget);
    expect(find.textContaining('never arrived'), findsOneWidget);
    expect(settings.calls, hasLength(1));

    await tester.tapText('Go back');
    expect(settings.calls, hasLength(1), reason: 'nothing saved');
    expect(find.byType(OwnNodeSetup), findsOneWidget);

    await tester.tapText('Use my node');
    await tester.tapText('Use my node');
    expect(settings.calls.last, 'use tcp://umbrel.local:50001');
    await tester.answer(settings.answers.last, null);
    expect(find.byType(OwnNodeSetup), findsNothing);
    expect(find.text('This connection is not encrypted'), findsNothing);
  });

  testWidgets('an unencrypted node on the internet gets a stronger warning', (
    tester,
  ) async {
    final settings = await openSetup(tester);
    await testAddress(tester, settings, 'node.example.com:50001', ready);
    await tester.tapText('Use my node');
    expect(find.text('Not safe without encryption'), findsOneWidget);
    await tester.tapText('Use it anyway');
    expect(settings.calls.last, 'use tcp://node.example.com:50001');
    settings.answers.last.completeError('disk full');
    await settle(tester);
    expect(find.text('disk full'), findsOneWidget);
    expect(find.text('Not safe without encryption'), findsOneWidget);
  });

  testWidgets('an encrypted node elsewhere is used without a question', (
    tester,
  ) async {
    final settings = await openSetup(tester);
    await testAddress(tester, settings, 'ssl://umbrel.local:50002', ready);
    await tester.tapText('Use my node');
    expect(settings.calls.last, 'use ssl://umbrel.local:50002');
  });

  testWidgets('a typed scheme and the choice of encryption agree', (
    tester,
  ) async {
    final settings = await openSetup(tester);
    bool tls() => tester
        .widget<SegmentedButton<bool>>(find.byType(SegmentedButton<bool>))
        .selected
        .single;
    await type(tester, 'ssl://localhost:50002');
    expect(tls(), isTrue);
    await tester.tapText('None');
    expect(find.text('localhost:50002'), findsOneWidget);
    await tester.tapText('Test connection');
    expect(settings.calls, ['test tcp://localhost:50002']);
  });

  testWidgets('a certificate is trusted only when the user says so', (
    tester,
  ) async {
    final settings = await openSetup(tester);
    const url = 'ssl://umbrel.local:50002';
    final untrusted = NodeCheck.certificatePromptNeeded(certificateFor(url));
    await testAddress(tester, settings, url, untrusted);
    expect(find.byType(TofuCertificateDialog), findsOneWidget);
    expect(find.text(url), findsOneWidget, reason: 'the address with its port');
    await tester.tapText('Reject');
    expect(find.byType(TofuCertificateDialog), findsNothing);
    expect(isEnabled(tester, 'Use my node'), isFalse);
    expect(settings.calls, ['test $url']);

    await testAddress(tester, settings, url, untrusted);
    await tester.tapText('Trust Certificate');
    expect(settings.calls.last, 'trust $url [1, 2, 3]');
    await tester.answer(settings.answers.last, null);
    expect(settings.calls.last, 'test $url');
    await tester.answer(settings.answers.last, ready);
    expect(isEnabled(tester, 'Use my node'), isTrue);
  });

  testWidgets('changing the node starts from its present address', (
    tester,
  ) async {
    final settings = await openSetup(tester, server: ownNode);
    expect(find.text('192.168.1.50:50001'), findsWidgets);
    await tester.tapText('Test connection');
    expect(settings.calls, ['test $node']);
  });

  group('on a desktop', () {
    void desktopTest(String name, Future<void> Function(WidgetTester) body) =>
        testWidgets(name, (tester) async {
          debugDefaultTargetPlatformOverride = TargetPlatform.linux;
          try {
            await body(tester);
          } finally {
            debugDefaultTargetPlatformOverride = null;
          }
        });

    desktopTest('searches only when asked, and a pick is not saved', (
      tester,
    ) async {
      final settings = await openSetup(tester, size: desktop);
      expect(settings.calls, isEmpty);
      await tester.tapText('Find node on this computer');
      expect(settings.calls, ['find']);
      await tester.answer(settings.answers.last, const [
        FoundNode(url: 'tcp://127.0.0.1:50001', check: ready),
        FoundNode(
          url: 'tcp://[::1]:50001',
          check: NodeCheck.missingAddressIndex(),
        ),
      ]);
      expect(isEnabled(tester, 'Use my node'), isFalse);

      await tester.tapText('A node');
      expect(find.textContaining('--sh-index'), findsOneWidget);
      expect(isEnabled(tester, 'Use my node'), isFalse);

      await tester.tapText('rbitcoin 0.10.5');
      expect(settings.calls, ['find']);
      await tester.tapText('Use my node');
      expect(settings.calls, ['find', 'use tcp://127.0.0.1:50001']);
    });

    desktopTest('a found certificate is a result, and picking it asks', (
      tester,
    ) async {
      const url = 'ssl://127.0.0.1:50002';
      final settings = await openSetup(tester, size: desktop);
      await tester.tapText('Find node on this computer');
      await tester.answer(settings.answers.last, [
        FoundNode(
          url: url,
          check: NodeCheck.certificatePromptNeeded(certificateFor(url)),
        ),
      ]);
      expect(find.textContaining('trust its certificate'), findsOneWidget);
      expect(find.byType(TofuCertificateDialog), findsNothing);
      await tester.tapText('A node');
      await tester.tapText('Trust Certificate');
      expect(settings.calls, ['find', 'trust $url [1, 2, 3]']);
      await tester.answer(settings.answers.last, null);
      await tester.answer(settings.answers.last, ready);
      expect(find.text('rbitcoin 0.10.5'), findsOneWidget, reason: 'its row');
      expect(find.textContaining('trust its certificate'), findsNothing);
    });

    desktopTest('the X of the title bar waits for a save too', (tester) async {
      final settings = await openSetup(tester, size: desktop);
      await testAddress(tester, settings, 'localhost:50001', ready);
      await tester.tapText('Use my node');
      await tester.tap(find.byTooltip('Close'));
      await settle(tester);
      expect(find.byType(OwnNodeSetup), findsOneWidget);
      settings.answers.last.completeError('disk full');
      await settle(tester);
      expect(find.text('disk full'), findsOneWidget);
      await tester.tap(find.byTooltip('Close'));
      await tester.pump(const Duration(seconds: 5));
      await settle(tester);
      expect(find.byType(OwnNodeSetup), findsNothing);
    });

    desktopTest('a search that finds nothing or fails says so', (tester) async {
      final settings = await openSetup(tester, size: desktop);
      await tester.tapText('Find node on this computer');
      await tester.answer(settings.answers.last, <FoundNode>[]);
      expect(find.textContaining('No node found'), findsOneWidget);
      await tester.tapText('Find node on this computer');
      settings.answers.last.completeError('no');
      await settle(tester);
      expect(find.text('no'), findsOneWidget);
    });

    desktopTest('a search that ends after closing changes nothing', (
      tester,
    ) async {
      final settings = await openSetup(tester, size: desktop);
      await tester.tapText('Find node on this computer');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byType(OwnNodeSetup), findsNothing);
      await tester.answer(settings.answers.last, <FoundNode>[]);
    });

    desktopTest('works by keyboard alone', (tester) async {
      final settings = await openSetup(tester, size: desktop);
      Future<void> tabTo(String label) async {
        for (var i = 0; i < 20; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          final focus = FocusManager.instance.primaryFocus?.context;
          final found = focus == null
              ? find.byKey(const ValueKey('nothing'))
              : find.descendant(
                  of: find.byElementPredicate((e) => e == focus),
                  matching: find.text(label),
                );
          if (found.evaluate().isNotEmpty) return;
        }
        fail('"$label" can\'t be reached');
      }

      await tabTo('Find node on this computer');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.answer(settings.answers.last, const [
        FoundNode(url: 'tcp://127.0.0.1:50001', check: ready),
      ]);
      await tabTo('rbitcoin 0.10.5');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle(tester);
      await tabTo('Use my node');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle(tester);
      expect(settings.calls, ['find', 'use tcp://127.0.0.1:50001']);
    });
  });

  testWidgets('a phone offers no search', (tester) async {
    await openSetup(tester);
    expect(find.text('Find node on this computer'), findsNothing);
  });

  test('the address reader keeps the network out of it', () {
    final address = readOwnNodeAddress(typed: 'umbrel.local:50001', tls: false);
    expect(
      (address.url, address.reach),
      ('tcp://umbrel.local:50001', Reach.localNetwork),
    );
    expect(
      knownBlockExplorers(network: BitcoinNetwork.regtest),
      isEmpty,
      reason: 'no public explorer shows regtest',
    );
  });
}
