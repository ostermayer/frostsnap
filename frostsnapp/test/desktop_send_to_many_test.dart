import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/desktop/send_pane.dart';
import 'package:frostsnap/desktop/send_pane_parts.dart';
import 'package:frostsnap/desktop/send_table.dart';
import 'package:frostsnap/src/rust/api/payments_table.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_send_controllers.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/fonts.dart';
import 'support/native_menu.dart';
import 'support/rust_lib.dart';
import 'support/send_fakes.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

/// A file picker that opens `table`, as the user picking a CSV file would.
class _Picker extends FilePicker {
  final String table;

  _Picker(this.table);

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    final bytes = Uint8List.fromList(utf8.encode(table));
    return FilePickerResult([
      PlatformFile(name: 'payments.csv', size: bytes.length, bytes: bytes),
    ]);
  }
}

/// The clipboard holding `text`.
void _clipboard(WidgetTester tester, String text) {
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async => call.method == 'Clipboard.getData' ? {'text': text} : null,
  );
}

Future<FakeHomeWallet> _pumpHome(
  WidgetTester tester, {
  Size window = const Size(1280, 800),
}) async {
  tester.view.physicalSize = window;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final wallet = FakeHomeWallet(
    'Savings',
    txState: TxState(
      txs: [FakeTx('in', delta: 20000, confirmations: 3)],
      balance: 20000,
      untrustedPendingBalance: 0,
    ),
  );
  await tester.pumpWidget(
    fakeHome([wallet], theme: appTheme(darkColorScheme())),
  );
  await tester.pumpAndSettle();
  return wallet;
}

/// Opens the Send pane as Send to Many does, from the native menu.
Future<FakeHomeWallet> _sendToMany(
  WidgetTester tester, {
  Size window = const Size(1280, 800),
}) async {
  final menu = NativeMenu(tester);
  final wallet = await _pumpHome(tester, window: window);
  await menu.select(tester, 'Send to Many…');
  await tester.pumpAndSettle();
  return wallet;
}

const _read = PaymentsTable(
  payments: [
    TablePayment(
      line: 2,
      address: fakeSendAddress,
      amount: 1000,
      label: 'Rent',
    ),
    TablePayment(
      line: 3,
      address: fakeOtherAddress,
      amount: 2500,
      label: 'Gym',
    ),
  ],
  problems: [],
);

Finder _cell(String hint, int row) =>
    find.widgetWithText(TextField, hint, skipOffstage: false).at(row);

ButtonStyleButton _sign(WidgetTester tester) =>
    tester.widget<ButtonStyleButton>(
      find.ancestor(
        of: find.text('Sign transaction'),
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      ),
    );

