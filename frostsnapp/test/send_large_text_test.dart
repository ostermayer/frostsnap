import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart' show Address;
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/send.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_send.dart';
import 'package:frostsnap/wallet_send_controllers.dart';

import 'support/large_text.dart';

const _recipient = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';

class _Stub {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeChanges extends _Stub implements UnitBcast {
  _FakeChanges([this.changed = const Stream.empty()]);

  final Stream<void> changed;

  @override
  Stream<void> watch() => changed;
}

class _FakeAccessStructure extends _Stub implements AccessStructure {
  @override
  AccessStructureId accessStructureId() =>
      AccessStructureId(field0: U8Array32(Uint8List(32)));
}

class _FakeSelection extends _Stub implements SignerSelection {
  @override
  int threshold() => 1;

  @override
  int remaining() => 0;

  @override
  int maxSignableInputs() => 100;

  @override
  void requireNonces({required int nonces}) {}

  @override
  List<SignerRow> rows() => const [];

  @override
  UnitBcast changes() => _FakeChanges();
}

class _FakeCoordinator extends _Stub implements Coordinator {
  @override
  SignerSelection signerSelection({required AccessStructure accessStructure}) =>
      _FakeSelection();
}

class _FakeAddress extends _Stub implements Address {
  @override
  String toString() => _recipient;
}

/// A send of the whole balance, which reaches the signers step without typing an amount.
class _FakeBuildTxState extends _Stub implements BuildTxState {
  static const available = 1234567;

  bool sendMax = false;

  final _changed = StreamController<void>.broadcast();

  @override
  List<AccessStructure> accessStructures() => [_FakeAccessStructure()];

  @override
  void setAccessId({required AccessStructureId accessId}) {}

  @override
  ConfirmationEstimates? confirmationEstimates() =>
      const ConfirmationEstimates(lastRefresh: 0, low: 1, medium: 2, high: 5);

  @override
  UnitBcast changes() => _FakeChanges(_changed.stream);

  @override
  int? confirmationBlocksOfFeerate() => 2;

  @override
  double? feerate() => 3.0;

  @override
  void setRecipientWithUri({required int recipient, required String uri}) {}

  @override
  Recipient? recipient({required int recipient}) =>
      Recipient.raw(address: _FakeAddress());

  @override
  int? availableAmount({required int recipient, required int maxInputs}) =>
      available;

  @override
  int? availableAmountIgnoringNonces({required int recipient}) => available;

  @override
  int amount({required int recipient, required int maxInputs}) {
    if (!sendMax) throw const AmountError.unspecifiedAmount();
    return available;
  }

  @override
  void clearAmount({required int recipient}) {}

  @override
  bool isSendMax({required int recipient}) => sendMax;

  @override
  bool toggleSendMax({required int recipient, int? fallbackAmount}) {
    sendMax = !sendMax;
    _changed.add(null);
    return !sendMax;
  }

  @override
  SendPlan tryFinish({required int maxInputs}) => _FakePlan();

  @override
  void dispose() {}
}

class _FakePlan extends _Stub implements SendPlan {
  @override
  int inputCount() => 2;

  @override
  int? recipientValue({required int index}) => 1234167;

  @override
  int fee() => 400;
}

class _FakeSuperWallet extends _Stub implements SuperWallet {
  @override
  BuildTxState? buildTx({
    required Coordinator coord,
    required MasterAppkey masterAppkey,
  }) => _FakeBuildTxState();

  @override
  String? ownedAddressLabel({
    required MasterAppkey masterAppkey,
    required String addressStr,
  }) => null;
}

/// Opens the send page the way the wallet does and goes on to the signers step, where the
/// recipient, amount and fee rows sum up the send.
Future<void> _openSignersStep(WidgetTester tester) async {
  coord = _FakeCoordinator();
  await tester.pumpWidget(
    SettingsContext(
      settings: StillSettings(),
      child: MaterialApp(
        theme: appTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showBottomSheetOrDialog(
                context,
                title: const Text('Send'),
                builder: (context, scrollController) => WalletSendPage(
                  scrollController: scrollController,
                  superWallet: _FakeSuperWallet(),
                  masterAppkey: MasterAppkey(field0: U8Array65(Uint8List(65))),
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

  await tester.enterText(find.byType(AddressInput), _recipient);
  await tester.tap(find.byIcon(Icons.done));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Send Max'));
  await tester.pumpAndSettle();
  await tester.tap(find.byIcon(Icons.done));
  // Moving on to a step scrolls the page to the top after a pause.
  await tester.pump(const Duration(seconds: 1));
  await tester.pumpAndSettle();
}

/// The narrowest window whose amount step fits its Send Max row at normal text size.
const _narrowestAmountStep = 360.0;

/// The rows that sum up the send, each a label and the amount beside it.
const _rows = {'Amount': '0.01 234 167', 'Fee': '0.00 000 400'};

void main() {
  for (final width in [...phoneWidths, 412.0, 600.0, 1280.0]) {
    for (final textScale in [1.0, ...largeTextScales]) {
      testWidgets(
        'the send summary shows whole at ${width.round()} px and ${textScale}x text',
        (tester) async {
          // The steps before the signers step have narrow-phone and large-text problems of
          // their own, so the page gets there at normal size and then takes on the size
          // under test.
          setScreen(tester, width: math.max(width, _narrowestAmountStep));
          await loadAppFonts(tester);
          await _openSignersStep(tester);
          tester.view.physicalSize = Size(width, 800);
          tester.platformDispatcher.textScaleFactorTestValue = textScale;
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull, reason: 'nothing overflows');
          expect(find.text('Select Signers'), findsOneWidget);
          for (final MapEntry(key: label, value: amount) in _rows.entries) {
            final row = find
                .ancestor(
                  of: paragraphOf(label),
                  matching: find.byType(ListTile),
                )
                .first;
            if (textScale == 1 && width >= 412) {
              expectBeside(tester, paragraphOf(label), amountOf(amount));
            }
            expectWholeText(
              tester,
              paragraphOf(label),
              within: row,
              wholeWords: wordsFitAt(textScale),
              textScale: textScale,
            );
            expectWholeText(
              tester,
              amountOf(amount),
              within: row,
              wholeWords: wordsFitAt(textScale),
              textScale: textScale,
            );
          }
          for (final (label, chip) in [
            ('Amount', 'Max'),
            ('Fee', '3.0 sat/vB'),
          ]) {
            final row = find
                .ancestor(
                  of: paragraphOf(label),
                  matching: find.byType(ListTile),
                )
                .first;
            expectWholeText(
              tester,
              find.descendant(of: row, matching: paragraphOf(chip)),
              within: row,
              wholeWords: wordsFitAt(textScale),
              textScale: textScale,
            );
          }
          if (textScale == 1 && width >= 412) {
            expectSameRightEdge(tester, [
              for (final amount in _rows.values) amountOf(amount),
            ]);
          }
        },
      );
    }
  }
}
