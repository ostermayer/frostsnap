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

const ourAddress =
    'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr';

/// What the wallet says about an address of ours that has been paid.
const reuseRefusal =
    "This address already received bitcoin, so Frostsnap won't pay it again. "
    "Ask for a new address.";

class _FakeApi implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeOpaqueBroadcast implements Broadcast {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUnitBcast extends UnitBcast {
  _FakeUnitBcast() : super(field0: _FakeOpaqueBroadcast());

  @override
  Stream<void> watch() => const Stream.empty();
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

/// The send form, refusing what the wallet refuses: an address of ours in [paid].
class _FakeBuildTxState implements BuildTxState {
  final paid = <String>{};
  Recipient? _recipient;

  @override
  List<AccessStructure> accessStructures() => [_FakeAccessStructure()];

  @override
  void setAccessId({required AccessStructureId accessId}) {}

  @override
  ConfirmationEstimates? confirmationEstimates() =>
      const ConfirmationEstimates(lastRefresh: 0, low: 1, medium: 2, high: 3);

  @override
  UnitBcast changes() => _FakeUnitBcast();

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
  int amount({required int recipient, required int maxInputs}) => 10000;

  @override
  bool isSendMax({required int recipient}) => false;

  @override
  Recipient? recipient({required int recipient}) => _recipient;

  @override
  void setRecipientWithUri({required int recipient, required String uri}) {
    if (paid.contains(uri.trim())) throw reuseRefusal;
    _recipient = Recipient.raw(address: _FakeAddress(uri.trim()));
  }

  @override
  SendPlan tryFinish({required int maxInputs}) {
    final address = _recipient?.address?.toString();
    if (paid.contains(address)) throw TryFinishTxError.usedAddress;
    throw TryFinishTxError.insufficientBalance;
  }

  @override
  void setAmount({required int recipient, required int amount}) {}

  @override
  void clearAmount({required int recipient}) {}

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
    await submitRecipient(tester, ourAddress);
    expect(onRecipientStep, findsNothing);
    expect(find.text('Amount'), findsOneWidget);

    superWallet.state.paid.add(ourAddress);
    await tester.tap(find.byIcon(Icons.done));
    await tester.pumpAndSettle();

    expect(onRecipientStep, findsOneWidget);
    expect(find.text(reuseRefusal), findsOneWidget);
  });
}
