import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/restoration/device_discovery.dart';
import 'package:frostsnap/restoration/state.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/recovery.dart';
import 'package:frostsnap/src/rust/frb_generated.dart';
import 'package:frostsnap/src/rust/lib.dart';

class _Stub {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRustApi extends _Stub implements RustLibApi {}

class _FakeRecoverShare extends _Stub implements RecoverShare {
  @override
  final heldBy = DeviceId(field0: U8Array33(Uint8List(33)));
}

const refusal = "This key share belongs to existing wallet 'Savings'";

class _FakeStartRestorationError extends _Stub
    implements StartRestorationError {
  @override
  String toString() => refusal;
}

/// Each discovery gets its own stream of devices, and each share check runs
/// [check].
class _FakeCoordinator extends _Stub implements Coordinator {
  final discoveries = <StreamController<WaitForSingleDeviceState>>[];
  Future<StartRestorationError?> Function() check = () async => null;
  var checks = 0;

  /// The latest discovery's devices.
  StreamController<WaitForSingleDeviceState> get devices => discoveries.last;

  @override
  Stream<WaitForSingleDeviceState> waitForSingleDevice() {
    final discovery = StreamController<WaitForSingleDeviceState>();
    discoveries.add(discovery);
    return discovery.stream;
  }

  @override
  Future<StartRestorationError?> checkStartRestoringKeyFromDeviceShare({
    required RecoverShare recoverShare,
    required SymmetricKey encryptionKey,
  }) {
    checks++;
    return check();
  }
}

const newRestoration = RecoveryContext.newRestoration();

final share = _FakeRecoverShare();
final deviceWithShare = WaitForSingleDeviceState.deviceWithShare(
  deviceId: share.heldBy,
  share: share,
);

Future<StartRestorationError?> failingCheck() async =>
    throw PanicException('keystore unavailable');

final errorCard = find.byIcon(Icons.error_outline);

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

/// The error card's buttons fit a 400 wide card only at a smaller text scale
/// with the test font.
Widget smallText(Widget child) => Builder(
  builder: (context) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: const TextScaler.linear(0.5)),
    child: child,
  ),
);

/// Opens discovery as a page, so it can be left, adding each share it hands
/// on to [ready].
Future<void> openDiscovery(
  WidgetTester tester,
  List<RecoverShare?> ready,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => Material(
                child: smallText(
                  DeviceDiscoveryWidget(
                    recoveryContext: newRestoration,
                    onDeviceReady: (_, share) => ready.add(share),
                  ),
                ),
              ),
            ),
          ),
          child: const Text('Open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await settle(tester);
}

/// Opens discovery, plugs in a device, and taps Cancel while its check runs,
/// leaving the page on its exit animation. Returns the check, for the test
/// to finish.
Future<Completer<StartRestorationError?>> leaveWhileChecking(
  WidgetTester tester,
  _FakeCoordinator fakeCoord,
  List<RecoverShare?> ready,
) async {
  final check = Completer<StartRestorationError?>();
  fakeCoord.check = () => check.future;
  await openDiscovery(tester, ready);
  fakeCoord.devices.add(deviceWithShare);
  await tester.pump();

  await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
  await tester.pump();
  expect(find.byType(DeviceDiscoveryWidget), findsOneWidget);
  return check;
}

/// Lets a check that finished during the exit animation land while the page
/// is still leaving, then lets it finish leaving.
Future<void> landWhileLeaving(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  expect(find.byType(DeviceDiscoveryWidget), findsOneWidget);
  expect(errorCard, findsNothing);
  await settle(tester);
  expect(find.byType(DeviceDiscoveryWidget), findsNothing);
}

void main() {
  late _FakeCoordinator fakeCoord;
  late List<RecoverShare?> ready;
  setUpAll(() => RustLib.initMock(api: _FakeRustApi()));
  setUp(() {
    coord = fakeCoord = _FakeCoordinator();
    ready = [];
  });

  // A check can fail without refusing the share: the keystore or the bridge
  // can throw. The screen must say so, not ask for a device that is already
  // plugged in, and offer to check it again.
  testWidgets('a share check that throws says so', (tester) async {
    fakeCoord.check = failingCheck;
    await openDiscovery(tester, ready);

    fakeCoord.devices.add(deviceWithShare);
    await settle(tester);

    expect(find.text("Couldn't check this device"), findsNWidgets(2));
    expect(find.textContaining('keystore unavailable'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Try Again'), findsOneWidget);
    expect(find.text('Incompatible Device'), findsNothing);
    expect(find.text('Try Another Device'), findsNothing);
    expect(find.textContaining('Plug in a Frostsnap'), findsNothing);
    expect(ready, isEmpty);
  });

  // A refused share keeps its title and reason, and the way on is another
  // device.
  testWidgets('a refused share says why', (tester) async {
    fakeCoord.check = () async => _FakeStartRestorationError();
    await openDiscovery(tester, ready);

    fakeCoord.devices.add(deviceWithShare);
    await settle(tester);

    expect(find.text('Incompatible Device'), findsNWidgets(2));
    expect(find.text(refusal), findsOneWidget);
    expect(
      find.widgetWithText(TextButton, 'Try Another Device'),
      findsOneWidget,
    );
    expect(find.text('Try Again'), findsNothing);
    expect(ready, isEmpty);
  });

  // Discovery finishes once it reports a device, so replugging it does
  // nothing. Try Again is the way out of a failed check: it starts a new
  // discovery, which checks the device still plugged in again.
  testWidgets('after a check throws, Try Again checks the device '
      'again', (tester) async {
    fakeCoord.check = failingCheck;
    await openDiscovery(tester, ready);
    fakeCoord.devices.add(deviceWithShare);
    await settle(tester);

    fakeCoord.check = () async => null;
    await tester.tap(find.text('Try Again'));
    await tester.pump();
    expect(errorCard, findsNothing);
    expect(fakeCoord.discoveries, hasLength(2));

    // A new discovery starts by reporting each device already plugged in.
    fakeCoord.devices.add(deviceWithShare);
    await settle(tester);

    // The device is handed on only after its share is checked again.
    expect(fakeCoord.checks, 2);
    expect(ready, [share]);
  });

  // The user can leave while a check runs, and the page stays mounted until
  // its exit animation ends. A pass that comes in then must not hand the
  // device on from a page the user left.
  testWidgets('a check that passes while the user leaves hands nothing on', (
    tester,
  ) async {
    final check = await leaveWhileChecking(tester, fakeCoord, ready);

    check.complete(null);
    await landWhileLeaving(tester);

    expect(tester.takeException(), isNull);
    expect(ready, isEmpty);
  });

  // The same for a check that throws: the leaving page doesn't show it.
  testWidgets('a check that throws while the user leaves shows nothing', (
    tester,
  ) async {
    final check = await leaveWhileChecking(tester, fakeCoord, ready);

    check.completeError(PanicException('keystore unavailable'));
    await landWhileLeaving(tester);

    expect(tester.takeException(), isNull);
    expect(ready, isEmpty);
  });
}
