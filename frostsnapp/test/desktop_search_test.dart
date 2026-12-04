import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/coins_table.dart';
import 'package:frostsnap/desktop/table_search.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';

import 'support/coin_fakes.dart' show FakeOutPoint;
import 'support/fake_home.dart' hide FakeOutPoint;
import 'support/fakes.dart';
import 'support/rust_lib.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

void main() {
  setUpAll(initRustLibForTests);

  group('a search', () {
    test('finds rows with every word, case aside', () {
      expect(searchMatches('rent may', ['Rent for May', 'abc']), isTrue);
      expect(searchMatches('rent june', ['Rent for May']), isFalse);
      expect(searchMatches('ABC', [null, 'xabcx']), isTrue);
      expect(searchMatches('  ', [null]), isTrue);
    });

    test('finds an amount in sats or in bitcoin', () {
      final texts = amountSearchTexts(100000);
      expect(texts, ['100000', '0.00100000']);
      expect(searchMatches('0.001', texts), isTrue);
      expect(searchMatches('0.00100000', texts), isTrue);
      expect(searchMatches('0.002', texts), isFalse);
      expect(amountSearchTexts(-250000000), ['-250000000', '-2.50000000']);
    });
  });

  testWidgets('the transactions table shows what the search finds', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final search = TableSearch();
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsContext(
          settings: FakeSettings(),
          child: Scaffold(
            body: TableSearchScope(
              search: search,
              child: TxTable(
                // As the wallet hands them over, built only when shown or found.
                rows: TxRows(
                  unbroadcast: const [],
                  history: [
                    FakeTx('aaaa', delta: 100000),
                    FakeTx('bbbb', delta: 7),
                  ],
                  balance: 100007,
                  labelOf: (tx) => tx.txid == 'aaaa' ? 'Rent' : null,
                ),
                onOpen: (_) {},
                onCopyTxid: (_) {},
                onEditLabel: (_) {},
                onExplore: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('Rent'), findsOneWidget);
    search.query = 'bbbb';
    await tester.pump();
    expect(find.text('Rent'), findsNothing);
    expect(find.text('Received'), findsOneWidget);
    search.query = '0.001';
    await tester.pump();
    expect(find.text('Rent'), findsOneWidget);
    search.query = 'zzz';
    await tester.pump();
    expect(find.text('Nothing matches “zzz”'), findsOneWidget);
  });

  testWidgets('⌘F takes the keyboard to the search, and Esc clears it', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      fakeHome([
        FakeHomeWallet(
          'Savings',
          txState: TxState(
            txs: [FakeTx('aaaa', delta: 1000), FakeTx('bbbb', delta: 2000)],
            balance: 3000,
            untrustedPendingBalance: 0,
          ),
        ),
      ], theme: appTheme(darkColorScheme())),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(Duration.zero);
    }
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    final field = find.byType(TableSearchField);
    final editable = find.descendant(
      of: field,
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);

    await tester.enterText(editable, '0.00002');
    await tester.pump();
    expect(
      find.text('Received'),
      findsOneWidget,
      reason: 'only bbbb is 2,000 sats',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.text('Received'), findsNWidgets(2));
    expect(tester.widget<EditableText>(editable).controller.text, isEmpty);
  }, variant: macOS);

  testWidgets('Select All picks only the coins a search shows', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final search = TableSearch()..query = 'rent';
    final key = GlobalKey<CoinsTableState>();
    Coin coin(String id, String? label) => Coin(
      outpoint: FakeOutPoint(id),
      value: 1000,
      address: 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
      isChange: false,
      derivationIndex: 0,
      confirmationHeight: 100,
      confirmationTime: 1700000000,
      frozen: false,
      label: label,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsContext(
          settings: FakeSettings(),
          child: Scaffold(
            body: TableSearchScope(
              search: search,
              child: CoinsTable(
                key: key,
                coins: [
                  coin('a', 'Rent'),
                  coin('b', 'Food'),
                  coin('c', 'rent'),
                ],
                tipHeight: 105,
                onSpend: (_) {},
                onSetFrozen: (_, _) {},
                onCopyAddress: (_) {},
                onCopyOutpoint: (_) {},
                onEditLabel: (_) {},
                onExplore: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(key.currentState!.selection, {'a', 'c'});
  }, variant: macOS);

  testWidgets('Spend selected spends only the picked coins a search shows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final search = TableSearch();
    final spent = <String>[];
    Coin coin(String id, String label) => Coin(
      outpoint: FakeOutPoint(id),
      value: 1000,
      address: 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
      isChange: false,
      derivationIndex: 0,
      confirmationHeight: 100,
      confirmationTime: 1700000000,
      frozen: false,
      label: label,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsContext(
          settings: FakeSettings(),
          child: Scaffold(
            body: TableSearchScope(
              search: search,
              child: CoinsTable(
                coins: [coin('a', 'Rent'), coin('b', 'Food')],
                tipHeight: 105,
                onSpend: (coins) =>
                    spent.addAll([for (final c in coins) '${c.outpoint}']),
                onSetFrozen: (_, _) {},
                onCopyAddress: (_) {},
                onCopyOutpoint: (_) {},
                onEditLabel: (_) {},
                onExplore: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(Checkbox).at(0));
    await tester.tap(find.byType(Checkbox).at(1));
    await tester.pump();
    search.query = 'rent';
    await tester.pump();
    await tester.tap(find.text('Spend selected'));
    await tester.pump();
    expect(spent, ['a']);
  }, variant: macOS);

  testWidgets('amounts find nothing while the balance is hidden', (
    tester,
  ) async {
    final settings = FakeSettings()..balanceHidden = true;
    final search = TableSearch()..query = '0.001';
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsContext(
          settings: settings,
          child: Scaffold(
            body: TableSearchScope(
              search: search,
              child: TxTable(
                rows: [
                  TxTableRow.canonical(
                    FakeTx('aaaa', delta: 100000),
                    balance: 0,
                    label: 'Rent',
                  ),
                ],
                onOpen: (_) {},
                onCopyTxid: (_) {},
                onEditLabel: (_) {},
                onExplore: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('Nothing matches “0.001”'), findsOneWidget);
    search.query = 'rent';
    await tester.pump();
    expect(find.text('Rent'), findsOneWidget);
  });

  test('a search builds only the transaction rows it finds', () {
    var built = 0;
    final rows = TxRows(
      unbroadcast: const [],
      history: [
        for (var i = 0; i < 50; i++) _CountingTx('tx$i', () => built++),
      ],
      balance: 0,
      labelOf: (tx) => tx.txid == 'tx7' ? 'Rent' : null,
    );
    final found = rows.matching('rent', amounts: true);
    expect([for (final row in found) row.txid], ['tx7']);
    expect(built, 1);
  });

  test('each keystroke reads a transaction\'s label from Rust only once', () {
    var labelReads = 0;
    final rows = TxRows(
      unbroadcast: const [],
      history: [for (var i = 0; i < 20; i++) FakeTx('tx$i', delta: i)],
      balance: 0,
      labelOf: (tx) {
        labelReads++;
        return null;
      },
    );
    rows.matching('t', amounts: true);
    rows.matching('tx', amounts: false);
    rows.matching('tx1', amounts: true);
    expect(labelReads, 20);
  });

  testWidgets(
    'hiding the balance takes amounts out of a search already typed',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final display = StreamController<DisplaySettings>.broadcast();
      addTearDown(display.close);
      await tester.pumpWidget(
        fakeHome(
          [
            FakeHomeWallet(
              'Savings',
              txState: TxState(
                txs: [FakeTx('aaaa', delta: 100000)],
                balance: 100000,
                untrustedPendingBalance: 0,
              ),
            ),
          ],
          theme: appTheme(darkColorScheme()),
          displaySettings: display.stream,
        ),
      );
      display.add(const DisplaySettings(hideBalance: false));
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final editable = find.descendant(
        of: find.byType(TableSearchField),
        matching: find.byType(EditableText),
      );
      await tester.enterText(editable, '0.001');
      await tester.pump();
      expect(find.text('Received'), findsOneWidget);

      display.add(const DisplaySettings(hideBalance: true));
      await tester.pump();
      await tester.pump();
      expect(find.text('Received'), findsNothing);
      expect(find.text('Nothing matches “0.001”'), findsOneWidget);
    },
    variant: macOS,
  );

  testWidgets('⌘F from the search picks its words again, and Esc hands the '
      'keyboard back to the row', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      fakeHome([
        FakeHomeWallet(
          'Savings',
          txState: TxState(
            txs: [FakeTx('aaaa', delta: 1000)],
            balance: 1000,
            untrustedPendingBalance: 0,
          ),
        ),
      ], theme: appTheme(darkColorScheme())),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(Duration.zero);
    }
    final row = Focus.of(tester.element(find.text('Received')));
    row.requestFocus();
    await tester.pump();
    Future<void> cmdF() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
    }

    await cmdF();
    final editable = find.descendant(
      of: find.byType(TableSearchField),
      matching: find.byType(EditableText),
    );
    // Words that keep the row on show, so it can have the keyboard back.
    await tester.enterText(editable, 'aaaa');
    await tester.pump();
    await tester.tap(editable);
    await tester.pump();
    await cmdF();
    final controller = tester.widget<EditableText>(editable).controller;
    expect(
      controller.selection,
      const TextSelection(baseOffset: 0, extentOffset: 4),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, row);
  }, variant: macOS);
}

/// A transaction that counts the rows built for it: building one asks for its recipients.
class _CountingTx extends FakeTx {
  final void Function() onBuilt;

  _CountingTx(super.txid, this.onBuilt)
    : super(delta: -5, outputsMine: const [false]);

  @override
  List<TxOutInfo> recipients() {
    onBuilt();
    return super.recipients();
  }
}