void main() {
  setUpAll(initRustLibForTests);

  testWidgets('Send to Many opens the Send pane as a table', (tester) async {
    await _sendToMany(tester);
    expect(find.byType(DesktopSendPane), findsOneWidget);
    expect(find.byType(PaymentGrid), findsOneWidget);
  }, variant: macOS);

  testWidgets(
    'the Material Wallet menu offers Send to Many',
    (tester) async {
      await _pumpHome(tester);
      await tester.tap(find.text('Wallet'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send to Many…'));
      await tester.pumpAndSettle();
      expect(find.byType(PaymentGrid), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets('Import CSV fills the table with every payment in the file', (
    tester,
  ) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    form.tableRead = _read;
    const file = 'address,amount,label\n...';
    FilePicker.platform = _Picker(file);
    await tester.tap(find.text('Import CSV…'));
    await tester.pumpAndSettle();

    expect(form.tablesRead, [(file, AmountDenomination.satoshi)]);
    expect(
      [for (final row in form.rows) row.address],
      [fakeSendAddress, fakeOtherAddress],
    );
    expect([for (final row in form.rows) row.typed], [1000, 2500]);
    expect(find.text('Rent'), findsOneWidget);
    expect(find.text('Gym'), findsOneWidget);
  }, variant: macOS);

  testWidgets('imported payments take the place of blank ones', (tester) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    await tester.tap(find.text('Add payment'));
    await tester.tap(find.text('Add payment'));
    await tester.pumpAndSettle();
    await tester.enterText(_cell('Address', 1), fakeOwnedAddress);
    await tester.pumpAndSettle();
    form.tableRead = _read;
    FilePicker.platform = _Picker('two');
    await tester.tap(find.text('Import CSV…'));
    await tester.pumpAndSettle();
    // The payment the user started stays, and the two blank ones go.
    expect(
      [for (final row in form.rows) row.address],
      [fakeOwnedAddress, fakeSendAddress, fakeOtherAddress],
    );
  }, variant: macOS);

  testWidgets('a file with a bad line adds nothing and lists every problem', (
    tester,
  ) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    form.tableRead = const PaymentsTable(
      payments: [],
      problems: [
        TableProblem(line: 2, message: 'Line 2 has a negative amount.'),
        TableProblem(line: 5, message: 'Line 5 needs a label.'),
      ],
    );
    FilePicker.platform = _Picker('bad');
    await tester.tap(find.text('Import CSV…'));
    await tester.pumpAndSettle();

    expect(find.text('Nothing was imported'), findsOneWidget);
    expect(find.text('Line 2 has a negative amount.'), findsOneWidget);
    expect(find.text('Line 5 needs a label.'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(form.rows, hasLength(1));
    expect(form.rows.single.address, isNull);
  }, variant: macOS);

  testWidgets('rows pasted from a spreadsheet become payments', (tester) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    form.tableRead = _read;
    const rows = '$fakeSendAddress\t1000\tRent\n$fakeOtherAddress\t2500\tGym';
    _clipboard(tester, rows);
    await tester.tap(_cell('Address', 0));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();

    expect(form.tablesRead.single.$1, rows);
    expect(form.rows, hasLength(2));
    expect(form.rows[1].typed, 2500);
  }, variant: macOS);

  // The Edit menu's Paste goes to the field with focus, not to a shortcut.
  testWidgets('rows pasted from the Edit menu become payments too', (
    tester,
  ) async {
    final menu = NativeMenu(tester);
    final wallet = await _pumpHome(tester, window: const Size(1280, 800));
    await menu.select(tester, 'Send to Many…');
    await tester.pumpAndSettle();
    final form = wallet.sendForms.single;
    form.tableRead = _read;
    const rows = '$fakeSendAddress\t1000\tRent\n$fakeOtherAddress\t2500\tGym';
    _clipboard(tester, rows);
    await tester.tap(_cell('Address', 0));
    await menu.select(tester, 'Paste');
    await tester.pumpAndSettle();

    expect(form.tablesRead.single.$1, rows);
    expect(form.rows, hasLength(2));
  }, variant: macOS);

  testWidgets('one value pasted from the Edit menu goes into the field', (
    tester,
  ) async {
    final menu = NativeMenu(tester);
    final wallet = await _pumpHome(tester, window: const Size(1280, 800));
    await menu.select(tester, 'Send to Many…');
    await tester.pumpAndSettle();
    final form = wallet.sendForms.single;
    _clipboard(tester, fakeSendAddress);
    await tester.tap(_cell('Address', 0));
    await menu.select(tester, 'Paste');
    await tester.pumpAndSettle();

    expect(form.tablesRead, isEmpty);
    expect(form.rows.single.address, fakeSendAddress);
  }, variant: macOS);

  testWidgets('a paste that reads the clipboard as the view changes pastes '
      'nowhere', (tester) async {
    final menu = NativeMenu(tester);
    final wallet = await _pumpHome(tester);
    await menu.select(tester, 'Send to Many…');
    await tester.pumpAndSettle();
    final form = wallet.sendForms.single;
    final clipboard = Completer<Object?>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async =>
          call.method == 'Clipboard.getData' ? clipboard.future : null,
    );
    await tester.tap(_cell('Address', 0));
    await menu.select(tester, 'Paste');
    // The cards take the address field's focus over from the table.
    await tester.tap(find.text('Cards'));
    await tester.pumpAndSettle();
    clipboard.complete({'text': fakeSendAddress});
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(form.rows.single.address, isNull);
  }, variant: macOS);

  testWidgets('one value pasted into the table goes into the field', (
    tester,
  ) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    _clipboard(tester, fakeSendAddress);
    await tester.tap(_cell('Address', 0));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();

    expect(form.tablesRead, isEmpty);
    expect(form.rows.single.address, fakeSendAddress);
  }, variant: macOS);

  testWidgets('Paste rows reads one line as a payment too', (tester) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    form.tableRead = const PaymentsTable(
      payments: [
        TablePayment(
          line: 1,
          address: fakeSendAddress,
          amount: 1000,
          label: 'Rent',
        ),
      ],
      problems: [],
    );
    _clipboard(tester, '$fakeSendAddress,1000,Rent');
    await tester.tap(find.text('Paste rows'));
    await tester.pumpAndSettle();
    expect(form.rows.single.typed, 1000);
  }, variant: macOS);

  testWidgets('Enter in the last amount starts a new line', (tester) async {
    final wallet = await _sendToMany(tester);
    await tester.enterText(_cell('Amount', 0), '1000');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(wallet.sendForms.single.rows, hasLength(2));
    final focused = FocusManager.instance.primaryFocus!.context!;
    expect(
      find.descendant(
        of: _cell('Address', 1),
        matching: find.byWidget(focused.widget),
      ),
      findsOneWidget,
    );
  }, variant: macOS);

  testWidgets('the unit applies to typing and to tables', (tester) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    await tester.tap(find.text('BTC'));
    await tester.pumpAndSettle();
    expect(find.text('₿'), findsOneWidget, reason: 'the amount cell');
    await tester.enterText(_cell('Amount', 0), '0.00001');
    await tester.pumpAndSettle();
    expect(form.rows.single.typed, 1000);
    _clipboard(tester, 'x');
    await tester.tap(find.text('Paste rows'));
    await tester.pumpAndSettle();
    expect(form.tablesRead.single.$2, AmountDenomination.bitcoin);
  }, variant: macOS);

  testWidgets('rows that end their lines with CR alone paste as rows', (
    tester,
  ) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    form.tableRead = _read;
    _clipboard(
      tester,
      '$fakeSendAddress,1000,Rent\r$fakeOtherAddress,2500,Gym',
    );
    await tester.tap(_cell('Address', 0));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(form.tablesRead, hasLength(1));
    expect(form.rows, hasLength(2));
  }, variant: macOS);

  testWidgets('imported payments show their amounts in the unit chosen', (
    tester,
  ) async {
    final wallet = await _sendToMany(tester);
    wallet.sendForms.single.tableRead = _read;
    await tester.tap(find.text('BTC'));
    await tester.pumpAndSettle();
    _clipboard(tester, 'rows');
    await tester.tap(find.text('Paste rows'));
    await tester.pumpAndSettle();
    expect(find.text('₿'), findsNWidgets(2), reason: 'both amount cells');
  }, variant: macOS);

  testWidgets('switching the unit keeps Send Max', (tester) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    await tester.enterText(_cell('Amount', 0), '1000');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Send Max for payment 1'));
    await tester.pumpAndSettle();
    expect(form.rows.single.sendMax, isTrue);
    await tester.tap(find.text('BTC'));
    await tester.pumpAndSettle();
    expect(form.rows.single.sendMax, isTrue);
  }, variant: macOS);

  testWidgets('a payment with amount text that can\'t be read is kept', (
    tester,
  ) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    form.tableRead = _read;
    await tester.enterText(_cell('Amount', 0), '99999999999999999999');
    await tester.pumpAndSettle();
    _clipboard(tester, 'rows');
    await tester.tap(find.text('Paste rows'));
    await tester.pumpAndSettle();
    expect(form.keptCounts, [1], reason: 'the wallet counts it');
    expect(form.rows, hasLength(3));
    expect(find.text('99999999999999999999'), findsOneWidget);
  }, variant: macOS);

  testWidgets('Send to Many opens with focus in the first address', (
    tester,
  ) async {
    await _sendToMany(tester);
    final focused = FocusManager.instance.primaryFocus!.context!;
    expect(
      find.descendant(
        of: _cell('Address', 0),
        matching: find.byWidget(focused.widget),
      ),
      findsOneWidget,
    );
  }, variant: macOS);

  testWidgets('a label typed over two lines keeps a space between them', (
    tester,
  ) async {
    await _sendToMany(tester);
    final label = _cell('Label', 0);
    await tester.enterText(label, 'Alice\nSmith');
    await tester.pump();
    expect(tester.widget<TextField>(label).controller!.text, 'Alice Smith');
  }, variant: macOS);

  testWidgets('Add payment stops at the most a send makes', (tester) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    // A table fills the send in one go, which is quicker to draw than a
    // hundred clicks.
    form.tableRead = PaymentsTable(
      payments: [
        for (var line = 1; line <= maxPayments(); line++)
          TablePayment(
            line: line,
            address: fakeSendAddress,
            amount: 1000,
            label: 'Rent $line',
          ),
      ],
      problems: const [],
    );
    _clipboard(tester, 'rows');
    await tester.tap(find.text('Paste rows'));
    await tester.pumpAndSettle();
    expect(form.rows, hasLength(maxPayments()));
    final add = tester.widget<ButtonStyleButton>(
      find.ancestor(
        of: find.text('Add payment', skipOffstage: false),
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      ),
    );
    expect(add.enabled, isFalse);
  }, variant: macOS);

  testWidgets('the table fits the smallest window', (tester) async {
    await loadAppFonts(tester);
    final wallet = await _sendToMany(tester, window: desktopMinWindowSize);
    wallet.sendForms.single.tableRead = _read;
    FilePicker.platform = _Picker('two');
    await tester.tap(find.text('Import CSV…'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Gym'), findsOneWidget);
  }, variant: macOS);

  testWidgets(
    'switching the unit keeps unparseable amount text and holds Sign back',
    (tester) async {
      final wallet = await _sendToMany(tester);
      final form = wallet.sendForms.single;
      await tester.enterText(_cell('Address', 0), fakeSendAddress);
      await tester.enterText(_cell('Label', 0), 'Rent');
      await tester.enterText(_cell('Amount', 0), '1000');
      await tester.pumpAndSettle();
      expect(_sign(tester).enabled, isTrue);

      await tester.enterText(_cell('Amount', 0), '99999999999999999999');
      await tester.pumpAndSettle();
      expect(find.text('Amount is too large.'), findsOneWidget);
      expect(form.rows.single.typed, isNull);
      expect(_sign(tester).enabled, isFalse);

      await tester.tap(find.text('BTC'));
      await tester.pumpAndSettle();
      expect(find.text('99999999999999999999'), findsOneWidget);
      expect(find.text('Amount is too large.'), findsOneWidget);
      expect(form.rows.single.typed, isNull);
      expect(_sign(tester).enabled, isFalse);
    },
    variant: macOS,
  );

  testWidgets(
    'switching the unit on a fresh row with unparseable text still keeps the row on import',
    (tester) async {
      final wallet = await _sendToMany(tester);
      final form = wallet.sendForms.single;
      form.tableRead = _read;
      await tester.enterText(_cell('Amount', 0), '99999999999999999999');
      await tester.pumpAndSettle();
      await tester.tap(find.text('BTC'));
      await tester.pumpAndSettle();
      expect(find.text('99999999999999999999'), findsOneWidget);

      _clipboard(tester, 'rows');
      await tester.tap(find.text('Paste rows'));
      await tester.pumpAndSettle();
      expect(form.keptCounts, [1]);
      expect(form.rows, hasLength(3));
      expect(find.text('99999999999999999999'), findsOneWidget);
    },
    variant: macOS,
  );

  testWidgets('the inline unit button stays in sync with the toolbar unit', (
    tester,
  ) async {
    final wallet = await _sendToMany(tester);
    final form = wallet.sendForms.single;
    await tester.tap(find.text('Add payment'));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.swap_vert).first);
    await tester.pumpAndSettle();
    expect(find.text('₿'), findsNWidgets(2));
    final unitSwitch = tester.widget<SegmentedButton<AmountUnit>>(
      find.byType(SegmentedButton<AmountUnit>),
    );
    expect(unitSwitch.selected, {AmountUnit.bitcoin});

    _clipboard(tester, 'rows');
    form.tableRead = _read;
    await tester.tap(find.text('Paste rows'));
    await tester.pumpAndSettle();
    expect(form.tablesRead.single.$2, AmountDenomination.bitcoin);

    await tester.tap(find.text('sat'));
    await tester.pumpAndSettle();
    expect(find.text('₿'), findsNothing);

    // Cards mode keeps the inline button and toolbar switch in sync too.
    await tester.tap(find.text('Cards'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.swap_vert).first);
    await tester.pumpAndSettle();
    expect(find.text('₿'), findsNWidgets(2));
    expect(
      tester
          .widget<SegmentedButton<AmountUnit>>(
            find.byType(SegmentedButton<AmountUnit>),
          )
          .selected,
      {AmountUnit.bitcoin},
    );
  }, variant: macOS);

  testWidgets(
    'removing a payment updates the summary and Sign before async changes arrive',
    (tester) async {
      final wallet = await _sendToMany(tester);
      final form = wallet.sendForms.single;
      form.tableRead = _read;
      _clipboard(tester, 'rows');
      await tester.tap(find.text('Paste rows'));
      await tester.pumpAndSettle();
      expect(find.text('Pays 2 payments'), findsOneWidget);

      form.deferChanges = true;
      await tester.tap(find.byTooltip('Remove payment 2'));
      await tester.pump();

      expect(find.text('Pays 2 payments'), findsNothing);
      final summary = tester.widget<SendSummary>(find.byType(SendSummary));
      final plan = summary.plan!;
      final pays = plan.inputTotal() - plan.fee() - (plan.changeValue() ?? 0);
      expect(pays, 1000);

      await tester.tap(find.text('Sign transaction'));
      await tester.pump();
      expect(wallet.commits, [
        ['Rent'],
      ]);
    },
    variant: macOS,
  );

  testWidgets(
    'removing the focused row moves focus to a surviving row and keeps paste working',
    (tester) async {
      final wallet = await _sendToMany(tester);
      final form = wallet.sendForms.single;
      await tester.tap(find.text('Add payment'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Remove payment 2'));
      await tester.pumpAndSettle();

      final focused = FocusManager.instance.primaryFocus!.context!;
      expect(
        find.descendant(
          of: _cell('Address', 0),
          matching: find.byWidget(focused.widget),
        ),
        findsOneWidget,
      );

      form.tableRead = _read;
      const rows = '$fakeSendAddress\t1000\tRent\n$fakeOtherAddress\t2500\tGym';
      _clipboard(tester, rows);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      expect(form.tablesRead.single.$1, rows);
      expect(form.rows, hasLength(2));
    },
    variant: macOS,
  );

  testWidgets(
    'pasting rows works from key and Edit menu when focus is outside the grid',
    (tester) async {
      final menu = NativeMenu(tester);
      final wallet = await _pumpHome(tester);
      await menu.select(tester, 'Send to Many…');
      await tester.pumpAndSettle();
      final form = wallet.sendForms.single;
      form.tableRead = _read;
      const rows = '$fakeSendAddress\t1000\tRent\n$fakeOtherAddress\t2500\tGym';
      _clipboard(tester, rows);

      // Focus moves to the toolbar button, outside the grid.
      final addButton = Focus.of(tester.element(find.text('Add payment')));
      addButton.requestFocus();
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      expect(form.tablesRead, hasLength(1));
      expect(form.rows, hasLength(2));

      // Edit > Paste also works when primary focus falls back to the TaskPane scope.
      FocusManager.instance.primaryFocus!.unfocus();
      await tester.pump();
      await menu.select(tester, 'Paste');
      await tester.pumpAndSettle();
      expect(form.tablesRead, hasLength(2));
    },
    variant: macOS,
  );
}
