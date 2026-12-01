import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/device_list.dart';
import 'package:frostsnap/src/rust/api/firmware.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/wallet_create.dart';

import 'support/rust_lib.dart';

DeviceId _id(int seed) =>
    DeviceId(field0: U8Array33(Uint8List(33)..[0] = seed));

FirmwareVersion _firmware(int byte) => FirmwareVersion(
  digest: Sha256Digest(
    field0: U8Array32(Uint8List(32)..fillRange(0, 32, byte)),
  ),
);

/// The firmware this app carries. No release has its digest, nor the device firmware below, so
/// the app reads as a dev build that can upgrade a device on other dev firmware.
final _latest = _firmware(0xcd);

ConnectedDevice _signer(int seed, {int protocol = 1}) => ConnectedDevice(
  thirdParty: SignerAnnouncement(
    protocol: SignerProtocolVersion(field0: protocol),
    maker: 'Acme',
    model: 'S1',
    softwareVersion: '0.1.0',
  ),
  latestFirmware: _latest,
  id: _id(seed),
  recoveryMode: const RecoveryMode.off(),
  genuine: const GenuineStatus.unverified(firmwareSupportsCheck: false),
);

ConnectedDevice _frostsnap(int seed, FirmwareVersion firmware) =>
    ConnectedDevice(
      firmware: firmware,
      latestFirmware: _latest,
      id: _id(seed),
      recoveryMode: const RecoveryMode.off(),
      genuine: const GenuineStatus.unverified(firmwareSupportsCheck: true),
    );

void main() {
  setUpAll(initRustLibForTests);

  group('the devices step', () {
    test('lets a named third-party signer through', () {
      expect(devicesStepComplete([_signer(1)], {_id(1): 'Bob'}), isTrue);
      expect(
        devicesStepComplete(
          [_signer(1), _frostsnap(2, _latest)],
          {_id(1): 'Bob', _id(2): 'Alice'},
        ),
        isTrue,
      );
    });

    test('still wants a name for it', () {
      expect(devicesStepComplete([_signer(1)], {}), isFalse);
    });

    test('stops a signer that speaks a protocol this app does not', () {
      expect(
        devicesStepComplete([_signer(1, protocol: 2)], {_id(1): 'Bob'}),
        isFalse,
      );
    });

    test('still stops a Frostsnap device that needs an upgrade', () {
      expect(
        devicesStepComplete(
          [_signer(1), _frostsnap(2, _firmware(0xab))],
          {_id(1): 'Bob', _id(2): 'Alice'},
        ),
        isFalse,
      );
    });
  });
}
