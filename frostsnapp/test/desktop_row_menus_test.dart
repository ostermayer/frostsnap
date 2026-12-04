import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/coins_table.dart';
import 'package:frostsnap/desktop/row_menu.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/coins.dart';

import 'support/coin_fakes.dart' show FakeOutPoint;
import 'support/fakes.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

Future<void> setWindow(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Widget app(Widget child) => MaterialApp(
  home: SettingsContext(
    settings: FakeSettings(),
    child: Scaffold(body: child),
  ),
);

Coin coin(String key, int value, {bool frozen = false}) => Coin(
  outpoint: FakeOutPoint(key),
  value: value,
  address: 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
  isChange: false,
  derivationIndex: 0,
  confirmationHeight: 100,
  confirmationTime: 1700000000,
  frozen: frozen,
);

List<String> keys(List<Coin> coins) => [for (final c in coins) '${c.outpoint}'];

/// A coins table that notes what it asked for, keyed `key`.
Widget coinsTable(
  GlobalKey<CoinsTableState> key,
  List<Coin> coins,
  List<String> calls,
) => app(
  CoinsTable(
    key: key,
    coins: coins,
    tipHeight: 105,
    onSpend: (c) => calls.add('spend ${keys(c).join(',')}'),
    onSetFrozen: (c, frozen) =>
        calls.add('${frozen ? 'freeze' : 'unfreeze'} ${keys(c).join(',')}'),
    onCopyAddress: (c) => calls.add('copy ${c.outpoint}'),
    onCopyOutpoint: (_) {},
    onEditLabel: (_) {},
    onExplore: (_) {},
  ),
);

/// The center of the row whose checkbox is the [index]th, clear of the checkbox.
Offset rowAt(WidgetTester tester, int index) =>
    tester.getCenter(find.byType(Checkbox).at(index)) + const Offset(300, 0);

/// Picks the coins whose checkboxes are at [indexes].
Future<void> pick(WidgetTester tester, List<int> indexes) async {
  for (final index in indexes) {
    await tester.tap(find.byType(Checkbox).at(index));
  }
}

Future<void> rightClick(WidgetTester tester, Offset at) async {
  await tester.tapAt(at, buttons: kSecondaryButton);
  await tester.pumpAndSettle();
}

bool enabled(WidgetTester tester, String label) => tester
    .widget<MenuItemButton>(
      find.ancestor(
        of: find.text(label),
        matching: find.byType(MenuItemButton),
      ),
    )
    .enabled;

void main() {
  testWidgets('a right click on a picked coin acts on every picked coin', (
    tester,
  ) async {
    await setWindow(tester);
    final key = GlobalKey<CoinsTableState>();
    final calls = <String>[];
    await tester.pumpWidget(
      coinsTable(key, [coin('a', 1), coin('b', 2), coin('c', 3)], calls),
    );
    await pick(tester, [0, 2]);
    await tester.pump();

    await rightClick(tester, rowAt(tester, 2));
    expect(find.text('Spend 2 coins'), findsOneWidget);
    // Copies and the label name one coin, so they wait for one.
    expect(enabled(tester, 'Copy address'), isFalse);
    expect(enabled(tester, 'Edit label…'), isFalse);
    await tester.tap(find.text('Freeze 2 coins'));
    await tester.pumpAndSettle();
    expect(calls, ['freeze a,c']);
    expect(key.currentState!.selection, {'a', 'c'});
  }, variant: macOS);

  testWidgets(
    'a right click on any other coin acts on it alone, and keeps the pick',
    (tester) async {
      await setWindow(tester);
      final key = GlobalKey<CoinsTableState>();
      final calls = <String>[];
      await tester.pumpWidget(
        coinsTable(key, [coin('a', 1), coin('b', 2), coin('c', 3)], calls),
      );
      await pick(tester, [0, 2]);
      await tester.pump();

      await rightClick(tester, rowAt(tester, 1));
      await tester.tap(find.text('Spend this coin'));
      await tester.pumpAndSettle();
      expect(calls, ['spend b']);
      expect(key.currentState!.selection, {'a', 'c'});
    },
    variant: macOS,
  );

  testWidgets(
    'with a frozen coin picked, the menu unfreezes it and holds the spend',
    (tester) async {
      await setWindow(tester);
      final key = GlobalKey<CoinsTableState>();
      final calls = <String>[];
      await tester.pumpWidget(
        coinsTable(key, [coin('a', 1, frozen: true), coin('b', 2)], calls),
      );
      await pick(tester, [0, 1]);
      await tester.pump();

      await rightClick(tester, rowAt(tester, 1));
      expect(enabled(tester, 'Spend 2 coins'), isFalse);
      await tester.tap(find.text('Unfreeze 2 coins'));
      await tester.pumpAndSettle();
      expect(calls, ['unfreeze a']);
    },
    variant: macOS,
  );

  testWidgets('a menu for several coins opened from the keyboard takes it', (
    tester,
  ) async {
    await setWindow(tester);
    final key = GlobalKey<CoinsTableState>();
    await tester.pumpWidget(
      coinsTable(key, [coin('a', 1), coin('b', 2)], <String>[]),
    );
    await pick(tester, [0, 1]);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
    await tester.pumpAndSettle();
    // Copy address is greyed out for two coins, so the keyboard lands on Spend.
    final focused = FocusManager.instance.primaryFocus!.context!;
    expect(
      focused.findAncestorWidgetOfExactType<MenuItemButton>()?.child,
      isA<Text>().having((t) => t.data, 'text', 'Spend 2 coins'),
    );
  }, variant: macOS);

  testWidgets('more choices join a transaction row menu and act on that row', (
    tester,
  ) async {
    await setWindow(tester);
    final calls = <String>[];
    await tester.pumpWidget(
      app(
        TxTable(
          rows: [
            TxTableRow.canonical(
              FakeTx('pending', delta: -5, confirmations: 0),
              balance: 0,
            ),
            TxTableRow.canonical(
              FakeTx('settled', delta: -7, confirmations: 6),
              balance: 0,
            ),
          ],
          onOpen: (_) {},
          onCopyTxid: (_) {},
          onEditLabel: (_) {},
          onExplore: (_) {},
          moreMenuItems: [
            RowMenuItem(
              icon: Icons.speed_rounded,
              label: (_) => 'Increase fee…',
              enabled: (row) => row.tx.confirmations == 0,
              onSelected: (row) => calls.add('bump ${row.txid}'),
            ),
          ],
        ),
      ),
    );

    await rightClick(tester, tester.getCenter(find.text('Confirmed')));
    expect(enabled(tester, 'Increase fee…'), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await rightClick(tester, tester.getCenter(find.text('Pending')));
    await tester.tap(find.text('Increase fee…'));
    await tester.pumpAndSettle();
    expect(calls, ['bump pending']);
  });

  testWidgets('Control+Return opens the row menu on a Mac', (tester) async {
    await setWindow(tester);
    await tester.pumpWidget(
      app(
        TxTable(
          rows: [TxTableRow.canonical(FakeTx('a', delta: 5), balance: 5)],
          onOpen: (_) {},
          onCopyTxid: (_) {},
          onEditLabel: (_) {},
          onExplore: (_) {},
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.text('Copy transaction ID'), findsOneWidget);
    // The menu has the keyboard.
    final focused = FocusManager.instance.primaryFocus!.context!;
    expect(
      focused.findAncestorWidgetOfExactType<MenuItemButton>()?.child,
      isA<Text>().having((t) => t.data, 'text', 'Copy transaction ID'),
    );
  }, variant: macOS);
}
