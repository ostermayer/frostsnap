import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/app_commands.dart';
import 'package:frostsnap/desktop/app_intents.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
final linux = TargetPlatformVariant.only(TargetPlatform.linux);

/// Counts each command's invocations, so a test can see which one ran.
class CommandLog {
  final counts = <String, int>{};

  VoidCallback _count(String name) =>
      () => counts[name] = (counts[name] ?? 0) + 1;

  int operator [](String name) => counts[name] ?? 0;

  AppCommands commands({bool walletSelected = true}) => AppCommands(
    newWallet: _count('newWallet'),
    openSettings: _count('openSettings'),
    toggleHideBalance: _count('toggleHideBalance'),
    showTransactions: walletSelected ? _count('showTransactions') : null,
    showCoins: walletSelected ? _count('showCoins') : null,
    showAddresses: walletSelected ? _count('showAddresses') : null,
    openPsbt: walletSelected ? _count('openPsbt') : null,
    send: walletSelected ? _count('send') : null,
    receive: walletSelected ? _count('receive') : null,
  );
}

Future<void> setWindow(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

/// The native macOS menu as last sent to the platform.
class NativeMenu {
  List<Object?> menus = const [];

  NativeMenu(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.menu,
      (call) async {
        if (call.method == 'Menu.setMenus') {
          menus = (call.arguments as Map)['0'] as List<Object?>;
        }
        return null;
      },
    );
  }

  Map<Object?, Object?>? item(String label, [List<Object?>? within]) {
    for (final entry in (within ?? menus).cast<Map<Object?, Object?>>()) {
      if (entry['label'] == label) return entry;
      final children = entry['children'];
      if (children is List<Object?>) {
        final found = item(label, children);
        if (found != null) return found;
      }
    }
    return null;
  }

  Future<void> select(WidgetTester tester, String label) async {
    final id = item(label)!['id'];
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      SystemChannels.menu.name,
      SystemChannels.menu.codec.encodeMethodCall(
        MethodCall('Menu.selectedCallback', id),
      ),
      (_) {},
    );
    await tester.pump();
  }
}

Future<void> chord(
  WidgetTester tester,
  LogicalKeyboardKey modifier,
  LogicalKeyboardKey key, {
  bool shift = false,
}) async {
  await tester.sendKeyDownEvent(modifier);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(modifier);
}

Widget harness(AppCommands commands, {Widget? body}) => MaterialApp(
  home: DesktopCommandScope(
    commands: commands,
    child: Scaffold(body: body ?? const Center(child: Text('home'))),
  ),
);

