import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/device_list.dart';
import 'package:frostsnap/src/rust/api/firmware.dart';
import 'package:frostsnap/src/rust/api/keygen.dart';
import 'package:frostsnap/src/rust/api/nonce_replenish.dart';
import 'package:frostsnap/src/rust/frb_generated.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/wallet_create.dart';

// A device drops the name preview it holds whenever it gets a `Cancel`, and the
// firmware panics if keygen finalizes while it holds no name. The form keeps the
// names, so starting keygen must send every selected device its name again,
// whatever was cancelled on the way there.

ConnectedDevice connectedDevice(int seed) => ConnectedDevice(
  firmware: FirmwareVersion(
    digest: Sha256Digest(field0: U8Array32(Uint8List(32))),
  ),
  id: DeviceId(field0: U8Array33(Uint8List(33)..[0] = seed)),
  recoveryMode: const RecoveryMode.off(),
  genuine: const GenuineStatus.unverified(firmwareSupportsCheck: false),
);

final alpha = connectedDevice(1);
final bravo = connectedDevice(2);

String label(DeviceId id) => id == alpha.id ? 'alpha' : 'bravo';

class _FakeApi implements RustLibApi {
  @override
  int crateApiNameKeyNameMaxLength() => 20;

  @override
  bool crateApiDeviceListConnectedDeviceNeedsFirmwareUpgrade({
    required ConnectedDevice that,
  }) => false;

