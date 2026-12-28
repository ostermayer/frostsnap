import 'dart:async';

import 'package:frostsnap/src/rust/api/transaction.dart';

class _FakeChanges implements UnitBcast {
  final Stream<void> changes;

  _FakeChanges(this.changes);

  @override
  Stream<void> watch() => changes;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A transaction form whose requests for fee rates are answered by the test.
class FakeBuildTxState implements BuildTxState {
  final _changes = StreamController<void>.broadcast();
  final requests = <Completer<void>>[];
  ConfirmationEstimates? estimates;
  ConfirmationTarget target = const ConfirmationTarget.medium();
  bool _refreshing = false;

  @override
  Future<ConfirmationEstimates?> refreshConfirmationEstimates() async {
    _refreshing = true;
    _changes.add(null);
    requests.add(Completer());
    try {
      await requests.last.future;
    } finally {
      _refreshing = false;
      _changes.add(null);
    }
    return estimates;
  }

  @override
  bool isRefreshingConfirmationEstimates() => _refreshing;

  @override
  ConfirmationEstimates? confirmationEstimates() => estimates;

  @override
  ConfirmationTarget confirmationTarget() => target;

  @override
  Future<void> setConfirmationTarget({
    required ConfirmationTarget target,
  }) async => this.target = target;

  @override
  UnitBcast changes() => _FakeChanges(_changes.stream);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
