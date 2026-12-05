import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/payment_notifications.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_list_controller.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/rust_lib.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
final linux = TargetPlatformVariant.only(TargetPlatform.linux);
final windows = TargetPlatformVariant.only(TargetPlatform.windows);

TxState state(List<FakeTx> txs, {bool synced = true}) =>
    TxState(txs: txs, balance: 0, untrustedPendingBalance: 0, synced: synced);

void main() {
  setUpAll(initRustLibForTests);

  test('only payments the wallet hadn\'t seen are news', () {
    final payments = newPayments(
      {'old'},
      state([
        FakeTx('old', delta: 5),
        FakeTx('in', delta: 7),
        FakeTx('out', delta: -9),
        FakeTx('unknown', delta: null),
        // History a restored wallet is still finding.
        FakeTx('history', delta: 7, confirmations: 40),
      ]),
    );
    expect([for (final tx in payments) tx.txid], ['in']);
  });

  test(
    'a payment confirmed while the app was offline a few blocks is news',
    () {
      final payments = newPayments(
        {},
        state([
          FakeTx('while asleep', delta: 7, confirmations: 3, seconds: 2000),
          FakeTx('history', delta: 7, confirmations: 40, seconds: 1000),
        ]),
        notBefore: 1500,
      );
      expect([for (final tx in payments) tx.txid], ['while asleep']);
    },
  );

  test('a notification names the amount only when asked to', () {
    expect(paymentNotification('Savings', null), (
      title: 'Payment received',
      body: 'Savings received a payment.',
    ));
    expect(
      paymentNotification('Savings', 123456789).body,
      'Savings received 1.23456789 BTC.',
    );
  });

  group('the notifier', () {
    final shown = <String>[];
    late Future<void> Function(PaymentNotification) real;
    late Future<bool> Function() realRequest;

    setUp(() {
      shown.clear();
      real = PaymentNotifier.show;
      PaymentNotifier.show = (notification) async =>
          shown.add(notification.body);
      realRequest = requestNotifications;
      requestNotifications = () async => true;
    });
    tearDown(() {
      PaymentNotifier.show = real;
      requestNotifications = realRequest;
    });

    Future<(FakeHomeWallet, FakeSettings)> pumpHome(
      WidgetTester tester, {
      bool notifications = false,
    }) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final wallet = FakeHomeWallet(
        'Savings',
        txState: state([FakeTx('old', delta: 1000)]),
      );
      await tester.pumpWidget(
        fakeHome(
          [wallet],
          theme: appTheme(darkColorScheme()),
          notifications: notifications,
        ),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final settings =
          SettingsContext.of(
                tester.element(find.byType(PaymentNotifier)),
              )!.settings
              as FakeSettings;
      return (wallet, settings);
    }

    Future<void> arrive(
      WidgetTester tester,
      FakeHomeWallet wallet,
      String txid, {
      int confirmations = 0,
    }) async {
      wallet.push(
        state([
          FakeTx(txid, delta: 2500, confirmations: confirmations),
          FakeTx('old', delta: 1000),
        ]),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
    }

    testWidgets('says nothing until the user turns it on', (tester) async {
      final (wallet, _) = await pumpHome(tester);
      await arrive(tester, wallet, 'new');
      expect(shown, isEmpty);
    }, variant: macOS);

    testWidgets('tells of a new payment, without its amount', (tester) async {
      final (wallet, _) = await pumpHome(tester, notifications: true);
      // The first state with notifications already on is baseline, not news.
      expect(shown, isEmpty);
      await arrive(tester, wallet, 'new');
      expect(shown, ['Savings received a payment.']);
      // The same payment confirmed is no news.
      await arrive(tester, wallet, 'new', confirmations: 3);
      expect(shown, hasLength(1));
    }, variant: macOS);

    testWidgets('names the amount once asked, unless the balance is hidden', (
      tester,
    ) async {
      final (wallet, settings) = await pumpHome(tester, notifications: true);
      settings.notificationAmounts_ = true;
      await tester.pump();
      await arrive(tester, wallet, 'one');
      settings.balanceHidden = true;
      await arrive(tester, wallet, 'two');
      expect(shown, [
        'Savings received 0.00002500 BTC.',
        'Savings received a payment.',
      ]);
    }, variant: macOS);

    testWidgets('off by default never subscribes to unselected wallets', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final selected = FakeHomeWallet('Savings', txState: state([]));
      final other = FakeHomeWallet(
        'Cold',
        txState: state([FakeTx('old', delta: 1000)]),
      );
      await tester.pumpWidget(
        fakeHome([selected, other], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(other.txStreamSubscriptions, 0);

      final settings =
          SettingsContext.of(
                tester.element(find.byType(PaymentNotifier)),
              )!.settings
              as FakeSettings;
      settings.notifications = true;
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(other.txStreamSubscriptions, 1);
      expect(other.activeTxStreamSubscriptions, 1);
      // Baseline on start of watching stays quiet.
      expect(shown, isEmpty);

      other.push(
        state([
          FakeTx('fresh', delta: 500, confirmations: 0),
          FakeTx('old', delta: 1000),
        ]),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(shown, ['Cold received a payment.']);

      // Turning notifications off tears down the underlying wallet stream.
      settings.notifications = false;
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(
        (other.activeTxStreamSubscriptions, other.txStreamUnsubscribes),
        (0, 1),
      );
      other.push(
        state([
          FakeTx('after-off', delta: 500, confirmations: 0),
          FakeTx('fresh', delta: 500, confirmations: 0),
          FakeTx('old', delta: 1000),
        ]),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(shown, ['Cold received a payment.']);

      // Turning notifications back on opens a fresh subscription.
      settings.notifications = true;
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(
        (
          other.txStreamSubscriptions,
          other.activeTxStreamSubscriptions,
          other.txStreamUnsubscribes,
        ),
        (2, 1, 1),
      );
    }, variant: macOS);

    testWidgets('evictWallet tears down the deleted wallet stream in Rust', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final selected = FakeHomeWallet('Savings', txState: state([]));
      final other = FakeHomeWallet('Cold', txState: state([]));
      await tester.pumpWidget(
        fakeHome(
          [selected, other],
          theme: appTheme(darkColorScheme()),
          notifications: true,
        ),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(other.activeTxStreamSubscriptions, 1);
      expect(other.txStreamUnsubscribes, 0);

      final superCtx = SuperWalletContext.of(
        tester.element(find.byType(PaymentNotifier)),
      )!;
      superCtx.evictWallet(other.keyId);
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(
        (other.activeTxStreamSubscriptions, other.txStreamUnsubscribes),
        (0, 1),
      );
    }, variant: macOS);

    testWidgets(
      'Windows mounts no notifier and never subscribes to unselected wallets',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final selected = FakeHomeWallet('Savings', txState: state([]));
        final other = FakeHomeWallet('Cold', txState: state([]));
        await tester.pumpWidget(
          fakeHome(
            [selected, other],
            theme: appTheme(darkColorScheme()),
            notifications: true,
          ),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(find.byType(PaymentNotifier), findsNothing);
        expect(other.txStreamSubscriptions, 0);
      },
      variant: windows,
    );

    testWidgets('deleting a wallet withdraws notifications already shown', (
      tester,
    ) async {
      final cleared = <String>[];
      final realClear = clearNotifications;
      clearNotifications = () async => cleared.add('clear');
      addTearDown(() => clearNotifications = realClear);

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final wallet = FakeHomeWallet('Savings', txState: state([]));
      final keys = StreamController<KeyState>.broadcast();
      addTearDown(keys.close);
      await tester.pumpWidget(
        fakeHome(
          [wallet],
          theme: appTheme(darkColorScheme()),
          keyStream: keys.stream,
          notifications: true,
        ),
      );
      keys.add(KeyState(keys: [wallet.frostKey], restoring: const []));
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(cleared, isEmpty);

      keys.add(const KeyState(keys: [], restoring: []));
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(cleared, ['clear']);
    }, variant: macOS);

    testWidgets(
      'adding a wallet while notifications are on baselines its history',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final first = FakeHomeWallet('Savings', txState: state([]));
        final added = FakeHomeWallet(
          'Vault',
          txState: state([FakeTx('existing', delta: 5000, confirmations: 0)]),
        );
        final keys = StreamController<KeyState>.broadcast();
        addTearDown(keys.close);
        await tester.pumpWidget(
          fakeHome(
            [first, added],
            theme: appTheme(darkColorScheme()),
            keyStream: keys.stream,
            notifications: true,
          ),
        );
        keys.add(KeyState(keys: [first.frostKey], restoring: const []));
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        keys.add(
          KeyState(keys: [first.frostKey, added.frostKey], restoring: const []),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, isEmpty);
      },
      variant: macOS,
    );

    testWidgets(
      'a wallet restored after long uptime does not notify on older confirmed payments',
      (tester) async {
        var now = DateTime.utc(2026, 1, 1, 12);
        final realClock = PaymentNotifier.clock;
        PaymentNotifier.clock = () => now;
        addTearDown(() => PaymentNotifier.clock = realClock);

        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final first = FakeHomeWallet('Savings', txState: state([]));
        final restored = FakeHomeWallet('Restored', txState: state([]));
        final keys = StreamController<KeyState>.broadcast();
        addTearDown(keys.close);
        await tester.pumpWidget(
          fakeHome(
            [first, restored],
            theme: appTheme(darkColorScheme()),
            keyStream: keys.stream,
            notifications: true,
          ),
        );
        keys.add(KeyState(keys: [first.frostKey], restoring: const []));
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }

        // Advance three days before restoring the second wallet.
        now = now.add(const Duration(days: 3));
        keys.add(
          KeyState(
            keys: [first.frostKey, restored.frostKey],
            restoring: const [],
          ),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }

        // Confirmed one day before restore (144 confirmations): older history stays quiet.
        final oneDayAgo =
            now.subtract(const Duration(days: 1)).millisecondsSinceEpoch ~/
            1000;
        restored.push(
          state([
            FakeTx(
              'old-history',
              delta: 5000,
              confirmations: 144,
              seconds: oneDayAgo,
            ),
          ]),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, isEmpty);

        // A genuinely recent payment still notifies.
        final justNow = now.millisecondsSinceEpoch ~/ 1000;
        restored.push(
          state([
            FakeTx('fresh', delta: 5000, confirmations: 3, seconds: justNow),
            FakeTx(
              'old-history',
              delta: 5000,
              confirmations: 144,
              seconds: oneDayAgo,
            ),
          ]),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, ['Restored received a payment.']);
      },
      variant: macOS,
    );

    testWidgets(
      'a restored wallet stays quiet through initial sync, including mempool and recent history',
      (tester) async {
        var now = DateTime.utc(2026, 1, 4, 12);
        final realClock = PaymentNotifier.clock;
        PaymentNotifier.clock = () => now;
        addTearDown(() => PaymentNotifier.clock = realClock);

        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final first = FakeHomeWallet('Savings', txState: state([]));
        final restored = FakeHomeWallet(
          'Restored',
          txState: state([], synced: false),
        );
        final keys = StreamController<KeyState>.broadcast();
        addTearDown(keys.close);
        await tester.pumpWidget(
          fakeHome(
            [first, restored],
            theme: appTheme(darkColorScheme()),
            keyStream: keys.stream,
            notifications: true,
          ),
        );
        keys.add(KeyState(keys: [first.frostKey], restoring: const []));
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }

        keys.add(
          KeyState(
            keys: [first.frostKey, restored.frostKey],
            restoring: const [],
          ),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }

        final justNow = now.millisecondsSinceEpoch ~/ 1000;
        final tenMinsAgo =
            now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch ~/
            1000;
        final thirtyMinsAgo =
            now.subtract(const Duration(minutes: 30)).millisecondsSinceEpoch ~/
            1000;
        final oneDayAgo =
            now.subtract(const Duration(days: 1)).millisecondsSinceEpoch ~/
            1000;

        // Pre-existing mempool, 1-conf, recent, and unanchored history arriving
        // before initial sync finishes must all stay quiet.
        restored.push(
          state([
            FakeTx(
              'mempool-old',
              delta: 5000,
              confirmations: 0,
              seconds: justNow,
            ),
            FakeTx(
              'one-conf-old',
              delta: 5000,
              confirmations: 1,
              seconds: tenMinsAgo,
            ),
            FakeTx(
              'recent-old',
              delta: 5000,
              confirmations: 3,
              seconds: thirtyMinsAgo,
            ),
            FakeTx(
              'unanchored-old',
              delta: 5000,
              confirmations: 0,
              seconds: null,
            ),
          ], synced: false),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, isEmpty);

        // Completing initial sync establishes the baseline without notifying.
        restored.push(
          state([
            FakeTx(
              'mempool-old',
              delta: 5000,
              confirmations: 0,
              seconds: justNow,
            ),
            FakeTx(
              'one-conf-old',
              delta: 5000,
              confirmations: 1,
              seconds: tenMinsAgo,
            ),
            FakeTx(
              'recent-old',
              delta: 5000,
              confirmations: 3,
              seconds: thirtyMinsAgo,
            ),
            FakeTx(
              'unanchored-old',
              delta: 5000,
              confirmations: 144,
              seconds: oneDayAgo,
            ),
          ], synced: true),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, isEmpty);

        // A genuinely new payment arriving after sync completes still notifies.
        restored.push(
          state([
            FakeTx(
              'live-payment',
              delta: 9000,
              confirmations: 0,
              seconds: justNow,
            ),
            FakeTx(
              'mempool-old',
              delta: 5000,
              confirmations: 0,
              seconds: justNow,
            ),
            FakeTx(
              'one-conf-old',
              delta: 5000,
              confirmations: 1,
              seconds: tenMinsAgo,
            ),
            FakeTx(
              'recent-old',
              delta: 5000,
              confirmations: 3,
              seconds: thirtyMinsAgo,
            ),
            FakeTx(
              'unanchored-old',
              delta: 5000,
              confirmations: 144,
              seconds: oneDayAgo,
            ),
          ], synced: true),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, ['Restored received a payment.']);
      },
      variant: macOS,
    );

    testWidgets(
      'an unanchored confirmed transaction waits for its block time before settling',
      (tester) async {
        var now = DateTime.utc(2026, 1, 4, 12);
        final realClock = PaymentNotifier.clock;
        PaymentNotifier.clock = () => now;
        addTearDown(() => PaymentNotifier.clock = realClock);

        final (wallet, _) = await pumpHome(tester, notifications: true);
        final oneDayAgo =
            now.subtract(const Duration(days: 1)).millisecondsSinceEpoch ~/
            1000;
        final justNow = now.millisecondsSinceEpoch ~/ 1000;

        // Arrives before ConfirmationJob supplies a block anchor: timestamp is null.
        wallet.push(
          state([
            FakeTx(
              'old-unanchored',
              delta: 5000,
              confirmations: 0,
              seconds: null,
            ),
            FakeTx(
              'fresh-unanchored',
              delta: 7000,
              confirmations: 0,
              seconds: null,
            ),
            FakeTx('old', delta: 1000),
          ]),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, isEmpty);

        // Once anchored, old history stays quiet while a recent payment notifies.
        wallet.push(
          state([
            FakeTx(
              'old-unanchored',
              delta: 5000,
              confirmations: 144,
              seconds: oneDayAgo,
            ),
            FakeTx(
              'fresh-unanchored',
              delta: 7000,
              confirmations: 1,
              seconds: justNow,
            ),
            FakeTx('old', delta: 1000),
          ]),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, ['Savings received a payment.']);
      },
      variant: macOS,
    );
  });

  group('the notifier, further', () {
    final shown = <String>[];
    late Future<void> Function(PaymentNotification) real;
    late Future<bool> Function() realRequest;

    setUp(() {
      shown.clear();
      real = PaymentNotifier.show;
      PaymentNotifier.show = (notification) async =>
          shown.add(notification.body);
      realRequest = requestNotifications;
      requestNotifications = () async => true;
    });
    tearDown(() {
      PaymentNotifier.show = real;
      requestNotifications = realRequest;
    });

    Future<(FakeHomeWallet, FakeSettings)> pump(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final wallet = FakeHomeWallet('Savings', txState: state([]));
      await tester.pumpWidget(
        fakeHome([wallet], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final settings =
          SettingsContext.of(
                tester.element(find.byType(PaymentNotifier)),
              )!.settings
              as FakeSettings;
      return (wallet, settings);
    }

    Future<void> push(
      WidgetTester tester,
      FakeHomeWallet wallet,
      FakeTx tx,
    ) async {
      wallet.push(state([tx]));
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
    }

    testWidgets(
      'a payment that came while notifications were off stays quiet',
      (tester) async {
        final (wallet, settings) = await pump(tester);
        await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 0));
        settings.notifications = true;
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 1));
        expect(shown, isEmpty);
      },
      variant: macOS,
    );

    testWidgets(
      'a transaction with unknown amount arriving while off stays quiet once prevouts arrive',
      (tester) async {
        final (wallet, settings) = await pump(tester);
        await push(tester, wallet, FakeTx('in', delta: null, confirmations: 0));
        settings.notifications = true;
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 0));
        expect(shown, isEmpty);
      },
      variant: macOS,
    );

    testWidgets(
      'a payment arriving while off before the settings stream settles stays quiet, even with unknown amount',
      (tester) async {
        final (wallet, settings) = await pump(tester);
        settings.notifications = true;
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        // Notifications turn off before the async settings stream cancels the
        // wallet subscription, so _onState still receives updates while off.
        settings.setNotificationsWithoutStream(false);
        wallet.push(
          state([
            FakeTx('known-while-off', delta: 5, confirmations: 0),
            FakeTx('unknown-while-off', delta: null, confirmations: 0),
          ]),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, isEmpty);

        // Once notifications return on and prevouts arrive, neither payment notifies.
        settings.setNotificationsWithoutStream(true);
        wallet.push(
          state([
            FakeTx('known-while-off', delta: 5, confirmations: 1),
            FakeTx('unknown-while-off', delta: 5, confirmations: 0),
          ]),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(shown, isEmpty);
      },
      variant: macOS,
    );

    testWidgets(
      'a payment queued behind a pending permission ask stays quiet if notifications turn off before the answer arrives',
      (tester) async {
        final answer = Completer<bool>();
        final realRequest = requestNotifications;
        requestNotifications = () => answer.future;
        addTearDown(() => requestNotifications = realRequest);
        final (wallet, settings) = await pump(tester);
        settings.notifications = true;
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        unawaited(askForNotifications());
        await push(
          tester,
          wallet,
          FakeTx('during-ask', delta: 5, confirmations: 0),
        );
        expect(shown, isEmpty);

        // Notifications turn off before the permission prompt resolves and
        // before the settings stream tears down the subscription.
        settings.setNotificationsWithoutStream(false);
        answer.complete(true);
        await tester.pump();
        expect(shown, isEmpty);
      },
      variant: macOS,
    );

    testWidgets(
      'a non-UI opt-out on the settings stream withdraws shown notifications',
      (tester) async {
        final cleared = <String>[];
        final realClear = clearNotifications;
        clearNotifications = () async => cleared.add('clear');
        addTearDown(() => clearNotifications = realClear);

        final (_, settings) = await pump(tester);
        settings.notifications = true;
        settings.notificationAmounts_ = true;
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(cleared, isEmpty);

        settings.notificationAmounts_ = false;
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(cleared, ['clear']);

        settings.notifications = false;
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        expect(cleared, ['clear', 'clear']);
      },
      variant: macOS,
    );

    testWidgets('a payment that comes while the system is asking shows once '
        'allowed', (tester) async {
      final answer = Completer<bool>();
      final realRequest = requestNotifications;
      requestNotifications = () => answer.future;
      addTearDown(() => requestNotifications = realRequest);
      final (wallet, settings) = await pump(tester);
      settings.notifications = true;
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      unawaited(askForNotifications());
      await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 0));
      expect(shown, isEmpty);
      answer.complete(true);
      await tester.pump();
      expect(shown, ['Savings received a payment.']);
    }, variant: macOS);

    testWidgets(
      'a payment that comes while the system is asking stays quiet if denied',
      (tester) async {
        final answer = Completer<bool>();
        final realRequest = requestNotifications;
        requestNotifications = () => answer.future;
        addTearDown(() => requestNotifications = realRequest);
        final (wallet, settings) = await pump(tester);
        settings.notifications = true;
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        unawaited(askForNotifications());
        await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 0));
        expect(shown, isEmpty);
        answer.complete(false);
        await tester.pump();
        expect(shown, isEmpty);
      },
      variant: macOS,
    );

    testWidgets('a payment that came while off stays quiet, though the system '
        'answers after notifications go on', (tester) async {
      final answer = Completer<bool>();
      final realRequest = requestNotifications;
      requestNotifications = () => answer.future;
      addTearDown(() => requestNotifications = realRequest);
      final (wallet, settings) = await pump(tester);
      unawaited(askForNotifications());
      await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 0));
      settings.notifications = true;
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      answer.complete(true);
      await tester.pump();
      expect(shown, isEmpty);
    }, variant: macOS);

    testWidgets(
      'a payment first seen a few blocks deep while running is news',
      (tester) async {
        final (wallet, settings) = await pump(tester);
        settings.notifications = true;
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        await push(
          tester,
          wallet,
          FakeTx('in', delta: 5, confirmations: 3, seconds: now),
        );
        expect(shown, ['Savings received a payment.']);
      },
      variant: macOS,
    );

    testWidgets('a payment whose amount comes later is news then', (
      tester,
    ) async {
      final (wallet, settings) = await pump(tester);
      settings.notifications = true;
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      await push(tester, wallet, FakeTx('in', delta: null, confirmations: 0));
      expect(shown, isEmpty);
      await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 0));
      expect(shown, ['Savings received a payment.']);
    }, variant: macOS);

    testWidgets(
      'replacing the wallet list controller stops watching the old one and watches the new one',
      (tester) async {
        final firstWallet = FakeHomeWallet('First', txState: state([]));
        final secondWallet = FakeHomeWallet('Second', txState: state([]));
        final settings = FakeSettings()..notifications = true;
        final appCtx = SettingsContext(
          settings: settings,
          child: const SizedBox.shrink(),
        );
        // Pump fakeHome once to set coord for both wallets.
        await tester.pumpWidget(
          fakeHome(
            [firstWallet, secondWallet],
            theme: appTheme(darkColorScheme()),
            notifications: true,
          ),
        );
        final superCtx = SuperWalletContext.of(
          tester.element(find.byType(PaymentNotifier)),
        )!;
        final realSettings = SettingsContext.of(
          tester.element(find.byType(PaymentNotifier)),
        )!.settings;
        expect(appCtx.settings, isNotNull);

        final firstController = WalletListController(
          keyStream: Stream.value(
            KeyState(keys: [firstWallet.frostKey], restoring: const []),
          ),
        );
        final secondController = WalletListController(
          keyStream: Stream.value(
            KeyState(keys: [secondWallet.frostKey], restoring: const []),
          ),
        );
        addTearDown(firstController.dispose);
        addTearDown(secondController.dispose);

        Widget wrap(WalletListController controller) => MaterialApp(
          home: SettingsContext(
            settings: realSettings,
            child: SuperWalletContext(
              appCtx: superCtx.appCtx,
              child: PaymentNotifier(
                wallets: controller,
                child: const SizedBox.shrink(),
              ),
            ),
          ),
        );

        await tester.pumpWidget(wrap(firstController));
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
        await tester.pumpWidget(wrap(secondController));
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }

        await push(
          tester,
          firstWallet,
          FakeTx('from-first', delta: 5, confirmations: 0),
        );
        await push(
          tester,
          secondWallet,
          FakeTx('from-second', delta: 5, confirmations: 0),
        );
        expect(shown, ['Second received a payment.']);
      },
      variant: macOS,
    );
  });

  testWidgets('notifications and their amounts start off, and amounts wait', (
    tester,
  ) async {
    final settings = FakeSettings();
    final asked = <String>[];
    final realRequest = requestNotifications;
    requestNotifications = () async {
      asked.add('request');
      return true;
    };
    addTearDown(() => requestNotifications = realRequest);
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsContext(
          settings: settings,
          child: const Scaffold(body: NotificationSettings()),
        ),
      ),
    );
    final switches = find.byType(Switch);
    expect(tester.widget<Switch>(switches.at(0)).value, isFalse);
    expect(tester.widget<Switch>(switches.at(1)).onChanged, isNull);
    await tester.tap(switches.at(0));
    await tester.pumpAndSettle();
    expect(settings.notifications, isTrue);
    expect(asked, ['request'], reason: 'the system asks as they go on');
    await tester.tap(switches.at(1));
    await tester.pumpAndSettle();
    expect(settings.notificationAmounts_, isTrue);
  });

  testWidgets('says so when the system has notifications off, and coalesces '
      'concurrent startup permission asks', (tester) async {
    final asked = <String>[];
    final realRequest = requestNotifications;
    requestNotifications = () async {
      asked.add('request');
      return false;
    };
    addTearDown(() => requestNotifications = realRequest);
    final settings = FakeSettings()..notifications = true;
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsContext(
          settings: settings,
          child: PaymentNotifier(
            wallets: WalletListController(keyStream: const Stream.empty()),
            child: const Scaffold(body: NotificationSettings()),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(asked, ['request']);
    expect(
      find.text(
        'The system has notifications off for Frostsnap. Turn them on in its '
        'notification settings.',
      ),
      findsOneWidget,
    );
  });

  test('concurrent permission asks share one native request', () async {
    final answer = Completer<bool>();
    final asked = <String>[];
    final realRequest = requestNotifications;
    requestNotifications = () {
      asked.add('request');
      return answer.future;
    };
    addTearDown(() => requestNotifications = realRequest);

    final first = askForNotifications();
    final second = askForNotifications();
    expect(asked, ['request']);
    answer.complete(true);
    expect(await first, isTrue);
    expect(await second, isTrue);
  });

  testWidgets(
    'turning notifications off clears amounts so turning them back on keeps amounts off',
    (tester) async {
      final realRequest = requestNotifications;
      requestNotifications = () async => true;
      addTearDown(() => requestNotifications = realRequest);
      final cleared = <String>[];
      final realClear = clearNotifications;
      clearNotifications = () async => cleared.add('clear');
      addTearDown(() => clearNotifications = realClear);
      final settings = FakeSettings()
        ..notifications = true
        ..notificationAmounts_ = true;
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: settings,
            child: const Scaffold(body: NotificationSettings()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final switches = find.byType(Switch);
      expect(tester.widget<Switch>(switches.at(0)).value, isTrue);
      expect(tester.widget<Switch>(switches.at(1)).value, isTrue);

      await tester.tap(switches.at(0));
      await tester.pumpAndSettle();
      expect(settings.notifications, isFalse);
      expect(settings.notificationAmounts_, isFalse);
      expect(tester.widget<Switch>(switches.at(1)).value, isFalse);
      expect(cleared, ['clear']);

      await tester.tap(switches.at(0));
      await tester.pumpAndSettle();
      expect(settings.notifications, isTrue);
      expect(settings.notificationAmounts_, isFalse);
      expect(tester.widget<Switch>(switches.at(1)).value, isFalse);
    },
  );

  testWidgets('a superseded off toggle still withdraws shown notifications', (
    tester,
  ) async {
    final realRequest = requestNotifications;
    requestNotifications = () async => true;
    addTearDown(() => requestNotifications = realRequest);
    final cleared = <String>[];
    final realClear = clearNotifications;
    clearNotifications = () async => cleared.add('clear');
    addTearDown(() => clearNotifications = realClear);

    final settings = _SlowSettings()
      ..notifications = true
      ..notificationAmounts_ = true;
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsContext(
          settings: settings,
          child: const Scaffold(body: NotificationSettings()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final notify = find.byType(Switch).first;

    // Flip OFF, then immediately back ON before the OFF write completes.
    await tester.tap(notify);
    await tester.pump();
    await tester.tap(notify);
    await tester.pump();

    settings.finish();
    await tester.pump();
    expect(cleared, ['clear']);

    settings.finish();
    await tester.pumpAndSettle();
    expect(settings.notifications, isTrue);
    expect(settings.notificationAmounts_, isFalse);
  });

  testWidgets(
    'closing settings mid-write still withdraws notifications on opt-out',
    (tester) async {
      final realRequest = requestNotifications;
      requestNotifications = () async => true;
      addTearDown(() => requestNotifications = realRequest);
      final cleared = <String>[];
      final realClear = clearNotifications;
      clearNotifications = () async => cleared.add('clear');
      addTearDown(() => clearNotifications = realClear);

      // Case 1: turning notifications off, then closing Settings mid-write.
      final settings1 = _SlowSettings()
        ..notifications = true
        ..notificationAmounts_ = true;
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: settings1,
            child: const Scaffold(body: NotificationSettings()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch).first);
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      settings1.finish();
      await tester.pump();
      expect(cleared, ['clear']);

      // Case 2: turning amounts off, then closing Settings mid-write.
      cleared.clear();
      final settings2 = _SlowSettings()
        ..notifications = true
        ..notificationAmounts_ = true;
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: settings2,
            child: const Scaffold(body: NotificationSettings()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Switch).at(1));
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      settings2.finishAmounts();
      await tester.pump();
      expect(cleared, ['clear']);
    },
  );

  testWidgets(
    'closing settings mid-write still asks the system for permission on opt-in',
    (tester) async {
      final asked = <String>[];
      final realRequest = requestNotifications;
      requestNotifications = () async {
        asked.add('request');
        return true;
      };
      addTearDown(() => requestNotifications = realRequest);

      final settings = _SlowSettings();
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: settings,
            child: const Scaffold(body: NotificationSettings()),
          ),
        ),
      );
      await tester.tap(find.byType(Switch).first);
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      settings.finish();
      await tester.pump();
      expect(settings.notifications, isTrue);
      expect(asked, ['request']);
    },
  );

  testWidgets(
    'a reopened settings page serializes writes after an unmounted page',
    (tester) async {
      final realRequest = requestNotifications;
      requestNotifications = () async => true;
      addTearDown(() => requestNotifications = realRequest);
      final cleared = <String>[];
      final realClear = clearNotifications;
      clearNotifications = () async => cleared.add('clear');
      addTearDown(() => clearNotifications = realClear);

      final settings = _SlowSettings();
      final showPage = ValueNotifier<bool>(true);
      addTearDown(showPage.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: settings,
            child: ValueListenableBuilder<bool>(
              valueListenable: showPage,
              builder: (_, visible, _) => visible
                  ? const Scaffold(body: NotificationSettings())
                  : const SizedBox.shrink(),
            ),
          ),
        ),
      );

      // Start an ON write, close the page, reopen it, and queue an OFF write.
      await tester.tap(find.byType(Switch).first);
      await tester.pump();
      showPage.value = false;
      await tester.pump();
      showPage.value = true;
      await tester.pump();
      // First write is still in flight; start a second write on the new page.
      await tester.tap(find.byType(Switch).first);
      await tester.pump();
      expect(settings.writes, [true]);

      settings.finish();
      await tester.pump();
      expect(settings.writes, [true, true]);
      settings.finish();
      await tester.pump();
      expect(settings.notifications, isTrue);
    },
  );

  testWidgets(
    'a failed off then on clears amounts, or reveals amounts when clearing fails',
    (tester) async {
      final realRequest = requestNotifications;
      requestNotifications = () async => true;
      addTearDown(() => requestNotifications = realRequest);
      final cleared = <String>[];
      final realClear = clearNotifications;
      clearNotifications = () async => cleared.add('clear');
      addTearDown(() => clearNotifications = realClear);

      // Case 1: OFF fails while ON succeeds and explicitly clears amounts.
      final settings1 = _SlowSettings()
        ..notifications = true
        ..notificationAmounts_ = true
        ..failNext = true;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: rootNavKey,
          home: SettingsContext(
            settings: settings1,
            child: const Scaffold(body: NotificationSettings()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final notify = find.byType(Switch).first;
      await tester.tap(notify);
      await tester.pump();
      await tester.tap(notify);
      await tester.pump();

      // First write (OFF) fails.
      settings1.finish();
      await tester.pump();
      // Second write (ON) runs setDesktopNotifications(true), then clears amounts.
      settings1.finish();
      await tester.pump();
      settings1.finishAmounts();
      await tester.pumpAndSettle();

      expect(settings1.notifications, isTrue);
      expect(settings1.notificationAmounts_, isFalse);
      expect(tester.widget<Switch>(find.byType(Switch).at(1)).value, isFalse);
      expect(cleared, ['clear']);

      // Case 2: OFF fails and clearing amounts during ON also fails; UI shows
      // amounts still on instead of hiding that they remain enabled.
      await tester.pumpWidget(const SizedBox.shrink());
      final settings2 = _SlowSettings()
        ..notifications = true
        ..notificationAmounts_ = true
        ..failNext = true
        ..failAmountsNext = true;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: rootNavKey,
          home: SettingsContext(
            settings: settings2,
            child: const Scaffold(body: NotificationSettings()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(notify);
      await tester.pump();
      await tester.tap(notify);
      await tester.pump();

      settings2.finish();
      await tester.pump();
      settings2.finish();
      await tester.pump();
      settings2.finishAmounts();
      await tester.pump();
      await tester.pump();

      expect(settings2.notifications, isTrue);
      expect(settings2.notificationAmounts_, isTrue);
      expect(tester.widget<Switch>(find.byType(Switch).at(0)).value, isTrue);
      expect(tester.widget<Switch>(find.byType(Switch).at(1)).value, isTrue);
      expect(find.text('Saving the setting failed.'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('amounts read off while notifications are off', (tester) async {
    final settings = FakeSettings()..notificationAmounts_ = true;
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsContext(
          settings: settings,
          child: const Scaffold(body: NotificationSettings()),
        ),
      ),
    );
    expect(tester.widget<Switch>(find.byType(Switch).at(1)).value, isFalse);
  });

  testWidgets('a switch that fails to save says so', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: rootNavKey,
        home: SettingsContext(
          settings: _FailingSettings(),
          child: const Scaffold(body: NotificationSettings()),
        ),
      ),
    );
    await tester.tap(find.byType(Switch).first);
    await tester.pump();
    await tester.pump();
    expect(tester.widget<Switch>(find.byType(Switch).first).value, isFalse);
    expect(find.text('Saving the setting failed.'), findsOneWidget);
    // Lets the snackbar go.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('turning amounts off takes back what was shown, and so does '
      'hiding the balance', (tester) async {
    final realRequest = requestNotifications;
    requestNotifications = () async => true;
    addTearDown(() => requestNotifications = realRequest);
    final cleared = <String>[];
    final realClear = clearNotifications;
    clearNotifications = () async => cleared.add('clear');
    addTearDown(() => clearNotifications = realClear);
    final settings = FakeSettings()
      ..notifications = true
      ..notificationAmounts_ = true;
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsContext(
          settings: settings,
          child: const Scaffold(body: NotificationSettings()),
        ),
      ),
    );
    await tester.tap(find.byType(Switch).at(1));
    await tester.pumpAndSettle();
    expect(cleared, ['clear']);

    final display = StreamController<DisplaySettings>();
    addTearDown(display.close);
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      fakeHome(
        [FakeHomeWallet('Savings', txState: state([]))],
        theme: appTheme(darkColorScheme()),
        displaySettings: display.stream,
      ),
    );
    cleared.clear();
    display.add(const DisplaySettings(hideBalance: true));
    await tester.pump();
    await tester.pump();
    expect(cleared, ['clear']);
  }, variant: macOS);

  testWidgets(
    'quick switches save in order and skip stale permission prompts',
    (tester) async {
      final asked = <String>[];
      final realRequest = requestNotifications;
      requestNotifications = () async {
        asked.add('request');
        return true;
      };
      addTearDown(() => requestNotifications = realRequest);
      final settings = _SlowSettings();
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: settings,
            child: const Scaffold(body: NotificationSettings()),
          ),
        ),
      );
      final notify = find.byType(Switch).first;
      await tester.tap(notify);
      await tester.pump();
      await tester.tap(notify);
      await tester.pump();
      // The first write is still on its way when the second is asked for.
      expect(settings.writes, [true]);
      settings.finish();
      await tester.pump();
      settings.finish();
      await tester.pump();
      expect(settings.writes, [true, false]);
      expect(settings.notifications, isFalse);
      expect(asked, isEmpty);
    },
  );

  testWidgets('a failed earlier write does not clobber a newer queued toggle', (
    tester,
  ) async {
    final realRequest = requestNotifications;
    requestNotifications = () async => true;
    addTearDown(() => requestNotifications = realRequest);
    final settings = _SlowSettings()..failNext = true;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: rootNavKey,
        home: SettingsContext(
          settings: settings,
          child: const Scaffold(body: NotificationSettings()),
        ),
      ),
    );
    final notify = find.byType(Switch).first;
    // Flip ON (will fail), then OFF, then ON (succeeds).
    await tester.tap(notify);
    await tester.pump();
    await tester.tap(notify);
    await tester.pump();
    await tester.tap(notify);
    await tester.pump();
    expect(tester.widget<Switch>(notify).value, isTrue);

    // First write fails; the switch stays ON while the newer writes run.
    settings.finish();
    await tester.pump();
    expect(tester.widget<Switch>(notify).value, isTrue);

    settings.finish();
    await tester.pump();
    settings.finish();
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(notify).value, isTrue);
    expect(settings.notifications, isTrue);
  });

  testWidgets('permission denial announces the blocked message', (
    tester,
  ) async {
    final realRequest = requestNotifications;
    requestNotifications = () async => false;
    addTearDown(() => requestNotifications = realRequest);

    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: FakeSettings(),
            child: const Scaffold(body: NotificationSettings()),
          ),
        ),
      );
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();
      const blocked =
          'The system has notifications off for Frostsnap. Turn them on in its '
          'notification settings.';
      expect([
        for (final a in tester.takeAnnouncements()) a.message,
      ], contains(blocked));
      final node = tester.getSemantics(find.text(blocked));
      expect(node.flagsCollection.isLiveRegion, isTrue);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
    'SettingsPage shows Notifications unnested from ListTile on macOS and Linux',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: FakeSettings(),
            child: const SettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(NotificationSettings), findsOneWidget);
      expect(
        find.ancestor(
          of: find.byType(NotificationSettings),
          matching: find.byType(ListTile),
        ),
        findsNothing,
      );
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'SettingsPage hides Notifications on Windows and phones',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: FakeSettings(),
            child: const SettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(NotificationSettings), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets(
    'phones have no notifier at 390x844',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        fakeHome([
          FakeHomeWallet('Savings', txState: state([])),
        ], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      expect(find.byType(PaymentNotifier), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}

/// Settings that can't save, as on a full disk.
class _FailingSettings extends FakeSettings {
  @override
  Future<void> setDesktopNotifications({required bool value}) async =>
      throw Exception('disk full');
}

/// Settings whose notification writes each wait for [finish], as a write on the bridge's
/// worker thread can.
class _SlowSettings extends FakeSettings {
  final writes = <bool>[];
  final amountWrites = <bool>[];
  bool failNext = false;
  bool failAmountsNext = false;
  Completer<void> _write = Completer();
  Completer<void> _amountsWrite = Completer();

  void finish() {
    _write.complete();
    _write = Completer();
  }

  void finishAmounts() {
    _amountsWrite.complete();
    _amountsWrite = Completer();
  }

  @override
  Future<void> setDesktopNotifications({required bool value}) async {
    writes.add(value);
    final shouldFail = failNext;
    failNext = false;
    await _write.future;
    if (shouldFail) throw Exception('disk full');
    await super.setDesktopNotifications(value: value);
  }

  @override
  Future<void> setNotificationAmounts({required bool value}) async {
    amountWrites.add(value);
    final shouldFail = failAmountsNext;
    failAmountsNext = false;
    await _amountsWrite.future;
    if (shouldFail) throw Exception('disk full');
    await super.setNotificationAmounts(value: value);
  }
}
