import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/coins_table.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coins.dart';

import 'support/fakes.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

class FakeOutPoint implements OutPoint {
  final String key;

  FakeOutPoint(this.key);

  @override
  String toString() => key;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Coin coin(String key, int value, {bool frozen = false, int index = 0}) => Coin(
  outpoint: FakeOutPoint(key),
  value: value,
  address: 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
  isChange: index.isOdd,
  derivationIndex: index,
  confirmationHeight: 100,
  confirmationTime: 1700000000,
  frozen: frozen,
);

/// What the table asked its owner to do.
class Calls {
  final spent = <List<String>>[];
  final frozen = <String>[];
  final copied = <String>[];
  final explored = <String>[];
}

List<String> keys(List<Coin> coins) => [for (final c in coins) '${c.outpoint}'];

Widget table(List<Coin> coins, Calls calls) => MaterialApp(
  home: SettingsContext(
    settings: FakeSettings(),
    child: Scaffold(
      body: CoinsTable(
        coins: coins,
        tipHeight: 105,
        onSpend: (c) => calls.spent.add(keys(c)),
        onSetFrozen: (c, frozen) =>
            calls.frozen.add('${keys(c).join(',')} frozen: $frozen'),
        onCopyAddress: (c) => calls.copied.add('address ${c.outpoint}'),
        onCopyOutpoint: (c) => calls.copied.add('outpoint ${c.outpoint}'),
        onExplore: (c) => calls.explored.add('${c.outpoint}'),
      ),
    ),
  ),
);

Future<void> setWindow(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Finder row(String key) => find.byKey(ValueKey('coin $key'));

Future<void> clickWith(
  WidgetTester tester,
  Finder target,
  LogicalKeyboardKey? modifier,
) async {
  if (modifier != null) await tester.sendKeyDownEvent(modifier);
  await tester.tap(target);
  if (modifier != null) await tester.sendKeyUpEvent(modifier);
  await tester.pump();
}

Set<String> selected(WidgetTester tester) =>
    tester.state<CoinsTableState>(find.byType(CoinsTable)).selection;

final abc = [coin('a', 1000), coin('b', 2000), coin('c', 4000)];

void main() {
  testWidgets('a click picks one coin; ⌘-click and Shift-click extend', (
    tester,
  ) async {
    await setWindow(tester);
    await tester.pumpWidget(table(abc, Calls()));

    await clickWith(tester, row('a'), null);
    expect(selected(tester), {'a'});
    await clickWith(tester, row('c'), LogicalKeyboardKey.metaLeft);
    expect(selected(tester), {'a', 'c'});
    await clickWith(tester, row('a'), LogicalKeyboardKey.metaLeft);
    expect(selected(tester), {'c'});
    // ⌘-click moved the anchor to `a`, so Shift-click runs from there.
    await clickWith(tester, row('c'), LogicalKeyboardKey.shiftLeft);
    expect(selected(tester), {'a', 'b', 'c'});
    await clickWith(tester, row('b'), null);
    expect(selected(tester), {'b'});
  }, variant: macOS);

  testWidgets('⌘A picks every coin and Space toggles the focused one', (
    tester,
  ) async {
    await setWindow(tester);
    await tester.pumpWidget(table(abc, Calls()));
    await clickWith(tester, row('a'), null);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(selected(tester), {'a', 'b', 'c'});

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(selected(tester), {'b', 'c'}, reason: 'row a has focus');
  }, variant: macOS);

  testWidgets('the checkbox toggles one coin', (tester) async {
    await setWindow(tester);
    await tester.pumpWidget(table(abc, Calls()));
    await tester.tap(
      find.descendant(of: row('b'), matching: find.byType(Checkbox)),
    );
    await tester.tap(
      find.descendant(of: row('c'), matching: find.byType(Checkbox)),
    );
    await tester.pump();
    expect(selected(tester), {'b', 'c'});
  }, variant: macOS);

  testWidgets('the summary shows totals and the selection', (tester) async {
    await setWindow(tester);
    final coins = [...abc, coin('f', 8000, frozen: true)];
    await tester.pumpWidget(table(coins, Calls()));
    final summary = tester.widget<CoinsSummary>(find.byType(CoinsSummary));
    expect((summary.total, summary.frozen), (15000, 8000));
    expect((summary.selectedCount, summary.selectedValue), (0, 0));

    await clickWith(tester, row('b'), null);
    await clickWith(tester, row('c'), LogicalKeyboardKey.metaLeft);
    final after = tester.widget<CoinsSummary>(find.byType(CoinsSummary));
    expect((after.selectedCount, after.selectedValue), (2, 6000));
    expect(find.text('2 selected'), findsOneWidget);
  }, variant: macOS);

  testWidgets('Spend selected passes exactly the selected outpoints', (
    tester,
  ) async {
    await setWindow(tester);
    final calls = Calls();
    await tester.pumpWidget(table(abc, calls));
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Spend selected'),
          )
          .onPressed,
      isNull,
      reason: 'nothing selected yet',
    );

    await clickWith(tester, row('c'), null);
    await clickWith(tester, row('a'), LogicalKeyboardKey.metaLeft);
    await tester.tap(find.text('Spend selected'));
    expect(calls.spent, [
      ['a', 'c'],
    ], reason: 'in table order');
    // Opening Send, and so cancelling it, leaves the choice as it was.
    expect(selected(tester), {'a', 'c'});
  }, variant: macOS);

