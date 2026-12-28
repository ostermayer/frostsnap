import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/explorer_link.dart';
import 'package:frostsnap/servers/explorer_preference.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

import 'support/rust_lib.dart';
import 'support/server_fakes.dart';

const _launcher = MethodChannel('plugins.flutter.io/url_launcher');

void main() {
  setUpAll(initRustLibForTests);

  /// The addresses that were opened outside the app.
  late List<String> opened;

  setUp(() {
    opened = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_launcher, (call) async {
          if (call.method == 'launch') opened.add(call.arguments['url']);
          return true;
        });
  });

  Future<FakeSettings> pumpLink(
    WidgetTester tester,
    ElectrumServer server,
  ) async {
    final settings = FakeSettings(server);
    await pumpPage(
      tester,
      settings,
      ExplorerLinks(
        network: BitcoinNetwork.bitcoin,
        builder: (context, shown) => Column(
          children: [
            if (shown) const Text('link'),
            TextButton(
              onPressed: () => openInExplorer(
                context,
                network: BitcoinNetwork.bitcoin,
                txid: 'ab',
              ),
              child: const Text('open'),
            ),
          ],
        ),
      ),
    );
    return settings;
  }

  testWidgets('without an explorer there is no link and nothing opens', (
    tester,
  ) async {
    final settings = await pumpLink(tester, publicServer);
    expect(find.text('link'), findsOneWidget);
    await tester.tapText('open');
    expect(opened, ['https://mempool.space/tx/ab']);

    // The user chose their own node a moment ago.
    settings.show(ownNode);
    await tester.tap(find.text('open'));
    await settle(tester);
    expect(find.text('link'), findsNothing);
    expect(opened, hasLength(1));
  });

  testWidgets('only a web page opens', (tester) async {
    await pumpLink(
      tester,
      serverWith(mode: ServerMode.public, txUrlBase: 'file:///etc/'),
    );
    await tester.tapText('open');
    expect(opened, isEmpty);
    expect(find.textContaining('didn\'t open'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await settle(tester);
  });

  group('choosing an explorer', () {
    Future<FakeSettings> open(
      WidgetTester tester,
      ElectrumServer server,
    ) async {
      final settings = FakeSettings(server);
      await pumpPage(tester, settings, ExplorerPreference(server: server));
      await tester.tapText('Block explorer');
      return settings;
    }

    testWidgets('a public one says what it sees and is saved on Save', (
      tester,
    ) async {
      final settings = await open(tester, ownNode);
      expect(find.textContaining('It sees the transactions'), findsNWidgets(2));
      await tester.tapText('mempool.space');
      expect(settings.calls, isEmpty);
      final save = find.text('Save');
      await tester.tap(save);
      await tester.tap(save);
      await settle(tester);
      expect(settings.calls, [
        'explorer ${const BlockExplorer.mempoolSpace()}',
      ]);
      await tester.answer(settings.answers.last, null);
      expect(find.byType(ExplorerChoice), findsNothing);
    });

    testWidgets('stays open while it saves', (tester) async {
      final settings = await open(tester, ownNode);
      await tester.tapText('mempool.space');
      await tester.tapText('Save');
      await tester.tapAt(const Offset(200, 5));
      await settle(tester);
      expect(find.byType(ExplorerChoice), findsOneWidget);
      settings.answers.last.completeError('disk full');
      await settle(tester);
      expect(find.text('disk full'), findsOneWidget);
      await tester.tapAt(const Offset(200, 5));
      await settle(tester);
      expect(find.byType(ExplorerChoice), findsNothing);
    });

    testWidgets('a bad address of my own is explained', (tester) async {
      final settings = await open(tester, ownNode);
      await tester.tapText('My own explorer');
      await tester.enterText(find.byType(TextField), 'umbrel.local:3006');
      await tester.tapText('Save');
      settings.answers.last.completeError('must start with http');
      await settle(tester);
      expect(find.text('must start with http'), findsOneWidget);
      await tester.enterText(
        find.byType(TextField),
        'http://umbrel.local:3006',
      );
      await tester.tapText('Save');
      expect(settings.calls.last, contains('http://umbrel.local:3006'));
    });
  });
}