void main() {
  testWidgets('shortcut and menu invoke the same send intent on macOS', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final menu = NativeMenu(tester);
    final log = CommandLog();
    await tester.pumpWidget(harness(log.commands()));

    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyS);
    expect(log['send'], 1);

    await menu.select(tester, 'Send…');
    expect(log['send'], 2);
    expect(log.counts.keys, ['send']);
  }, variant: macOS);

  testWidgets('shortcut and menu invoke the same send intent on Linux', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final log = CommandLog();
    await tester.pumpWidget(harness(log.commands()));

    await chord(
      tester,
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.keyS,
    );
    expect(log['send'], 1);

    await tester.tap(find.text('Wallet'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send…'));
    await tester.pumpAndSettle();
    expect(log['send'], 2);
    expect(log.counts.keys, ['send']);
  }, variant: linux);

  testWidgets('every command has its documented key', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    final log = CommandLog();
    await tester.pumpWidget(harness(log.commands()));
    const meta = LogicalKeyboardKey.metaLeft;

    await chord(tester, meta, LogicalKeyboardKey.keyN);
    await chord(tester, meta, LogicalKeyboardKey.keyO);
    await chord(tester, meta, LogicalKeyboardKey.keyR);
    await chord(tester, meta, LogicalKeyboardKey.comma);
    await chord(tester, meta, LogicalKeyboardKey.digit1);
    await chord(tester, meta, LogicalKeyboardKey.digit2);
    await chord(tester, meta, LogicalKeyboardKey.digit3);
    await chord(tester, meta, LogicalKeyboardKey.keyH, shift: true);

    expect(log.counts, {
      'newWallet': 1,
      'openPsbt': 1,
      'receive': 1,
      'openSettings': 1,
      'showTransactions': 1,
      'showCoins': 1,
      'showAddresses': 1,
      'toggleHideBalance': 1,
    });
  }, variant: macOS);

  test('plain letters are never shortcuts', () {
    for (final platform in TargetPlatform.values) {
      for (final activator in appShortcuts(platform).keys) {
        final key = activator as SingleActivator;
        expect(
          key.meta || key.control,
          isTrue,
          reason: '$key on $platform needs Cmd or Ctrl',
        );
      }
    }
  });

  testWidgets('shortcuts are ignored while a text field has focus', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final log = CommandLog();
    final field = TextEditingController();
    addTearDown(field.dispose);
    await tester.pumpWidget(
      harness(log.commands(), body: TextField(controller: field)),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();

    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyS);
    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyR);
    await tester.enterText(find.byType(TextField), 's');
    expect(log.counts, isEmpty);
    expect(field.text, 's');
  }, variant: macOS);

  testWidgets('shortcuts do nothing while a modal route is open', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final menu = NativeMenu(tester);
    final log = CommandLog();
    late BuildContext homeContext;
    var sheets = 0;
    final commands = log.commands();
    await tester.pumpWidget(
      harness(
        AppCommands(
          newWallet: commands.newWallet,
          openSettings: commands.openSettings,
          toggleHideBalance: commands.toggleHideBalance,
          send: () {
            commands.send!();
            sheets++;
            showDialog<void>(
              context: homeContext,
              builder: (_) => const AlertDialog(content: Text('Send sheet')),
            );
          },
        ),
        body: Builder(
          builder: (context) {
            homeContext = context;
            return const Text('home');
          },
        ),
      ),
    );

    // Two presses inside one frame: the second must not stack another sheet.
    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyS);
    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyS);
    await tester.pumpAndSettle();
    expect(sheets, 1);

    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyS);
    await menu.select(tester, 'Send…');
    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyN);
    await tester.pumpAndSettle();
    expect(sheets, 1);
    expect(log['newWallet'], 0);
    expect(find.text('Send sheet'), findsOneWidget);

    Navigator.of(homeContext).pop();
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyN);
    expect(log['newWallet'], 1);
  }, variant: macOS);

  testWidgets(
    'no shortcuts on a phone',
    (tester) async {
      await setWindow(tester, const Size(1280, 800));
      final log = CommandLog();
      await tester.pumpWidget(harness(log.commands()));

      await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyS);
      await chord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyS,
      );
      expect(log.counts, isEmpty);
      expect(find.byType(MenuBar), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('a small desktop window keeps its keys and menus', (
    tester,
  ) async {
    // Smaller than the app allows, in case a window manager ignores that.
    await setWindow(tester, const Size(390, 844));
    final menu = NativeMenu(tester);
    final log = CommandLog();
    await tester.pumpWidget(harness(log.commands()));

    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyS);
    expect(log['send'], 1);
    expect(menu.item('Send…'), isNotNull);
  }, variant: macOS);

  testWidgets('menu items are disabled without a wallet and show their keys', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final log = CommandLog();
    await tester.pumpWidget(harness(log.commands(walletSelected: false)));

    await tester.tap(find.text('Wallet'));
    await tester.pumpAndSettle();
    final send = tester.widget<MenuItemButton>(
      find.widgetWithText(MenuItemButton, 'Send…'),
    );
    expect(send.onPressed, isNull);
    final key = send.shortcut! as SingleActivator;
    expect(key.trigger, LogicalKeyboardKey.keyS);
    expect((key.control, key.meta), (true, false));

    await chord(
      tester,
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.keyS,
    );
    expect(log.counts, isEmpty);
  }, variant: linux);

  testWidgets('the command scope adds no tab stop of its own', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    await tester.pumpWidget(
      harness(
        CommandLog().commands(),
        body: Row(
          children: [
            TextButton(onPressed: () {}, child: const Text('first')),
            TextButton(onPressed: () {}, child: const Text('last')),
          ],
        ),
      ),
    );
    String? focused() => FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<TextButton>()
        ?.child
        .toString();

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(focused(), contains('first'));

    // Back from the first control wraps to the last, not to an invisible stop.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(focused(), contains('last'));
  }, variant: macOS);

  testWidgets('the macOS Edit menu edits the focused text field', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final menu = NativeMenu(tester);
    final field = TextEditingController(text: 'bc1qexample');
    addTearDown(field.dispose);
    await tester.pumpWidget(
      harness(CommandLog().commands(), body: TextField(controller: field)),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();

    await menu.select(tester, 'Select All');
    expect(
      field.selection,
      const TextSelection(baseOffset: 0, extentOffset: 11),
    );
    for (final label in ['Undo', 'Redo', 'Cut', 'Copy', 'Paste']) {
      expect(menu.item(label), isNotNull, reason: label);
    }
  }, variant: macOS);

  testWidgets('the View menu switches to Coins and Addresses like the keys', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final menu = NativeMenu(tester);
    final log = CommandLog();
    await tester.pumpWidget(harness(log.commands()));

    await menu.select(tester, 'Coins');
    await menu.select(tester, 'Addresses');
    await menu.select(tester, 'Transactions');
    expect(log.counts, {
      'showCoins': 1,
      'showAddresses': 1,
      'showTransactions': 1,
    });
    expect(
      [
        for (final label in ['Transactions', 'Coins', 'Addresses'])
          menu.item(label)!['shortcutTrigger'],
      ],
      [
        LogicalKeyboardKey.digit1.keyId,
        LogicalKeyboardKey.digit2.keyId,
        LogicalKeyboardKey.digit3.keyId,
      ],
    );
  }, variant: macOS);

  testWidgets('⌘2 does nothing while a dialog is open', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    final log = CommandLog();
    late BuildContext home;
    await tester.pumpWidget(
      harness(
        log.commands(),
        body: Builder(
          builder: (context) {
            home = context;
            return const Text('home');
          },
        ),
      ),
    );
    showDialog<void>(context: home, builder: (_) => const Text('dialog'));
    await tester.pumpAndSettle();
    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit2);
    await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit3);
    expect(log.counts, isEmpty);
  }, variant: macOS);
}
