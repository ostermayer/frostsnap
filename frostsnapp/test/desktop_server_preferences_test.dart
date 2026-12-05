import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/preferences_server.dart';
import 'package:frostsnap/electrum_server_settings.dart';
import 'package:frostsnap/explorer_link.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:rxdart/rxdart.dart';

import 'support/explorers.dart';
import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/fonts.dart';
import 'support/rust_lib.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

const pinned = 'ssl://pinned.example:50002';
const plain = 'tcp://plain.example:50001';
const fingerprint =
    'ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12';

/// The server check, recording what the section asks Rust to do.
class ServerCheck implements ElectrumServerCheck {
  final tests = <(BitcoinNetwork, String)>[];
  final trustReads = <String>[];
  Completer<ConnectionResult> testResult = Completer();

  /// Hosts with a pinned certificate.
  final pinnedHosts = {'pinned.example'};

  /// Trust reads that never finish, by url, as a slow read stays.
  final stalled = <String>{};
  bool trustFails = false;

  /// Results for the next tests, in order, before [testResult].
  final queued = <ConnectionResult>[];

  /// Every call, in order, as "test url" or "trust url".
  final calls = <String>[];

  @override
  Future<ConnectionResult> test({
    required BitcoinNetwork network,
    required String url,
  }) {
    tests.add((network, url));
    calls.add('test $url');
    if (queued.isNotEmpty) return Future.value(queued.removeAt(0));
    return testResult.future;
  }

  /// Trusting a certificate waits on this, while it's set.
  Completer<void>? trustGate;

  @override
  Future<void> trustCertificate({
    required BitcoinNetwork network,
    required String serverUrl,
    required List<int> certificate,
  }) async {
    calls.add('trust $serverUrl');
    await trustGate?.future;
    pinnedHosts.add(serverUrl.substring('ssl://'.length).split(':').first);
  }

