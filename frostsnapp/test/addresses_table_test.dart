import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/addresses_table.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/wallet.dart';

import 'support/fakes.dart';

AddressRow row(
  int index, {
  bool change = false,
  bool used = false,
  int txs = 0,
  int balance = 0,
  bool next = false,
}) => AddressRow(
  index: index,
  address: '${change ? 'change' : 'receive'}-address-$index',
  isChange: change,
  used: used,
  txCount: txs,
  balance: balance,
  isNext: next,
);

final receive = [
  row(0, used: true, txs: 7),
  row(1, used: true, txs: 1, balance: 5000),
  row(2),
  row(3, next: true),
];
final change = [
  row(0, change: true, used: true, txs: 1, balance: 700),
  row(1, change: true, next: true),
];

class Calls {
  final log = <String>[];
  final read = <bool>[];
}

Widget table(Calls calls) => MaterialApp(
  home: SettingsContext(
    settings: FakeSettings(),
    child: Scaffold(
      body: AddressesTable(
        rowsFor: (wantChange) {
          calls.read.add(wantChange);
          return wantChange ? change : receive;
        },
        scanAhead: 50,
        onCopy: (r) => calls.log.add('copy ${r.address}'),
        onVerify: (r) => calls.log.add('verify ${r.address}'),
        onShowInReceive: (r) => calls.log.add('show ${r.address}'),
      ),
    ),
  ),
);

Future<void> setWindow(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets('receive and change each list their own addresses', (
    tester,
  ) async {
    await setWindow(tester);
    await tester.pumpWidget(table(Calls()));
    expect(find.text('receive-address-1'), findsOneWidget);
    expect(find.text('change-address-0'), findsNothing);

    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(find.text('change-address-0'), findsOneWidget);
    expect(find.text('receive-address-1'), findsNothing);
  });

  testWidgets('rows show counts, balance, the next marker and the gap', (
    tester,
  ) async {
    await setWindow(tester);
    await tester.pumpWidget(table(Calls()));

    final balances = tester.widgetList<SatoshiText>(find.byType(SatoshiText));
    expect([for (final b in balances) b.value], [0, 5000, 0, 0]);
    expect(find.text('7'), findsOneWidget, reason: 'transactions at #0');
    expect(find.text('Used'), findsNWidgets(2));
    expect(find.text('Next'), findsOneWidget);

    // The gap starts after the last used address, #1.
    final gap = tester.getRect(find.byKey(const Key('address-gap')));
    expect(
      gap.top,
      greaterThan(tester.getRect(find.text('receive-address-1')).bottom),
    );
    expect(
      gap.bottom,
      lessThan(tester.getRect(find.text('receive-address-2')).top),
    );
    expect(find.textContaining('50 addresses'), findsOneWidget);
  });

  testWidgets('verify and show in Receive are offered on receive rows only', (
    tester,
  ) async {
    await setWindow(tester);
    final calls = Calls();
    await tester.pumpWidget(table(calls));

    await tester.tap(find.text('receive-address-3'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Copy address'), findsOneWidget);
    expect(find.text('Show in Receive'), findsOneWidget);
    await tester.tap(find.text('Verify on device'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('change-address-0'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Verify on device'), findsNothing);
    expect(find.text('Show in Receive'), findsNothing);
    await tester.tap(find.text('Copy address'));
    await tester.pumpAndSettle();

    expect(calls.log, ['verify receive-address-3', 'copy change-address-0']);
  });

  testWidgets('only the shown keychain is read', (tester) async {
    await setWindow(tester);
    final calls = Calls();
    await tester.pumpWidget(table(calls));
    expect(calls.read.toSet(), {false});

    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(calls.read.last, isTrue);
  });
}
