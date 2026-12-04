import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/payment_notifications.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_list_controller.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/rust_lib.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

TxState state(List<FakeTx> txs) =>
    TxState(txs: txs, balance: 0, untrustedPendingBalance: 0);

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

    setUp(() {
      shown.clear();
      real = PaymentNotifier.show;
      PaymentNotifier.show = (notification) async =>
          shown.add(notification.body);
    });
    tearDown(() => PaymentNotifier.show = real);

    Future<(FakeHomeWallet, FakeSettings)> pumpHome(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final wallet = FakeHomeWallet(
        'Savings',
        txState: state([FakeTx('old', delta: 1000)]),
      );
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
      final (wallet, settings) = await pumpHome(tester);
      settings.notifications = true;
      await arrive(tester, wallet, 'new');
      expect(shown, ['Savings received a payment.']);
      // The same payment confirmed is no news.
      await arrive(tester, wallet, 'new', confirmations: 3);
      expect(shown, hasLength(1));
    }, variant: macOS);

    testWidgets('names the amount once asked, unless the balance is hidden', (
      tester,
    ) async {
      final (wallet, settings) = await pumpHome(tester);
      settings
        ..notifications = true
        ..notificationAmounts_ = true;
      await arrive(tester, wallet, 'one');
      settings.balanceHidden = true;
      await arrive(tester, wallet, 'two');
      expect(shown, [
        'Savings received 0.00002500 BTC.',
        'Savings received a payment.',
      ]);
    }, variant: macOS);
  });

  group('the notifier, further', () {
    final shown = <String>[];
    late Future<void> Function(PaymentNotification) real;

    setUp(() {
      shown.clear();
      real = PaymentNotifier.show;
      PaymentNotifier.show = (notification) async =>
          shown.add(notification.body);
    });
    tearDown(() => PaymentNotifier.show = real);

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
        await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 1));
        expect(shown, isEmpty);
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
      unawaited(askForNotifications());
      await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 0));
      expect(shown, isEmpty);
      answer.complete(true);
      await tester.pump();
      expect(shown, ['Savings received a payment.']);
    }, variant: macOS);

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
      answer.complete(true);
      await tester.pump();
      expect(shown, isEmpty);
    }, variant: macOS);

    testWidgets(
      'a payment first seen a few blocks deep while running is news',
      (tester) async {
        final (wallet, settings) = await pump(tester);
        settings.notifications = true;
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
      await push(tester, wallet, FakeTx('in', delta: null, confirmations: 0));
      expect(shown, isEmpty);
      await push(tester, wallet, FakeTx('in', delta: 5, confirmations: 0));
      expect(shown, ['Savings received a payment.']);
    }, variant: macOS);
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

  testWidgets('says so when the system has notifications off, and asks at '
      'start when they were on before', (tester) async {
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
    expect(asked, ['request', 'request']);
    expect(
      find.text(
        'The system has notifications off for Frostsnap. Turn them on in its '
        'notification settings.',
      ),
      findsOneWidget,
    );
  });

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

  testWidgets('quick switches save in the order they were made', (
    tester,
  ) async {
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
  });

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
  Completer<void> _write = Completer();

  void finish() {
    _write.complete();
    _write = Completer();
  }

  @override
  Future<void> setDesktopNotifications({required bool value}) async {
    writes.add(value);
    await _write.future;
    notifications = value;
  }
}
