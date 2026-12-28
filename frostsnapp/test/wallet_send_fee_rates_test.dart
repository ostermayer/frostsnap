import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_send.dart';

import 'support/fee_fakes.dart';
import 'support/server_fakes.dart';

class _FakeAccessStructure implements AccessStructure {
  @override
  AccessStructureId accessStructureId() =>
      AccessStructureId(field0: U8Array32(Uint8List(32)));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSelection implements SignerSelection {
  @override
  int maxSignableInputs() => 1;

  @override
  int threshold() => 1;

  @override
  int remaining() => 1;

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

class _FakeWallet implements SuperWallet {
  @override
  String? ownedAddressLabel({
    required MasterAppkey masterAppkey,
    required String addressStr,
  }) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The form as it is before anything is entered.
class _FakeForm extends FakeBuildTxState {
  @override
  List<AccessStructure> accessStructures() => [_FakeAccessStructure()];

  @override
  bool isSendMax({required int recipient}) => false;

  @override
  int amount({required int recipient, required int maxInputs}) =>
      throw const AmountError.unspecifiedAmount();

  /// Nothing is set yet, and nobody asks for what is.
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _SendPage extends WalletSendPage {
  final BuildTxState form;

  const _SendPage({
    required this.form,
    required super.superWallet,
    required super.masterAppkey,
  });

  @override
  BuildTxState buildTx() => form;
}

class _FakeAppkey implements MasterAppkey {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  /// The page hears of every step of the keyboard's way up.
  testWidgets('asks once for fee rates, also while the keyboard moves', (
    tester,
  ) async {
    coord = _FakeCoordinator();
    final form = _FakeForm();
    await pumpPage(tester, FakeSettings(publicServer), const SizedBox());
    showBottomSheetOrDialog(
      tester.element(find.byType(SizedBox).last),
      builder: (context, scrollController) => _SendPage(
        form: form,
        superWallet: _FakeWallet(),
        masterAppkey: _FakeAppkey(),
      ),
    );
    await settle(tester);
    expect(form.requests, hasLength(1));
    form.requests.last.completeError('no');
    await settle(tester);
    for (final height in [100.0, 200.0, 300.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: height);
      await settle(tester);
    }
    expect(find.text('Recipient'), findsOneWidget);
    expect(form.requests, hasLength(1));
  });
}
