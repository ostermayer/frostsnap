import 'dart:async';
import 'dart:typed_data';

import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart'
    show Address, BitcoinNetwork, OutPoint;
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/send.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/src/rust/lib.dart';

/// The address the fake send form takes as valid. Anything else is refused,
/// the way the wallet refuses a typo, except [fakeOtherAddress] and
/// [fakeOwnedAddress], and `bitcoin:` links to any of the three.
const fakeSendAddress = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';
const fakeOtherAddress = 'bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq';

/// One of the fake wallet's own addresses.
const fakeOwnedAddress =
    'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr';

/// The address and amount in sats that `text` names, or null for neither.
(String, int?)? _parse(String text) {
  final trimmed = text.trim();
  final uri = RegExp(
    r'^bitcoin:(\w+)(\?amount=([0-9.]+))?$',
  ).firstMatch(trimmed);
  final address = uri?.group(1) ?? trimmed;
  if (![
    fakeSendAddress,
    fakeOtherAddress,
    fakeOwnedAddress,
  ].contains(address)) {
    return null;
  }
  final btc = uri?.group(3);
  return (address, btc == null ? null : (double.parse(btc) * 1e8).round());
}

class _FakeChanges implements UnitBcast {
  final Stream<void> changed;

  _FakeChanges(this.changed);

  @override
  Stream<void> watch() => changed;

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

/// A plan paying [pays] for a 200 sat fee, with change, from [inputs] coins.
class FakeSendPlan implements SendPlan {
  final int pays;
  final int inputs;

  FakeSendPlan(this.pays, {this.inputs = 1});

  @override
  int fee() => 200;

  @override
  int? changeValue() => 5000;

  @override
  int inputCount() => inputs;

  @override
  int inputTotal() => pays + 200 + 5000;

  @override
  int? recipientValue({required int index}) => index == 0 ? pays : null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The Rust send form for one payment, with [available] sats to send and
/// [fakeSendAddress] the one address it takes.
class FakeSendForm implements BuildTxState {
  final int available;
  String? address;
  int? typed;
  bool sendMax = false;
  List<OutPoint>? coins;
  var disposed = false;

  /// How many coins a plan spends. A test raises it to stand for a wallet
  /// update the form has yet to hear about.
  int inputs = 1;

  /// Like the bridge's, an edit announces itself, which rebuilds the form.
  final _changed = StreamController<void>.broadcast();

  FakeSendForm({this.available = 20000});

  void _announce() => _changed.add(null);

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
  double? feerate() => 2.0;

  @override
  int? setAddressText({required int recipient, required String text}) {
    final parsed = _parse(text);
    final address = parsed?.$1;
    if (address != this.address) {
      this.address = address;
      _announce();
    }
    if (parsed == null) throw 'Invalid address';
    return parsed.$2;
  }

  @override
  int? availableAmount({required int recipient, required int maxInputs}) =>
      available;

  @override
  int? availableAmountIgnoringNonces({required int recipient}) => available;

  @override
  int? availableAmountIfUnfrozen({required int recipient}) => available;

  @override
  int amount({required int recipient, required int maxInputs}) {
    final amount = sendMax ? available : typed;
    if (amount == null) throw const AmountError.unspecifiedAmount();
    if (amount > available) {
      throw AmountError.targetExceedsAvailable(
        target: amount,
        available: available,
      );
    }
    if (address == null) throw const AmountError.unspecifiedAddress();
    // As the wallet does for a P2WPKH address. Planning here doesn't check,
    // so a test can tell the form's own check apart.
    if (amount < 294) throw const AmountError.amountBelowDust(minNonDust: 294);
    return amount;
  }

  @override
  void setAmount({required int recipient, required int amount}) {
    typed = amount;
    sendMax = false;
    _announce();
  }

  @override
  void clearAmount({required int recipient}) {
    typed = null;
    _announce();
  }

  /// How many recipients the form holds. The fake pays the first alone.
  var recipients = 0;

  @override
  int addRecipient() {
    _announce();
    return recipients++;
  }

  @override
  bool isSendMax({required int recipient}) => sendMax;

  @override
  Recipient? recipient({required int recipient}) => Recipient.raw(
    address: switch (address) {
      final address? => Address.fromString(
        s: address,
        network: BitcoinNetwork.bitcoin,
      ),
      null => null,
    },
    amount: sendMax
        ? const AmountType.sendMax()
        : switch (typed) {
            final typed? => AmountType.value(typed),
            null => null,
          },
  );

  @override
  bool toggleSendMax({required int recipient, int? fallbackAmount}) {
    final was = sendMax;
    sendMax = !sendMax;
    if (was) typed = fallbackAmount;
    _announce();
    return was;
  }

  @override
  List<OutPoint>? selectedCoins() => coins;

  @override
  void setSelectedCoins({required List<OutPoint> outpoints}) {
    coins = outpoints;
    _announce();
  }

  @override
  bool selectedCoinsUnavailable() => false;

  @override
  SendPlan tryFinish({required int maxInputs}) {
    final amount = sendMax ? available : typed;
    if (address == null || amount == null) {
      throw TryFinishTxError.incompleteRecipientValues;
    }
    if (amount > available) throw TryFinishTxError.insufficientBalance;
    return FakeSendPlan(amount, inputs: inputs);
  }

  @override
  void dispose() => disposed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// One device, already selected unless [remaining] says otherwise, with
/// nonces for [noncesHeld] inputs. A plan of more deselects it, as the
/// bridge's selection does.
class FakeSignerSelection implements SignerSelection {
  int remainingDevices;
  int noncesHeld = 100;

  /// Each input count the form asked the devices to hold nonces for.
  final nonceRequests = <int>[];

  final _changed = StreamController<void>.broadcast();

  FakeSignerSelection({int remaining = 0}) : remainingDevices = remaining;

  @override
  int threshold() => 1;

  @override
  int remaining() => remainingDevices;

  @override
  int maxSignableInputs() => 100;

  @override
  void requireNonces({required int nonces}) {
    nonceRequests.add(nonces);
    if (nonces > noncesHeld) remainingDevices = 1;
    // As the bridge's selection does, every requirement announces a change.
    _changed.add(null);
  }

  @override
  List<SignerRow> rows() => const [];

  @override
  List<DeviceId> selected() => const [];

  @override
  UnitBcast changes() => _FakeChanges(_changed.stream);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
