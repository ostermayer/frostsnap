import 'package:flutter/foundation.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/theme.dart';

/// Gets the fee rates of [state], and knows why there are none.
///
/// A failure ends here: whoever only opens a page has not asked for fee rates,
/// and can still enter their own.
class FeeRates extends ChangeNotifier {
  final BuildTxState state;

  FeeRates(this.state);

  bool _isRefreshing = false;
  bool _disposed = false;

  /// Why the last attempt failed, in one sentence.
  String? get problem => _problem;
  String? _problem;

  Future<void> refresh() async {
    if (_isRefreshing) return;
    _isRefreshing = true;
    try {
      await state.refreshConfirmationEstimates();
      _problem = null;
    } catch (e) {
      _problem =
          'Can\'t get fee rates: ${_clause(displayExceptionMessage(e))}.';
    } finally {
      _isRefreshing = false;
      if (!_disposed) notifyListeners();
    }
  }

  static String _clause(String message) => message.isEmpty
      ? message
      : message[0].toLowerCase() + message.substring(1);

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
