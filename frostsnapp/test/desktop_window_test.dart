import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/addresses_table.dart';
import 'package:frostsnap/desktop/coins_table.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/device_action_fullscreen_dialog.dart';
import 'package:frostsnap/desktop/desktop_wallet_view.dart';
import 'package:frostsnap/desktop/status_bar.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/desktop/wallet_views.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:google_fonts/google_fonts.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/rust_lib.dart';

final desktops = TargetPlatformVariant({
  TargetPlatform.macOS,
  TargetPlatform.windows,
  TargetPlatform.linux,
});
final phones = TargetPlatformVariant({
  TargetPlatform.android,
  TargetPlatform.iOS,
});

const btc = 100000000;

/// The busiest screen a wallet shows: both banners, a pending incoming
/// amount, a transaction waiting to broadcast, and amounts up to 99 BTC.
FakeHomeWallet busiestWallet({
  Set<String> refuseFreezing = const {},
}) => FakeHomeWallet(
  'Family savings',
  refuseFreezing: refuseFreezing,
  backupsUnfinished: true,
  strandedCoins: 2,
  unbroadcasted: [
    FakeTx('unsent', delta: -(12 * btc + 34567890), seconds: null),
  ],
  coins: [
    for (var i = 0; i < 12; i++)
      Coin(
        outpoint: FakeOutPoint('${'ab' * 32}:$i'),
        value: 12 * btc + 34567890 - i,
        address:
            'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr',
        isChange: i.isOdd,
        derivationIndex: 100 + i,
        confirmationHeight: i == 0 ? null : 285123 - i * 1000,
        confirmationTime: i == 0 ? null : 1700000000,
        frozen: i == 1,
      ),
  ],
  receiveRows: [
    for (var i = 0; i <= 120; i++)
      AddressRow(
        index: i,
        address:
            'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr',
        isChange: false,
        used: i < 119,
        txCount: i < 119 ? 12 : 0,
        balance: i < 119 ? 12 * btc + 34567890 : 0,
        isNext: i == 120,
      ),
  ],
  changeRows: const [],
  txState: TxState(
    txs: [
      for (var i = 0; i < 12; i++)
        FakeTx(
          'tx$i',
          // Running balances stay two-digit, like the amounts.
          delta: i.isEven ? 12 * btc + 34567890 : -(10 * btc + 12345678),
          // Pending, then up to six-digit counts for the oldest.
          confirmations: i == 0 ? 0 : 123456 ~/ (12 - i),
          outputsMine: i == 2 ? [true, true] : [false, true],
        ),
    ],
    balance: 99 * btc + 99999999,
    untrustedPendingBalance: 1 * btc + 23456789,
  ),
);

Future<void> loadAppFonts(WidgetTester tester) async {
  GoogleFonts.config.allowRuntimeFetching = false;
  await tester.runAsync(
    () => GoogleFonts.pendingFonts([
      GoogleFonts.notoSansMono(),
      GoogleFonts.notoSansTextTheme(),
    ]),
  );
}

/// Three wallets in the sidebar, the busiest one selected.
Future<void> pumpHome(WidgetTester tester, Size window) async {
  tester.view.physicalSize = window;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  // A fresh app each time: a dialog left open would swallow the keys.
  await tester.pumpWidget(const SizedBox());
  final quiet = TxState(txs: const [], balance: 0, untrustedPendingBalance: 0);
  await tester.pumpWidget(
    fakeHome([
      busiestWallet(),
      FakeHomeWallet('Spending', txState: quiet),
      FakeHomeWallet('Cold storage', txState: quiet),
    ], theme: appTheme(darkColorScheme())),
  );
  // Let the fake streams land.
  for (var i = 0; i < 3; i++) {
    await tester.pump(Duration.zero);
  }
}

/// The server URL may shorten: it is user-configurable and any length, and
/// the server sheet it opens shows it in full.
///
/// A full address shows where it fits, and shortens where it does not.
const _mayShorten = {
  'ssl://bitcoin-mainnet.blockstream.info:50002',
  'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr',
};

final _layoutErrors = <String>[];

/// Runs [body] with overflow reports kept for [cutOff] rather than failing
/// the test, so a search can try windows that are too small.
Future<T> collectingOverflows<T>(Future<T> Function() body) async {
  final previous = FlutterError.onError;
  FlutterError.onError = (details) =>
      _layoutErrors.add(details.exceptionAsString());
  try {
    return await body();
  } finally {
    FlutterError.onError = previous;
  }
}

