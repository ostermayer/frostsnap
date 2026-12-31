import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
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
import 'package:zxing2/qrcode.dart';

import 'support/rust_lib.dart';

// Valid BIP-350 Bech32m signet Taproot addresses.
const _addr0 = 'tb1pqqqqp399et2xygdj5xreqhjjvcmzhxw4aywxecjdzew6hylgvsesf3hn0c';
const _addr1 = 'tb1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqp3mvzv';
const _changeAddr0 =
    'tb1pqypqxpq9qcrsszg2pvxq6rs0zqg3yyc5z5tpwxqergd3c8g7rusqe7ea7u';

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
    this.revealed = false,
  }) : used = false,
       derivationPath = Uint32List.fromList([external ? 0 : 1, index]);

  _FakeAddressInfo copyWith({bool? revealed}) => _FakeAddressInfo(
    address: address,
    index: index,
    external: external,
    revealed: revealed ?? this.revealed,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSuperWallet implements SuperWallet {
  final List<_FakeAddressInfo> receiveAddresses;
  final List<int> sharedIndices = [];
  Completer<bool>? markSharedCompleter;
  Object? markSharedError;

  _FakeSuperWallet(this.receiveAddresses);

  @override
  AddressInfo nextAddress({required MasterAppkey masterAppkey}) =>
      receiveAddresses
          .firstWhere(
            (a) => !a.revealed && !a.used,
            orElse: () => receiveAddresses.last,
          )
          .copyWith();

  @override
  AddressInfo? getAddressInfo({
    required MasterAppkey masterAppkey,
    required int index,
  }) {
    for (final addr in receiveAddresses) {
      if (addr.external && addr.index == index) return addr.copyWith();
    }
    return null;
  }

  @override
  List<AddressInfo> addressesState({required MasterAppkey masterAppkey}) =>
      receiveAddresses.map((a) => a.copyWith()).toList();

  @override
  Future<bool> markAddressShared({
    required MasterAppkey masterAppkey,
    required int derivationIndex,
  }) async {
    sharedIndices.add(derivationIndex);
    final error = markSharedError;
    if (error != null) {
      throw error;
    }
    final completer = markSharedCompleter;
    if (completer != null) {
      await completer.future;
    }
    for (final addr in receiveAddresses) {
      if (addr.external && addr.index == derivationIndex) {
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

Future<String> _decodeQrFromBoundary(
  WidgetTester tester,
  GlobalKey boundaryKey,
) async {
  late String decoded;
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final rgba = byteData!.buffer.asUint8List();
    final argb = Int32List(image.width * image.height);
    for (var i = 0; i < argb.length; i++) {
      final o = i * 4;
      argb[i] =
          (rgba[o + 3] << 24) |
          (rgba[o] << 16) |
          (rgba[o + 1] << 8) |
          rgba[o + 2];
    }
    final source = RGBLuminanceSource(image.width, image.height, argb);
    final bitmap = BinaryBitmap(HybridBinarizer(source));
    decoded = QRCodeReader().decode(bitmap).text;
  });
  return decoded;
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
    changeAddr = Address.fromString(
      s: _changeAddr0,
      network: BitcoinNetwork.signet,
    )!;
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
      GlobalKey rootBoundary,
    })
  >
  pumpReceive(
    WidgetTester tester, {
    AddressInfo? initialAddress,
    Size size = const Size(390, 844),
    double textScale = 1.0,
    bool inModalSheet = false,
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
    final rootBoundary = GlobalKey();

    await tester.pumpWidget(
      RepaintBoundary(
        key: rootBoundary,
        child: MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(textScale),
          ),
          child: FrostsnapContext(
            logStream: const Stream.empty(),
            appCtx: _FakeAppCtx(),
            child: MaterialApp(
              theme: appTheme,
              home: WalletContext(
                wallet: wallet,
                txStream: txStream.stream,
                backupStream: const Stream.empty(),
                signingSessionSignals: const Stream.empty(),
                child: inModalSheet
                    ? Scaffold(
                        body: Builder(
                          builder: (context) => Center(
                            child: ElevatedButton(
                              onPressed: () {
                                final walletCtx = WalletContext.of(context)!;
                                showBottomSheetOrDialog(
                                  context,
                                  title: const Text('Receive'),
                                  builder: (context, scrollController) =>
                                      walletCtx.wrap(
                                        ReceivePage(
                                          wallet: wallet,
                                          txStream: txStream.stream,
                                          scrollController: scrollController,
                                          address: initialAddress,
                                        ),
                                      ),
                                );
                              },
                              child: const Text('Open Receive'),
                            ),
                          ),
                        ),
                      )
                    : Scaffold(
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
      ),
    );
    await tester.pumpAndSettle();
    if (inModalSheet) {
      await tester.tap(find.text('Open Receive'));
      await tester.pumpAndSettle();
    }
    return (
      superWallet: superWallet,
      coordinator: coordinator,
      txStream: txStream,
      rootBoundary: rootBoundary,
    );
  }

  testWidgets(
    'shows a decodable QR inline in the Share card immediately without a QR button',
    (tester) async {
      final env = await pumpReceive(tester);

      expect(
        find.byKey(const Key('receive-inline-qr')).hitTestable(),
        findsOneWidget,
      );
      expect(find.text('QR Code'), findsNothing);
      expect(find.text('Copy').hitTestable(), findsOneWidget);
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

      // End-to-end visual check: painted dark-theme pixels decode back to bip21Uri().
      final decoded = await _decodeQrFromBoundary(tester, env.rootBoundary);
      expect(decoded, addr0.bip21Uri());
    },
  );

  testWidgets(
    'tapping the inline QR opens a larger decodable dialog; Close dismisses cleanly and Verify on device marks shared and verifies',
    (tester) async {
      final env = await pumpReceive(tester);

      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();

      final enlargedFinder = find.byKey(const Key('receive-enlarged-qr'));
      expect(enlargedFinder, findsOneWidget);
      expect(find.text('Close'), findsOneWidget);
      expect(find.text('Verify on device'), findsOneWidget);

      final inlineSize = tester.getSize(
        find.descendant(
          of: find.byKey(const Key('receive-inline-qr')),
          matching: find.byType(PrettyQrView),
        ),
      );
      final enlargedSize = tester.getSize(enlargedFinder);
      expect(enlargedSize.width, greaterThan(inlineSize.width));

      final decoded = await _decodeQrFromBoundary(tester, env.rootBoundary);
      expect(decoded, addr0.bip21Uri());

      // Tapping Close dismisses without burning the address or starting Verify.
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      expect(enlargedFinder, findsNothing);
      expect(env.superWallet.sharedIndices, isEmpty);
      expect(env.coordinator.verifyCalls, 0);
      expect(
        find.byKey(const Key('receive-inline-qr')).hitTestable(),
        findsOneWidget,
      );

      // Reopen and tap Verify on device: marks shared and starts hardware verify.
      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Verify on device'));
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
    'dismissing the enlarged QR dialog via back leaves Share open and does not mark shared',
    (tester) async {
      final env = await pumpReceive(tester);

      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('receive-enlarged-qr')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('receive-enlarged-qr')), findsNothing);
      expect(env.superWallet.sharedIndices, isEmpty);
      expect(env.coordinator.verifyCalls, 0);
      expect(
        find.byKey(const Key('receive-inline-qr')).hitTestable(),
        findsOneWidget,
      );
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
    'switching addresses while Verify is active cancels the previous verify protocol',
    (tester) async {
      final env = await pumpReceive(tester);

      // Start Verify on address #0.
      await tester.tap(find.text('Verify Address'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(env.coordinator.verifyCalls, 1);
      expect(env.coordinator.verifiedIndices, [0]);
      expect(env.coordinator.cancelCalls, 0);

      // Switch to address #1 via the Share header picker while Verify is active.
      await tester.tap(find.text('Address #0').hitTestable());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('#1').hitTestable());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(env.coordinator.cancelCalls, 1);
      expect(
        find.byKey(const Key('receive-inline-qr')).hitTestable(),
        findsOneWidget,
      );

      // Starting Verify again verifies address #1, not #0.
      await tester.tap(find.text('Verify Address'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(env.coordinator.verifyCalls, 2);
      expect(env.coordinator.verifiedIndices, [0, 1]);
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

      await tester.pump(const Duration(milliseconds: 900));
      expect(env.coordinator.verifyCalls, 0);
      expect(find.byKey(const Key('receive-enlarged-qr')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(env.coordinator.verifyCalls, 0);
    },
  );

  testWidgets(
    'opening AddressPicker during Copy delay cancels the stale jump to Verify',
    (tester) async {
      final env = await pumpReceive(tester);

      await tester.tap(find.text('Copy'));
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('Address #0').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('Receive Addresses'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 900));
      expect(env.coordinator.verifyCalls, 0);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(env.coordinator.verifyCalls, 0);
    },
  );

  testWidgets(
    'switching focus while markAddressShared is pending after Verify on device does not hijack focus',
    (tester) async {
      final env = await pumpReceive(tester);
      final completer = Completer<bool>();
      env.superWallet.markSharedCompleter = completer;

      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Verify on device'));
      await tester.pumpAndSettle();

      // User opens Activity before markAddressShared completes.
      await tester.tap(find.text('Activity').hitTestable());
      await tester.pumpAndSettle();

      completer.complete(true);
      await tester.pumpAndSettle();

      expect(env.coordinator.verifyCalls, 0);
      expect(find.text('Waiting for transactions...'), findsOneWidget);
    },
  );

  testWidgets(
    'markAddressShared failure does not suppress on-device verification',
    (tester) async {
      final env = await pumpReceive(tester);
      env.superWallet.markSharedError = StateError('db locked');

      await tester.tap(find.text('Copy'));
      await tester.pump(const Duration(milliseconds: 900));

      expect(env.coordinator.verifyCalls, 1);
      expect(env.coordinator.verifiedIndices, [0]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'clipboard failure does not show Copied, mark shared, or start Verify',
    (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              throw PlatformException(code: 'clipboard_unavailable');
            }
            return null;
          });

      final env = await pumpReceive(tester);

      await tester.tap(find.text('Copy'));
      await tester.pump(const Duration(milliseconds: 900));

      expect(find.text('Copied'), findsNothing);
      expect(find.text('Copy').hitTestable(), findsOneWidget);
      expect(env.superWallet.sharedIndices, isEmpty);
      expect(env.coordinator.verifyCalls, 0);
    },
  );

  testWidgets(
    'change address shows its own QR, offers only Close, and keeps Share focused',
    (tester) async {
      final changeInfo = _FakeAddressInfo(
        address: changeAddr,
        index: 0,
        external: false,
      );
      final env = await pumpReceive(tester, initialAddress: changeInfo);

      expect(
        find.byKey(const Key('receive-inline-qr')).hitTestable(),
        findsOneWidget,
      );
      expect(find.text('Verify Address'), findsNothing);

      final inlineQr = tester.widget<PrettyQrView>(
        find.descendant(
          of: find.byKey(const Key('receive-inline-qr')),
          matching: find.byType(PrettyQrView),
        ),
      );
      expect(
        _qrMatricesEqual(_qrImageOf(inlineQr), _expectedQrFor(changeAddr)),
        isTrue,
      );

      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();
      expect(find.text('Verify on device'), findsNothing);
      expect(find.text('Close'), findsOneWidget);

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      expect(env.superWallet.sharedIndices, isEmpty);
      expect(env.coordinator.verifyCalls, 0);
      expect(
        find.byKey(const Key('receive-inline-qr')).hitTestable(),
        findsOneWidget,
      );
    },
  );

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
    expect(inlineQr.hitTestable(), findsOneWidget);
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

  testWidgets('inline QR exposes accessible button semantics without Tooltip', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      await pumpReceive(tester);

      expect(
        find.ancestor(
          of: find.byKey(const Key('receive-inline-qr')),
          matching: find.byType(Tooltip),
        ),
        findsNothing,
      );

      final semantics = tester.getSemantics(
        find.byKey(const Key('receive-inline-qr')),
      );
      final data = semantics.getSemanticsData();
      expect(semantics.label, contains('Address QR code'));
      expect(semantics.hint, contains('Tap to enlarge'));
      expect(data.hasAction(SemanticsAction.tap), isTrue);
      expect(data.flagsCollection.isButton, isTrue);
    } finally {
      handle.dispose();
    }
  });

  testWidgets(
    'slow clipboard write still marks address shared even if picker opens mid-copy',
    (tester) async {
      final clipCompleter = Completer<void>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              await clipCompleter.future;
              return null;
            }
            return null;
          });

      final env = await pumpReceive(tester);

      await tester.tap(find.text('Copy'));
      await tester.pump();

      // Open picker before clipboard write completes.
      await tester.tap(find.text('Address #0').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('Receive Addresses'), findsOneWidget);

      // Clipboard write succeeds while picker is open: index #0 must still be marked shared,
      // without hijacking focus to Verify.
      clipCompleter.complete();
      await tester.pump(const Duration(milliseconds: 500));

      expect(env.superWallet.sharedIndices, [0]);
      expect(env.coordinator.verifyCalls, 0);
    },
  );

  testWidgets(
    'switching addresses immediately after Copy clears the Copied feedback on the new address',
    (tester) async {
      await pumpReceive(tester);

      await tester.tap(find.text('Copy'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Copied'), findsOneWidget);

      await tester.tap(find.text('Address #0').hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.text('#1').hitTestable());
      await tester.pumpAndSettle();

      expect(find.text('Address #1').hitTestable(), findsOneWidget);
      expect(find.text('Copied'), findsNothing);
      expect(find.text('Copy').hitTestable(), findsOneWidget);
    },
  );

  testWidgets(
    'dismissing the Receive sheet during Copy delay does not start Verify',
    (tester) async {
      final env = await pumpReceive(tester, inModalSheet: true);

      await tester.tap(find.text('Copy'));
      await tester.pump(const Duration(milliseconds: 100));

      // Pop the Receive sheet mid-delay before Copy's 300ms timer expires.
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();

      expect(env.coordinator.verifyCalls, 0);
    },
  );

  testWidgets(
    'enlarged QR stays fully within viewport and larger than inline on 320px portrait and landscape',
    (tester) async {
      // Narrow portrait inside showBottomSheetOrDialog.
      await pumpReceive(tester, size: const Size(320, 640), inModalSheet: true);
      final inlineSize = tester.getSize(
        find.descendant(
          of: find.byKey(const Key('receive-inline-qr')),
          matching: find.byType(PrettyQrView),
        ),
      );
      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();
      final enlargedRect = tester.getRect(
        find.byKey(const Key('receive-enlarged-qr')),
      );
      expect(enlargedRect.width, greaterThan(inlineSize.width));
      expect(enlargedRect.top, greaterThanOrEqualTo(0));
      expect(enlargedRect.bottom, lessThanOrEqualTo(640));
      expect(tester.takeException(), isNull);

      // Landscape phone inside showBottomSheetOrDialog: enlarged QR stays larger than inline
      // with actions beside it and zero clipping.
      await pumpReceive(tester, size: const Size(800, 360), inModalSheet: true);
      final inlineLandscapeSize = tester.getSize(
        find.descendant(
          of: find.byKey(const Key('receive-inline-qr')),
          matching: find.byType(PrettyQrView),
        ),
      );
      await tester.tap(find.byKey(const Key('receive-inline-qr')));
      await tester.pumpAndSettle();
      final landscapeRect = tester.getRect(
        find.byKey(const Key('receive-enlarged-qr')),
      );
      expect(landscapeRect.width, closeTo(landscapeRect.height, 0.5));
      expect(landscapeRect.width, greaterThan(inlineLandscapeSize.width));
      expect(landscapeRect.top, greaterThanOrEqualTo(0));
      expect(landscapeRect.bottom, lessThanOrEqualTo(360));
      expect(find.text('Close').hitTestable(), findsOneWidget);
      expect(find.text('Verify on device').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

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
