import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart' show OutPoint;
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_coins.dart';
import 'package:frostsnap/wallet_send.dart';
import 'package:frostsnap/wallet_send_controllers.dart';
import 'package:google_fonts/google_fonts.dart';

import 'support/coin_fakes.dart';

const _cantCoverFee = 'The selected coins can\'t cover the fee.';

/// Builds the line as the amount step does, and returns what it built.
Future<Widget?> _buildLine(
  WidgetTester tester, {
  required bool isSendMax,
  required Widget? amountErr,
}) async {
  Widget? line;
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) {
            line = sendMaxErrorLine(
              context,
              isSendMax: isSendMax,
              amountErr: amountErr,
            );
            return line ?? const SizedBox.shrink();
          },
        ),
      ),
    ),
  );
  return line;
}

class _Stub {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeChanges extends _Stub implements UnitBcast {
  @override
  Stream<void> watch() => const Stream.empty();
}

class _FakeAccessStructure extends _Stub implements AccessStructure {
  @override
  AccessStructureId accessStructureId() =>
      AccessStructureId(field0: U8Array32(Uint8List(32)));
}

class _FakeSignerSelection extends _Stub implements SignerSelection {
  @override
  int threshold() => 2;
}

class _FakeCoordinator extends _Stub implements Coordinator {
  @override
  SignerSelection signerSelection({required AccessStructure accessStructure}) =>
      _FakeSignerSelection();
}

/// The bridge's send state, with only what the recipient and amount steps read, and the coin
/// choice the picker writes.
class _FakeBuildTxState extends _Stub implements BuildTxState {
  List<OutPoint>? selected;

  @override
  List<AccessStructure> accessStructures() => [_FakeAccessStructure()];

  @override
  void setAccessId({required AccessStructureId accessId}) {}

  @override
  ConfirmationEstimates? confirmationEstimates() =>
      const ConfirmationEstimates(lastRefresh: 0, low: 1, medium: 2, high: 5);

  @override
  UnitBcast changes() => _FakeChanges();

  @override
  int? confirmationBlocksOfFeerate() => 2;

  @override
  double? feerate() => 3.0;

  @override
  void setRecipientWithUri({required int recipient, required String uri}) {}

  @override
  Recipient? recipient({required int recipient}) => null;

  @override
  int? availableAmount({required int recipient}) => 20000;

  @override
  int amount({required int recipient}) =>
      throw const AmountError.unspecifiedAmount();

  @override
  void clearAmount({required int recipient}) {}

  @override
  bool isSendMax({required int recipient}) => false;

  @override
  List<OutPoint>? selectedCoins() => selected;

  @override
  bool selectedCoinsUnavailable() => false;

  @override
  void setSelectedCoins({required List<OutPoint> outpoints}) =>
      selected = outpoints;

  @override
  void useAutomaticCoins() => selected = null;

  @override
  void dispose() {}
}

class _FakeSuperWallet extends _Stub implements SuperWallet {
  _FakeSuperWallet(this.state, this.coins);

  final _FakeBuildTxState state;
  final List<Coin> coins;

  @override
  BuildTxState? buildTx({
    required Coordinator coord,
    required MasterAppkey masterAppkey,
  }) => state;

  @override
  List<Coin> listCoins({required MasterAppkey masterAppkey}) => coins;

  @override
  int height() => 105;

