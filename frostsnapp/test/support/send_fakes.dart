import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart'
    show Address, BitcoinNetwork, OutPoint;
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/payments_table.dart';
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

/// A plan paying what [pays] says, in the plan's order, for a 200 sat fee,
/// with change, from [inputs] coins. As in the wallet, the plan pays send
/// max last, and [places] finds each form recipient's place in [pays].
class FakeSendPlan implements SendPlan {
  final List<int> pays;
  final List<int> places;
  final int inputs;

  FakeSendPlan(this.pays, {List<int>? places, this.inputs = 1})
    : places = places ?? [for (var i = 0; i < pays.length; i++) i];

  @override
  int fee() => 200;

  @override
  int? changeValue() => 5000;

  @override
  int inputCount() => inputs;

  @override
  int inputTotal() => pays.fold(0, (a, b) => a + b) + 200 + 5000;

  @override
  int? recipientValue({required int index}) =>
      index < places.length ? pays[places[index]] : null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// One recipient of the fake form.
class FakeRow {
  String? address;
  int? typed;
  bool sendMax = false;
}

/// The Rust send form, with [available] sats to send across its recipients
/// and the fake addresses above the only ones it takes.
class FakeSendForm implements BuildTxState {
  final int available;
  final rows = <FakeRow>[];
  List<OutPoint>? coins;
  var disposed = false;

  /// How many coins a plan spends. A test raises it to stand for a wallet
  /// update the form has yet to hear about.
  int inputs = 1;

  /// Like the bridge's, an edit announces itself, which rebuilds the form.
  final _changed = StreamController<void>.broadcast();

  /// Holds back [changes] events until flushed, simulating the async native
  /// stream arriving after the synchronous frame from [PaymentDrafts].
  bool deferChanges = false;
  var _pendingChanges = false;

  FakeSendForm({this.available = 20000});

  void _announce() {
    if (deferChanges) {
      _pendingChanges = true;
    } else {
      _changed.add(null);
    }
  }

  void flushChanges() {
    if (!_pendingChanges) return;
    _pendingChanges = false;
    _changed.add(null);
  }

  FakeRow _row(int recipient) {
    while (rows.length <= recipient) {
      rows.add(FakeRow());
    }
    return rows[recipient];
  }

  /// Recipient `recipient` as the wallet reads it: there, or nothing. Only
  /// writes make a recipient, as in the wallet.
  FakeRow? _at(int recipient) =>
      recipient < rows.length ? rows[recipient] : null;

  // The first recipient, as tests of one payment read it.
  String? get address => _at(0)?.address;
  int? get typed => _at(0)?.typed;
  set typed(int? typed) => _row(0).typed = typed;
  bool get sendMax => _at(0)?.sendMax ?? false;
  int get recipients => rows.length;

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
    final row = _row(recipient);
    if (parsed?.$1 != row.address) {
      row.address = parsed?.$1;
      _announce();
    }
    if (parsed == null) throw 'Invalid address';
    return parsed.$2;
  }

  /// What the others' fixed amounts leave for `recipient`, as the wallet
  /// works it out.
  int _left(int recipient) {
    var others = 0;
    for (var i = 0; i < rows.length; i++) {
      if (i != recipient && !rows[i].sendMax) others += rows[i].typed ?? 0;
    }
    return available - others < 0 ? 0 : available - others;
  }

  @override
  int? availableAmount({required int recipient, required int maxInputs}) =>
      _left(recipient);

  @override
  int? availableAmountIgnoringNonces({required int recipient}) =>
      _left(recipient);

  @override
  int? availableAmountIfUnfrozen({required int recipient}) => _left(recipient);

