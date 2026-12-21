import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/broadcast.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/send.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/src/rust/frb_generated.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/wallet_send.dart';
import 'package:frostsnap/wallet_send_controllers.dart';

const ourAddress =
    'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr';

/// What the wallet says about an address of ours that has been paid.
const reuseRefusal =
    "This address already received bitcoin, so Frostsnap won't pay it again. "
    "Ask for a new address.";

class _FakeApi implements RustLibApi {
  /// The tests type whole satoshis; past what an int holds is too large.
  @override
  int crateApiTransactionParseAmount({
    required String text,
    required AmountDenomination denomination,
  }) => int.tryParse(text) ?? (throw ParseAmountError.tooLarge);

  @override
  bool crateApiTransactionAmountTypeIsSendMax({required AmountType that}) =>
      that is AmountType_SendMax;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeOpaqueBroadcast implements Broadcast {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUnitBcast extends UnitBcast {
  _FakeUnitBcast([this.events = const Stream.empty()])
    : super(field0: _FakeOpaqueBroadcast());

  final Stream<void> events;

  @override
  Stream<void> watch() => events;
}

class _FakeSelection implements SignerSelection {
  @override
  UnitBcast changes() => _FakeUnitBcast();

  @override
  int maxSignableInputs() => 10;

  @override
  int threshold() => 1;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAccessStructure implements AccessStructure {
  @override
  AccessStructureId accessStructureId() =>
      AccessStructureId(field0: U8Array32(Uint8List(32)));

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

class _FakeAddress implements Address {
  _FakeAddress(this.text);
  final String text;

  @override
  String toString() => text;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSettings implements Settings {
  @override
  Stream<DeveloperSettings> subDeveloperSettings() => const Stream.empty();

  @override
  Stream<ElectrumSettings> subElectrumSettings() => const Stream.empty();

  @override
  Stream<DisplaySettings> subDisplaySettings() => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The send form, refusing what the wallet refuses: an address of ours in [paid]. Like the
/// Rust form, setting a recipient replaces the amount with its payment request's, or none.
///
/// This tests the page's wiring only. Whether an address is refused is the Rust guard's call,
/// tested in `frostsnap_coordinator`'s send tests.
class _FakeBuildTxState implements BuildTxState {
  final paid = <String>{};
  Address? _address;
  int? _amount;
  final _changed = StreamController<void>.broadcast();

  @override
  List<AccessStructure> accessStructures() => [_FakeAccessStructure()];

  @override
  void setAccessId({required AccessStructureId accessId}) {}

  @override
  ConfirmationEstimates? confirmationEstimates() =>
      const ConfirmationEstimates(lastRefresh: 0, low: 1, medium: 2, high: 3);

  @override
  UnitBcast changes() => _FakeUnitBcast(_changed.stream);

  @override
  int? confirmationBlocksOfFeerate() => 2;

  @override
  double? feerate() => 2;

  @override
  int? availableAmount({required int recipient, required int maxInputs}) =>
      100000;

  @override
  int? availableAmountIgnoringNonces({required int recipient}) => 100000;

  @override
  int amount({required int recipient, required int maxInputs}) =>
      _amount ?? (throw const AmountError.unspecifiedAmount());

  @override
  bool isSendMax({required int recipient}) => false;

  @override
  Recipient? recipient({required int recipient}) => _address == null
      ? null
      : Recipient.raw(
          address: _address,
          amount: _amount == null ? null : AmountType.value(_amount!),
        );

  @override
  void setRecipientWithUri({required int recipient, required String uri}) {
    final request = Uri.parse(uri.trim());
    final address = request.path;
    if (paid.contains(address)) throw reuseRefusal;
    _address = _FakeAddress(address);
    final btc = request.queryParameters['amount'];
    _amount = btc == null ? null : (double.parse(btc) * 100000000).round();
    _changed.add(null);
  }

  @override
  SendPlan tryFinish({required int maxInputs}) {
    if (paid.contains(_address?.toString())) throw TryFinishTxError.usedAddress;
    throw TryFinishTxError.insufficientBalance;
  }

  @override
  void setAmount({required int recipient, required int amount}) {
    _amount = amount;
    _changed.add(null);
  }

  @override
  void clearAmount({required int recipient}) {
    _amount = null;
    _changed.add(null);
  }

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSuperWallet implements SuperWallet {
  final state = _FakeBuildTxState();

  @override
  BuildTxState? buildTx({
    required Coordinator coord,
    required MasterAppkey masterAppkey,
  }) => state;

  @override
  String? ownedAddressLabel({
    required MasterAppkey masterAppkey,
    required String addressStr,
  }) => addressStr.trim() == ourAddress ? 'Receive #3' : null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget sendPage(_FakeSuperWallet superWallet) => MaterialApp(
  home: Scaffold(
    body: SettingsContext(
      settings: _FakeSettings(),
      child: WalletSendPage(
        superWallet: superWallet,
        masterAppkey: MasterAppkey(field0: U8Array65(Uint8List(65))),
      ),
    ),
  ),
);

Future<void> submitRecipient(WidgetTester tester, String text) async {
  await tester.enterText(find.byType(TextField), text);
  await tester.tap(find.byIcon(Icons.done));
  await tester.pumpAndSettle();
}

final onRecipientStep = find.widgetWithText(TextField, 'Recipient');
final amountField = find.descendant(
  of: find.byType(AmountInput),
  matching: find.byType(TextField),
);
const otherAddress = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';

Future<void> enterAmount(WidgetTester tester, String text) async {
  await tester.enterText(amountField, text);
  await tester.pump();
}

/// Pay [ourAddress] 10,000 sats, and have it paid by someone else before confirming.
Future<void> sendToAddressPaidMeanwhile(
  WidgetTester tester,
  _FakeSuperWallet superWallet,
) async {
  await submitRecipient(tester, ourAddress);
  await enterAmount(tester, '10000');
  superWallet.state.paid.add(ourAddress);
  await tester.tap(find.byIcon(Icons.done));
  await tester.pumpAndSettle();
}

Future<void> replaceRecipient(WidgetTester tester, String text) async {
  await tester.enterText(onRecipientStep, text);
  // Editing clears the refusal, which re-enables the button on the next frame.
  await tester.pump();
  await tester.tap(find.byIcon(Icons.done).hitTestable());
  await tester.pumpAndSettle();
}

String shownAmount(WidgetTester tester) =>
    tester.widget<TextField>(amountField).controller!.text;

void main() {
  setUpAll(() {
    RustLib.initMock(api: _FakeApi());
    coord = _FakeCoordinator();
  });

  testWidgets('an address of ours that was paid is refused at the recipient', (
    tester,
  ) async {
    final superWallet = _FakeSuperWallet();
    superWallet.state.paid.add(ourAddress);
    await tester.pumpWidget(sendPage(superWallet));

    await submitRecipient(tester, ourAddress);

    expect(find.text(reuseRefusal), findsOneWidget);
    expect(onRecipientStep, findsOneWidget);
    expect(find.text('Amount'), findsNothing);
  });

  testWidgets('a payment to the recipient after it was entered sends the user '
      'back to it with the reason', (tester) async {
    final superWallet = _FakeSuperWallet();
    await tester.pumpWidget(sendPage(superWallet));
    await sendToAddressPaidMeanwhile(tester, superWallet);

    expect(onRecipientStep, findsOneWidget);
    expect(find.text(reuseRefusal), findsOneWidget);
  });

  testWidgets('a new recipient without an amount clears the amount shown', (
    tester,
  ) async {
    final superWallet = _FakeSuperWallet();
    await tester.pumpWidget(sendPage(superWallet));
    await sendToAddressPaidMeanwhile(tester, superWallet);

    await replaceRecipient(tester, otherAddress);

    expect(shownAmount(tester), '');
  });

  testWidgets('a new payment request shows its own amount', (tester) async {
    final superWallet = _FakeSuperWallet();
    await tester.pumpWidget(sendPage(superWallet));
    await sendToAddressPaidMeanwhile(tester, superWallet);

    await replaceRecipient(tester, 'bitcoin:$otherAddress?amount=0.0002');

    expect(shownAmount(tester), '20000');
  });

  testWidgets('a new payment request for the same amount replaces an amount '
      'typed too large', (tester) async {
    final superWallet = _FakeSuperWallet();
    await tester.pumpWidget(sendPage(superWallet));
    final request = 'bitcoin:$otherAddress?amount=0.0001';
    await submitRecipient(tester, request);
    const tooLarge = '99999999999999999999';
    await enterAmount(tester, tooLarge);
    expect(shownAmount(tester), tooLarge);
    expect(find.text('Amount is too large.'), findsOneWidget);

    await tester.tap(find.text('Recipient'));
    await tester.pumpAndSettle();
    await replaceRecipient(tester, request);

    expect(shownAmount(tester), '10000');
  });
}
