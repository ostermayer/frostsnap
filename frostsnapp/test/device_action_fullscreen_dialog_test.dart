import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/device_action_fullscreen_dialog.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/lib.dart';

final _device = DeviceId(field0: U8Array33(Uint8List(33)..fillRange(0, 33, 2)));

// The dialog's device art animates forever, so pumpAndSettle never returns.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets('clearing a covered dialog closes it, not the route above', (
    tester,
  ) async {
    late BuildContext home;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            home = context;
            return const SizedBox();
          },
        ),
      ),
    );
    final connected = StreamController<Set<DeviceId>>();
    final controller = FullscreenActionDialogController<void>(
      context: home,
      devices: [_device],
      title: 'sign',
      connectedDevices: connected.stream,
    );
    connected.add({_device});
    await _settle(tester);
    expect(find.text('sign'), findsOneWidget);
    Navigator.of(
      home,
      rootNavigator: true,
    ).push(MaterialPageRoute<void>(builder: (_) => const Text('above')));
    await _settle(tester);

    var dismissed = false;
    controller.clearAllActionsNeeded().then((_) => dismissed = true);
    await _settle(tester);

    expect(dismissed, isTrue);
    expect(find.text('above'), findsOneWidget);
    expect(find.text('sign', skipOffstage: false), findsNothing);

    controller.dispose();
    connected.close();
  });

  testWidgets('disposing the controller closes its dialog', (tester) async {
    late BuildContext home;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            home = context;
            return const SizedBox();
          },
        ),
      ),
    );
    final connected = StreamController<Set<DeviceId>>();
    var calledBack = false;
    final controller = FullscreenActionDialogController<void>(
      context: home,
      devices: [_device],
      title: 'verify',
      connectedDevices: connected.stream,
      onDismissed: () => calledBack = true,
    );
    connected.add({_device});
    await _settle(tester);
    expect(find.text('verify'), findsOneWidget);

    controller.dispose();
    await _settle(tester);

    expect(find.text('verify', skipOffstage: false), findsNothing);
    expect(calledBack, isFalse, reason: 'the owner let go first');
    connected.close();
  });

  testWidgets(
    'an owner disposing the controller as it goes closes its dialog',
    (tester) async {
      final connected = StreamController<Set<DeviceId>>.broadcast();
      addTearDown(connected.close);
      await tester.pumpWidget(
        MaterialApp(home: _DialogOwner(connected: connected.stream)),
      );
      connected.add({_device});
      await _settle(tester);
      expect(find.text('owned'), findsOneWidget);

      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await _settle(tester);

      expect(tester.takeException(), isNull);
      expect(find.text('owned', skipOffstage: false), findsNothing);
    },
  );

  testWidgets('disposing the controller before its dialog first builds closes '
      'it', (tester) async {
    late BuildContext home;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            home = context;
            return const SizedBox();
          },
        ),
      ),
    );
    final connected = StreamController<Set<DeviceId>>.broadcast(sync: true);
    addTearDown(connected.close);
    final controller = FullscreenActionDialogController<void>(
      context: home,
      devices: [_device],
      title: 'unbuilt',
      connectedDevices: connected.stream,
    );
    // Pushes the dialog at once; it builds on the next frame.
    connected.add({_device});
    controller.dispose();
    await _settle(tester);

    expect(tester.takeException(), isNull);
    expect(find.text('unbuilt', skipOffstage: false), findsNothing);
  });
}

/// A screen that owns a device dialog for as long as it is up, the way Receive owns its
/// verification dialog.
class _DialogOwner extends StatefulWidget {
  const _DialogOwner({required this.connected});

  final Stream<Set<DeviceId>> connected;

  @override
  State<_DialogOwner> createState() => _DialogOwnerState();
}

class _DialogOwnerState extends State<_DialogOwner> {
  late final FullscreenActionDialogController<void> controller;

  @override
  void initState() {
    super.initState();
    controller = FullscreenActionDialogController<void>(
      context: context,
      devices: [_device],
      title: 'owned',
      connectedDevices: widget.connected,
      onDismissed: () {},
    );
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox();
}