  @override
  int amount({required int recipient, required int maxInputs}) {
    final row = _at(recipient) ?? FakeRow();
    final left = _left(recipient);
    final amount = row.sendMax ? left : row.typed;
    if (amount == null) throw const AmountError.unspecifiedAmount();
    if (amount > left) {
      throw AmountError.targetExceedsAvailable(target: amount, available: left);
    }
    if (row.address == null) throw const AmountError.unspecifiedAddress();
    // As the wallet does for a P2WPKH address. Planning here doesn't check,
    // so a test can tell the form's own check apart.
    if (amount < 294) throw const AmountError.amountBelowDust(minNonDust: 294);
    return amount;
  }

  @override
  void setAmount({required int recipient, required int amount}) {
    _row(recipient)
      ..typed = amount
      ..sendMax = false;
    _announce();
  }

  @override
  void clearAmount({required int recipient}) {
    _row(recipient).typed = null;
    _announce();
  }

  @override
  int addRecipient() {
    rows.add(FakeRow());
    _announce();
    return rows.length - 1;
  }

  @override
  bool removeRecipient({required int recipient}) {
    rows.removeAt(recipient);
    _announce();
    return true;
  }

  @override
  int? addressPaidBefore({required int recipient}) {
    final address = _at(recipient)?.address;
    if (address == null) return null;
    final first = rows.indexWhere((row) => row.address == address);
    return first < recipient ? first : null;
  }

  @override
  bool isSendMax({required int recipient}) => _at(recipient)?.sendMax ?? false;

  @override
  Recipient? recipient({required int recipient}) {
    final row = _at(recipient);
    if (row == null) return null;
    return Recipient.raw(
      address: switch (row.address) {
        final address? => Address.fromString(
          s: address,
          network: BitcoinNetwork.bitcoin,
        ),
        null => null,
      },
      amount: row.sendMax
          ? const AmountType.sendMax()
          : switch (row.typed) {
              final typed? => AmountType.value(typed),
              null => null,
            },
    );
  }

  /// Send Max moves rather than spreads, as in the wallet, and the
  /// recipient it leaves has no amount.
  @override
  bool toggleSendMax({required int recipient, int? fallbackAmount}) {
    final row = _row(recipient);
    final was = row.sendMax;
    if (was) {
      row
        ..sendMax = false
        ..typed = fallbackAmount;
    } else {
      for (final other in rows) {
        if (other.sendMax) {
          other
            ..sendMax = false
            ..typed = null;
        }
      }
      row.sendMax = true;
    }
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
    final fixed = <int>[];
    int? max;
    final places = <int>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final amount = row.sendMax ? _left(i) : row.typed;
      if (row.address == null || amount == null) {
        throw TryFinishTxError.incompleteRecipientValues;
      }
      if (row.sendMax) {
        max = amount;
        places.add(-1);
      } else {
        places.add(fixed.length);
        fixed.add(amount);
      }
    }
    if (rows.isEmpty) throw TryFinishTxError.incompleteRecipientValues;
    // Send max goes after the fixed amounts, as planning pays it.
    final pays = [...fixed, ?max];
    if (pays.fold(0, (a, b) => a + b) > available) {
      throw TryFinishTxError.insufficientBalance;
    }
    return FakeSendPlan(
      pays,
      places: [for (final place in places) place < 0 ? fixed.length : place],
      inputs: inputs,
    );
  }

  /// What reading a table gives, and each table read with its unit and the
  /// payments the form said it keeps.
  PaymentsTable tableRead = const PaymentsTable(payments: [], problems: []);
  final tablesRead = <(String, AmountDenomination)>[];
  final keptCounts = <int>[];

  @override
  PaymentsTable readPaymentsTable({
    required List<int> table,
    required AmountDenomination unit,
    required int kept,
  }) {
    tablesRead.add((utf8.decode(table), unit));
    keptCounts.add(kept);
    return tableRead;
  }

  @override
  void setSendMax({required int recipient}) {
    for (final row in rows) {
      if (row.sendMax) {
        row
          ..sendMax = false
          ..typed = null;
      }
    }
    _row(recipient).sendMax = true;
    _announce();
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