  testWidgets('Spend selected is off while a frozen coin is selected', (
    tester,
  ) async {
    await setWindow(tester);
    final calls = Calls();
    final coins = [coin('a', 1000), coin('f', 8000, frozen: true)];
    await tester.pumpWidget(table(coins, calls));
    await clickWith(tester, row('a'), null);
    await clickWith(tester, row('f'), LogicalKeyboardKey.metaLeft);

    final spend = find.widgetWithText(FilledButton, 'Spend selected');
    expect(tester.widget<FilledButton>(spend).onPressed, isNull);
    expect(find.byTooltip('Unfreeze it first'), findsOneWidget);
    await tester.tap(spend, warnIfMissed: false);
    expect(calls.spent, isEmpty);
  }, variant: macOS);

  testWidgets('freezing names each coin and waits for the source', (
    tester,
  ) async {
    await setWindow(tester);
    final calls = Calls();
    await tester.pumpWidget(table(abc, calls));
    await clickWith(tester, row('a'), null);
    await clickWith(tester, row('b'), LogicalKeyboardKey.metaLeft);
    expect(find.text('Unfreeze selected'), findsNothing);

    await tester.tap(find.text('Freeze selected'));
    await tester.pump();
    expect(calls.frozen, ['a,b frozen: true']);
    // Nothing shows frozen until the coin list says so.
    expect(find.text('Frozen'), findsNothing);

    await tester.pumpWidget(
      table([
        coin('a', 1000, frozen: true),
        coin('b', 2000, frozen: true),
        abc[2],
      ], calls),
    );
    expect(find.text('Frozen'), findsNWidgets(2));
    expect(find.text('Freeze selected'), findsNothing);
    expect(find.text('Unfreeze selected'), findsOneWidget);
  }, variant: macOS);

  test('freezing many carries on past a failure and reports it', () {
    final named = <String>[];
    final failures = setCoinsFrozen(abc, true, (c) {
      named.add('${c.outpoint}');
      if ('${c.outpoint}' == 'b') throw StateError('spent');
    });
    expect(named, ['a', 'b', 'c']);
    expect([for (final (c, _) in failures) '${c.outpoint}'], ['b']);
  });

  testWidgets('a coin that leaves the list leaves the selection', (
    tester,
  ) async {
    await setWindow(tester);
    final calls = Calls();
    await tester.pumpWidget(table(abc, calls));
    await clickWith(tester, row('a'), null);
    await clickWith(tester, row('b'), LogicalKeyboardKey.metaLeft);

    // `a` was spent, and `b` frozen elsewhere.
    await tester.pumpWidget(
      table([coin('b', 2000, frozen: true), abc[2]], calls),
    );
    expect(selected(tester), {'b'});
    final spend = find.widgetWithText(FilledButton, 'Spend selected');
    expect(tester.widget<FilledButton>(spend).onPressed, isNull);
  }, variant: macOS);

  testWidgets('the row menu offers what applies to the coin', (tester) async {
    await setWindow(tester);
    final calls = Calls();
    final coins = [coin('a', 1000), coin('f', 8000, frozen: true)];
    await tester.pumpWidget(table(coins, calls));

    await tester.tap(row('f'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    for (final item in [
      'Copy address',
      'Copy outpoint',
      'Spend this coin',
      'Unfreeze',
      'View transaction in block explorer',
    ]) {
      expect(find.text(item), findsOneWidget, reason: item);
    }
    final spendThis = tester.widget<MenuItemButton>(
      find.widgetWithText(MenuItemButton, 'Spend this coin'),
    );
    expect(
      spendThis.onPressed,
      isNull,
      reason: 'a frozen coin is never offered',
    );
    await tester.tap(find.text('Copy outpoint'));
    await tester.pumpAndSettle();

    // From the keyboard, on the focused row.
    await clickWith(tester, row('a'), null);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(find.text('Freeze'), findsOneWidget);
    await tester.tap(find.text('Spend this coin'));
    await tester.pumpAndSettle();

    expect(calls.copied, ['outpoint f']);
    expect(calls.spent, [
      ['a'],
    ]);
  }, variant: macOS);
}
