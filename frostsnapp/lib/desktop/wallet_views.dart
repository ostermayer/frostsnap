import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/app_intents.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart' show OutPoint;

/// What the desktop layout shows of the selected wallet.
enum WalletView {
  transactions('Transactions', ShowTransactionsIntent()),
  coins('Coins', ShowCoinsIntent()),
  addresses('Addresses', ShowAddressesIntent());

  final String label;

  /// The command that shows this view, and so its key.
  final Intent intent;

  const WalletView(this.label, this.intent);
}

/// A task that takes over the wallet's content area, the way Sparrow's Send
/// tab does, until it ends or the user leaves. It is not a route, so nothing
/// stacks on the wallet while it runs. Device prompts still open over it.
sealed class WalletTask {
  const WalletTask();
}

/// Building a new send.
final class SendTask extends WalletTask {
  /// The coins to spend, chosen before Send opened. The wallet chooses when
  /// null.
  final List<OutPoint>? coins;

  const SendTask({this.coins});
}

/// Handing out a receive address.
final class ReceiveTask extends WalletTask {
  /// The receive address to open on, by its index, or the next one the
  /// wallet hands out when null.
  final int? index;

  /// Whether the device check starts as Receive opens.
  final bool verify;

  const ReceiveTask({this.index, this.verify = false});
}

/// Which view each wallet is on, so switching wallets and back returns to
/// where the user was, and the task covering it, if any.
class WalletViews extends ChangeNotifier {
  final _views = <KeyId, WalletView>{};
  final _tasks = <KeyId, WalletTask>{};

  WalletView of(KeyId wallet) => _views[wallet] ?? WalletView.transactions;

  /// The task covering the wallet's view, if one is open.
  WalletTask? taskOf(KeyId wallet) => _tasks[wallet];

  /// Shows `view`, ending any task that covers it.
  void show(KeyId wallet, WalletView view) {
    final hadTask = _tasks.remove(wallet) != null;
    if (of(wallet) == view && !hadTask) return;
    _views[wallet] = view;
    notifyListeners();
  }

  /// Opens `task` over the wallet's view, in place of any task already open.
  void open(KeyId wallet, WalletTask task) {
    _tasks[wallet] = task;
    notifyListeners();
  }

  /// Ends the task covering the wallet's view, back to the view under it.
  void close(KeyId wallet) {
    if (_tasks.remove(wallet) != null) notifyListeners();
  }

  /// Ends `task` if it still covers the wallet's view, and leaves a task
  /// opened since in place. A pane ends its task this way after it goes,
  /// which can be after the app has let the views go too.
  void end(KeyId wallet, WalletTask task) {
    if (!_disposed && identical(_tasks[wallet], task)) close(wallet);
  }

  var _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Picks the wallet view, each labelled with its key.
class WalletViewStrip extends StatelessWidget {
  final WalletView view;
  final ValueChanged<WalletView> onChanged;

  const WalletViewStrip({
    super.key,
    required this.view,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final platform = defaultTargetPlatform;
    return SegmentedButton<WalletView>(
      showSelectedIcon: false,
      style: const ButtonStyle(visualDensity: VisualDensity.compact),
      segments: [
        for (final option in WalletView.values)
          ButtonSegment(
            value: option,
            // The key rides in the tooltip, so the labels stay short.
            tooltip: switch (shortcutFor(option.intent, platform)) {
              final key? => shortcutLabel(key, platform),
              null => null,
            },
            label: Text(option.label),
          ),
      ],
      selected: {view},
      onSelectionChanged: (selection) => onChanged(selection.single),
    );
  }
}
