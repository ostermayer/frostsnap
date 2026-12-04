import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/addresses_table.dart';
import 'package:frostsnap/desktop/coins_table.dart';
import 'package:frostsnap/desktop/table_columns.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/lib.dart';

import 'support/coin_fakes.dart' show FakeOutPoint;
import 'support/fakes.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

Future<void> setWindow(
  WidgetTester tester, [
  Size size = const Size(1280, 800),
]) async {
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

TxTableRow txRow(String txid, int amount, {int seconds = 1700000000}) =>
    TxTableRow.canonical(
      FakeTx(txid, delta: amount, seconds: seconds),
      balance: 0,
    );

TxTable txTable(
  List<TxTableRow> rows, {
  TableLayoutStore? store,
  List<String>? calls,
}) => TxTable(
  rows: rows,
  layoutStore: store,
  onOpen: (row) => calls?.add('open ${row.txid}'),
  onCopyTxid: (row) => calls?.add('copy ${row.txid}'),
  onEditLabel: (_) {},
  onExplore: (_) {},
);

Coin coin(String key, int value, {int? height = 100, bool change = false}) =>
    Coin(
      outpoint: FakeOutPoint(key),
      value: value,
      address: 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
      isChange: change,
      derivationIndex: 0,
      confirmationHeight: height,
      confirmationTime: height == null ? null : 1700000000,
      frozen: false,
    );

/// A coins table that asks for nothing anyone checks.
CoinsTable coinsTable(GlobalKey<CoinsTableState> key, List<Coin> coins) =>
    CoinsTable(
      key: key,
      coins: coins,
      tipHeight: 105,
      onSpend: (_) {},
      onSetFrozen: (_, _) {},
      onCopyAddress: (_) {},
      onCopyOutpoint: (_) {},
      onEditLabel: (_) {},
      onExplore: (_) {},
    );

/// Settings whose layout writes each wait for [finishWrite], as a write on the bridge's worker
/// thread can.
class _SlowSettings extends FakeSettings {
  final written = <TableLayout>[];
  Completer<void> _write = Completer();

  void finishWrite() {
    _write.complete();
    _write = Completer();
  }

  @override
  TableLayout? tableLayout({
    required KeyId wallet,
    required DesktopTable table,
  }) => written.lastOrNull;

  @override
  Future<void> setTableLayout({
    required KeyId wallet,
    required DesktopTable table,
    required TableLayout layout,
  }) async {
    written.add(layout);
    await _write.future;
  }
}

/// The txids of the transaction rows on screen, top to bottom.
List<String> shownTxids(WidgetTester tester, List<TxTableRow> rows) {
  final shown = [
    for (final row in rows)
      if (find
          .text(txTimeLabel(row.time, DateTime.now()))
          .evaluate()
          .isNotEmpty)
        (
          tester
              .getTopLeft(
                find.text(txTimeLabel(row.time, DateTime.now())).first,
              )
              .dy,
          row.txid,
        ),
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  return [for (final (_, txid) in shown) txid];
}

void main() {
  group('the layout controller', () {
    final columns = [
      TableColumn<int>(
        id: 'value',
        title: 'Value',
        width: 100,
        minWidth: 40,
        compare: (a, b) => a.compareTo(b),
      ),
      TableColumn<int>(
        id: 'parity',
        title: 'Parity',
        width: 100,
        minWidth: 40,
        compare: (a, b) => (a % 2) - (b % 2),
      ),
      const TableColumn<int>(
        id: 'label',
        title: 'Label',
        minWidth: 100,
        flexible: true,
      ),
    ];
    const natural = ColumnSort(column: 'value', ascending: false);

    test('rows in their own order are left as they came', () {
      final layout = TableLayoutController(
        columns: columns,
        naturalSort: natural,
      );
      final rows = [3, 2, 1];
      expect(identical(layout.sorted(rows), rows), isTrue);
    });

    test(
      'a click sorts ascending, a second click descending, ties keep their order',
      () {
        final layout = TableLayoutController(
          columns: columns,
          naturalSort: natural,
        );
        final rows = [5, 4, 3, 2, 1];
        layout.sortBy(columns[1]);
        expect(layout.sorted(rows), [4, 2, 5, 3, 1]);
        layout.sortBy(columns[1]);
        expect(layout.sorted(rows), [5, 3, 1, 4, 2]);
        // The natural column turned around reads the rows back to front.
        layout.sortBy(columns[0]);
        expect(layout.sorted(rows), [1, 2, 3, 4, 5]);
        // A column that doesn't sort leaves the sort alone.
        layout.sortBy(columns[2]);
        expect(layout.sort.column, 'value');
      },
    );

    test('a resize keeps the minimum and is saved with the sort', () {
      final store = MemoryTableLayoutStore();
      final layout = TableLayoutController(
        columns: columns,
        naturalSort: natural,
        store: store,
      );
      layout.resize(columns[0], 10);
      expect(layout.widthOf(columns[0]), 40);
      layout.resize(columns[0], 180);
      layout.sortBy(columns[1]);
      expect(store.layout?.widths.single.width, 180);
      expect(store.layout?.sort?.column, 'parity');

      final reopened = TableLayoutController(
        columns: columns,
        naturalSort: natural,
        store: store,
      );
      expect(reopened.widthOf(columns[0]), 180);
      expect(reopened.sort.column, 'parity');
      expect(reopened.minWidth(1), 180 + 100 + 100);
      expect(reopened.minWidth(2), 2 * (180 + 100 + 100));
    });

    test('rows missing a value sort last both ways', () {
      final labels = [
        TableColumn<String?>(
          id: 'label',
          title: 'Label',
          minWidth: 100,
          compare: compareLabels,
          missing: (label) => label == null,
        ),
      ];
      final layout = TableLayoutController(
        columns: labels,
        naturalSort: const ColumnSort(column: 'none', ascending: true),
      );
      final rows = [null, 'b', null, 'A', 'c'];
      layout.sortBy(labels.single);
      expect(layout.sorted(rows), ['A', 'b', 'c', null, null]);
      layout.sortBy(labels.single);
      expect(layout.sorted(rows), ['c', 'b', 'A', null, null]);
    });

    test('a width stays between the minimum and what the settings keep', () {
      final layout = TableLayoutController(
        columns: columns,
        naturalSort: natural,
      );
      layout.resize(columns[0], 1e6);
      expect(layout.widthOf(columns[0]), maxColumnWidth);
    });

    test('a table back while its layout is being written opens as it was left, '
        'and the writes land in order', () async {
      final settings = _SlowSettings();
      final wallet = KeyId(field0: U8Array32(Uint8List(32)));
      SettingsTableLayoutStore store() =>
          SettingsTableLayoutStore(settings, wallet, DesktopTable.coins);
      const first = TableLayout(
        widths: [ColumnWidth(column: 'amount', width: 200)],
      );
      const second = TableLayout(
        widths: [ColumnWidth(column: 'amount', width: 300)],
      );
      store().save(first);
      store().save(second);
      expect(store().load(), second);
      await pumpEventQueue();
      expect(settings.written, [first]);
      settings.finishWrite();
      await pumpEventQueue();
      expect(settings.written, [first, second]);
    });

    test('a saved layout naming columns the table lacks is ignored', () {
      final store = MemoryTableLayoutStore(
        const TableLayout(
          widths: [
            ColumnWidth(column: 'gone', width: 300),
            ColumnWidth(column: 'label', width: 300),
            ColumnWidth(column: 'value', width: 5),
          ],
          sort: ColumnSort(column: 'gone', ascending: true),
        ),
      );
      final layout = TableLayoutController(
        columns: columns,
        naturalSort: natural,
        store: store,
      );
      // A flexible column takes what is left, whatever was saved.
      expect(layout.widthOf(columns[2]), 0);
      expect(layout.widthOf(columns[0]), 40);
      expect(layout.isNatural, isTrue);
    });
  });

  group('sorting', () {
    testWidgets(
      'a heading click sorts by it and a second click turns it around',
      (tester) async {
        await setWindow(tester);
        final rows = [
          txRow('b', 200, seconds: 1700000300),
          txRow('c', 300, seconds: 1700000200),
          txRow('a', 100, seconds: 1700000100),
        ];
        final store = MemoryTableLayoutStore();
        await tester.pumpWidget(app(txTable(rows, store: store)));
        expect(shownTxids(tester, rows), ['b', 'c', 'a']);

        await tester.tap(find.text('Amount'));
        await tester.pump();
        expect(shownTxids(tester, rows), ['a', 'b', 'c']);
        expect(
          tester.getSemantics(find.bySemanticsLabel('Sort by Amount')),
          matchesSemantics(
            label: 'Sort by Amount',
            value: 'Sorted ascending',
            isButton: true,
            hasTapAction: true,
          ),
        );

        await tester.tap(find.text('Amount'));
        await tester.pump();
        expect(shownTxids(tester, rows), ['c', 'b', 'a']);
        expect(store.layout?.sort?.ascending, isFalse);

        // The table opens sorted as it was left.
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(app(txTable(rows, store: store)));
        expect(shownTxids(tester, rows), ['c', 'b', 'a']);
      },
    );

    testWidgets(
      'coins sort by amount, and Shift-click extends in that order',
      (tester) async {
        await setWindow(tester);
        final coins = [coin('a', 300), coin('b', 100), coin('c', 200)];
        final key = GlobalKey<CoinsTableState>();
        await tester.pumpWidget(
          app(
            CoinsTable(
              key: key,
              coins: coins,
              tipHeight: 105,
              onSpend: (_) {},
              onSetFrozen: (_, _) {},
              onCopyAddress: (_) {},
              onCopyOutpoint: (_) {},
              onEditLabel: (_) {},
              onExplore: (_) {},
            ),
          ),
        );
        await tester.tap(find.text('Amount'));
        await tester.pump();
        // Smallest first: b (100), c (200), a (300). Picking b, then Shift on a, takes all
        // three, where the wallet's own order would take only a and b.
        Offset row(int index) =>
            tester.getCenter(find.byType(Checkbox).at(index)) +
            const Offset(300, 0);
        await tester.tapAt(row(0));
        await tester.pump();
        expect(key.currentState!.selection, {'b'});
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
        await tester.tapAt(row(2));
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
        await tester.pump();
        expect(key.currentState!.selection, {'a', 'b', 'c'});
      },
      variant: macOS,
    );
  });

  group('resizing', () {
    testWidgets('dragging a column edge resizes it, and the width is kept', (
      tester,
    ) async {
      await setWindow(tester);
      final rows = [txRow('a', 100)];
      final store = MemoryTableLayoutStore();
      await tester.pumpWidget(app(txTable(rows, store: store)));
      final date = find.byKey(const ValueKey('column date'));
      final before = tester.getSize(date).width;

      // The Date column's edge sits at its end, left of the flexible Label column.
      await tester.dragFrom(
        tester.getTopRight(date) + const Offset(-2, 10),
        const Offset(60, 0),
      );
      await tester.pump(kDoubleTapTimeout);
      expect(tester.getSize(date).width, closeTo(before + 60, 1));
      expect(store.layout?.widths.single.column, 'date');

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app(txTable(rows, store: store)));
      expect(tester.getSize(date).width, closeTo(before + 60, 1));

      // A double click on the edge puts the column back.
      final edge = tester.getTopRight(date) + const Offset(-2, 10);
      await tester.tapAt(edge);
      await tester.pump(kDoubleTapMinTime);
      await tester.tapAt(edge);
      await tester.pumpAndSettle();
      expect(tester.getSize(date).width, closeTo(before, 1));
      expect(store.layout?.widths, isEmpty);
    });

    testWidgets('a column right of the label widens toward the label', (
      tester,
    ) async {
      await setWindow(tester);
      final store = MemoryTableLayoutStore();
      await tester.pumpWidget(app(txTable([txRow('a', 100)], store: store)));
      final status = find.byKey(const ValueKey('column status'));
      final before = tester.getRect(status);
      await tester.dragFrom(
        before.topLeft + const Offset(2, 10),
        const Offset(-50, 0),
      );
      // Past the wait for a second click on the edge.
      await tester.pump(kDoubleTapTimeout);
      final after = tester.getRect(status);
      expect(after.width, closeTo(before.width + 50, 1));
      // The window edge stays put, and the label gives up the room.
      expect(after.right, closeTo(before.right, 1));
    });
  });

  group('the keyboard', () {
    testWidgets('arrows, Home, End and Page Down move through a long table', (
      tester,
    ) async {
      await setWindow(tester);
      final rows = [
        for (var i = 0; i < 200; i++)
          txRow('tx$i', i, seconds: 1700000000 - i * 3600),
      ];
      final calls = <String>[];
      await tester.pumpWidget(app(txTable(rows, calls: calls)));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      Future<void> press(LogicalKeyboardKey key) async {
        await tester.sendKeyEvent(key);
        await tester.pump();
        await tester.pump();
      }

      Future<String> opened() async {
        calls.clear();
        await press(LogicalKeyboardKey.enter);
        return calls.single;
      }

      expect(await opened(), 'open tx0');
      await press(LogicalKeyboardKey.arrowDown);
      await press(LogicalKeyboardKey.arrowDown);
      expect(await opened(), 'open tx2');
      await press(LogicalKeyboardKey.arrowUp);
      expect(await opened(), 'open tx1');
      await press(LogicalKeyboardKey.end);
      expect(await opened(), 'open tx199');
      // The last row is on screen.
      expect(
        find.text(txTimeLabel(rows.last.time, DateTime.now())),
        findsOneWidget,
      );
      await press(LogicalKeyboardKey.home);
      expect(await opened(), 'open tx0');
      await press(LogicalKeyboardKey.pageDown);
      final paged = int.parse((await opened()).substring('open tx'.length));
      expect(paged, greaterThan(5));
    });

    testWidgets('a later key wins over one still waiting for its row', (
      tester,
    ) async {
      await setWindow(tester);
      final rows = [
        for (var i = 0; i < 200; i++)
          txRow('tx$i', i, seconds: 1700000000 - i * 3600),
      ];
      final calls = <String>[];
      await tester.pumpWidget(app(txTable(rows, calls: calls)));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      // End waits a frame for the last row to be built. Home's row is already there.
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pump();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(calls, ['open tx0']);
    });

    testWidgets('⌘X copies nothing: a row can\'t be cut', (tester) async {
      await setWindow(tester);
      final calls = <String>[];
      await tester.pumpWidget(app(txTable([txRow('a', 1)], calls: calls)));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      expect(calls, isEmpty);
    }, variant: macOS);

    testWidgets('⌘C copies the row the keyboard is on', (tester) async {
      await setWindow(tester);
      final calls = <String>[];
      await tester.pumpWidget(
        app(txTable([txRow('a', 1), txRow('b', 2)], calls: calls)),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      expect(calls, ['copy b']);
    }, variant: macOS);

    testWidgets('Shift and an arrow pick the row the keyboard starts on too', (
      tester,
    ) async {
      await setWindow(tester);
      final key = GlobalKey<CoinsTableState>();
      await tester.pumpWidget(
        app(coinsTable(key, [coin('a', 1), coin('b', 2)])),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(key.currentState!.selection, isEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
      await tester.pump();
      expect(key.currentState!.selection, {'a', 'b'});
    }, variant: macOS);

    testWidgets('a new sort keeps the keyboard on the same coin', (
      tester,
    ) async {
      await setWindow(tester);
      final key = GlobalKey<CoinsTableState>();
      await tester.pumpWidget(
        app(coinsTable(key, [coin('a', 3), coin('b', 1), coin('c', 2)])),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.tap(find.text('Amount'));
      await tester.pump();
      // Space picks the coin the keyboard was on, wherever the sort put it.
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(key.currentState!.selection, {'a'});
    }, variant: macOS);

    testWidgets('Shift and an arrow pick coins as Shift-click does', (
      tester,
    ) async {
      await setWindow(tester);
      final key = GlobalKey<CoinsTableState>();
      await tester.pumpWidget(
        app(
          CoinsTable(
            key: key,
            coins: [coin('a', 1), coin('b', 2), coin('c', 3)],
            tipHeight: 105,
            onSpend: (_) {},
            onSetFrozen: (_, _) {},
            onCopyAddress: (_) {},
            onCopyOutpoint: (_) {},
            onEditLabel: (_) {},
            onExplore: (_) {},
          ),
        ),
      );
      await tester.pump();
      // The table holds the keyboard as it opens, and an arrow moves onto the first row.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(key.currentState!.selection, {'a'});
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
      await tester.pump();
      expect(key.currentState!.selection, {'a', 'b', 'c'});
    }, variant: macOS);
  });

  group('copy on click', () {
    testWidgets('pointing at an address shows a copy button that copies it', (
      tester,
    ) async {
      await setWindow(tester);
      final copied = <String>[];
      await tester.pumpWidget(
        app(
          AddressesTable(
            rowsFor: (change) => [
              const AddressRow(
                index: 0,
                address: 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
                isChange: false,
                used: false,
                txCount: 0,
                balance: 0,
                isNext: true,
              ),
            ],
            scanAhead: 20,
            onCopy: (row) => copied.add(row.address),
            onEditLabel: (_) {},
            onVerify: (_) {},
            onShowInReceive: (_) {},
          ),
        ),
      );
      expect(find.byTooltip('Copy address'), findsNothing);
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(
        tester.getCenter(
          find.text('bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4'),
        ),
      );
      await tester.pump();
      await tester.tap(find.byTooltip('Copy address'));
      await tester.pump();
      expect(copied, ['bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4']);
      // The click copied, and opened no row menu.
      expect(find.text('Verify on device'), findsNothing);
    });
  });
}
