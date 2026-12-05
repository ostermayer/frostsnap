import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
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
/// carry a block or mempool timestamp, and are in the mempool or the latest block, or confirmed
/// since [notBefore] (Unix seconds), as when the app was offline for a few blocks. Confirmed
/// transactions without a block anchor yet wait for their timestamp before counting as news.
List<Transaction> newPayments(
  Set<String> seen,
  TxState state, {
  int? notBefore,
}) => [
  for (final tx in state.txs)
    if (!seen.contains(tx.txid) &&
        tx.timestamp() != null &&
        (tx.confirmations <= 1 ||
            (notBefore != null && tx.timestamp()! >= notBefore)) &&
        (tx.balanceDelta() ?? 0) > 0)
      tx,
];

/// How far a block's time can run behind the clock. A payment confirmed in a block stamped
/// this much before the app began watching still counts as news.
const _blockTimeSlack = Duration(hours: 2);

/// The txids in [state] a later state can't bring news of. A transaction whose effect on the
/// balance or timestamp isn't known yet stays out, so it can still be news once both arrive.
Iterable<String> settledTxids(TxState state) => [
  for (final tx in state.txs)
    if (tx.balanceDelta() != null && tx.timestamp() != null) tx.txid,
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

/// Tells the system about each payment that arrives in any wallet while the
/// app runs, once the user turns notifications on. Each wallet waits for its
/// initial sync to finish before establishing a baseline, so restored history
/// stays quiet.
class PaymentNotifier extends StatefulWidget {
  final WalletListController wallets;
  final Widget child;

  /// Shows a notification. Tests replace it.
  @visibleForTesting
  static Future<void> Function(PaymentNotification notification) show =
      _showNative;

  /// Current time for per-wallet watch baselines. Tests replace it.
  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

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
  if (_asking case final pending?) return pending;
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

  /// Starts and stops watching wallets as notifications turn on or off.
  StreamSubscription<DesktopNotificationSettings>? _notificationSettings;
  bool? _wasOn;
  bool? _hadAmounts;

  /// The txids each wallet has had, by wallet, from its first state on.
  final _seen = <String, Set<String>>{};

  /// When watching began for each wallet, less the slack a block's time can have.
  final _watchedFrom = <String, int>{};

  @override
  void initState() {
    super.initState();
    widget.wallets.addListener(_watch);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _watch();
      _askIfOn();
    });
  }

  @override
  void didUpdateWidget(PaymentNotifier oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.wallets != widget.wallets) {
      oldWidget.wallets.removeListener(_watch);
      widget.wallets.addListener(_watch);
      _watch();
    }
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

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final settingsCtx = SettingsContext.of(context);
    _display ??= settingsCtx?.displaySettings.listen((display) {
      if (display.hideBalance) unawaited(clearNotifications());
    });
    _notificationSettings ??= settingsCtx?.notificationSettings.listen((s) {
      if ((_wasOn == true && !s.desktopNotifications) ||
          (_hadAmounts == true && !s.notificationAmounts)) {
        unawaited(clearNotifications());
      }
      _wasOn = s.desktopNotifications;
      _hadAmounts = s.notificationAmounts;
      _watch();
    });
  }

  @override
  void dispose() {
    widget.wallets.removeListener(_watch);
    _display?.cancel();
    _notificationSettings?.cancel();
    _stopWatching();
    super.dispose();
  }

  void _stopWatching() {
    for (final watching in _watching.values) {
      watching.cancel();
    }
    _watching.clear();
    _seen.clear();
    _watchedFrom.clear();
  }

  /// Follows every wallet in the list while notifications are enabled, and
  /// stops following any wallet that left the list or when notifications turn
  /// off.
  void _watch() {
    if (!mounted) return;
    final settings = SettingsContext.of(context)?.settings;
    if (!(settings?.desktopNotifications() ?? false)) {
      _stopWatching();
      return;
    }
    final superWallets = SuperWalletContext.of(context);
    if (superWallets == null) return;
    final keys = {
      for (final item in widget.wallets.wallets)
        if (item is WalletItemKey) item.frostKey,
    };
    final ids = {for (final key in keys) key.keyId().toHex()};
    final gone = _watching.keys.where((id) => !ids.contains(id)).toList();
    for (final id in gone) {
      _watching.remove(id)?.cancel();
      _seen.remove(id);
      _watchedFrom.remove(id);
    }
    // Withdraw notifications that may still name a deleted wallet.
    if (gone.isNotEmpty) unawaited(clearNotifications());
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
    if (!state.synced) return;
    final seen = _seen[id];
    // The first synced state is the wallet as it was, so nothing in it is news.
    if (seen == null) {
      _seen[id] = {for (final tx in state.txs) tx.txid};
      _watchedFrom[id] =
          PaymentNotifier.clock()
              .subtract(_blockTimeSlack)
              .millisecondsSinceEpoch ~/
          1000;
      return;
    }
    // A payment that comes while notifications are off stays quiet, whatever
    // prevouts or confirmations arrive later.
    if (!(SettingsContext.of(context)?.settings.desktopNotifications() ??
        false)) {
      seen.addAll(state.txs.map((tx) => tx.txid));
      return;
    }
    final payments = newPayments(seen, state, notBefore: _watchedFrom[id]);
    seen.addAll(settledTxids(state));
    if (payments.isEmpty) return;
    final asking = _asking;
    if (asking == null) return _tell(id, payments);
    // A payment that comes while the system is still asking waits for its
    // answer and stays quiet if permission was denied.
    unawaited(
      asking.then((allowed) {
        if (allowed) _tell(id, payments);
      }),
    );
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
  late final SettingsContext _settingsCtx = SettingsContext.of(context)!;
  late final Settings _settings = _settingsCtx.settings;
  late bool _on = _settings.desktopNotifications();
  late bool _amounts = _on && _settings.notificationAmounts();

  static const _blockedMessage =
      'The system has notifications off for Frostsnap. Turn them on in its '
      'notification settings.';

  /// Whether the system turned notifications off for the app, as seen when the page opened
  /// or the switch went on.
  bool _blocked = false;

  /// Monotonic counters so superseded async writes skip stale side effects.
  int _onSeq = 0;
  int _amountsSeq = 0;

  @override
  void initState() {
    super.initState();
    // The choice may be on from before, with the system's permission taken back since.
    if (_settings.desktopNotifications()) unawaited(_checkPermission());
  }

  Future<void> _checkPermission() async {
    final allowed = await askForNotifications();
    if (!mounted) return;
    final blocked = _on && !allowed;
    final becameBlocked = blocked && !_blocked;
    setState(() => _blocked = blocked);
    if (becameBlocked) {
      unawaited(
        SemanticsService.sendAnnouncement(
          View.of(context),
          _blockedMessage,
          Directionality.of(context),
        ),
      );
    }
  }

  void _saveFailed() {
    if (mounted) showErrorSnackbar(context, 'Saving the setting failed.');
  }

  Future<void> _setOn(bool on) async {
    final seq = ++_onSeq;
    final amountsSeq = ++_amountsSeq;
    setState(() {
      _on = on;
      if (!on) _amounts = false;
    });
    var clearedAmounts = false;
    final saved = await _settingsCtx.runNotificationWrite(() async {
      await _settings.setDesktopNotifications(value: on);
      if (on && _settings.notificationAmounts()) {
        await _settings.setNotificationAmounts(value: false);
        clearedAmounts = true;
      }
    });
    if (!saved) {
      if (!mounted) return;
      final updateOn = seq == _onSeq;
      final updateAmounts = amountsSeq == _amountsSeq;
      if (updateOn || updateAmounts) {
        setState(() {
          if (updateOn) _on = _settings.desktopNotifications();
          if (updateAmounts) {
            _amounts =
                _settings.desktopNotifications() &&
                _settings.notificationAmounts();
          }
        });
      }
      if (updateOn) _saveFailed();
      return;
    }
    // Any opt-out withdraws notifications already on screen, even if this page
    // closed or a later toggle superseded the write while running.
    if (!on || clearedAmounts) unawaited(clearNotifications());
    if (seq != _onSeq) return;
    if (!on) {
      if (mounted) setState(() => _blocked = false);
      return;
    }
    if (!mounted) {
      // Ask the system once notifications save as on, even after this page closes.
      unawaited(askForNotifications());
      return;
    }
    if (amountsSeq == _amountsSeq) {
      setState(
        () => _amounts =
            _settings.desktopNotifications() && _settings.notificationAmounts(),
      );
    }
    // The system asks once, as notifications go on, rather than at the first payment.
    await _checkPermission();
  }

  Future<void> _setAmounts(bool amounts) async {
    final seq = ++_amountsSeq;
    setState(() => _amounts = amounts);
    if (!await _settingsCtx.runNotificationWrite(
      () => _settings.setNotificationAmounts(value: amounts),
    )) {
      if (!mounted || seq != _amountsSeq) return;
      setState(
        () => _amounts =
            _settings.desktopNotifications() && _settings.notificationAmounts(),
      );
      _saveFailed();
      return;
    }
    // Amounts already on screen go with the choice, even if this page closed
    // or a later toggle superseded the write while running.
    if (!amounts) unawaited(clearNotifications());
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Notify me of incoming payments'),
        subtitle: _blocked
            ? Semantics(liveRegion: true, child: const Text(_blockedMessage))
            : const Text(
                'A notification can show on a locked or shared screen.',
              ),
        value: _on,
        onChanged: _setOn,
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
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