  @override
  Future<ServerTrust> trust({
    required BitcoinNetwork network,
    required String url,
  }) async {
    trustReads.add(url);
    if (stalled.contains(url)) return Completer<ServerTrust>().future;
    if (trustFails) throw AnyhowException('database is locked');
    if (!url.startsWith('ssl://')) return const ServerTrust.unencrypted();
    final host = url.substring('ssl://'.length).split(':').first;
    return pinnedHosts.contains(host)
        ? ServerTrust.trustedOnFirstUse(
            fingerprint: fingerprint,
            trustedSince:
                DateTime(2026, 12, 3, 12).millisecondsSinceEpoch ~/ 1000,
          )
        : const ServerTrust.publicAuthorities();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Settings for the Server section, recording what it asks Rust to do.
class ServerSettings extends FakeSettings {
  final developer = BehaviorSubject.seeded(
    const DeveloperSettings(developerMode: false),
  );
  final electrum = BehaviorSubject.seeded(servers(pinned, plain));
  final explorers = BehaviorSubject.seeded(mempoolExplorers);
  final check = ServerCheck();
  final picked = <(BitcoinNetwork, BlockExplorer)>[];

  /// What Change… saved, as (network, url, backup).
  final saved = <(BitcoinNetwork, String, bool)>[];

  @override
  Future<void> setElectrumServer({
    required BitcoinNetwork network,
    required String url,
    required bool isBackup,
  }) async {
    await saveGate?.future;
    saved.add((network, url, isBackup));
  }

  /// Saving a server waits on this, while it's set.
  Completer<void>? saveGate;

  /// Explorer writes wait on these, one per write, while any are left.
  final explorerGates = <Completer<void>>[];
  bool explorerWritesFail = false;

  ServerSettings()
    : super(
        chainStatus: (_) => Stream.value(
          const ChainStatus(
            primaryUrl: pinned,
            backupUrl: plain,
            onBackup: false,
            state: ChainStatusState.connected,
          ),
        ),
      );

  static ElectrumSettings servers(String primary, String backup) =>
      ElectrumSettings(
        electrumServers: [
          for (final network in [BitcoinNetwork.bitcoin, BitcoinNetwork.signet])
            ElectrumServer(
              network: network,
              url: primary,
              backupUrl: backup,
              enabled: ElectrumEnabled.all,
            ),
        ],
      );

  @override
  Stream<ElectrumSettings> subElectrumSettings() => electrum;

  @override
  Stream<DeveloperSettings> subDeveloperSettings() => developer;

  @override
  ElectrumServerCheck electrumServerCheck() => check;

  @override
  ExplorerSettings explorerSettings() => explorers.value;

  @override
  Stream<ExplorerSettings> subExplorerSettings() => explorers;

  /// Rejects what Rust rejects first, a custom address without a web scheme.
  /// Rust's own checks are tested in Rust.
  @override
  Future<void> setBlockExplorer({
    required BitcoinNetwork network,
    required BlockExplorer explorer,
  }) async {
    picked.add((network, explorer));
    if (explorerGates.isNotEmpty) await explorerGates.removeAt(0).future;
    if (explorerWritesFail) throw AnyhowException('database is locked');
    if (explorer case BlockExplorer_Custom(
      :final field0,
    ) when !field0.startsWith('http')) {
      picked.removeLast();
      throw AnyhowException('The address must start with https:// or http://.');
    }
    explorers.add(
      ExplorerSettings(
        explorers: [
          for (final e in explorers.value.explorers)
            e.network == network
                ? NetworkExplorer(
                    network: network,
                    explorer: explorer,
                    txUrlBase: explorer is BlockExplorer_None ? null : 'x/',
                  )
                : e,
        ],
      ),
    );
  }
}

Future<void> pumpServer(WidgetTester tester, ServerSettings settings) async {
  tester.view.physicalSize = const Size(860, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    SettingsContext(
      settings: settings,
      child: const MaterialApp(home: Scaffold(body: ServerPreferences())),
    ),
  );
  await tester.pumpAndSettle();
}

Finder bitcoinButton(String label) => find.text(label).first;

TextButton cancelButton(WidgetTester tester) =>
    tester.widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'));

OutlinedButton testButton(WidgetTester tester) => tester.widget<OutlinedButton>(
  find.widgetWithText(OutlinedButton, 'Test connection').first,
);

/// The first network's explorer menu.
final explorerMenu = find.byWidgetPredicate((w) => w is DropdownButton).first;

Future<void> pick(WidgetTester tester, String label) async {
  await tester.tap(explorerMenu);
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

final addressField = find.widgetWithText(TextField, 'Explorer address');

void main() {
  setUpAll(initRustLibForTests);

  testWidgets('each server shows its address and how it is protected', (
    tester,
  ) async {
    final settings = ServerSettings();
    await pumpServer(tester, settings);

    expect(find.text('Bitcoin'), findsOneWidget);
    expect(find.text(pinned), findsOneWidget);
    expect(find.text(plain), findsOneWidget);
    expect(
      find.text(
        'Encrypted. Frostsnap accepts only the certificate pinned on '
        'Thursday, December 3, 2026.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('SHA-256 AB:12:AB:12'), findsOneWidget);
    expect(find.textContaining('Not encrypted.'), findsOneWidget);

    // Test networks wait for developer mode, as on the phone.
    expect(find.text('Signet'), findsNothing);
    settings.developer.add(const DeveloperSettings(developerMode: true));
    await tester.pumpAndSettle();
    expect(find.text('Signet'), findsOneWidget);
  });

  testWidgets('Test connection asks Rust and says how it went', (tester) async {
    final settings = ServerSettings();
    await pumpServer(tester, settings);

    await tester.tap(bitcoinButton('Test connection'));
    await tester.pump();
    expect(settings.check.tests, [(BitcoinNetwork.bitcoin, pinned)]);
    expect(find.text('Testing…'), findsOneWidget);
    // One test at a time per server: each holds a worker until it ends.
    expect(testButton(tester).onPressed, isNull);

    settings.check.testResult.complete(const ConnectionResult.success());
    await tester.pumpAndSettle();
    expect(find.text('The server answered on Bitcoin.'), findsOneWidget);
    expect(testButton(tester).onPressed, isNotNull);

    settings.check.testResult = Completer()
      ..complete(
        const ConnectionResult.failed('connecting to $pinned: refused'),
      );
    await tester.tap(bitcoinButton('Test connection'));
    await tester.pumpAndSettle();
    expect(
      find.text('The test failed. connecting to $pinned: refused'),
      findsOneWidget,
    );
    expect(find.text('The server answered on Bitcoin.'), findsNothing);
  });

  testWidgets('a test that meets an untrusted certificate says what to do', (
    tester,
  ) async {
    final settings = ServerSettings();
    settings.check.testResult.complete(
      ConnectionResult.certificatePromptNeeded(
        UntrustedCertificate(
          fingerprint: fingerprint,
          serverUrl: 'pinned.example',
          isChanged: true,
          oldFingerprint: '00',
          certificateDer: Uint8List(0),
        ),
      ),
    );
    await pumpServer(tester, settings);

    await tester.tap(bitcoinButton('Test connection'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('certificate changed since you first trusted'),
      findsOneWidget,
    );
  });

  testWidgets('Change… offers the network\'s public servers', (tester) async {
    await pumpServer(tester, ServerSettings());

    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    expect(find.byType(EditServerDialog), findsOneWidget);

    await tester.tap(find.byTooltip('Public servers'));
    await tester.pumpAndSettle();
    expect(find.text('Blockstream'), findsOneWidget);
    expect(find.text('ssl://electrum.acinq.co:50002'), findsOneWidget);

    await tester.tap(find.text('ACINQ'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'ssl://electrum.acinq.co:50002');
  });

  testWidgets('the phone server dialog keeps its plain field', (tester) async {
    await tester.pumpWidget(
      SettingsContext(
        settings: ServerSettings(),
        child: const MaterialApp(
          home: EditServerDialog(
            network: BitcoinNetwork.bitcoin,
            initialUrl: pinned,
            isBackup: false,
          ),
        ),
      ),
    );
    expect(find.byTooltip('Public servers'), findsNothing);
  });

  testWidgets('the explorer menu saves each pick, None included', (
    tester,
  ) async {
    final settings = ServerSettings();
    await pumpServer(tester, settings);

    await pick(tester, 'Blockstream');
    await pick(tester, 'None');
    expect(settings.picked, [
      (BitcoinNetwork.bitcoin, const BlockExplorer.blockstream()),
      (BitcoinNetwork.bitcoin, const BlockExplorer.none()),
    ]);
  });

  testWidgets('a custom explorer takes an address and shows why one fails', (
    tester,
  ) async {
    final settings = ServerSettings();
    await pumpServer(tester, settings);

    await tester.tap(explorerMenu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Custom…').last);
    await tester.pumpAndSettle();

    final field = find.widgetWithText(TextField, 'Explorer address');
    await tester.enterText(field, 'umbrel.local');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(
      find.text('The address must start with https:// or http://.'),
      findsOneWidget,
    );
    expect(settings.picked, isEmpty);

    await tester.enterText(field, 'http://umbrel.local:3006');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(settings.picked, [
      (
        BitcoinNetwork.bitcoin,
        const BlockExplorer.custom('http://umbrel.local:3006'),
      ),
    ]);
    expect(find.textContaining('must start with'), findsNothing);
  });

  testWidgets('None hides the explorer items in both desktop tables', (
    tester,
  ) async {
    await loadAppFonts(tester);
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final coinKey = '${'ab' * 32}:0';
    Future<void> pumpHome(ExplorerSettings explorers) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        fakeHome(
          [
            FakeHomeWallet(
              'Family savings',
              txState: TxState(
                txs: [FakeTx('ab' * 32, delta: 5000)],
                balance: 5000,
                untrustedPendingBalance: 0,
              ),
              coins: [
                Coin(
                  outpoint: FakeOutPoint(coinKey),
                  value: 5000,
                  address: 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
                  isChange: false,
                  derivationIndex: 0,
                  confirmationHeight: 100,
                  confirmationTime: 1700000000,
                  frozen: false,
                ),
              ],
            ),
          ],
          theme: appTheme(darkColorScheme()),
          explorers: explorers,
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> openTxMenu() async {
      await tester.tap(find.text('Received').first, buttons: kSecondaryButton);
      await tester.pumpAndSettle();
    }

    Future<void> openCoinMenu() async {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(ValueKey('coin $coinKey')),
        buttons: kSecondaryButton,
      );
      await tester.pumpAndSettle();
    }

    await pumpHome(mempoolExplorers);
    await openTxMenu();
    expect(find.text('View in block explorer'), findsOneWidget);
    await openCoinMenu();
    expect(find.text('View transaction in block explorer'), findsOneWidget);

    await pumpHome(
      ExplorerSettings(
        explorers: [
          NetworkExplorer(
            network: BitcoinNetwork.bitcoin,
            explorer: const BlockExplorer.none(),
            txUrlBase: null,
          ),
        ],
      ),
    );
    await openTxMenu();
    expect(find.text('Copy transaction ID'), findsOneWidget);
    expect(find.text('View in block explorer'), findsNothing);
    await openCoinMenu();
    expect(find.text('Copy outpoint'), findsOneWidget);
    expect(find.text('View transaction in block explorer'), findsNothing);
  }, variant: macOS);

  testWidgets('closing Change… rereads both servers\' trust and drops an old '
      'test', (tester) async {
    final settings = ServerSettings();
    const shared = 'ssl://shared.example:50002';
    settings.electrum.add(
      ServerSettings.servers(shared, 'ssl://shared.example:50003'),
    );
    settings.check.testResult.complete(
      ConnectionResult.certificatePromptNeeded(
        UntrustedCertificate(
          fingerprint: fingerprint,
          serverUrl: 'shared.example',
          isChanged: false,
          certificateDer: Uint8List(0),
        ),
      ),
    );
    await pumpServer(tester, settings);
    expect(find.textContaining('checks the certificate'), findsNWidgets(2));

    await tester.tap(bitcoinButton('Test connection'));
    await tester.pumpAndSettle();
    expect(find.textContaining("isn't trusted yet"), findsOneWidget);

    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    // The user trusts the certificate in the editor, which pins the host for
    // both ports.
    settings.check.pinnedHosts.add('shared.example');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.textContaining('accepts only the certificate'),
      findsNWidgets(2),
    );
    expect(find.textContaining("isn't trusted yet"), findsNothing);
  });

  testWidgets('a new address never shows the old address\'s trust', (
    tester,
  ) async {
    final settings = ServerSettings();
    await pumpServer(tester, settings);
    expect(find.textContaining('accepts only the certificate'), findsOneWidget);
    expect(find.textContaining('Not encrypted'), findsOneWidget);

    // Swapped, with neither new read finished yet.
    settings.check.stalled.addAll([pinned, plain]);
    settings.electrum.add(ServerSettings.servers(plain, pinned));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('accepts only the certificate'), findsNothing);
    expect(find.textContaining('Not encrypted'), findsNothing);
  });

  testWidgets('a trust read that fails says so', (tester) async {
    final settings = ServerSettings();
    settings.check.trustFails = true;
    await pumpServer(tester, settings);
    expect(
      find.text("Frostsnap couldn't read how this connection is protected."),
      findsNWidgets(2),
    );
  });

  testWidgets('explorer picks are stored in the order they were made', (
    tester,
  ) async {
    final settings = ServerSettings();
    final first = Completer<void>();
    settings.explorerGates.add(first);
    await pumpServer(tester, settings);

    await pick(tester, 'Blockstream');
    await pick(tester, 'None');
    // The second write waits for the first, so None can't land first.
    expect(settings.picked, [
      (BitcoinNetwork.bitcoin, const BlockExplorer.blockstream()),
    ]);

    first.complete();
    await tester.pumpAndSettle();
    expect(settings.picked.last, (
      BitcoinNetwork.bitcoin,
      const BlockExplorer.none(),
    ));
    expect(
      settings.explorers.value.explorers.first.explorer,
      const BlockExplorer.none(),
    );
  });

  testWidgets('a pick that finishes late leaves a newer Custom… open', (
    tester,
  ) async {
    final settings = ServerSettings();
    final first = Completer<void>();
    settings.explorerGates.add(first);
    await pumpServer(tester, settings);

    await pick(tester, 'Blockstream');
    await pick(tester, 'Custom…');
    await tester.enterText(addressField, 'http://umbrel.local');
    first.complete();
    await tester.pumpAndSettle();
    expect(addressField, findsOneWidget);
    expect(find.text('http://umbrel.local'), findsOneWidget);
  });

  testWidgets('a pick that fails to save says why under the menu', (
    tester,
  ) async {
    final settings = ServerSettings();
    settings.explorerWritesFail = true;
    await pumpServer(tester, settings);

    await pick(tester, 'None');
    expect(find.text('database is locked'), findsOneWidget);
    expect(addressField, findsNothing);
  });

  testWidgets('a link that won\'t open says so', (tester) async {
    final settings = ServerSettings();
    settings.explorers.add(
      ExplorerSettings(
        explorers: [
          NetworkExplorer(
            network: BitcoinNetwork.bitcoin,
            explorer: const BlockExplorer.custom('https://[bad'),
            txUrlBase: 'https://[bad/tx/',
          ),
        ],
      ),
    );
    await tester.pumpWidget(
      SettingsContext(
        settings: settings,
        child: MaterialApp(
          navigatorKey: rootNavKey,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => openInExplorer(
                  context,
                  network: BitcoinNetwork.bitcoin,
                  txid: 'ab' * 32,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(
      find.text(
        "The block explorer didn't open. Check its address in Settings.",
      ),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('Change… tests the server, then saves the server', (
    tester,
  ) async {
    final settings = ServerSettings();
    settings.check.queued.add(const ConnectionResult.success());
    await pumpServer(tester, settings);

    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect & Save'));
    await tester.pumpAndSettle();
    expect(settings.check.calls, ['test $pinned']);
    expect(settings.saved, [(BitcoinNetwork.bitcoin, pinned, false)]);
    expect(find.text('Server saved'), findsOneWidget);
  });

  testWidgets('Cancel abandons a change, and the editor stays open meanwhile', (
    tester,
  ) async {
    final settings = ServerSettings();
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect & Save'));
    await tester.pump();

    // Esc and a click outside wait while it connects.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(EditServerDialog), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pump();
    settings.check.testResult.complete(const ConnectionResult.success());
    await tester.pumpAndSettle();
    expect(settings.saved, isEmpty);
    expect(find.text('Connect & Save'), findsOneWidget);
  });

  testWidgets('trusting a certificate saves the pin, then tests again', (
    tester,
  ) async {
    const fresh = 'ssl://fresh.example:50002';
    final settings = ServerSettings();
    settings.check.queued.addAll([
      ConnectionResult.certificatePromptNeeded(
        UntrustedCertificate(
          fingerprint: fingerprint,
          serverUrl: 'fresh.example',
          isChanged: false,
          certificateDer: Uint8List(0),
        ),
      ),
      const ConnectionResult.success(),
    ]);
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), fresh);
    await tester.tap(find.text('Connect & Save'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Trust Certificate'));
    await tester.pumpAndSettle();

    expect(settings.check.calls, [
      'test $fresh',
      'trust $fresh',
      'test $fresh',
    ]);
    expect(settings.saved, [(BitcoinNetwork.bitcoin, fresh, false)]);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.byType(EditServerDialog), findsNothing);
  });

  testWidgets('a Cancel tap just after the save starts waits for the save', (
    tester,
  ) async {
    final settings = ServerSettings();
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect & Save'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    // The test passes and the save starts, but the next frame, which
    // disables Cancel, hasn't been drawn when the tap lands.
    final save = settings.saveGate = Completer();
    settings.check.testResult.complete(const ConnectionResult.success());
    for (var i = 0; i < 10; i++) {
      await Future<void>.value();
    }
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Connect & Save'), findsNothing);

    save.complete();
    await tester.pumpAndSettle();
    expect(find.text('Server saved'), findsOneWidget);
  });

  testWidgets('a Cancel tap held until the server is saved leaves the saved '
      'page', (tester) async {
    final settings = ServerSettings();
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect & Save'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    final cancel = await tester.startGesture(
      tester.getCenter(find.text('Cancel')),
    );
    settings.check.testResult.complete(const ConnectionResult.success());
    // The saved page fades in while the tap is still held.
    await tester.pump();
    await cancel.up();
    await tester.pumpAndSettle();
    expect(find.text('Server saved'), findsOneWidget);
  });

  testWidgets('a Reject tap held until the server is saved leaves the saved '
      'page', (tester) async {
    final settings = ServerSettings();
    settings.check.queued.addAll([
      ConnectionResult.certificatePromptNeeded(
        UntrustedCertificate(
          fingerprint: fingerprint,
          serverUrl: 'pinned.example',
          isChanged: false,
          certificateDer: Uint8List(0),
        ),
      ),
      const ConnectionResult.success(),
    ]);
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect & Save'));
    await tester.pumpAndSettle();

    final reject = await tester.startGesture(
      tester.getCenter(find.text('Reject')),
    );
    await tester.tap(find.text('Trust Certificate'));
    // The saved page fades in while the tap is still held.
    await tester.pump();
    await reject.up();
    await tester.pumpAndSettle();
    expect(find.text('Server saved'), findsOneWidget);
  });

  testWidgets('a Cancel tap held through a certificate prompt leaves the '
      'retry alone', (tester) async {
    final settings = ServerSettings();
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect & Save'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    final cancel = await tester.startGesture(
      tester.getCenter(find.text('Cancel')),
    );
    final first = settings.check.testResult;
    settings.check.testResult = Completer();
    first.complete(
      ConnectionResult.certificatePromptNeeded(
        UntrustedCertificate(
          fingerprint: fingerprint,
          serverUrl: 'pinned.example',
          isChanged: false,
          certificateDer: Uint8List(0),
        ),
      ),
    );
    await tester.pump();
    // The retry waits on the new test result while the tap is still held.
    await tester.tap(find.text('Trust Certificate'));
    await tester.pump();
    await cancel.up();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Connect & Save'), findsNothing);

    settings.check.testResult.complete(const ConnectionResult.success());
    await tester.pumpAndSettle();
    expect(find.text('Server saved'), findsOneWidget);
  });

  testWidgets('a Reject tap held through a second certificate leaves the '
      'second certificate alone', (tester) async {
    final settings = ServerSettings();
    settings.check.queued.addAll([
      ConnectionResult.certificatePromptNeeded(
        UntrustedCertificate(
          fingerprint: fingerprint,
          serverUrl: 'pinned.example',
          isChanged: false,
          certificateDer: Uint8List(0),
        ),
      ),
      ConnectionResult.certificatePromptNeeded(
        UntrustedCertificate(
          fingerprint: fingerprint,
          serverUrl: 'pinned.example',
          isChanged: false,
          certificateDer: Uint8List(0),
        ),
      ),
    ]);
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect & Save'));
    await tester.pumpAndSettle();

    final reject = await tester.startGesture(
      tester.getCenter(find.text('Reject')),
    );
    await tester.tap(find.text('Trust Certificate'));
    await tester.pump();
    await reject.up();
    await tester.pumpAndSettle();
    expect(find.text('Trust Certificate'), findsOneWidget);
  });

  testWidgets('a Connect & Save tap held until the server is saved leaves '
      'the saved page', (tester) async {
    final settings = ServerSettings();
    settings.check.queued.add(const ConnectionResult.success());
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();

    final connect = await tester.startGesture(
      tester.getCenter(find.text('Connect & Save')),
    );
    await tester.showKeyboard(find.byType(TextField));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await connect.up();
    await tester.pumpAndSettle();
    expect(find.text('Server saved'), findsOneWidget);
    expect(settings.check.calls, ['test $pinned']);
  });

  testWidgets('a public servers tap held until the server is saved opens '
      'no menu', (tester) async {
    final settings = ServerSettings();
    settings.check.queued.add(const ConnectionResult.success());
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();

    final menu = await tester.startGesture(
      tester.getCenter(find.byTooltip('Public servers')),
    );
    await tester.showKeyboard(find.byType(TextField));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(find.text('Server saved'), findsOneWidget);
    await menu.up();
    await tester.pumpAndSettle();
    expect(find.text('Server saved'), findsOneWidget);
    expect(find.text('Blockstream'), findsNothing);
  });

  testWidgets('a Reject tap that started before the trust waits for the '
      'trust', (tester) async {
    final settings = ServerSettings();
    final gate = settings.check.trustGate = Completer();
    settings.check.queued.addAll([
      ConnectionResult.certificatePromptNeeded(
        UntrustedCertificate(
          fingerprint: fingerprint,
          serverUrl: 'pinned.example',
          isChanged: false,
          certificateDer: Uint8List(0),
        ),
      ),
      const ConnectionResult.success(),
    ]);
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect & Save'));
    await tester.pumpAndSettle();

    final reject = await tester.startGesture(
      tester.getCenter(find.text('Reject')),
    );
    await tester.tap(find.text('Trust Certificate'));
    await tester.pump();
    await reject.up();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Connect & Save'), findsNothing);

    gate.complete();
    await tester.pumpAndSettle();
    expect(settings.saved, [(BitcoinNetwork.bitcoin, pinned, false)]);
  });

  testWidgets('Cancel waits while a trusted certificate is stored', (
    tester,
  ) async {
    final settings = ServerSettings();
    final gate = settings.check.trustGate = Completer();
    settings.check.queued.addAll([
      ConnectionResult.certificatePromptNeeded(
        UntrustedCertificate(
          fingerprint: fingerprint,
          serverUrl: 'pinned.example',
          isChanged: false,
          certificateDer: Uint8List(0),
        ),
      ),
      const ConnectionResult.success(),
    ]);
    await pumpServer(tester, settings);
    await tester.tap(bitcoinButton('Change…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect & Save'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Trust Certificate'));
    await tester.pump();

    expect(cancelButton(tester).onPressed, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(EditServerDialog), findsOneWidget);

    // The certificate page is still fading out, and its Reject takes no tap.
    await tester.tap(find.text('Reject'), warnIfMissed: false);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Connecting to server...'), findsOneWidget);
    expect(find.text('Connect & Save'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(EditServerDialog), findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(settings.saved, [(BitcoinNetwork.bitcoin, pinned, false)]);
  });

}
