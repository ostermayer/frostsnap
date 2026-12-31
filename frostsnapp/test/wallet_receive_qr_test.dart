import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/device_list.dart';
import 'package:frostsnap/src/rust/api/init.dart';
import 'package:frostsnap/src/rust/api/psbt_manager.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_receive.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';

import 'support/rust_lib.dart';

const _addr0 = 'tb1pqqqqp399et2xygdj5xreqhjjvcmzhxw4aywxecjdzew6hylgvsesf3hn0c';
const _addr1 = 'tb1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqp3mvzv';
const _changeAddr0 =
    'tb1p4v5dxtlzgtkfste5tvak26498g4f54g4n5w6e2g0z7h8e9f0q3r4s5t6u7';

class _FakeAddressInfo implements AddressInfo {
  @override
  Address address;

  @override
  Uint32List derivationPath;

  @override
  bool external;

  @override
  int index;

  @override
  bool revealed;

  @override
  bool used;

  _FakeAddressInfo({
    required this.address,
    required this.index,
    this.external = true,
  }) : revealed = false,
       used = false,
       derivationPath = Uint32List.fromList([external ? 0 : 1, index]);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSuperWallet implements SuperWallet {
  final List<_FakeAddressInfo> receiveAddresses;
  final List<int> sharedIndices = [];
  Completer<bool>? markSharedCompleter;

  _FakeSuperWallet(this.receiveAddresses);

  @override
  AddressInfo nextAddress({required MasterAppkey masterAppkey}) =>
      receiveAddresses.firstWhere(
        (a) => !a.revealed && !a.used,
        orElse: () => receiveAddresses.last,
      );

  @override
  AddressInfo? getAddressInfo({
    required MasterAppkey masterAppkey,
    required int index,
  }) {
    for (final addr in receiveAddresses) {
      if (addr.index == index) return addr;
    }
    return null;
  }

  @override
  List<AddressInfo> addressesState({required MasterAppkey masterAppkey}) =>
      receiveAddresses;

  @override
  Future<bool> markAddressShared({
    required MasterAppkey masterAppkey,
    required int derivationIndex,
  }) async {
    sharedIndices.add(derivationIndex);
    final completer = markSharedCompleter;
    if (completer != null) {
      await completer.future;
    }
    for (final addr in receiveAddresses) {
      if (addr.index == derivationIndex) {
        addr.revealed = true;
      }
    }
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeFrostKey implements FrostKey {
  @override
  List<AccessStructure> accessStructures() => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCoordinator implements Coordinator {
  int verifyCalls = 0;
  int cancelCalls = 0;
  final List<int> verifiedIndices = [];

  @override
  DeviceListState deviceListState() =>
      const DeviceListState(devices: [], unlisted: [], stateId: 0);

  @override
  Stream<DeviceListUpdate> subDeviceEvents() => const Stream.empty();

  @override
  FrostKey? getFrostKey({required KeyId keyId}) => _FakeFrostKey();

  @override
  Stream<VerifyAddressProtocolState> verifyAddress({
    required KeyId keyId,
    required int addressIndex,
  }) {
    verifyCalls++;
    verifiedIndices.add(addressIndex);
    return const Stream.empty();
  }

  @override
  Future<void> cancelProtocol() async {
    cancelCalls++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakePsbtManager implements PsbtManager {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAppCtx implements AppCtx {
  @override
  PsbtManager get psbtManager => _FakePsbtManager();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// PrettyQrView marks qrImage and decoration @protected; inspect them in tests
// via helpers to verify the rendered QR payload and quiet zone.
// ignore: invalid_use_of_protected_member
QrImage _qrImageOf(PrettyQrView view) => view.qrImage;

// ignore: invalid_use_of_protected_member
PrettyQrDecoration? _qrDecorationOf(PrettyQrView view) => view.decoration;

bool _qrMatricesEqual(QrImage a, QrImage b) {
  if (a.moduleCount != b.moduleCount) return false;
  for (var r = 0; r < a.moduleCount; r++) {
    for (var c = 0; c < a.moduleCount; c++) {
      if (a.isDark(r, c) != b.isDark(r, c)) return false;
    }
  }
  return true;
}

QrImage _expectedQrFor(Address address) {
  return QrImage(
    QrCode.fromData(
      data: address.bip21Uri(),
      errorCorrectLevel: QrErrorCorrectLevel.M,
    ),
  );
}

Future<ThemeData> _loadAppTheme() async {
  GoogleFonts.config.allowRuntimeFetching = false;
  final icons = FontLoader('MaterialIcons')
    ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
  await icons.load();
  final base = ThemeData(
    colorScheme: ColorScheme.fromSeed(
      brightness: Brightness.dark,
      seedColor: seedColor,
    ),
    useMaterial3: true,
  );
  final text = GoogleFonts.notoSansTextTheme(base.textTheme);
  await GoogleFonts.pendingFonts([GoogleFonts.notoSansMono(), text]);
  return base.copyWith(textTheme: text);
}

void main() {
  late ThemeData appTheme;
  late Address addr0;
  late Address addr1;
  late Address changeAddr;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    appTheme = await _loadAppTheme();
    await initRustLibForTests();
    addr0 = Address.fromString(s: _addr0, network: BitcoinNetwork.signet)!;
    addr1 = Address.fromString(s: _addr1, network: BitcoinNetwork.signet)!;
    changeAddr =
        Address.fromString(s: _changeAddr0, network: BitcoinNetwork.signet) ??
        addr1;
  });

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') return null;
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Future<
    ({
      _FakeSuperWallet superWallet,
      _FakeCoordinator coordinator,
      StreamController<TxState> txStream,
    })
  >
  pumpReceive(
    WidgetTester tester, {
    AddressInfo? initialAddress,
    Size size = const Size(390, 844),
    double textScale = 1.0,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final coordinator = _FakeCoordinator();
    coord = coordinator;
    final superWallet = _FakeSuperWallet([
      _FakeAddressInfo(address: addr0, index: 0),
      _FakeAddressInfo(address: addr1, index: 1),
    ]);
    final txStream = StreamController<TxState>.broadcast();
    addTearDown(txStream.close);

    final masterAppkey = MasterAppkey(field0: U8Array65(Uint8List(65)));
    final wallet = Wallet(superWallet: superWallet, masterAppkey: masterAppkey);

    await tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(
          size: size,
          textScaler: TextScaler.linear(textScale),
        ),
        child: MaterialApp(
          theme: appTheme,
          home: FrostsnapContext(
            logStream: const Stream.empty(),
            appCtx: _FakeAppCtx(),
            child: WalletContext(
              wallet: wallet,
              txStream: txStream.stream,
              backupStream: const Stream.empty(),
              signingSessionSignals: const Stream.empty(),
              child: Scaffold(
                body: ReceivePage(
                  wallet: wallet,
                  txStream: txStream.stream,
                  address: initialAddress,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (
      superWallet: superWallet,
      coordinator: coordinator,
      txStream: txStream,
    );
  }

  testWidgets(
    'shows the QR code inline in the Share card immediately without a QR button',
    (tester) async {
      final env = await pumpReceive(tester);

      expect(find.byKey(const Key('receive-inline-qr')), findsOneWidget);
      expect(find.text('QR Code'), findsNothing);
      expect(find.text('Copy'), findsOneWidget);
      expect(find.text('Tap to enlarge'), findsOneWidget);
      expect(env.superWallet.sharedIndices, isEmpty);

      final qrWidget = tester.widget<PrettyQrView>(
        find.descendant(
          of: find.byKey(const Key('receive-inline-qr')),
          matching: find.byType(PrettyQrView),
        ),
      );
      expect(
        _qrMatricesEqual(_qrImageOf(qrWidget), _expectedQrFor(addr0)),
        isTrue,
      );
      expect(
        _qrDecorationOf(qrWidget)?.quietZone,
        const PrettyQrQuietZone.modules(4),
      );
    },
  );

  testWidgets(
    'tapping the inline QR opens an enlarged dialog with matching QR; Done marks shared and verifies',
    (tester) async {
      final env = await pumpReceive(tester);

      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();

      final enlargedFinder = find.byKey(const Key('receive-enlarged-qr'));
      expect(enlargedFinder, findsOneWidget);

      final inlineSize = tester.getSize(
        find.descendant(
          of: find.byKey(const Key('receive-inline-qr')),
          matching: find.byType(PrettyQrView),
        ),
      );
      final enlargedSize = tester.getSize(enlargedFinder);
      expect(enlargedSize.width, greaterThan(inlineSize.width));

      final enlargedQr = tester.widget<PrettyQrView>(enlargedFinder);
      expect(
        _qrMatricesEqual(_qrImageOf(enlargedQr), _expectedQrFor(addr0)),
        isTrue,
      );

      await tester.tap(find.text('Done'));
      // Verify card uses an infinite AnimatedGradientBorder, so pump instead of pumpAndSettle.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(enlargedFinder, findsNothing);
      expect(env.superWallet.sharedIndices, [0]);
      expect(env.coordinator.verifyCalls, 1);
      expect(env.coordinator.verifiedIndices, [0]);
    },
  );

  testWidgets(
    'dismissing the enlarged QR dialog via barrier or back leaves Share open and does not mark shared',
    (tester) async {
      final env = await pumpReceive(tester);

      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('receive-enlarged-qr')), findsOneWidget);

      // Dismiss with Navigator pop (system back / Esc).
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('receive-enlarged-qr')), findsNothing);
      expect(env.superWallet.sharedIndices, isEmpty);
      expect(env.coordinator.verifyCalls, 0);
      expect(find.byKey(const Key('receive-inline-qr')), findsOneWidget);
    },
  );

  testWidgets(
    'switching addresses updates both the inline QR and the enlarged QR',
    (tester) async {
      await pumpReceive(tester);

      await tester.tap(find.text('Address #0').hitTestable());
      await tester.pumpAndSettle();

      await tester.tap(find.text('#1').hitTestable());
      await tester.pumpAndSettle();

      final inlineQr = tester.widget<PrettyQrView>(
        find.descendant(
          of: find.byKey(const Key('receive-inline-qr')),
          matching: find.byType(PrettyQrView),
        ),
      );
      expect(
        _qrMatricesEqual(_qrImageOf(inlineQr), _expectedQrFor(addr1)),
        isTrue,
      );

      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();

      final enlargedQr = tester.widget<PrettyQrView>(
        find.byKey(const Key('receive-enlarged-qr')),
      );
      expect(
        _qrMatricesEqual(_qrImageOf(enlargedQr), _expectedQrFor(addr1)),
        isTrue,
      );
    },
  );

  testWidgets(
    'tapping the inline QR during Copy delay cancels the stale jump to Verify',
    (tester) async {
      final env = await pumpReceive(tester);

      await tester.tap(find.text('Copy'));
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('receive-enlarged-qr')), findsOneWidget);

      // Wait past Copy's 300ms beforeVerify and 800ms copyRevert timers.
      await tester.pump(const Duration(milliseconds: 900));
      expect(env.coordinator.verifyCalls, 0);
      expect(find.byKey(const Key('receive-enlarged-qr')), findsOneWidget);

      // Dismiss without Done: should stay on Share, not jump to Verify.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(env.coordinator.verifyCalls, 0);
    },
  );

  testWidgets('change address shows inline QR and does not verify on Done', (
    tester,
  ) async {
    final changeInfo = _FakeAddressInfo(
      address: changeAddr,
      index: 0,
      external: false,
    );
    final env = await pumpReceive(tester, initialAddress: changeInfo);

    expect(find.byKey(const Key('receive-inline-qr')), findsOneWidget);
    expect(find.text('Verify Address'), findsNothing);

    await tester.tap(find.byKey(const Key('receive-inline-qr')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    expect(env.superWallet.sharedIndices, isEmpty);
    expect(env.coordinator.verifyCalls, 0);
  });

  testWidgets('double-tapping the inline QR opens only one enlarged dialog', (
    tester,
  ) async {
    await pumpReceive(tester);

    final inlineQr = find.byKey(const Key('receive-inline-qr'));
    await tester.tap(inlineQr);
    await tester.tap(inlineQr, warnIfMissed: false);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('receive-enlarged-qr')), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('receive-enlarged-qr')), findsNothing);
    expect(find.byKey(const Key('receive-inline-qr')), findsOneWidget);
  });

  testWidgets(
    'Copy copies the bare address, marks shared, and moves to Verify',
    (tester) async {
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              copiedText = args['text'] as String?;
            }
            return null;
          });

      final env = await pumpReceive(tester);

      await tester.tap(find.text('Copy'));
      await tester.pump(const Duration(milliseconds: 900));

      expect(copiedText, _addr0);
      expect(env.superWallet.sharedIndices, [0]);
      expect(env.coordinator.verifyCalls, 1);
      expect(env.coordinator.verifiedIndices, [0]);
    },
  );

  testWidgets('inline QR exposes accessible button semantics', (tester) async {
    final handle = tester.ensureSemantics();
    try {
      await pumpReceive(tester);

      final semantics = tester.getSemantics(
        find.byKey(const Key('receive-inline-qr')),
      );
      expect(semantics.label, contains('Address QR code'));
      expect(semantics.hint, contains('Tap to enlarge'));
      expect(
        semantics.getSemanticsData().hasAction(SemanticsAction.tap),
        isTrue,
      );
    } finally {
      handle.dispose();
    }
  });

  for (final width in [360.0, 390.0, 1280.0]) {
    for (final scale in [1.0, 1.3, 2.0]) {
      testWidgets(
        'fits without overflow at width $width and text scale $scale',
        (tester) async {
          await pumpReceive(tester, size: Size(width, 800), textScale: scale);
          expect(tester.takeException(), isNull);

          await tester.tap(find.byKey(const Key('receive-inline-qr')));
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('receive-enlarged-qr')), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
