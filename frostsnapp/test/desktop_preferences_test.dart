import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/preferences_server.dart';
import 'package:frostsnap/desktop/preferences_window.dart';
import 'package:frostsnap/desktop/window_lock.dart';
import 'package:frostsnap/electrum_server_settings.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/logs.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/device_list.dart';
import 'package:frostsnap/src/rust/api/init.dart';
import 'package:frostsnap/src/rust/api/psbt_manager.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/udev_setup.dart';
import 'package:rxdart/rxdart.dart';

import 'support/fakes.dart';
import 'support/fonts.dart';
import 'support/rust_lib.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
final linux = TargetPlatformVariant.only(TargetPlatform.linux);
final desktops = TargetPlatformVariant({
  TargetPlatform.macOS,
  TargetPlatform.windows,
  TargetPlatform.linux,
});
final phones = TargetPlatformVariant({
  TargetPlatform.android,
  TargetPlatform.iOS,
});

/// The longest default server, so a layout check sees a real address.
const longServer = 'ssl://bitcoin-mainnet.blockstream.info:50002';

/// Settings whose switches can be flipped and read back, so a test can
/// drive the real rows and watch what they write.
class PrefsSettings extends FakeSettings {
  final display = BehaviorSubject.seeded(
    const DisplaySettings(hideBalance: false),
  );
  final developer = BehaviorSubject.seeded(
    const DeveloperSettings(developerMode: false),
  );
  final appearances = <Appearance>[];

  PrefsSettings()
    : super(
        chainStatus: (_) => Stream.value(
          const ChainStatus(
            primaryUrl: longServer,
            backupUrl: 'ssl://electrum.acinq.co:50002',
            onBackup: false,
            state: ChainStatusState.connected,
          ),
        ),
      );

  @override
  Stream<DisplaySettings> subDisplaySettings() => display;

  @override
  Stream<DeveloperSettings> subDeveloperSettings() => developer;

  @override
  Stream<ElectrumSettings> subElectrumSettings() => Stream.value(
    const ElectrumSettings(
      electrumServers: [
        ElectrumServer(
          network: BitcoinNetwork.bitcoin,
          url: longServer,
          backupUrl: 'ssl://electrum.acinq.co:50002',
          enabled: ElectrumEnabled.all,
        ),
      ],
    ),
  );

  @override
  Appearance? appearance() => null;

  @override
  Future<void> setAppearance({required Appearance value}) async =>
      appearances.add(value);

  @override
  bool hideBalance() => display.value.hideBalance;

  @override
  Future<void> setHideBalance({required bool value}) async =>
      display.add(DisplaySettings(hideBalance: value));

  @override
  bool isInDeveloperMode() => developer.value.developerMode;

  @override
  Future<void> setDeveloperMode({required bool value}) async {
    usbCalls.add('developer $value');
    developer.add(DeveloperSettings(developerMode: value));
  }
}

/// What the rows asked of USB and developer mode, in order.
final usbCalls = <String>[];

class _PrefsCoordinator implements Coordinator {
  bool usb = true;

  @override
  String? upgradeFirmwareVersionName() => '0.4.0';

  @override
  String? upgradeFirmwareDigest() => 'ab' * 32;

  @override
  bool usbEnabled() => usb;

  @override
  void setUsbEnabled({required bool enabled}) {
    usb = enabled;
    usbCalls.add('usb $enabled');
  }

