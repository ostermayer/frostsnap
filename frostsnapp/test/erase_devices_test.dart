import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/preferences_window.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/device_list.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:rxdart/rxdart.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/rust_lib.dart';

/// The device list, held back until a test lets it through, as when the
/// app has yet to hear from USB.
final deviceEvents = StreamController<DeviceListUpdate>.broadcast();

class _Coordinator implements Coordinator {
  @override
  Stream<DeviceListUpdate> subDeviceEvents() => deviceEvents.stream;

  @override
  String? upgradeFirmwareVersionName() => null;

  @override
  String? upgradeFirmwareDigest() => null;

  @override
  bool usbEnabled() => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Settings extends FakeSettings {
  @override
  Stream<DeveloperSettings> subDeveloperSettings() =>
      BehaviorSubject.seeded(const DeveloperSettings(developerMode: true));

  @override
  Appearance? appearance() => null;
}

void main() {
  setUpAll(() async {
    await initRustLibForTests();
    coord = _Coordinator();
  });

  testWidgets(
    'closing Settings while the device list loads erases nothing',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        SettingsContext(
          settings: _Settings(),
          child: MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => showPreferencesWindow(
                  context,
                  section: PreferencesSection.devices,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Erase multiple devices'));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(PreferencesWindow), findsNothing);

      deviceEvents.add(
        DeviceListUpdate(
          changes: const [],
          state: DeviceListState(
            devices: [plugged],
            unlisted: const [],
            stateId: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Erase Multiple Devices'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
