import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/id_ext.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/wallet_list_controller.dart';

/// Shows a system notification through the native runner. macOS and Linux have one, and
/// Windows doesn't yet.
const notificationsChannel = MethodChannel('frostsnap/notifications');

/// Whether this platform's runner can show notifications.
bool get canNotify =>
    defaultTargetPlatform == TargetPlatform.macOS ||
    defaultTargetPlatform == TargetPlatform.linux;

/// The payments in [state] the wallet hadn't [seen]: transactions that add to its balance,
/// and are in the mempool or the latest block, or confirmed since [notBefore] (Unix seconds),
/// as when the app was offline for a few blocks. An older one is history the wallet is still
/// finding, as a restored wallet does, and no news.
List<Transaction> newPayments(
  Set<String> seen,
  TxState state, {
  int? notBefore,
}) => [
  for (final tx in state.txs)
    if (!seen.contains(tx.txid) &&
        (tx.confirmations <= 1 ||
            (notBefore != null && (tx.timestamp() ?? 0) >= notBefore)) &&
        (tx.balanceDelta() ?? 0) > 0)
      tx,
];

/// How far a block's time can run behind the clock. A payment confirmed in a block stamped
/// this much before the app began watching still counts as news.
const _blockTimeSlack = Duration(hours: 2);

/// The txids in [state] a later state can't bring news of. A transaction whose effect on the
/// balance isn't known yet stays out, so it can still be news once the effect is known.
Iterable<String> settledTxids(TxState state) => [
  for (final tx in state.txs)
    if (tx.balanceDelta() != null) tx.txid,
];

typedef PaymentNotification = ({String title, String body});

/// What a notification says about a payment to [walletName]: the amount only when the user
/// asked for amounts.
PaymentNotification paymentNotification(String walletName, int? amount) => (
  title: 'Payment received',
  body: amount == null
      ? '$walletName received a payment.'
      : '$walletName received ${bitcoinText(amount)} BTC.',
);

/// [sats] in bitcoin, with all eight places.
String bitcoinText(int sats) =>
    '${sats ~/ 100000000}.${(sats % 100000000).toString().padLeft(8, '0')}';

/// Tells the system about each payment that arrives in any wallet while the app runs, once
/// the user turns notifications on. Payments already there when the app starts, or when a
/// wallet appears, say nothing.
class PaymentNotifier extends StatefulWidget {
  final WalletListController wallets;
  final Widget child;

  /// Shows a notification. Tests replace it.
  @visibleForTesting
  static Future<void> Function(PaymentNotification notification) show =
      _showNative;

  const PaymentNotifier({
    super.key,
    required this.wallets,
    required this.child,
  });

  @override
  State<PaymentNotifier> createState() => _PaymentNotifierState();
}

/// How [askForNotifications] asks the system. A runner without notifications, as in a test,
/// says yes. Tests replace it.
@visibleForTesting
Future<bool> Function() requestNotifications = () async {
  try {
    return await notificationsChannel.invokeMethod<bool>('request') ?? false;
  } on MissingPluginException {
    return true;
  } on PlatformException {
    return false;
  }
};

/// The ask still waiting for the system's answer, if any.
Future<bool>? _asking;

/// Asks the system to let the app show notifications, and says whether it may. A payment
/// that arrives meanwhile waits for the answer, so it shows once allowed.
Future<bool> askForNotifications() {
  final asked = requestNotifications().catchError((_) => false);
  _asking = asked;
  unawaited(
    asked.whenComplete(() {
      if (identical(_asking, asked)) _asking = null;
    }),
  );
  return asked;
}

/// Takes back every notification the app has shown, so no amount stays on screen once the
/// user has asked for amounts to stay out. Tests replace it.
@visibleForTesting
Future<void> Function() clearNotifications = () async {
  try {
    await notificationsChannel.invokeMethod<void>('clear');
  } on MissingPluginException {
    return;
  } on PlatformException catch (e) {
    debugPrint('Clearing notifications failed: $e');
  }
};

Future<void> _showNative(PaymentNotification notification) async {
  try {
    await notificationsChannel.invokeMethod<void>('show', {
      'title': notification.title,
      'body': notification.body,
    });
  } on MissingPluginException {
    return;
  } on PlatformException catch (e) {
    debugPrint('Showing a notification failed: $e');
  }
}

class _PaymentNotifierState extends State<PaymentNotifier> {
  final _watching = <String, StreamSubscription<TxState>>{};

  /// Hiding the balance takes back notifications that show amounts.
  StreamSubscription<DisplaySettings>? _display;

  /// The txids each wallet has had, by wallet, from its first state on.
  final _seen = <String, Set<String>>{};

