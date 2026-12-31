import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_send.dart';
import 'package:google_fonts/google_fonts.dart';

import 'support/rust_lib.dart';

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
  );
  final text = GoogleFonts.notoSansTextTheme(base.textTheme);
  await GoogleFonts.pendingFonts([GoogleFonts.notoSansMono(), text]);
  return base.copyWith(textTheme: text);
}

// BIP-350 / BIP-86 valid mainnet taproot test vector address.
const _validAddress =
    'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr';
const _otherValidAddress =
    'bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0';

class _FakeAccessStructureId implements AccessStructureId {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAccessStructure implements AccessStructure {
  @override
  AccessStructureId accessStructureId() => _FakeAccessStructureId();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUnitBcast implements UnitBcast {
  final Stream<void> _stream;

  _FakeUnitBcast(this._stream);

  @override
  Stream<void> watch() => _stream;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSelection implements SignerSelection {
  final _changes = StreamController<void>.broadcast();

  @override
  UnitBcast changes() => _FakeUnitBcast(_changes.stream);

  @override
  int maxSignableInputs() => 10;

  @override
  int threshold() => 1;

  @override
  int remaining() => 0;

  @override
  List<SignerRow> rows() => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCoordinator implements Coordinator {
  @override
  SignerSelection signerSelection({required AccessStructure accessStructure}) =>
      _FakeSelection();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeBuildTxState implements BuildTxState {
  final _changes = StreamController<void>.broadcast();
  final BitcoinNetwork network = BitcoinNetwork.bitcoin;
  final List<Recipient> _recipients = [];
  ConfirmationEstimates? _estimates = const ConfirmationEstimates(
    lastRefresh: 1,
    low: 1.0,
    medium: 2.0,
    high: 3.0,
  );
  ConfirmationTarget _target = const ConfirmationTarget.medium();
  int availableSats = 100000;
  bool disposed = false;

  void _notify() {
    if (!_changes.isClosed) _changes.add(null);
  }

  Recipient _getOrCreate(int index) {
    while (_recipients.length <= index) {
      _recipients.add(Recipient());
    }
    return _recipients[index];
  }

  @override
  List<AccessStructure> accessStructures() => [_FakeAccessStructure()];

  @override
  void setAccessId({required AccessStructureId accessId}) {}

  @override
  ConfirmationEstimates? confirmationEstimates() => _estimates;

  @override
  Future<ConfirmationEstimates?> refreshConfirmationEstimates() async =>
      _estimates;

  @override
  UnitBcast changes() => _FakeUnitBcast(_changes.stream);

  @override
  double? feerate() => switch (_target) {
    ConfirmationTarget_Low() => _estimates?.low,
    ConfirmationTarget_Medium() => _estimates?.medium,
    ConfirmationTarget_High() => _estimates?.high,
    ConfirmationTarget_Custom(:final field0) => field0,
  };

  @override
  int? confirmationBlocksOfFeerate() => switch (_target) {
    ConfirmationTarget_Low() => 3,
    ConfirmationTarget_Medium() => 2,
    ConfirmationTarget_High() => 1,
    ConfirmationTarget_Custom() => null,
  };

  @override
  int? availableAmount({required int recipient, required int maxInputs}) =>
      feerate() == null ? null : availableSats;

  @override
  int? availableAmountIgnoringNonces({required int recipient}) =>
      feerate() == null ? null : availableSats;

  @override
  bool isSendMax({required int recipient}) =>
      _recipients.length > recipient &&
      (_recipients[recipient].amount?.isSendMax() ?? false);

  @override
  int amount({required int recipient, required int maxInputs}) {
    if (feerate() == null) throw const AmountError.unspecifiedFeerate();
    final r = this.recipient(recipient: recipient);
    if (r?.address == null) throw const AmountError.unspecifiedAddress();
    final amt = r?.amount;
    if (amt == null) throw const AmountError.unspecifiedAmount();
    return amt.value() ?? availableSats;
  }

  @override
  Recipient? recipient({required int recipient}) =>
      recipient < _recipients.length ? _recipients[recipient] : null;

  @override
  void setRecipientWithUri({required int recipient, required String uri}) {
    final info = network.validateDestinationAddress(uri: uri);
    _getOrCreate(recipient);
    _recipients[recipient] = Recipient(
      address: info.address,
      amount: info.amount != null ? AmountType.value(info.amount!) : null,
    );
    _notify();
  }

  @override
  void clearAddress({required int recipient}) {
    if (recipient < _recipients.length) {
      final old = _recipients[recipient];
      _recipients[recipient] = Recipient(address: null, amount: old.amount);
      _notify();
    }
  }

  @override
  void clearAmount({required int recipient}) {
    if (recipient < _recipients.length) {
      final old = _recipients[recipient];
      _recipients[recipient] = Recipient(address: old.address, amount: null);
      _notify();
    }
  }

  @override
  void setAmount({required int recipient, required int amount}) {
    _getOrCreate(recipient);
    final old = _recipients[recipient];
    _recipients[recipient] = Recipient(
      address: old.address,
      amount: AmountType.value(amount),
    );
    _notify();
  }

  @override
  void dispose() {
    disposed = true;
    _changes.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSettings implements Settings {
  @override
  Stream<DisplaySettings> subDisplaySettings() =>
      Stream.value(const DisplaySettings(hideBalance: false));

  @override
  Stream<DeveloperSettings> subDeveloperSettings() =>
      Stream.value(const DeveloperSettings(developerMode: false));

  @override
  Stream<ElectrumSettings> subElectrumSettings() => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSuperWallet implements SuperWallet {
  final _FakeBuildTxState buildTxState;
  final Map<String, String> ownedLabels;

  _FakeSuperWallet(this.buildTxState, {this.ownedLabels = const {}});

  @override
  BuildTxState? buildTx({
    required Coordinator coord,
    required MasterAppkey masterAppkey,
  }) => buildTxState;

  @override
  String? ownedAddressLabel({
    required MasterAppkey masterAppkey,
    required String addressStr,
  }) => ownedLabels[addressStr];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late final ThemeData appTheme;
  late _FakeBuildTxState txState;
  late _FakeSuperWallet superWallet;
  late MasterAppkey masterAppkey;
  String? clipboardText;

  setUpAll(() async {
    await initRustLibForTests();
    appTheme = await _loadAppTheme();
    coord = _FakeCoordinator();
  });

  setUp(() {
    txState = _FakeBuildTxState();
    superWallet = _FakeSuperWallet(
      txState,
      ownedLabels: {_validAddress: 'Address #3'},
    );
    masterAppkey = MasterAppkey(field0: U8Array65(Uint8List(65)));
    clipboardText = null;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            return clipboardText == null ? null : {'text': clipboardText};
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Future<void> pumpSendPage(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double textScale = 1.0,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.pumpWidget(
      SettingsContext(
        settings: _FakeSettings(),
        child: MaterialApp(
          theme: appTheme,
          home: Scaffold(
            body: WalletSendPage(
              superWallet: superWallet,
              masterAppkey: masterAppkey,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> pasteAndSubmit(WidgetTester tester, String text) async {
    clipboardText = text;
    await tester.tap(find.text('Paste'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets(
    'valid paste-submit locks the recipient and returning shows Edit and Clear without a TextField',
    (tester) async {
      await pumpSendPage(tester);
      expect(find.byType(TextField), findsOneWidget);

      await pasteAndSubmit(tester, _validAddress);

      // Flow advanced to amount step and shows the completed Recipient row.
      expect(find.text('Recipient'), findsOneWidget);
      expect(find.text('Send Max'), findsOneWidget);

      // Tapping the Recipient summary row returns to the locked recipient card.
      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsNothing);
      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('Clear'), findsOneWidget);
      expect(find.text(spacedHex(_validAddress, groupSize: 4)), findsOneWidget);
      expect(find.text('To self: Address #3'), findsOneWidget);

      // Tapping the address in the locked card does not show a TextField.
      await tester.tap(find.text(spacedHex(_validAddress, groupSize: 4)));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
    },
  );

  testWidgets('Edit opens a focused TextField pre-filled with the address', (
    tester,
  ) async {
    await pumpSendPage(tester);
    await pasteAndSubmit(tester, _validAddress);

    await tester.tap(find.text('Recipient'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();

    final fieldFinder = find.byType(TextField);
    expect(fieldFinder, findsOneWidget);
    final field = tester.widget<TextField>(fieldFinder);
    expect(field.controller?.text, equals(_validAddress));
    expect(field.focusNode?.hasFocus, isTrue);
  });

  testWidgets('Clear empties the field and clears the state recipient', (
    tester,
  ) async {
    await pumpSendPage(tester);
    await pasteAndSubmit(tester, _validAddress);
    expect(txState.recipient(recipient: 0)?.address?.toString(), _validAddress);

    await tester.tap(find.text('Recipient'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();

    final fieldFinder = find.byType(TextField);
    expect(fieldFinder, findsOneWidget);
    final field = tester.widget<TextField>(fieldFinder);
    expect(field.controller?.text, isEmpty);
    expect(txState.recipient(recipient: 0)?.address, isNull);
  });

  testWidgets(
    'editing to an invalid address shows the error and cannot advance',
    (tester) async {
      await pumpSendPage(tester);
      await pasteAndSubmit(tester, _validAddress);

      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'not-a-bitcoin-address');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.done));
      await tester.pumpAndSettle();

      // Still on the recipient editing step with a validation error.
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('Send Max'), findsNothing);
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.decoration?.errorText, isNotNull);
    },
  );

  testWidgets(
    'BIP21 paste locks the parsed address, keeps To self pill, and Continue advances',
    (tester) async {
      await pumpSendPage(tester);
      await pasteAndSubmit(tester, 'bitcoin:$_validAddress?amount=0.0005');

      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsNothing);
      expect(find.text(spacedHex(_validAddress, groupSize: 4)), findsOneWidget);
      expect(find.text('To self: Address #3'), findsOneWidget);

      // Continue button advances back to Amount without editing.
      await tester.tap(find.byIcon(Icons.done));
      await tester.pumpAndSettle();
      expect(find.text('Send Max'), findsOneWidget);

      // Edit pre-fills the parsed address (not raw URI), and re-submitting a
      // new valid address updates and locks it.
      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller?.text,
        equals(_validAddress),
      );
      await tester.enterText(find.byType(TextField), _otherValidAddress);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.done));
      await tester.pumpAndSettle();
      expect(
        txState.recipient(recipient: 0)?.address?.toString(),
        _otherValidAddress,
      );

      // Returning shows the new non-owned address locked without To self pill.
      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();
      expect(
        find.text(spacedHex(_otherValidAddress, groupSize: 4)),
        findsOneWidget,
      );
      expect(find.textContaining('To self'), findsNothing);
    },
  );

  testWidgets('locked card exposes address semantics and button tooltips', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pumpSendPage(tester);
    await pasteAndSubmit(tester, _validAddress);

    await tester.tap(find.text('Recipient'));
    await tester.pumpAndSettle();

    expect(
      find.bySemanticsLabel('Recipient address $_validAddress'),
      findsOneWidget,
    );
    expect(find.byTooltip('Edit recipient'), findsOneWidget);
    expect(find.byTooltip('Clear recipient'), findsOneWidget);
    semantics.dispose();
  });

  for (final size in const [Size(360, 800), Size(390, 844), Size(1280, 800)]) {
    for (final textScale in const [1.0, 1.3, 2.0]) {
      testWidgets(
        'locked card fits at width ${size.width.toInt()} and text scale $textScale',
        (tester) async {
          await pumpSendPage(tester, size: size, textScale: textScale);
          await pasteAndSubmit(tester, _validAddress);
          // Drain any pre-existing overflow from the intermediate amount step
          // before returning to the locked recipient card.
          tester.takeException();
          await tester.tap(find.text('Recipient'));
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          expect(find.text('Edit'), findsOneWidget);
          expect(find.text('Clear'), findsOneWidget);
          expect(find.byIcon(Icons.done), findsOneWidget);
        },
      );
    }
  }
}
