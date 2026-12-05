import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/addresses_table.dart';
import 'package:frostsnap/desktop/coins_table.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/desktop/table_keyboard.dart';
import 'package:frostsnap/desktop/table_search.dart';
import 'package:frostsnap/desktop/wallet_views.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';

import 'support/coin_fakes.dart' show FakeOutPoint;
import 'support/fake_home.dart' hide FakeOutPoint;
import 'support/fakes.dart';
import 'support/native_menu.dart';
import 'support/rust_lib.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
final linux = TargetPlatformVariant.only(TargetPlatform.linux);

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
            synced: true,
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
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);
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
                // Through TxRows, as the wallet table uses it.
                rows: TxRows(
                  unbroadcast: const [],
                  history: [FakeTx('aaaa', delta: 100000)],
                  balance: 100000,
                  labelOf: (_) => 'Rent',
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
                synced: true,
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
            synced: true,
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

  testWidgets(
    'the addresses table filters rows and hides the unused gap while searching',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final settings = FakeSettings();
      final search = TableSearch();
      const rows = [
        AddressRow(
          index: 0,
          address: 'bc1qusedaddr',
          isChange: false,
          used: true,
          txCount: 1,
          balance: 100000,
          isNext: false,
          label: 'Rent',
        ),
        AddressRow(
          index: 1,
          address: 'bc1qnextaddr',
          isChange: false,
          used: false,
          txCount: 0,
          balance: 0,
          isNext: true,
          label: 'Savings',
        ),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: settings,
            child: Scaffold(
              body: TableSearchScope(
                search: search,
                child: AddressesTable(
                  rowsFor: (_) => rows,
                  scanAhead: 50,
                  onCopy: (_) {},
                  onEditLabel: (_) {},
                  onVerify: (_) {},
                  onShowInReceive: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.byKey(const Key('address-gap')), findsOneWidget);

      search.query = 'nextaddr';
      await tester.pump();
      expect(find.text('Savings'), findsOneWidget);
      expect(find.text('Rent'), findsNothing);
      expect(find.byKey(const Key('address-gap')), findsNothing);

      search.query = '0.001';
      await tester.pump();
      expect(find.text('Rent'), findsOneWidget);
      expect(find.text('Savings'), findsNothing);

      settings.balanceHidden = true;
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsContext(
            settings: settings,
            child: Scaffold(
              body: TableSearchScope(
                search: search,
                searchesAmounts: false,
                child: AddressesTable(
                  rowsFor: (_) => rows,
                  scanAhead: 50,
                  onCopy: (_) {},
                  onEditLabel: (_) {},
                  onVerify: (_) {},
                  onShowInReceive: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text('Nothing matches “0.001”'), findsOneWidget);

      search.query = '';
      await tester.pump();
      expect(find.byKey(const Key('address-gap')), findsOneWidget);
    },
  );

  testWidgets('an open addresses row menu ignores a row that leaves the search', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final search = TableSearch()..query = 'rent';
    final copied = <String>[];
    Widget table(String label) => MaterialApp(
      home: SettingsContext(
        settings: FakeSettings(),
        child: Scaffold(
          body: TableSearchScope(
            search: search,
            child: AddressesTable(
              rowsFor: (_) => [
                AddressRow(
                  index: 0,
                  address: 'bc1qone',
                  isChange: false,
                  used: false,
                  txCount: 0,
                  balance: 0,
                  isNext: true,
                  label: label,
                ),
                const AddressRow(
                  index: 1,
                  address: 'bc1qtwo',
                  isChange: false,
                  used: false,
                  txCount: 0,
                  balance: 0,
                  isNext: false,
                  label: 'Rent backup',
                ),
              ],
              scanAhead: 50,
              onCopy: (row) => copied.add(row.address),
              onEditLabel: (_) {},
              onVerify: (_) {},
              onShowInReceive: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpWidget(table('Rent'));
    await tester.tap(find.text('Rent'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Copy address'), findsOneWidget);

    // A wallet update renames the row out of the search while its menu is open.
    await tester.pumpWidget(table('Food'));
    await tester.pump();
    await tester.tap(find.text('Copy address'));
    await tester.pumpAndSettle();
    expect(copied, isEmpty);
  });

  testWidgets(
    'Esc after clicking search, clicking outside, or hiding a row keeps shortcuts working',
    (tester) async {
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
              synced: true,
            ),
            coins: [
              Coin(
                outpoint: FakeOutPoint('coin0'),
                value: 1000,
                address: 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
                isChange: false,
                derivationIndex: 0,
                confirmationHeight: 100,
                confirmationTime: 1700000000,
                frozen: false,
                label: 'Rent',
              ),
              Coin(
                outpoint: FakeOutPoint('coin1'),
                value: 2000,
                address:
                    'bc1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3qccfmv3',
                isChange: false,
                derivationIndex: 1,
                confirmationHeight: 100,
                confirmationTime: 1700000000,
                frozen: false,
                label: 'Food',
              ),
            ],
          ),
        ], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final editable = find.descendant(
        of: find.byType(TableSearchField),
        matching: find.byType(EditableText),
      );
      Future<void> cmd(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
      }

      // Click search directly (no _returnTo), then press Esc, then Cmd+F -> Esc
      // again so a saved enclosing FocusScopeNode cannot bounce focus back in.
      await tester.tap(editable);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);

      await cmd(LogicalKeyboardKey.keyF);
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);

      // App shortcuts must still work.
      await cmd(LogicalKeyboardKey.digit2);
      expect(find.byType(CoinsTable), findsOneWidget);

      // Click search, then click non-focusable space outside it.
      await tester.tap(editable);
      await tester.pump();
      await tester.tapAt(const Offset(500, 30));
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);
      await cmd(LogicalKeyboardKey.keyF);
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);

      // Focus one of two coin rows, press Cmd+F, filter the row away, then press Esc:
      // search must lose focus and Cmd+A must select both coins, not just coin0.
      await tester.tap(find.text('Rent'));
      await tester.pump();
      final coinsState = tester.state<CoinsTableState>(find.byType(CoinsTable));
      expect(coinsState.selection, {'coin0'});
      await cmd(LogicalKeyboardKey.keyF);
      await tester.enterText(editable, 'zzz');
      await tester.pump();
      expect(find.text('Nothing matches “zzz”'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);

      await cmd(LogicalKeyboardKey.keyA);
      expect(coinsState.selection, {'coin0', 'coin1'});
      await cmd(LogicalKeyboardKey.digit1);
      await tester.pump();
      expect(find.byType(TxTable), findsOneWidget);
    },
    variant: macOS,
  );

  testWidgets(
    'leaving search on Coins keeps Select All, Edit > Select All, and arrow keys working',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final menu = NativeMenu(tester);
      await tester.pumpWidget(
        fakeHome([
          FakeHomeWallet(
            'Savings',
            txState: TxState(
              txs: [FakeTx('aaaa', delta: 1000)],
              balance: 1000,
              untrustedPendingBalance: 0,
              synced: true,
            ),
            coins: [
              Coin(
                outpoint: FakeOutPoint('coin0'),
                value: 1000,
                address: 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
                isChange: false,
                derivationIndex: 0,
                confirmationHeight: 100,
                confirmationTime: 1700000000,
                frozen: false,
                label: 'Rent',
              ),
              Coin(
                outpoint: FakeOutPoint('coin1'),
                value: 2000,
                address:
                    'bc1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3qccfmv3',
                isChange: false,
                derivationIndex: 1,
                confirmationHeight: 100,
                confirmationTime: 1700000000,
                frozen: false,
                label: 'Food',
              ),
            ],
          ),
        ], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final editable = find.descendant(
        of: find.byType(TableSearchField),
        matching: find.byType(EditableText),
      );
      Future<void> cmd(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
      }

      bool rowHasFocus() {
        final ctx = FocusManager.instance.primaryFocus?.context;
        return ctx != null &&
            ctx.findAncestorWidgetOfExactType<TableRows>() != null;
      }

      // Switch to Coins.
      await cmd(LogicalKeyboardKey.digit2);
      await tester.pump();
      expect(find.byType(CoinsTable), findsOneWidget);

      // Trigger 1: click search on Coins, press Esc -> Cmd+A and ArrowDown work.
      await tester.tap(editable);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);
      await cmd(LogicalKeyboardKey.keyA);
      expect(tester.state<CoinsTableState>(find.byType(CoinsTable)).selection, {
        'coin0',
        'coin1',
      });
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(rowHasFocus(), isTrue);

      // Trigger 2: filter Coins in search, click empty space outside -> Edit > Select All
      // picks only the filtered coin, and ArrowDown moves onto its row.
      await tester.tap(editable);
      await tester.pump();
      await tester.enterText(editable, 'rent');
      await tester.pump();
      await tester.tapAt(const Offset(500, 30));
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);
      await menu.select(tester, 'Select All');
      expect(tester.state<CoinsTableState>(find.byType(CoinsTable)).selection, {
        'coin0',
      });
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(rowHasFocus(), isTrue);

      // Clear search and switch back to Transactions for Trigger 3.
      await cmd(LogicalKeyboardKey.keyF);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await cmd(LogicalKeyboardKey.digit1);
      await tester.pump();
      expect(find.byType(TxTable), findsOneWidget);

      // Trigger 3: Cmd+F on Transactions, Cmd+2 to Coins while searching, then Esc ->
      // Cmd+A selects both coins and ArrowDown focuses the first row.
      await cmd(LogicalKeyboardKey.keyF);
      await cmd(LogicalKeyboardKey.digit2);
      await tester.pump();
      expect(find.byType(CoinsTable), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);
      await cmd(LogicalKeyboardKey.keyA);
      expect(tester.state<CoinsTableState>(find.byType(CoinsTable)).selection, {
        'coin0',
        'coin1',
      });
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(rowHasFocus(), isTrue);
    },
    variant: macOS,
  );

  testWidgets(
    'F10 still opens the menu bar after Esc leaves a clicked search',
    (tester) async {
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
              synced: true,
            ),
          ),
        ], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final editable = find.descendant(
        of: find.byType(TableSearchField),
        matching: find.byType(EditableText),
      );
      await tester.tap(editable);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.f10);
      await tester.pumpAndSettle();
      expect(find.text('New or Restore Wallet…'), findsOneWidget);
    },
    variant: linux,
  );

  testWidgets(
    'clearing search from outside the field does not steal focus back to a stale row',
    (tester) async {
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
              synced: true,
            ),
          ),
        ], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final rows = find.text('Received');
      final firstRow = Focus.of(tester.element(rows.first));
      final secondRow = Focus.of(tester.element(rows.last));
      firstRow.requestFocus();
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      final editable = find.descendant(
        of: find.byType(TableSearchField),
        matching: find.byType(EditableText),
      );
      await tester.enterText(editable, '0.0000');
      await tester.pump();

      // Move focus elsewhere normally, then click the Clear search button.
      secondRow.requestFocus();
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, secondRow);

      await tester.tap(find.byTooltip('Clear search'));
      await tester.pump();
      expect(tester.widget<EditableText>(editable).controller.text, isEmpty);
      expect(FocusManager.instance.primaryFocus, secondRow);
    },
    variant: macOS,
  );

  testWidgets(
    'macOS menu items and view or balance shortcuts work while searching',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final menu = NativeMenu(tester);
      await tester.pumpWidget(
        fakeHome([
          FakeHomeWallet(
            'Savings',
            txState: TxState(
              txs: [FakeTx('aaaa', delta: 1000)],
              balance: 1000,
              untrustedPendingBalance: 0,
              synced: true,
            ),
          ),
        ], theme: appTheme(darkColorScheme())),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(Duration.zero);
      }
      final settings =
          SettingsContext.of(
                tester.element(find.byType(TableSearchField)),
              )!.settings
              as FakeSettings;
      final editable = find.descendant(
        of: find.byType(TableSearchField),
        matching: find.byType(EditableText),
      );

      await tester.tap(editable);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);

      // Non-search macOS key equivalents are stripped while searching so AppKit
      // cannot fire them, while the menu items remain clickable and view/balance
      // shortcuts stay registered.
      for (final label in [
        'Send…',
        'Receive…',
        'New or Restore Wallet…',
        'Open PSBT…',
        'Settings…',
      ]) {
        expect(
          menu.item(label)!['shortcutTrigger'],
          isNull,
          reason: '$label must not register a macOS key equivalent in search',
        );
        expect(
          menu.item(label)!['enabled'],
          isTrue,
          reason: '$label must remain clickable from the menu bar',
        );
      }
      for (final label in [
        'Transactions',
        'Coins',
        'Addresses',
        'Hide Balance',
        'Find…',
      ]) {
        expect(
          menu.item(label)!['shortcutTrigger'],
          isNotNull,
          reason: '$label keeps its macOS key equivalent in search',
        );
      }

      // Native menu selections run even while the search field keeps focus.
      await menu.select(tester, 'Coins');
      expect(find.byType(CoinsTable), findsOneWidget);
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);

      await menu.select(tester, 'Hide Balance');
      expect(settings.balanceHidden, isTrue);

      // View and balance keyboard shortcuts work while searching.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit3);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      expect(find.byType(AddressesTable), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      expect(settings.balanceHidden, isFalse);

      // Leaving search restores the full macOS key equivalents.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isFalse);
      for (final label in [
        'Send…',
        'Receive…',
        'New or Restore Wallet…',
        'Open PSBT…',
        'Settings…',
      ]) {
        expect(
          menu.item(label)!['shortcutTrigger'],
          isNotNull,
          reason:
              '$label restores its macOS key equivalent after leaving search',
        );
      }
    },
    variant: macOS,
  );

  testWidgets('Linux keyboard menu commands run while searching', (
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
            txs: [FakeTx('aaaa', delta: 1000)],
            balance: 1000,
            untrustedPendingBalance: 0,
            synced: true,
          ),
        ),
      ], theme: appTheme(darkColorScheme())),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(Duration.zero);
    }
    final editable = find.descendant(
      of: find.byType(TableSearchField),
      matching: find.byType(EditableText),
    );
    await tester.tap(editable);
    await tester.pump();
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);

    // Open File, move to View, down to Coins, press Enter.
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(CoinsTable), findsOneWidget);
  }, variant: linux);

  testWidgets('swapping TableSearch rebinds the field without leaking', (
    tester,
  ) async {
    final first = TableSearch()..query = 'one';
    final second = TableSearch()..query = 'two';
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: TableSearchField(search: first)),
      ),
    );
    final editable = find.byType(EditableText);
    expect(tester.widget<EditableText>(editable).controller.text, 'one');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: TableSearchField(search: second)),
      ),
    );
    expect(tester.widget<EditableText>(editable).controller.text, 'two');

    second.query = 'updated';
    await tester.pump();
    expect(tester.widget<EditableText>(editable).controller.text, 'updated');

    first.query = 'stale';
    await tester.pump();
    expect(tester.widget<EditableText>(editable).controller.text, 'updated');

    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    expect(() => first.query = 'after dispose', returnsNormally);
  });

  test('disposing WalletViews disposes its table searches', () {
    final views = WalletViews();
    final keyId = KeyId(field0: U8Array32(Uint8List(32)..[0] = 7));
    final walletSearch = views.searchOf(keyId);
    views.dispose();
    expect(() => walletSearch.addListener(() {}), throwsFlutterError);
  });

  testWidgets('an empty search field omits suffixIcon', (tester) async {
    tester.view.physicalSize = desktopMinWindowSize;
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
            synced: true,
          ),
        ),
      ], theme: appTheme(darkColorScheme())),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(Duration.zero);
    }
    final textField = tester.widget<TextField>(
      find.descendant(
        of: find.byType(TableSearchField),
        matching: find.byType(TextField),
      ),
    );
    expect(textField.decoration?.suffixIcon, isNull);
  }, variant: macOS);

  testWidgets(
    'at 2.5x text scale in the smallest window, the search field keeps typing width',
    (tester) async {
      tester.view.physicalSize = desktopMinWindowSize;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 2.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      // Ignore overflows inside the unchanged mobile drawer, as desktop_window_test does.
      final overflows = <String>[];
      final previous = FlutterError.onError;
      FlutterError.onError = (details) {
        final inDrawer = (details.informationCollector?.call() ?? const []).any(
          (node) =>
              node.value is DebugCreator &&
              (node.value as DebugCreator).element
                      .findAncestorWidgetOfExactType<WalletDrawer>() !=
                  null,
        );
        if (!inDrawer) overflows.add(details.exceptionAsString());
      };
      try {
        await tester.pumpWidget(
          fakeHome([
            FakeHomeWallet(
              'Savings',
              txState: TxState(
                txs: [FakeTx('aaaa', delta: 1000)],
                balance: 1000,
                untrustedPendingBalance: 0,
                synced: true,
              ),
            ),
          ], theme: appTheme(darkColorScheme())),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(Duration.zero);
        }
      } finally {
        FlutterError.onError = previous;
      }
      expect(overflows, isEmpty);
      final editable = find.descendant(
        of: find.byType(TableSearchField),
        matching: find.byType(EditableText),
      );
      expect(tester.getSize(editable).width, greaterThanOrEqualTo(150));
    },
    variant: macOS,
  );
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