  @override
  void initState() {
    super.initState();
    widget.wallets.addListener(_watch);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _watch();
      _askIfOn();
    });
  }

  /// Notifications may be on from before, on a system not asked yet, as after a reinstall.
  /// Asking now rather than at the first payment lets that payment show.
  void _askIfOn() {
    if (!mounted) return;
    final settings = SettingsContext.of(context)?.settings;
    if (settings?.desktopNotifications() ?? false) {
      unawaited(askForNotifications());
    }
  }

  /// When the app began watching, less the slack a block's time can have.
  final _watchedFrom =
      DateTime.now().subtract(_blockTimeSlack).millisecondsSinceEpoch ~/ 1000;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _display ??= SettingsContext.of(context)?.displaySettings.listen((display) {
      if (display.hideBalance) unawaited(clearNotifications());
    });
  }

  @override
  void dispose() {
    widget.wallets.removeListener(_watch);
    _display?.cancel();
    for (final watching in _watching.values) {
      watching.cancel();
    }
    super.dispose();
  }

  /// Follows every wallet in the list, and stops following any that left it.
  void _watch() {
    if (!mounted) return;
    final superWallets = SuperWalletContext.of(context);
    if (superWallets == null) return;
    final keys = {
      for (final item in widget.wallets.wallets)
        if (item is WalletItemKey) item.frostKey,
    };
    final ids = {for (final key in keys) key.keyId().toHex()};
    for (final gone
        in _watching.keys.where((id) => !ids.contains(id)).toList()) {
      _watching.remove(gone)?.cancel();
      _seen.remove(gone);
    }
    for (final key in keys) {
      final id = key.keyId().toHex();
      if (_watching.containsKey(id)) continue;
      final stream = superWallets.txStateStream(key.keyId())?.$2;
      if (stream == null) continue;
      _watching[id] = stream.listen((state) => _onState(id, state));
    }
  }

  void _onState(String id, TxState state) {
    if (!mounted) return;
    final seen = _seen[id];
    // The first state is the wallet as it was: nothing in it is news.
    if (seen == null) {
      _seen[id] = {for (final tx in state.txs) tx.txid};
      return;
    }
    final payments = newPayments(seen, state, notBefore: _watchedFrom);
    seen.addAll(settledTxids(state));
    if (payments.isEmpty) return;
    // A payment that comes while notifications are off stays quiet, whatever comes later.
    if (!(SettingsContext.of(context)?.settings.desktopNotifications() ??
        false)) {
      return;
    }
    final asking = _asking;
    if (asking == null) return _tell(id, payments);
    // A payment that comes while the system is still asking waits for its answer.
    unawaited(asking.then((_) => _tell(id, payments)));
  }

  /// Shows each of [payments] to the wallet [id], as the settings are now.
  void _tell(String id, List<Transaction> payments) {
    if (!mounted || !_watching.containsKey(id)) return;
    final settings = SettingsContext.of(context)?.settings;
    if (settings == null || !settings.desktopNotifications()) return;
    final amounts = settings.notificationAmounts() && !settings.hideBalance();
    // Named as the wallet is now, after any rename.
    final name = _nameOf(id);
    for (final tx in payments) {
      unawaited(
        PaymentNotifier.show(
          paymentNotification(name, amounts ? tx.balanceDelta() : null),
        ),
      );
    }
  }

  String _nameOf(String id) {
    for (final item in widget.wallets.wallets) {
      if (item is WalletItemKey && item.frostKey.keyId().toHex() == id) {
        return item.frostKey.keyName();
      }
    }
    return 'A wallet';
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The notification settings: off until the user turns them on, and amounts off until they
/// turn those on too.
class NotificationSettings extends StatefulWidget {
  const NotificationSettings({super.key});

  @override
  State<NotificationSettings> createState() => _NotificationSettingsState();
}

class _NotificationSettingsState extends State<NotificationSettings> {
  late final Settings _settings = SettingsContext.of(context)!.settings;
  late bool _on = _settings.desktopNotifications();
  late bool _amounts = _settings.notificationAmounts();

  /// Whether the system turned notifications off for the app, as seen when the page opened
  /// or the switch went on.
  bool _blocked = false;

  @override
  void initState() {
    super.initState();
    // The choice may be on from before, with the system's permission taken back since.
    if (_settings.desktopNotifications()) unawaited(_checkPermission());
  }

  Future<void> _checkPermission() async {
    final allowed = await askForNotifications();
    if (mounted) setState(() => _blocked = _on && !allowed);
  }

  void _saveFailed() {
    if (mounted) showErrorSnackbar(context, 'Saving the setting failed.');
  }

  /// The bridge runs each write on a worker thread, so writes wait their turn: two quick
  /// switches could otherwise land in either order and save the older choice.
  Future<void> _lastWrite = Future.value();

  /// Runs [write] after every earlier write, and says whether it saved.
  Future<bool> _inOrder(Future<void> Function() write) {
    final saved = _lastWrite
        .then((_) => write())
        .then((_) => true, onError: (_) => false);
    _lastWrite = saved;
    return saved;
  }

  Future<void> _setOn(bool on) async {
    setState(() => _on = on);
    if (!await _inOrder(() => _settings.setDesktopNotifications(value: on))) {
      // Shown as the settings hold it.
      if (mounted) setState(() => _on = _settings.desktopNotifications());
      _saveFailed();
      return;
    }
    if (!on) {
      unawaited(clearNotifications());
      if (mounted) setState(() => _blocked = false);
      return;
    }
    // The system asks once, as notifications go on, rather than at the first payment.
    await _checkPermission();
  }

  Future<void> _setAmounts(bool amounts) async {
    setState(() => _amounts = amounts);
    if (!await _inOrder(
      () => _settings.setNotificationAmounts(value: amounts),
    )) {
      if (mounted) setState(() => _amounts = _settings.notificationAmounts());
      _saveFailed();
      return;
    }
    // Amounts already on screen go with the choice.
    if (!amounts) unawaited(clearNotifications());
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      SwitchListTile(
        title: const Text('Notify me of incoming payments'),
        subtitle: Text(
          _blocked
              ? 'The system has notifications off for Frostsnap. Turn them on '
                    'in its notification settings.'
              : 'A notification can show on a locked or shared screen.',
        ),
        value: _on,
        onChanged: _setOn,
      ),
      SwitchListTile(
        title: const Text('Show amounts in notifications'),
        subtitle: Text(
          _on
              ? 'Amounts stay out while the balance is hidden.'
              : 'Turn on notifications first.',
        ),
        // Off while notifications are, so a screen reader never reads it as on.
        value: _on && _amounts,
        onChanged: _on ? _setAmounts : null,
      ),
    ],
  );
}