  @override
  Stream<DeviceListUpdate> subDeviceEvents() => Stream.value(
    const DeviceListUpdate(
      changes: [],
      state: DeviceListState(devices: [], unlisted: [], stateId: 0),
    ),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakePsbtManager implements PsbtManager {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> setWindow(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

/// An app with one button that opens Settings, the way the menu, the ⌘,
/// key and the sidebar all do.
Widget app(Settings settings) => FrostsnapContext(
  logStream: Stream.value('a log line'),
  appCtx: AppCtx(settings: settings, psbtManager: _FakePsbtManager()),
  child: SettingsContext(
    settings: settings,
    child: MaterialApp(
      theme: appTheme(darkColorScheme()),
      builder: (context, app) => WindowLockScope(child: app!),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => openSettings(context),
            child: const Text('open settings'),
          ),
        ),
      ),
    ),
  ),
);

Future<void> openPreferences(
  WidgetTester tester,
  PrefsSettings settings,
) async {
  await tester.pumpWidget(app(settings));
  await tester.tap(find.text('open settings'));
  await tester.pumpAndSettle();
}

Future<void> openSection(WidgetTester tester, String section) async {
  await tester.tap(
    find.descendant(of: find.byType(ListTile), matching: find.text(section)),
  );
  await tester.pumpAndSettle();
}

final window = find.byType(PreferencesWindow);

/// The window's own surface, not the dialog's full-screen layout around it.
Rect surface(WidgetTester tester) => tester.getRect(
  find
      .descendant(of: find.byType(Dialog), matching: find.byType(Material))
      .first,
);

void main() {
  setUpAll(() async {
    await initRustLibForTests();
    coord = _PrefsCoordinator();
  });
  setUp(usbCalls.clear);

  testWidgets(
    'desktop Settings opens as a preferences window with sections',
    (tester) async {
      await setWindow(tester, const Size(1280, 800));
      await openPreferences(tester, PrefsSettings());

      expect(window, findsOneWidget);
      expect(find.byType(SettingsPage), findsNothing);
      for (final section in ['General', 'Server', 'Privacy', 'Devices']) {
        expect(
          find.descendant(
            of: find.byType(ListTile),
            matching: find.text(section),
          ),
          findsOneWidget,
          reason: section,
        );
      }
      // General opens first.
      expect(find.text('Theme'), findsOneWidget);
      expect(find.text('Developer mode'), findsOneWidget);
      expect(find.text('Logs'), findsOneWidget);
      expect(find.text('App version'), findsOneWidget);
      expect(surface(tester).size, PreferencesWindow.size);
    },
    variant: desktops,
  );

  testWidgets('every section and page fits the smallest desktop window', (
    tester,
  ) async {
    await loadAppFonts(tester);
    await setWindow(tester, const Size(1140, 600));
    final settings = PrefsSettings();
    settings.developer.add(const DeveloperSettings(developerMode: true));
    await openPreferences(tester, settings);

    final screen = Offset.zero & const Size(1140, 600);
    for (final section in PreferencesSection.values) {
      await openSection(tester, section.label);
      expect(tester.takeException(), isNull, reason: section.label);
      expect(screen.contains(surface(tester).topLeft), isTrue);
      expect(screen.contains(surface(tester).bottomRight), isTrue);
    }
    await openSection(tester, 'Privacy');
    expect(find.text('Lock now'), findsOneWidget);
    await openSection(tester, 'General');
    await tester.tap(find.text('Logs'));
    await tester.pumpAndSettle();
    expect(find.byType(LogPane), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: desktops);

  testWidgets('the sidebar switches sections and shows which is open', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    await openPreferences(tester, PrefsSettings());

    await openSection(tester, 'Privacy');
    expect(find.text('Hide amounts'), findsOneWidget);
    expect(find.text('Theme'), findsNothing);

    final tile = find.ancestor(
      of: find.text('Privacy'),
      matching: find.byType(ListTile),
    );
    expect(tester.widget<ListTile>(tile).selected, isTrue);
    // A tile paints its highlight on the nearest Material, so that one must
    // be the sidebar, with nothing painted over the highlight.
    final material = tester.widget<Material>(
      find.ancestor(of: tile, matching: find.byType(Material)).first,
    );
    expect(
      material.color,
      Theme.of(tester.element(tile)).colorScheme.surfaceContainerLow,
    );
  }, variant: macOS);

  testWidgets('Tab goes through the sidebar before the section', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    await openPreferences(tester, PrefsSettings());
    // Server's controls sit level with the sidebar's lower tiles.
    await openSection(tester, 'Server');

    Focus.of(
      tester.element(
        find.descendant(
          of: find.byType(ListTile),
          matching: find.text('General'),
        ),
      ),
    ).requestFocus();
    await tester.pump();
    for (final next in ['Server', 'Privacy', 'Devices']) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final focused = FocusManager.instance.primaryFocus!.context!;
      expect(
        find.descendant(
          of: find.byWidget(focused.widget),
          matching: find.text(next),
        ),
        findsOneWidget,
        reason: next,
      );
    }
  }, variant: macOS);