/// Everything on screen that is cut off, overflowing or shrunk to fit.
List<String> cutOff(WidgetTester tester) {
  final problems = [..._layoutErrors];
  _layoutErrors.clear();
  for (final text in tester.renderObjectList<RenderParagraph>(
    find.byType(RichText),
  )) {
    final oneLine = !text.softWrap || text.maxLines == 1;
    final needed = text.getMaxIntrinsicWidth(double.infinity);
    final shortened = oneLine && text.size.width + 0.5 < needed;
    if (shortened && !_mayShorten.contains(text.text.toPlainText())) {
      problems.add('cut: "${text.text.toPlainText()}"');
    }
  }
  for (final box in tester.renderObjectList<RenderFittedBox>(
    find.byType(FittedBox),
  )) {
    final child = box.child;
    if (child != null && child.size.width > box.size.width + 0.5) {
      problems.add('shrunk to fit');
    }
  }
  return problems;
}

/// Rows of the shown table, transactions by default, shown in full.
int visibleRows(WidgetTester tester, [Type table = TxTable]) {
  final rows = find.descendant(
    of: find.byType(table),
    matching: find.byType(ListView),
  );
  final list = tester.getRect(rows);
  return tester
      .widgetList(find.descendant(of: rows, matching: find.byType(InkWell)))
      .map((row) => tester.getRect(find.byWidget(row)))
      .where((row) => row.top >= list.top && row.bottom <= list.bottom + 0.5)
      .length;
}

/// Enough of the history to read it as a table.
const minimumRows = 5;

/// Whether the sidebar shows every destination down to Settings.
bool sidebarFits(WidgetTester tester) {
  final sidebar = tester.getRect(
    find.descendant(
      of: find.byType(WalletDrawer),
      matching: find.byType(ListView),
    ),
  );
  final settings = tester.getRect(
    find.widgetWithText(NavigationDrawerDestination, 'Settings'),
  );
  return settings.bottom <= sidebar.bottom + 0.5;
}

/// The tallest device prompt, "Record key backup", as
/// `device_action_backup.dart` builds it.
Future<void> showTallestPrompt(WidgetTester tester) async {
  final context = tester.element(find.byType(DesktopWalletView));
  final controller = FullscreenActionDialogController<bool>(
    context: context,
    devices: [plugged.id],
    title: 'Record key backup',
    body: (context) {
      final style = Theme.of(context).textTheme.bodyLarge;
      return Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              Text(
                'The device is displaying the key backup. Write down the:',
                style: style,
              ),
              Text('1. Key number', style: style),
              Text('2. All 25 words in order', style: style),
              const Text(
                'This key backup is secret information. Anyone with access '
                'to 2 of the 3 keys can steal all your bitcoin.',
              ),
            ],
          ),
        ),
      );
    },
    actionButtons: [
      OutlinedButton(onPressed: () {}, child: const Text('Cancel')),
      const DeviceActionHint(label: 'Write down backup', icon: Icons.edit_note),
    ],
  );
  addTearDown(controller.dispose);
  await tester.pumpAndSettle();
}

/// Switches the view with its key, as the user would.
Future<void> press(WidgetTester tester, LogicalKeyboardKey digit) async {
  final modifier = defaultTargetPlatform == TargetPlatform.macOS
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(digit);
  await tester.sendKeyUpEvent(modifier);
  await settle(tester);
}

/// A view's table subscribes to the wallet's stream when it appears; let
/// the replayed state land.
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 2; i++) {
    await tester.pump(Duration.zero);
  }
}

/// Every wallet view shows in full, each with enough rows.
Future<bool> everyViewFits(WidgetTester tester) async {
  if (!fitsAll(tester)) return false;
  for (final (digit, table) in [
    (LogicalKeyboardKey.digit2, CoinsTable),
    (LogicalKeyboardKey.digit3, AddressesTable),
  ]) {
    await press(tester, digit);
    if (cutOff(tester).isNotEmpty || visibleRows(tester, table) < minimumRows) {
      return false;
    }
  }
  await press(tester, LogicalKeyboardKey.digit1);
  return true;
}

