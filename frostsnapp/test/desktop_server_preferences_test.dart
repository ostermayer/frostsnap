import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/preferences_server.dart';
import 'package:frostsnap/electrum_server_settings.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:rxdart/rxdart.dart';

import 'support/fakes.dart';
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

  @override
  Future<ConnectionResult> test({
    required BitcoinNetwork network,
    required String url,
  }) {
    tests.add((network, url));
    return testResult.future;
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
  final check = ServerCheck();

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

OutlinedButton testButton(WidgetTester tester) => tester.widget<OutlinedButton>(
  find.widgetWithText(OutlinedButton, 'Test connection').first,
);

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
}