  testWidgets('the window names itself for screen readers', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    final semantics = tester.ensureSemantics();
    await openPreferences(tester, PrefsSettings());

    expect(find.bySemanticsLabel('Settings'), findsWidgets);
    final named = find.byWidgetPredicate(
      (w) =>
          w is Semantics &&
          w.properties.namesRoute == true &&
          w.properties.label == 'Settings',
    );
    expect(named, findsOneWidget);
    semantics.dispose();
  }, variant: macOS);

  testWidgets('Hide amounts flips the same setting as the balance toggle', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final settings = PrefsSettings();
    await openPreferences(tester, settings);
    await openSection(tester, 'Privacy');

    await tester.tap(find.text('Hide amounts'));
    await tester.pumpAndSettle();
    expect(settings.hideBalance(), isTrue);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isTrue,
    );

    // The menu's toggle changes it outside the window; the switch follows.
    settings.display.add(const DisplaySettings(hideBalance: false));
    await tester.pumpAndSettle();
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isFalse,
    );
  }, variant: macOS);

  testWidgets('the theme picker stores the pick', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    final settings = PrefsSettings();
    await openPreferences(tester, settings);

    await tester.tap(find.text('Light'));
    await tester.pumpAndSettle();
    expect(settings.appearances, [Appearance.light]);
  }, variant: macOS);

  testWidgets('Server lists the servers', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    await openPreferences(tester, PrefsSettings());
    await openSection(tester, 'Server');

    expect(find.text(longServer), findsOneWidget);
    expect(find.text('ssl://electrum.acinq.co:50002'), findsOneWidget);
  }, variant: macOS);

  testWidgets('Esc and the close button shut the window', (tester) async {
    await setWindow(tester, const Size(1280, 800));
    await openPreferences(tester, PrefsSettings());

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(window, findsNothing);

    await tester.tap(find.text('open settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(window, findsNothing);
  }, variant: macOS);

  testWidgets('Logs opens over the window and Esc returns to the window', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    await openPreferences(tester, PrefsSettings());

    await tester.tap(find.text('Logs'));
    await tester.pumpAndSettle();
    expect(find.text('a log line'), findsOneWidget);
    final page = ModalRoute.of(tester.element(find.byType(LogPane)))!;
    expect((page as DialogRoute).barrierColor, Colors.transparent);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(LogPane), findsNothing);
    expect(window, findsOneWidget);
  }, variant: macOS);

  testWidgets('developer mode and USB keep their rules through the window', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final settings = PrefsSettings();
    await openPreferences(tester, settings);

    await tester.tap(find.text('Developer mode'));
    await tester.pumpAndSettle();
    await openSection(tester, 'Devices');
    await tester.tap(find.widgetWithText(SwitchListTile, 'USB'));
    await tester.pumpAndSettle();
    await openSection(tester, 'General');
    await tester.tap(find.text('Developer mode'));
    await tester.pumpAndSettle();

    // Leaving developer mode turns USB back on, since its switch hides.
    expect(usbCalls, [
      'developer true',
      'usb false',
      'usb true',
      'developer false',
    ]);
  }, variant: macOS);

  testWidgets('Devices shows the developer tools only in developer mode', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final settings = PrefsSettings();
    await openPreferences(tester, settings);
    await openSection(tester, 'Devices');

    expect(find.text('Erase multiple devices'), findsNothing);
    expect(find.textContaining('needs no setup'), findsOneWidget);

    settings.developer.add(const DeveloperSettings(developerMode: true));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(SwitchListTile, 'USB'), findsOneWidget);
    expect(find.text('Erase multiple devices'), findsOneWidget);
    expect(find.textContaining('needs no setup'), findsNothing);
  }, variant: macOS);

  testWidgets('a section in developer mode draws its tools from the start', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final settings = PrefsSettings();
    settings.developer.add(const DeveloperSettings(developerMode: true));
    await openPreferences(tester, settings);

    await tester.tap(
      find.descendant(
        of: find.byType(ListTile),
        matching: find.text('Devices'),
      ),
    );
    await tester.pump();
    expect(find.text('Erase multiple devices'), findsOneWidget);
    expect(find.textContaining('needs no setup'), findsNothing);
  }, variant: macOS);

  testWidgets('erasing with no devices says so inside the window', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    final settings = PrefsSettings();
    settings.developer.add(const DeveloperSettings(developerMode: true));
    await openPreferences(tester, settings);
    await openSection(tester, 'Devices');

    await tester.tap(find.text('Erase multiple devices'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 750));
    expect(
      find.descendant(
        of: window,
        matching: find.text('Connect one or more devices to erase'),
      ),
      findsOneWidget,
    );
  }, variant: macOS);

  testWidgets('Linux opens the USB device setup and comes back', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    await openPreferences(tester, PrefsSettings());
    await openSection(tester, 'Devices');
    expect(find.textContaining('needs no setup'), findsNothing);

    await tester.tap(find.text('USB device setup'));
    // The page checks the rules on disk, and spins until it knows.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(UdevSetupPage), findsOneWidget);

    await tester.tap(find.byType(BackButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(UdevSetupPage), findsNothing);
    expect(window, findsOneWidget);
  }, variant: linux);

  testWidgets('phones keep the Settings page at 390x844', (tester) async {
    await setWindow(tester, const Size(390, 844));
    await openPreferences(tester, PrefsSettings());

    expect(find.byType(SettingsPage), findsOneWidget);
    expect(window, findsNothing);
    expect(find.text('Appearance'), findsOneWidget);
    expect(find.text('Electrum server'), findsOneWidget);
  }, variant: phones);

  testWidgets('the phone rows keep developer mode and USB as they were', (
    tester,
  ) async {
    await setWindow(tester, const Size(390, 844));
    await openPreferences(tester, PrefsSettings());

    expect(find.text('Erase multiple devices'), findsNothing);
    await tester.scrollUntilVisible(find.text('Developer mode'), 100);
    await tester.tap(find.text('Developer mode'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Erase multiple devices'), 100);
    expect(find.text('Erase multiple devices'), findsOneWidget);

    await tester.tap(find.widgetWithText(SwitchListTile, 'USB'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Developer mode'));
    await tester.pumpAndSettle();
    expect(usbCalls, [
      'developer true',
      'usb false',
      'usb true',
      'developer false',
    ]);
    expect(find.text('Erase multiple devices'), findsNothing);
  }, variant: phones);

  testWidgets('Server shows the desktop server settings, not the phone page', (
    tester,
  ) async {
    await setWindow(tester, const Size(1280, 800));
    await openPreferences(tester, PrefsSettings());
    await openSection(tester, 'Server');
    expect(find.byType(ServerPreferences), findsOneWidget);
    expect(find.byType(ElectrumServerSettingsPage), findsNothing);
  }, variant: macOS);
}