/// The whole desktop window shows in full.
bool fitsAll(WidgetTester tester) =>
    cutOff(tester).isEmpty &&
    visibleRows(tester) >= minimumRows &&
    sidebarFits(tester);

/// The smallest window, in steps of [step], at which [fits] holds, assuming
/// it holds at [high] and that bigger never hurts.
Future<double> smallest(
  double low,
  double high,
  Future<bool> Function(double) fits, {
  double step = 1,
}) async {
  while (high - low > step) {
    final mid = ((low + high) / 2).roundToDouble();
    if (await fits(mid)) {
      high = mid;
    } else {
      low = mid;
    }
  }
  return high;
}

void main() {
  setUpAll(initRustLibForTests);

  testWidgets('the minimum is the smallest window that shows everything', (
    tester,
  ) async {
    await loadAppFonts(tester);
    final width = await smallest(
      600,
      1600,
      (w) => collectingOverflows(() async {
        await pumpHome(tester, Size(w, 1200));
        return cutOff(tester).isEmpty;
      }),
    );
    final height = await smallest(
      300,
      1200,
      (h) => collectingOverflows(() async {
        await pumpHome(tester, Size(width, h));
        if (!await everyViewFits(tester)) return false;
        await showTallestPrompt(tester);
        return cutOff(tester).isEmpty;
      }),
    );
    debugPrint('$debugDefaultTargetPlatformOverride needs ${width}x$height');

    // The minimum covers every desktop platform, with a little to spare.
    expect(desktopMinWindowSize.width, inInclusiveRange(width, width + 20));
    expect(desktopMinWindowSize.height, greaterThanOrEqualTo(height));
  }, variant: desktops);

  testWidgets('nothing overflows at exactly the minimum size', (tester) async {
    await loadAppFonts(tester);
    final (problems, rows, sidebar) = await collectingOverflows(() async {
      await pumpHome(tester, desktopMinWindowSize);
      final window = cutOff(tester);
      final rows = visibleRows(tester);
      final sidebar = sidebarFits(tester);
      await showTallestPrompt(tester);
      return ([...window, ...cutOff(tester)], rows, sidebar);
    });
    expect(problems, isEmpty);
    expect(rows, greaterThanOrEqualTo(minimumRows));
    expect(sidebar, isTrue);
  }, variant: desktops);

  testWidgets(
    'the desktop layout is chosen at the minimum size on macOS, Windows and Linux',
    (tester) async {
      // Below the minimum too, in case a window manager ignores it.
      for (final window in [desktopMinWindowSize, const Size(800, 600)]) {
        // An 800 px window may overflow; only the layout matters here.
        await collectingOverflows(() => pumpHome(tester, window));
        _layoutErrors.clear();
        expect(find.byType(DesktopWalletView), findsOneWidget);
        expect(find.byType(DesktopStatusBar), findsOneWidget);
        expect(find.byType(TxList), findsNothing);
        expect(find.byType(WalletBottomBar), findsNothing);
      }
    },
    variant: desktops,
  );

  testWidgets('phone layout still at 390x844 on Android and iOS', (
    tester,
  ) async {
    await pumpHome(tester, const Size(390, 844));
    expect(find.byType(TxList), findsOneWidget);
    expect(find.byType(WalletBottomBar), findsOneWidget);
    expect(find.byType(DesktopWalletView), findsNothing);
    expect(find.byType(DesktopStatusBar), findsNothing);
  }, variant: phones);

  test('native windows open at the default size and keep the minimum', () {
    final min = desktopMinWindowSize;
    final open = desktopDefaultWindowSize;
    String read(String path) => File(path).readAsStringSync();
    void has(String path, String code) =>
        expect(read(path), contains(code), reason: path);

    has(
      'macos/Runner/MainFlutterWindow.swift',
      'setContentSize(NSSize(width: ${open.width.toInt()}, height: ${open.height.toInt()}))',
    );
    has(
      'macos/Runner/MainFlutterWindow.swift',
      'contentMinSize = NSSize(width: ${min.width.toInt()}, height: ${min.height.toInt()})',
    );
    has(
      'macos/Runner/Base.lproj/MainMenu.xib',
      'key="contentRect" x="335" y="390" width="${open.width.toInt()}" height="${open.height.toInt()}"',
    );
    has(
      'windows/runner/main.cpp',
      'Win32Window::Size size(${open.width.toInt()}, ${open.height.toInt()});',
    );
    has(
      'windows/runner/main.cpp',
      'window.SetMinimumSize(Win32Window::Size(${min.width.toInt()}, ${min.height.toInt()}));',
    );
    has(
      'linux/runner/my_application.cc',
      'gtk_window_set_default_size(window, ${open.width.toInt()}, ${open.height.toInt()});',
    );
    has(
      'linux/runner/my_application.cc',
      'gtk_widget_set_size_request(GTK_WIDGET(view), ${min.width.toInt()}, ${min.height.toInt()});',
    );
  });

  WalletView stripView(WidgetTester tester) => tester
      .widget<SegmentedButton<WalletView>>(
        find.byType(SegmentedButton<WalletView>),
      )
      .selected
      .single;

  testWidgets('⌘2 and ⌘3 switch the wallet view, and the strip agrees', (
    tester,
  ) async {
    await loadAppFonts(tester);
    await pumpHome(tester, desktopDefaultWindowSize);
    expect(stripView(tester), WalletView.transactions);

    await press(tester, LogicalKeyboardKey.digit2);
    expect(find.byType(CoinsTable), findsOneWidget);
    expect(stripView(tester), WalletView.coins);

    await press(tester, LogicalKeyboardKey.digit3);
    expect(find.byType(AddressesTable), findsOneWidget);
    expect(stripView(tester), WalletView.addresses);

    await tester.tap(
      find.descendant(
        of: find.byType(SegmentedButton<WalletView>),
        matching: find.text('Transactions'),
      ),
    );
    await settle(tester);
    expect(find.byType(TxTable), findsOneWidget);
    expect(stripView(tester), WalletView.transactions);
  }, variant: desktops);

  testWidgets('every wallet view fits at the minimum size', (tester) async {
    await loadAppFonts(tester);
    for (final (digit, table) in [
      (LogicalKeyboardKey.digit2, CoinsTable),
      (LogicalKeyboardKey.digit3, AddressesTable),
    ]) {
      final (problems, rows) = await collectingOverflows(() async {
        await pumpHome(tester, desktopMinWindowSize);
        await press(tester, digit);
        return (cutOff(tester), visibleRows(tester, table));
      });
      expect(problems, isEmpty, reason: '$table');
      expect(rows, greaterThanOrEqualTo(minimumRows), reason: '$table');
    }
  }, variant: desktops);

  testWidgets(
    'freezing several reports the ones that failed',
    (tester) async {
      await loadAppFonts(tester);
      final wallet = busiestWallet(refuseFreezing: {'${'ab' * 32}:3'});
      tester.view.physicalSize = desktopDefaultWindowSize;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        fakeHome([wallet], theme: appTheme(darkColorScheme())),
      );
      await settle(tester);
      await press(tester, LogicalKeyboardKey.digit2);

      final modifier = defaultTargetPlatform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.tap(find.byKey(ValueKey('coin ${'ab' * 32}:2')));
      await tester.sendKeyDownEvent(modifier);
      await tester.tap(find.byKey(ValueKey('coin ${'ab' * 32}:3')));
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();
      await tester.tap(find.text('Freeze selected'));
      await tester.pump();

      expect(wallet.frozenCalls, ['${'ab' * 32}:2 frozen: true']);
      expect(
        find.textContaining("Couldn't freeze 1 of 2 coins"),
        findsOneWidget,
      );
      // The table shows what the wallet says, not what was asked: the one
      // coin frozen in the fixture is still the only one.
      expect(find.text('Frozen'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'copying a receive address hands it out, like Receive does',
    (tester) async {
      await loadAppFonts(tester);
      final wallet = busiestWallet();
      tester.view.physicalSize = desktopDefaultWindowSize;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        fakeHome([wallet], theme: appTheme(darkColorScheme())),
      );
      await settle(tester);
      await press(tester, LogicalKeyboardKey.digit3);
      final reads = wallet.addressReads;

      // The last row is the next address.
      await tester.dragUntilVisible(
        find.text('120'),
        find.byType(ListView).last,
        const Offset(0, -400),
      );
      await tester.tap(find.text('120'), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy address'));
      await settle(tester);

      expect(wallet.shared, [120]);
      expect(
        wallet.addressReads,
        greaterThan(reads),
        reason: 'the table re-reads, so Next moves on',
      );
      await tester.pump(const Duration(seconds: 3));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
