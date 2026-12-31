import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/send.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/signing.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_send.dart';
import 'package:frostsnap/wallet_send_controllers.dart';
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

// BIP-350 / BIP-86 valid mainnet taproot test vector addresses.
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
  int requiredNonces = 0;

  @override
  UnitBcast changes() => _FakeUnitBcast(_changes.stream);

  @override
  int maxSignableInputs() => 10;

  @override
  void requireNonces({required int nonces}) {
    requiredNonces = nonces;
  }

  @override
  int threshold() => 1;

  @override
  int remaining() => 0;

  @override
  List<SignerRow> rows() => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSendPlan implements SendPlan {
  final int value;
  final int txFee;

  _FakeSendPlan({required this.value, required this.txFee});

  @override
  int inputCount() => 1;

  @override
  int fee() => txFee;

  @override
  int? recipientValue({required int index}) => index == 0 ? value : null;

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
  ConfirmationEstimates? estimates = const ConfirmationEstimates(
    lastRefresh: 1,
    low: 1.0,
    medium: 2.0,
    high: 3.0,
  );
  ConfirmationTarget _target = const ConfirmationTarget.medium();
  int availableSats = 100000000;
  int tryFinishCalls = 0;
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
  ConfirmationEstimates? confirmationEstimates() => estimates;

  @override
  bool isRefreshingConfirmationEstimates() => false;

  @override
  Future<ConfirmationEstimates?> refreshConfirmationEstimates() async =>
      estimates;

  @override
  ConfirmationTarget confirmationTarget() => _target;

  @override
  void setConfirmationTarget({required ConfirmationTarget target}) {
    _target = target;
    _notify();
  }

  @override
  UnitBcast changes() => _FakeUnitBcast(_changes.stream);

  @override
  double? feerate() => switch (_target) {
    ConfirmationTarget_Low() => estimates?.low,
    ConfirmationTarget_Medium() => estimates?.medium,
    ConfirmationTarget_High() => estimates?.high,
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
  void setSendMax({required int recipient}) {
    _getOrCreate(recipient);
    final old = _recipients[recipient];
    _recipients[recipient] = Recipient(
      address: old.address,
      amount: const AmountType.sendMax(),
    );
    _notify();
  }

  @override
  bool toggleSendMax({required int recipient, int? fallbackAmount}) {
    if (recipient >= _recipients.length) return false;
    final old = _recipients[recipient];
    final wasSendMax = old.amount?.isSendMax() ?? false;
    _recipients[recipient] = Recipient(
      address: old.address,
      amount: wasSendMax
          ? (fallbackAmount != null ? AmountType.value(fallbackAmount) : null)
          : const AmountType.sendMax(),
    );
    _notify();
    return wasSendMax;
  }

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
  SendPlan tryFinish({required int maxInputs}) {
    tryFinishCalls++;
    final rate = feerate();
    if (rate == null) throw TryFinishTxError.missingFeerate;
    final r = recipient(recipient: 0);
    if (r?.address == null || r?.amount == null) {
      throw TryFinishTxError.incompleteRecipientValues;
    }
    final value = r!.amount!.value() ?? availableSats;
    return _FakeSendPlan(value: value, txFee: (rate * 150).round());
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
  int commitSendCalls = 0;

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
  UnsignedTx commitSend({required Coordinator coord, required SendPlan plan}) {
    commitSendCalls++;
    throw StateError('commitSend should not be reached with stale plan');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late final ThemeData appTheme;
  late _FakeBuildTxState txState;
  late _FakeSuperWallet superWallet;
  late MasterAppkey masterAppkey;
  String? clipboardText;
  Completer<String?>? pendingClipboard;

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
    pendingClipboard = null;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            if (pendingClipboard != null) {
              final text = await pendingClipboard!.future;
              return text == null ? null : {'text': text};
            }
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
    bool withWalletContext = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    Widget page = WalletSendPage(
      superWallet: superWallet,
      masterAppkey: masterAppkey,
    );
    if (withWalletContext) {
      page = WalletContext(
        wallet: Wallet(superWallet: superWallet, masterAppkey: masterAppkey),
        txStream: const Stream.empty(),
        backupStream: const Stream.empty(),
        signingSessionSignals: const Stream.empty(),
        child: page,
      );
    }

    await tester.pumpWidget(
      SettingsContext(
        settings: _FakeSettings(),
        child: MaterialApp(
          theme: appTheme,
          home: Scaffold(body: page),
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

      // Tapping the address in the locked card does not show a TextField or
      // mutate the submitted recipient.
      await tester.tap(find.text(spacedHex(_validAddress, groupSize: 4)));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(
        txState.recipient(recipient: 0)?.address?.toString(),
        _validAddress,
      );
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

  testWidgets(
    'Clear empties the field, focuses it, and clears address, BIP21 amount, and Send Max',
    (tester) async {
      await pumpSendPage(tester);
      await pasteAndSubmit(tester, 'bitcoin:$_validAddress?amount=0.0005');
      expect(
        txState.recipient(recipient: 0)?.address?.toString(),
        _validAddress,
      );
      expect(txState.recipient(recipient: 0)?.amount?.value(), 50000);

      // Also enable Send Max so AmountInput is hidden and text is synced.
      await tester.tap(find.text('Send Max'));
      await tester.pumpAndSettle();
      expect(txState.isSendMax(recipient: 0), isTrue);

      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Clear'));
      await tester.pumpAndSettle();

      final fieldFinder = find.byType(TextField);
      expect(fieldFinder, findsOneWidget);
      final field = tester.widget<TextField>(fieldFinder);
      expect(field.controller?.text, isEmpty);
      expect(field.focusNode?.hasFocus, isTrue);
      expect(txState.recipient(recipient: 0)?.address, isNull);
      expect(txState.recipient(recipient: 0)?.amount, isNull);
      expect(txState.isSendMax(recipient: 0), isFalse);
    },
  );

  testWidgets(
    'editing to an invalid address clears To self pill, shows error, and cannot advance',
    (tester) async {
      await pumpSendPage(tester);
      await pasteAndSubmit(tester, _validAddress);

      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();
      expect(find.text('To self: Address #3'), findsOneWidget);

      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'not-a-bitcoin-address');
      await tester.pump();

      // Stale To self pill must disappear while editing a non-owned string.
      expect(find.textContaining('To self'), findsNothing);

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
    'BIP21 paste syncs amount into AmountInput and replaces any stale smaller amount',
    (tester) async {
      await pumpSendPage(tester);

      // Start with plain address A and enter 1000 sat.
      await pasteAndSubmit(tester, _validAddress);
      await tester.enterText(find.byType(TextField), '1000');
      await tester.pumpAndSettle();
      expect(txState.recipient(recipient: 0)?.amount?.value(), 1000);

      // Return, Edit, and paste a BIP21 URI for address B with 0.9 BTC.
      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();

      await pasteAndSubmit(tester, 'bitcoin:$_otherValidAddress?amount=0.9');

      // AmountInput must display 90000000 sat (never stale '1000' or blank).
      final amountField = tester.widget<TextField>(
        find.descendant(
          of: find.byType(AmountInput),
          matching: find.byType(TextField),
        ),
      );
      expect(amountField.controller?.text, equals('90000000'));
      expect(txState.recipient(recipient: 0)?.amount?.value(), 90000000);

      // Returning shows the parsed address locked without To self pill, and
      // Continue advances cleanly back to Amount with 90000000 still shown.
      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(
        find.text(spacedHex(_otherValidAddress, groupSize: 4)),
        findsOneWidget,
      );
      expect(find.textContaining('To self'), findsNothing);

      await tester.tap(find.byTooltip('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('Send Max'), findsOneWidget);
      final afterContinueField = tester.widget<TextField>(
        find.descendant(
          of: find.byType(AmountInput),
          matching: find.byType(TextField),
        ),
      );
      expect(afterContinueField.controller?.text, equals('90000000'));
    },
  );

  testWidgets(
    'Edit then Done preserves amount for same address and clears it for a different plain address',
    (tester) async {
      await pumpSendPage(tester);
      await pasteAndSubmit(tester, _validAddress);

      // Enter 25000 sat and confirm into Signers (builds a SendPlan).
      await tester.enterText(find.byType(TextField), '25000');
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.done));
      await tester.pumpAndSettle();
      expect(find.text('Sign transaction'), findsOneWidget);
      expect(txState.tryFinishCalls, 1);

      // Return to Recipient -> Edit -> Done with the SAME address unchanged.
      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Confirm recipient'));
      await tester.pumpAndSettle();

      // Amount is preserved in both Rust state and AmountInput, and Done works.
      expect(txState.recipient(recipient: 0)?.amount?.value(), 25000);
      final sameAddrField = tester.widget<TextField>(
        find.descendant(
          of: find.byType(AmountInput),
          matching: find.byType(TextField),
        ),
      );
      expect(sameAddrField.controller?.text, equals('25000'));
      final doneButton = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.done),
          matching: find.byType(IconButton),
        ),
      );
      expect(doneButton.onPressed, isNotNull);

      // Now Edit to a DIFFERENT plain address -> Done resets amount in both
      // Rust state and AmountInput (no stale '25000' beside a dead button).
      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), _otherValidAddress);
      await tester.pump();
      await tester.tap(find.byTooltip('Confirm recipient'));
      await tester.pumpAndSettle();

      expect(
        txState.recipient(recipient: 0)?.address?.toString(),
        _otherValidAddress,
      );
      expect(txState.recipient(recipient: 0)?.amount, isNull);
      final diffAddrField = tester.widget<TextField>(
        find.descendant(
          of: find.byType(AmountInput),
          matching: find.byType(TextField),
        ),
      );
      expect(diffAddrField.controller?.text, isEmpty);
    },
  );

  testWidgets(
    'double-activating Continue or simultaneous Continue and Clear cannot skip Amount or leave a null recipient',
    (tester) async {
      await pumpSendPage(tester);
      await pasteAndSubmit(tester, _validAddress);

      await tester.enterText(find.byType(TextField), '25000');
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.done));
      await tester.pumpAndSettle();
      expect(find.text('Sign transaction'), findsOneWidget);

      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();

      // Invoke Continue twice in the same frame before rebuilding: must stop
      // at Amount and never jump into Signers with a stale plan.
      final continueBtn = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.done),
          matching: find.byType(IconButton),
        ),
      );
      final clearBtn = tester.widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text('Clear'),
          matching: find.bySubtype<ButtonStyleButton>(),
        ),
      );
      continueBtn.onPressed!();
      continueBtn.onPressed!();
      clearBtn.onPressed!();
      await tester.pumpAndSettle();

      expect(find.text('Send Max'), findsOneWidget);
      expect(find.text('Sign transaction'), findsNothing);
      expect(
        txState.recipient(recipient: 0)?.address?.toString(),
        _validAddress,
      );
    },
  );

  testWidgets(
    'dismissing fee picker after valid submit keeps the recipient locked and stays on Recipient',
    (tester) async {
      txState.estimates = null;
      await pumpSendPage(tester, withWalletContext: true);

      await pasteAndSubmit(tester, _validAddress);

      // FeeRatePickerDialog opened because feerate() == null; dismiss it.
      expect(find.text('Feerate'), findsOneWidget);
      Navigator.of(tester.element(find.text('Feerate'))).pop();
      await tester.pumpAndSettle();

      // Still on Recipient, now locked.
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Send Max'), findsNothing);
      expect(find.text(spacedHex(_validAddress, groupSize: 4)), findsOneWidget);
      expect(find.byTooltip('Continue'), findsOneWidget);
    },
  );

  testWidgets(
    'stale async Paste completing after locking does not overwrite the locked recipient',
    (tester) async {
      await pumpSendPage(tester);

      // Start an async Paste that stays pending.
      pendingClipboard = Completer<String?>();
      await tester.tap(find.text('Paste'));
      await tester.pump();

      // Meanwhile user enters and confirms _validAddress.
      await tester.enterText(find.byType(TextField), _validAddress);
      await tester.pump();
      await tester.tap(find.byTooltip('Confirm recipient'));
      await tester.pumpAndSettle();
      expect(find.text('Send Max'), findsOneWidget);

      // Now return to the locked card and resolve the stale clipboard future
      // with a different address.
      await tester.tap(find.text('Recipient'));
      await tester.pumpAndSettle();
      pendingClipboard!.complete(_otherValidAddress);
      await tester.pumpAndSettle();

      expect(
        txState.recipient(recipient: 0)?.address?.toString(),
        _validAddress,
      );
      expect(find.text(spacedHex(_validAddress, groupSize: 4)), findsOneWidget);
    },
  );

  testWidgets('recipient cards expose address semantics and button tooltips', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pumpSendPage(tester);
    expect(find.byTooltip('Confirm recipient'), findsOneWidget);

    await pasteAndSubmit(tester, _validAddress);

    await tester.tap(find.text('Recipient'));
    await tester.pumpAndSettle();

    expect(
      find.bySemanticsLabel('Recipient address $_validAddress'),
      findsOneWidget,
    );
    expect(find.byTooltip('Edit recipient'), findsOneWidget);
    expect(find.byTooltip('Clear recipient'), findsOneWidget);
    expect(find.byTooltip('Continue'), findsOneWidget);
    semantics.dispose();
  });

  for (final size in const [Size(360, 800), Size(390, 844), Size(1280, 800)]) {
    for (final textScale in const [1.0, 1.3, 2.0]) {
      testWidgets(
        'locked and unlocked cards fit without overflow at width ${size.width.toInt()} and text scale $textScale',
        (tester) async {
          await pumpSendPage(tester, size: size, textScale: textScale);
          await pasteAndSubmit(tester, _validAddress);
          expect(tester.takeException(), isNull);

          await tester.tap(find.text('Recipient'));
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          expect(find.text('Edit'), findsOneWidget);
          expect(find.text('Clear'), findsOneWidget);
          expect(find.byTooltip('Continue'), findsOneWidget);

          // Returning to unlocked card via Edit also fits without overflow.
          await tester.tap(find.text('Edit'));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text('Paste'), findsOneWidget);
          expect(find.text('Scan'), findsOneWidget);
          expect(find.byTooltip('Confirm recipient'), findsOneWidget);
        },
      );
    }
  }
}
