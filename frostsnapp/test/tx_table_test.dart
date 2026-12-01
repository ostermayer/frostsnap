import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/app_commands.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/desktop/desktop_wallet_view.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/signing.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/wallet.dart';

import 'support/fakes.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

SigningState signing({
  required int got,
  required int needed,
  bool done = false,
}) {
  DeviceId device(int i) => DeviceId(field0: U8Array33(Uint8List(33)..[0] = i));
  return SigningState(
    sessionId: SignSessionId(field0: U8Array32(Uint8List(32))),
    gotShares: [for (var i = 0; i < got; i++) device(i)],
    neededFrom: [for (var i = 0; i < needed; i++) device(i)],
    finishedSignatures: done
        ? [EncodedSignature(field0: U8Array64(Uint8List(64)))]
        : null,
    connectedButNeedRequest: const [],
  );
}

Future<void> setWindow(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Widget app(Widget child) => MaterialApp(
  home: SettingsContext(
    settings: FakeSettings(),
    child: Scaffold(body: child),
  ),
);

void main() {
  test('running balances end at the current balance', () {
    final txs = [
      FakeTx('c', delta: -300),
      FakeTx('b', delta: 1000),
      FakeTx('a', delta: 500),
    ];
    expect(runningBalances(txs, 1200), [1200, 1500, 500]);
  });

  test('balances stop where a transaction has an unknown effect', () {
    final txs = [
      FakeTx('c', delta: -300),
      FakeTx('b', delta: null),
      FakeTx('a', delta: 500),
    ];
    expect(runningBalances(txs, 1200), [1200, 1500, null]);
  });

  testWidgets('pending and unbroadcast rows', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    final canonical = [
      FakeTx('incoming', delta: 700, confirmations: 0, untrusted: true),
      FakeTx(
        'outgoing',
        delta: -200,
        confirmations: 0,
        outputsMine: [false, true],
      ),
      FakeTx('old', delta: 1000, confirmations: 3),
    ];
    // The header shows 800: the pending incoming 700 is not in it yet.
    final balances = runningBalances(canonical, 800);
    expect(balances, [null, 800, 1000]);

    final rows = [
      TxTableRow.unbroadcast(
        FakeTx('signing', delta: -50, seconds: null),
        signing(got: 1, needed: 2),
      ),
      TxTableRow.unbroadcast(
        FakeTx('signed', delta: -60, seconds: null),
        signing(got: 2, needed: 2, done: true),
      ),
      for (final (i, tx) in canonical.indexed)
        TxTableRow.canonical(tx, balance: balances[i]),
    ];

    expect(
      [for (final row in rows) (row.type, row.status, row.balance)],
      [
        ('Signing…', '1 signature left', null),
        ('Signed', 'Ready to broadcast', null),
        ('Received', 'Pending', null),
        ('Sent', 'Pending', 800),
        ('Received', '3 confirmations', 1000),
      ],
    );

    await tester.pumpWidget(
      app(
        TxTable(
          rows: rows,
          onOpen: (_) {},
          onCopyTxid: (_) {},
          onExplore: (_) {},
        ),
      ),
    );
    expect(find.text('Ready to broadcast'), findsOneWidget);
    expect(find.text('1 signature left'), findsOneWidget);
    expect(find.text('Pending'), findsNWidgets(2));
  });

  test('self-transfer shows the fee only', () {
    final row = TxTableRow.canonical(
      FakeTx('consolidate', delta: -250, outputsMine: [true, true]),
      balance: 5000,
    );
    expect(row.type, 'Self-transfer');
    expect(row.amount, -250);

    final payment = TxTableRow.canonical(
      FakeTx('pay', delta: -10250, outputsMine: [false, true]),
      balance: 5000,
    );
    expect(payment.type, 'Sent');
  });

  test('times under a day are relative, older ones absolute', () {
    final now = DateTime(2026, 11, 30, 12, 0);
    expect(txTimeLabel(null, now), '—');
    expect(txTimeLabel(DateTime(2026, 11, 30, 9, 0), now), '3 hours ago');
    expect(txTimeLabel(DateTime(2026, 11, 28, 7, 5), now), '2026-11-28 07:05');
  });

  testWidgets('a row click opens its details', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    final opened = <String>[];
    await tester.pumpWidget(
      app(
        TxTable(
          rows: [TxTableRow.canonical(FakeTx('abc', delta: 5), balance: 5)],
          onOpen: (row) => opened.add(row.txid),
          onCopyTxid: (_) {},
          onExplore: (_) {},
        ),
      ),
    );
    await tester.tap(find.text('Received'));
    expect(opened, ['abc']);
  });

  testWidgets('context menu lists copy/details/explorer', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    final calls = <String>[];
    await tester.pumpWidget(
      app(
        TxTable(
          rows: [
            TxTableRow.canonical(FakeTx('abc', delta: 5), balance: 5),
            TxTableRow.canonical(FakeTx('def', delta: 7), balance: 0),
          ],
          onOpen: (row) => calls.add('open ${row.txid}'),
          onCopyTxid: (row) => calls.add('copy ${row.txid}'),
          onExplore: (row) => calls.add('explore ${row.txid}'),
        ),
      ),
    );

    await tester.tap(find.text('Received').first, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Copy transaction ID'), findsOneWidget);
    expect(find.text('Show details'), findsOneWidget);
    expect(find.text('View in block explorer'), findsOneWidget);
    await tester.tap(find.text('Copy transaction ID'));
    await tester.pumpAndSettle();

    // The keyboard reaches the same menu from a focused row.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    await tester.tap(find.text('View in block explorer'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Received').first, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show details'));
    await tester.pumpAndSettle();

    expect(calls, ['copy abc', 'explore def', 'open abc']);
  });

  testWidgets(
    'a context menu opened before a refresh acts on the current row',
    (tester) async {
      await setWindow(tester, const Size(1280, 800));
      // Like the wallet view: each refresh builds new rows and a new lookup.
      var opens = <TxTableRow, String>{};
      final opened = <String>[];
      Widget table(String label) {
        final row = TxTableRow.canonical(FakeTx('abc', delta: 5), balance: 5);
        opens = {row: label};
        return app(
          TxTable(
            rows: [row],
            onOpen: (row) => opened.add(opens[row]!),
            onCopyTxid: (_) {},
            onExplore: (_) {},
          ),
        );
      }

      await tester.pumpWidget(table('first'));
      await tester.tap(find.text('Received'), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.pumpWidget(table('refreshed'));
      await tester.tap(find.text('Show details'));
      await tester.pumpAndSettle();
      expect(opened, ['refreshed']);
    },
  );

  // At 840 px the permanent drawer leaves about 536 px for the wallet.
  const narrowestContent = 536.0;

  testWidgets('amounts stay readable at the narrowest desktop width', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    await tester.pumpWidget(
      app(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: narrowestContent,
            height: 400,
            child: TxTable(
              rows: [
                TxTableRow.canonical(FakeTx('abc', delta: -12345), balance: 5),
              ],
              onOpen: (_) {},
              onCopyTxid: (_) {},
              onExplore: (_) {},
            ),
          ),
        ),
      ),
    );
    final amounts = find.descendant(
      of: find.byType(SatoshiText),
      matching: find.byType(RichText),
    );
    expect(amounts, findsNWidgets(2));
    for (final amount in tester.renderObjectList<RenderParagraph>(amounts)) {
      // A faded edge means digits were cut off.
      expect(amount.debugHasOverflowShader, isFalse);
    }
  });

  testWidgets('the header fits the narrowest desktop width', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    Widget header(double width) => app(
      Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: width,
          child: DesktopWalletHeader(
            name: 'Savings',
            // The largest balance there can be, with incoming on top.
            balance: DesktopBalance(
              txStream: Stream.value(
                const TxState(
                  txs: [],
                  balance: 2099999997690000,
                  untrustedPendingBalance: 2100000000,
                ),
              ),
            ),
            outgoing: 1,
            onMore: () {},
          ),
        ),
      ),
    );

    await tester.pumpWidget(header(narrowestContent));
    await tester.pump();
    expect(tester.takeException(), isNull);
    // The keys move into the tooltips to make room for the balance.
    expect(find.text('⌘S'), findsNothing);
    expect(find.byTooltip('Continue (⌘S)'), findsOneWidget);

    await tester.pumpWidget(header(1000));
    expect(find.text('⌘S'), findsOneWidget);
  }, variant: macOS);

  testWidgets('header actions show their keys and run the same commands', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final ran = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: DesktopCommandScope(
          commands: AppCommands(
            send: () => ran.add('send'),
            receive: () => ran.add('receive'),
          ),
          child: Scaffold(
            body: DesktopWalletActions(
              outgoing: 0,
              onMore: () => ran.add('more'),
            ),
          ),
        ),
      ),
    );

    expect(find.text('⌘R'), findsOneWidget);
    expect(find.text('⌘S'), findsOneWidget);
    await tester.tap(find.text('Receive'));
    await tester.tap(find.text('Send'));
    await tester.tap(find.byTooltip('More actions'));
    expect(ran, ['receive', 'send', 'more']);
  }, variant: macOS);

  testWidgets(
    'an unfinished send turns Send into Continue',
    (tester) async {
      await setWindow(tester, const Size(1280, 800));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopWalletActions(outgoing: 2, onMore: () {}),
          ),
        ),
      );
      expect(find.text('Continue'), findsOneWidget);
      expect(find.text('Send'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets('mobile layout still uses TxList', (tester) async {
    Widget body() => MaterialApp(
      home: DesktopLayoutBuilder(
        desktop: (_) => const Text('TxTable'),
        mobile: (_) => const Text('TxList'),
      ),
    );

    await setWindow(tester, const Size(390, 844));
    await tester.pumpWidget(body());
    expect(find.text('TxList'), findsOneWidget);

    await setWindow(tester, const Size(1280, 800));
    await tester.pumpWidget(body());
    expect(find.text('TxTable'), findsOneWidget);
  }, variant: macOS);

  testWidgets(
    'phones keep TxList at any width',
    (tester) async {
      await setWindow(tester, const Size(1280, 800));
      await tester.pumpWidget(
        MaterialApp(
          home: DesktopLayoutBuilder(
            desktop: (_) => const Text('TxTable'),
            mobile: (_) => const Text('TxList'),
          ),
        ),
      );
      expect(find.text('TxList'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