  @override
  FirmwareUpgradeEligibility
  crateApiDeviceListConnectedDeviceFirmwareUpgradeEligibility({
    required ConnectedDevice that,
  }) => const FirmwareUpgradeEligibility.upToDate();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeNonceRequest implements NonceRequest {
  _FakeNonceRequest(this.noncesNeeded);

  final bool noncesNeeded;

  @override
  bool someNoncesRequested() => noncesNeeded;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Records, in order, what the wallet-create flow sends towards the devices.
class _FakeCoordinator implements Coordinator {
  final sent = <String>[];
  bool noncesNeeded = true;

  // Never closed, so the device list stays live for the whole test.
  final _deviceEvents = StreamController<DeviceListUpdate>()
    ..add(
      DeviceListUpdate(
        changes: [
          DeviceListChange(
            kind: DeviceListChangeKind.added,
            index: 0,
            device: alpha,
          ),
          DeviceListChange(
            kind: DeviceListChangeKind.added,
            index: 1,
            device: bravo,
          ),
        ],
        state: DeviceListState(
          devices: [alpha, bravo],
          unlisted: [],
          stateId: 1,
        ),
      ),
    );

  @override
  Stream<DeviceListUpdate> subDeviceEvents() => _deviceEvents.stream;

  // Like the real call, the preview is sent only after control returns to the
  // caller, so keygen must await it to be sure the preview goes out first.
  @override
  Future<void> updateNamePreview({
    required DeviceId id,
    required String name,
  }) async {
    await (previewGate?.future ?? Future<void>.value());
    sent.add('preview ${label(id)} $name');
    onPreviewSent?.call(id);
  }

  /// Runs once each preview is sent, while keygen is still waiting on it.
  void Function(DeviceId id)? onPreviewSent;
  Completer<void>? previewGate;

  /// Holds `cancelProtocol` until released, like a cancel still on its way.
  Completer<void>? cancelGate;

  @override
  Future<void> sendCancel({required DeviceId id}) async =>
      sent.add('cancel ${label(id)}');

  @override
  Future<void> cancelProtocol() async {
    await (cancelGate?.future ?? Future<void>.value());
    sent.add('cancel all');
  }

  @override
  NonceRequest createNonceRequest({required List<DeviceId> devices}) =>
      _FakeNonceRequest(noncesNeeded);

  @override
  Stream<NonceReplenishState> replenishNonces({
    required NonceRequest nonceRequest,
    required List<DeviceId> devices,
  }) => const Stream.empty();

  @override
  Stream<KeyGenState> generateNewKey({
    required int threshold,
    required List<DeviceId> devices,
    required String keyName,
    required BitcoinNetwork network,
  }) {
    sent.add('keygen $threshold of ${devices.map(label).join(',')}');
    return const Stream.empty();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Opens wallet create on Add devices with both devices connected and named.
Future<(WalletCreateController, BuildContext)> openWithNamedDevices(
  WidgetTester tester,
) async {
  late BuildContext context;
  await tester.pumpWidget(
    Builder(
      builder: (c) {
        context = c;
        return const SizedBox();
      },
    ),
  );
  final controller = WalletCreateController();
  await tester.pump();

  controller.nameController.text = 'Savings';
  controller.next(context);
  await tester.pump();
  controller.setDeviceName(alpha.id, 'Alpha');
  controller.setDeviceName(bravo.id, 'Bravo');
  await tester.pump();
  return (controller, context);
}

void main() {
  late _FakeCoordinator fake;

  setUpAll(() {
    RustLib.initMock(api: _FakeApi());
    coord = fake = _FakeCoordinator();
  });

  setUp(() {
    fake.sent.clear();
    fake.noncesNeeded = true;
    fake.onPreviewSent = null;
    fake.previewGate = null;
    fake.cancelGate = null;
  });

  testWidgets(
    'going back from Preparing devices, keygen re-sends every name first',
    (tester) async {
      final (controller, context) = await openWithNamedDevices(tester);
      addTearDown(controller.dispose);
      controller.next(context);
      await tester.pump();
      expect(controller.step, WalletCreateStep.nonceReplenish);

      // Cancels the nonce protocol, which sends every device a `Cancel`.
      controller.back(context);
      fake.noncesNeeded = false;
      controller.next(context);
      await tester.pump();
      expect(controller.step, WalletCreateStep.threshold);

      await controller.startKeygen();

      final cancel = fake.sent.lastIndexOf('cancel all');
      expect(cancel, isNot(-1));
      expect(fake.sent.sublist(cancel + 1), [
        'preview alpha Alpha',
        'preview bravo Bravo',
        'keygen 2 of alpha,bravo',
      ]);
    },
  );

  testWidgets('keygen does not start while a device has no name', (
    tester,
  ) async {
    final (controller, context) = await openWithNamedDevices(tester);
    addTearDown(controller.dispose);
    fake.noncesNeeded = false;
    controller.next(context);
    await tester.pump();
    expect(controller.step, WalletCreateStep.threshold);
    expect(controller.canGoNext, isTrue);

    // Stands in for a name cleared on the way to the threshold step.
    controller.setDeviceName(bravo.id, '');
    expect(controller.canGoNext, isFalse);
    fake.sent.clear();
    await expectLater(
      controller.startKeygen(),
      throwsA(isA<WalletCreateException>()),
    );
    expect(fake.sent, isEmpty);
  });

  testWidgets('keygen does not start if a name is cleared while the names '
      'are sent', (tester) async {
    final (controller, context) = await openWithNamedDevices(tester);
    addTearDown(controller.dispose);
    fake.noncesNeeded = false;
    controller.next(context);
    await tester.pump();
    expect(controller.step, WalletCreateStep.threshold);

    fake.onPreviewSent = (id) {
      if (id == alpha.id) controller.setDeviceName(bravo.id, '');
    };
    await expectLater(
      controller.startKeygen(),
      throwsA(isA<WalletCreateException>()),
    );
    expect(fake.sent.where((s) => s.startsWith('keygen')), isEmpty);
  });

  testWidgets('keygen does not start once the page has closed', (tester) async {
    final (controller, context) = await openWithNamedDevices(tester);
    fake.noncesNeeded = false;
    controller.next(context);
    await tester.pump();
    expect(controller.step, WalletCreateStep.threshold);

    final gate = fake.previewGate = Completer();
    final keygen = controller.startKeygen();
    controller.dispose();
    gate.complete();
    await expectLater(keygen, throwsA(isA<WalletCreateException>()));
    expect(fake.sent.where((s) => s.startsWith('keygen')), isEmpty);
  });

  /// Opens on the threshold step with the first name preview of a keygen start
  /// held pending.
  Future<(WalletCreateController, BuildContext, Future<Stream<KeyGenState>>)>
  startKeygenHeld(WidgetTester tester) async {
    final (controller, context) = await openWithNamedDevices(tester);
    addTearDown(controller.dispose);
    fake.noncesNeeded = false;
    controller.next(context);
    await tester.pump();
    expect(controller.step, WalletCreateStep.threshold);
    expect(controller.form.threshold, 2);

    fake.previewGate = Completer();
    return (controller, context, controller.startKeygen());
  }

  testWidgets('keygen does not start after going back while the names are '
      'sent', (tester) async {
    final (controller, context, keygen) = await startKeygenHeld(tester);
    controller.back(context);
    expect(controller.step, WalletCreateStep.devices);

    fake.previewGate!.complete();
    await expectLater(keygen, throwsA(isA<WalletCreateException>()));
    expect(fake.sent.where((s) => s.startsWith('keygen')), isEmpty);
  });

  testWidgets('keygen uses the threshold from when Generate keys was tapped', (
    tester,
  ) async {
    final (controller, _, keygen) = await startKeygenHeld(tester);
    controller.form.threshold = 1;

    fake.previewGate!.complete();
    await keygen;
    expect(fake.sent.where((s) => s.startsWith('keygen')), [
      'keygen 2 of alpha,bravo',
    ]);
  });

  testWidgets('keygen waits for a cancel still on its way before the names', (
    tester,
  ) async {
    final (controller, context) = await openWithNamedDevices(tester);
    addTearDown(controller.dispose);
    controller.next(context);
    await tester.pump();
    expect(controller.step, WalletCreateStep.nonceReplenish);

    final cancel = fake.cancelGate = Completer();
    controller.back(context);
    fake.noncesNeeded = false;
    controller.next(context);
    await tester.pump();
    expect(controller.step, WalletCreateStep.threshold);

    fake.sent.clear();
    final keygen = controller.startKeygen();
    await tester.pump();
    cancel.complete();
    await keygen;
    expect(fake.sent, [
      'cancel all',
      'preview alpha Alpha',
      'preview bravo Bravo',
      'keygen 2 of alpha,bravo',
    ]);
  });
}
