import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/app_commands.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/desktop/status_bar.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_list_controller.dart';

import 'support/fakes.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

Future<void> setWindow(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

double contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  final (hi, lo) = la > lb ? (la, lb) : (lb, la);
  return (hi + 0.05) / (lo + 0.05);
}

const connected = ChainStatus(
  primaryUrl: 'ssl://electrum.example:50002',
  backupUrl: 'ssl://backup.example:50002',
  onBackup: false,
  state: ChainStatusState.connected,
);

Widget bar({
  Stream<ChainStatus>? chainStatus,
  Stream<int>? deviceCount,
  Stream<bool>? backupsUnfinished,
  VoidCallback? onOpenBackups,
  Brightness brightness = Brightness.dark,
}) => MaterialApp(
  theme: ThemeData(
    colorScheme: brightness == Brightness.dark
        ? darkColorScheme()
        : lightColorScheme(),
  ),
  home: Scaffold(
    bottomNavigationBar: DesktopStatusBar(
      chainStatus: chainStatus ?? Stream.value(connected),
      network: 'Signet',
      blockHeight: Stream.value(285123),
      deviceCount: deviceCount ?? Stream.value(0),
      backupsUnfinished: backupsUnfinished ?? Stream.value(false),
      onOpenBackups: onOpenBackups ?? () {},
      onOpenServerStatus: (_) {},
    ),
  ),
);

void main() {
  testWidgets('shows connected server and height', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    await tester.pumpWidget(bar());
    await tester.pump();
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('ssl://electrum.example:50002'), findsOneWidget);
    expect(find.text('Signet'), findsOneWidget);
    expect(find.text('Block 285,123'), findsOneWidget);

    await tester.pumpWidget(
      bar(
        chainStatus: Stream.value(
          const ChainStatus(
            primaryUrl: 'ssl://electrum.example:50002',
            backupUrl: 'ssl://backup.example:50002',
            onBackup: true,
            state: ChainStatusState.connected,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('ssl://backup.example:50002'), findsOneWidget);
  });

  testWidgets('shows device count updates', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    final devices = StreamController<int>();
    addTearDown(devices.close);
    await tester.pumpWidget(bar(deviceCount: devices.stream));

    // A zero-length pump lets the event land before the frame.
    devices.add(0);
    await tester.pump(Duration.zero);
    expect(find.text('No devices'), findsOneWidget);
    devices.add(2);
    await tester.pump(Duration.zero);
    expect(find.text('2 devices'), findsOneWidget);
    devices.add(1);
    await tester.pump(Duration.zero);
    expect(find.text('1 device'), findsOneWidget);
  });

  testWidgets('backup link only when unfinished', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    final backups = StreamController<bool>();
    addTearDown(backups.close);
    var opened = 0;
    await tester.pumpWidget(
      bar(backupsUnfinished: backups.stream, onOpenBackups: () => opened++),
    );

    backups.add(false);
    await tester.pump(Duration.zero);
    expect(find.text('Backups unfinished'), findsNothing);

    backups.add(true);
    await tester.pump(Duration.zero);
    await tester.tap(find.text('Backups unfinished'));
    expect(opened, 1);
  });

  test('status text meets 4.5:1 in both themes', () {
    for (final scheme in [lightColorScheme(), darkColorScheme()]) {
      final colors = StatusBarColors.of(scheme);
      for (final (name, color) in [
        ('text', colors.text),
        ('link', colors.link),
        ('warning', colors.warning),
      ]) {
        expect(
          contrast(color, colors.background),
          greaterThanOrEqualTo(4.5),
          reason: '$name in ${scheme.brightness}',
        );
      }
    }
  });

  testWidgets(
    'resizing across 840 keeps the selected wallet and pops nothing',
    (tester) async {
      await setWindow(tester, const Size(1280, 800));
      final wallets = WalletListController(
        keyStream: Stream.value(
          KeyState(
            keys: [FakeKey('Savings'), FakeKey('Spending')],
            restoring: [],
          ),
        ),
      );
      addTearDown(wallets.dispose);
      var mounts = 0;
      late BuildContext homeContext;

      await tester.pumpWidget(
        MaterialApp(
          home: DesktopCommandScope(
            commands: const AppCommands(),
            child: DesktopFrame(
              statusBar: const Text('status bar'),
              child: ListenableBuilder(
                listenable: wallets,
                builder: (context, _) {
                  homeContext = context;
                  return Scaffold(
                    body: _MountCounter(
                      onMount: () => mounts++,
                      child: Text('Showing ${wallets.selected?.name}'),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      wallets.selectedIndex = 1;
      await tester.pump();
      showDialog<void>(
        context: homeContext,
        builder: (_) => const AlertDialog(content: Text('Send sheet')),
      );
      await tester.pumpAndSettle();
      expect(find.text('status bar'), findsOneWidget);

      await setWindow(tester, const Size(390, 844));
      await tester.pumpAndSettle();
      expect(find.text('status bar'), findsNothing);
      expect(find.text('Send sheet'), findsOneWidget);
      expect(find.text('Showing Spending'), findsOneWidget);

      await setWindow(tester, const Size(1280, 800));
      await tester.pumpAndSettle();
      expect(find.text('status bar'), findsOneWidget);
      expect(find.text('Send sheet'), findsOneWidget);
      expect(find.text('Showing Spending'), findsOneWidget);
      expect(mounts, 1);
    },
    variant: macOS,
  );

  testWidgets('the phone bottom bar stays mounted while the window is wide', (
    tester,
  ) async {
    await setWindow(tester, const Size(390, 844));
    var mounts = 0;
    late BuildContext barContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: MobileOnly(
            child: _MountCounter(
              onMount: () => mounts++,
              child: Builder(
                builder: (context) {
                  barContext = context;
                  return const Text('bottom bar');
                },
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('bottom bar'), findsOneWidget);

    // A flow the bar started (a picker, a backup reminder) still holds its
    // context, so widening the window must not unmount it.
    await setWindow(tester, const Size(1280, 800));
    await tester.pumpAndSettle();
    expect(find.text('bottom bar'), findsNothing);
    expect(barContext.mounted, isTrue);

    await setWindow(tester, const Size(390, 844));
    await tester.pumpAndSettle();
    expect(find.text('bottom bar'), findsOneWidget);
    expect(mounts, 1);
  }, variant: macOS);
}

class _MountCounter extends StatefulWidget {
  final VoidCallback onMount;
  final Widget child;

  const _MountCounter({required this.onMount, required this.child});

  @override
  State<_MountCounter> createState() => _MountCounterState();
}

class _MountCounterState extends State<_MountCounter> {
  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