  @override
  String? ownedAddressLabel({
    required MasterAppkey masterAppkey,
    required String addressStr,
  }) => null;
}

const _automaticHint = 'The wallet chooses which coins to spend.';
const _selectedHint = 'This payment spends exactly the selected coins.';

/// The sizes the send page is drawn at: a bottom sheet on a phone, a dialog on a desktop.
const _windows = {
  'on a phone': Size(360, 780),
  'on a desktop': Size(1280, 800),
};

/// Opens the send page the way the wallet does, then enters a recipient to reach the amount
/// step. Returns the send state, which holds the coin choice.
Future<_FakeBuildTxState> _openAmountStep(
  WidgetTester tester,
  Size window,
) async {
  tester.view.physicalSize = window;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.runAsync(
    () => GoogleFonts.pendingFonts([
      GoogleFonts.notoSansMono(),
      GoogleFonts.notoSansTextTheme(),
    ]),
  );
  coord = _FakeCoordinator();
  final state = _FakeBuildTxState();
  final wallet = _FakeSuperWallet(state, [
    fakeCoin('a', value: 12000),
    fakeCoin('b', value: 8000),
  ]);

  await tester.pumpWidget(
    SettingsContext(
      settings: FakeSettings(),
      child: MaterialApp(
        theme: ThemeData(textTheme: GoogleFonts.notoSansTextTheme()),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showBottomSheetOrDialog(
                context,
                title: const Text('Send'),
                builder: (context, scrollController) => WalletSendPage(
                  scrollController: scrollController,
                  superWallet: wallet,
                  masterAppkey: MasterAppkey(field0: U8Array65(Uint8List(65))),
                  txStream: const Stream.empty(),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();

  await tester.enterText(
    find.byType(AddressInput),
    'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
  );
  await tester.tap(find.byIcon(Icons.done));
  await tester.pumpAndSettle();
  return state;
}

/// The Coins row, found the way a screen reader finds it.
Finder get _coinsRow => find.bySemanticsLabel('Coins');

/// Whether keyboard focus is on `finder` or inside it.
bool _hasFocus(WidgetTester tester, Finder finder) {
  final focused = FocusManager.instance.primaryFocus?.context;
  if (focused is! Element) return false;
  final target = tester.element(finder);
  var inside = focused == target;
  focused.visitAncestorElements((element) {
    inside = inside || element == target;
    return !inside;
  });
  return inside;
}

TextStyle? _styleOf(WidgetTester tester, Finder text) => tester
    .widget<RichText>(
      find.descendant(of: text, matching: find.byType(RichText)),
    )
    .text
    .style;

void main() {
  setUpAll(() {
    // The fonts the app ships, from its own assets, so widths are the ones a phone lays out.
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  group('the Coins row on the amount step', () {
    for (final MapEntry(key: where, value: window) in _windows.entries) {
      testWidgets('is a button named Coins that opens the picker $where', (
        tester,
      ) async {
        await _openAmountStep(tester, window);

        expect(_coinsRow, findsOneWidget);
        expect(
          tester.getSemantics(_coinsRow),
          containsSemantics(
            label: 'Coins',
            value: 'Automatic',
            hint: _automaticHint,
            isButton: true,
            hasTapAction: true,
          ),
        );
        expect(find.text(_automaticHint), findsOneWidget);

        await tester.tap(_coinsRow);
        await tester.pumpAndSettle();
        expect(find.byType(CoinPicker), findsOneWidget);
        expect(find.text('Choose coins'), findsOneWidget);
      });

      testWidgets('shows the choice the picker returns $where', (tester) async {
        final state = await _openAmountStep(tester, window);

        await tester.tap(_coinsRow);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Receive #0').first);
        await tester.pump();
        await tester.tap(find.text('Use 1 coin'));
        await tester.pumpAndSettle();

        expect(state.selected?.map((op) => op.toString()), ['a']);
        expect(
          tester.getSemantics(_coinsRow),
          containsSemantics(
            label: 'Coins',
            value: '1 selected',
            hint: _selectedHint,
          ),
        );
        expect(find.text(_selectedHint), findsOneWidget);

        // This time the way a screen reader opens it, through the node's tap action.
        tester.semantics.tap(find.semantics.byLabel('Coins'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Automatic'));
        await tester.pumpAndSettle();

        expect(state.selected, isNull);
        expect(
          tester.getSemantics(_coinsRow),
          containsSemantics(label: 'Coins', value: 'Automatic'),
        );
      });

      testWidgets('is reached with Tab and opened with Enter $where', (
        tester,
      ) async {
        await _openAmountStep(tester, window);

        for (var i = 0; i < 10 && !_hasFocus(tester, _coinsRow); i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
        }
        expect(_hasFocus(tester, _coinsRow), isTrue);
        expect(
          tester.getSemantics(_coinsRow),
          containsSemantics(label: 'Coins', isFocused: true),
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.byType(CoinPicker), findsOneWidget);
      });
    }
  });

  group('the line under the Coins row', () {
    testWidgets('under send max, says why ✓ is disabled, as the field would', (
      tester,
    ) async {
      await _buildLine(
        tester,
        isSendMax: true,
        amountErr: const Text(_cantCoverFee),
      );

      final text = find.text(_cantCoverFee);
      expect(text, findsOneWidget);
      final theme = Theme.of(tester.element(text));
      final style = _styleOf(tester, text);
      expect(style?.color, theme.colorScheme.error);
      expect(style?.fontSize, theme.textTheme.bodySmall?.fontSize);
    });

    testWidgets('under send max, carries an error of any cause', (
      tester,
    ) async {
      await _buildLine(
        tester,
        isSendMax: true,
        amountErr: Row(
          mainAxisSize: MainAxisSize.min,
          children: const [Text('Minimum amount is '), Text('546 sat')],
        ),
      );

      expect(find.text('Minimum amount is '), findsOneWidget);
      expect(find.text('546 sat'), findsOneWidget);
    });

    testWidgets('without send max, is not there: the amount field says it', (
      tester,
    ) async {
      final line = await _buildLine(
        tester,
        isSendMax: false,
        amountErr: const Text(_cantCoverFee),
      );

      expect(line, isNull);
    });

    testWidgets('under send max with nothing wrong, is not there', (
      tester,
    ) async {
      final line = await _buildLine(tester, isSendMax: true, amountErr: null);

      expect(line, isNull);
    });
  });

  group('the signers step', () {
    test('goes back when a chosen coin went, though the amount still holds', () {
      // Two coins chosen and one spent: the amount counts only the one left, so it is still
      // valid, while the plan on screen spends the coin that went.
      expect(
        signersStepMustGoBack(amountValid: true, selectedCoinsGone: true),
        isTrue,
      );
    });

    test('goes back when the amount is no longer valid', () {
      expect(
        signersStepMustGoBack(amountValid: false, selectedCoinsGone: false),
        isTrue,
      );
    });

    test('stays while the amount holds and every chosen coin is there', () {
      expect(
        signersStepMustGoBack(amountValid: true, selectedCoinsGone: false),
        isFalse,
      );
    });
  });
}
