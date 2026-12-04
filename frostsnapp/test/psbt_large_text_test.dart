import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/device_colors.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/maybe_fullscreen_dialog.dart';
import 'package:frostsnap/psbt.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/broadcast.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/signer_selection.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';
import 'package:frostsnap/src/rust/frb_generated.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:frostsnap/wallet.dart';

import 'support/large_text.dart';

class _Stub {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeApi extends _Stub implements RustLibApi {
  @override
  KeyId crateApiMasterAppkeyKeyId({required MasterAppkey that}) =>
      KeyId(field0: U8Array32(Uint8List(32)));
}

class _FakeOpaqueBroadcast extends _Stub implements Broadcast {}

class _FakeUnitBcast extends UnitBcast {
  _FakeUnitBcast() : super(field0: _FakeOpaqueBroadcast());

  @override
  Stream<void> watch() => const Stream.empty();
}

class _FakeSelection extends _Stub implements SignerSelection {
  @override
  UnitBcast changes() => _FakeUnitBcast();

  @override
  int threshold() => 1;

  @override
  int remaining() => 0;

  @override
  List<SignerRow> rows() => const [];
}

class _FakeAccessStructure extends _Stub implements AccessStructure {}

class _FakeFrostKey extends _Stub implements FrostKey {
  @override
  List<AccessStructure> accessStructures() => [_FakeAccessStructure()];
}

class _FakeCoordinator extends _Stub implements Coordinator {
  @override
  FrostKey? getFrostKey({required KeyId keyId}) => _FakeFrostKey();

  @override
  SignerSelection signerSelection({required AccessStructure accessStructure}) =>
      _FakeSelection();
}

class _FakeSuperWallet extends _Stub implements SuperWallet {}

/// Opens the PSBT page the way the wallet's More menu does.
Future<void> _openPsbtPage(WidgetTester tester) async {
  final wallet = Wallet(
    superWallet: _FakeSuperWallet(),
    masterAppkey: MasterAppkey(field0: U8Array65(Uint8List(65))),
  );
  await tester.pumpWidget(
    MaterialApp(
      theme: appTheme(),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => MaybeFullscreenDialog.show(
              context: context,
              child: LoadPsbtPage(wallet: wallet),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() {
    RustLib.initMock(api: _FakeApi());
    coord = _FakeCoordinator();
    caseAccentSource = (devices: const Stream.empty(), recorded: (_) => null);
  });

  // A phone, a small window that shows the page as a dialog, and a desktop.
  for (final width in [...phoneWidths, 412.0, 600.0, 1280.0]) {
    for (final textScale in [1.0, ...largeTextScales]) {
      testWidgets('Scan and Open file show whole at ${width.round()} px and '
          '${textScale}x text', (tester) async {
        setScreen(tester, width: width, textScale: textScale);
        await loadAppFonts(tester);
        await _openPsbtPage(tester);

        expect(tester.takeException(), isNull, reason: 'nothing overflows');
        final page = find.byType(LoadPsbtPage);
        Rect buttonAt(String label) => tester.getRect(
          find.ancestor(
            of: find.text(label),
            matching: find.bySubtype<ButtonStyleButton>(),
          ),
        );
        final scan = buttonAt('Scan');
        final open = buttonAt('Open file');
        if (textScale == 1) {
          expectBeside(tester, paragraphOf('Scan'), paragraphOf('Open file'));
        } else if (open.top >= scan.bottom) {
          expect(
            open.top - scan.bottom,
            greaterThanOrEqualTo(8),
            reason: 'stacked buttons keep their gap',
          );
        }
        for (final button in ['Scan', 'Open file']) {
          expectWholeText(
            tester,
            paragraphOf(button),
            within: page,
            wholeWords: wordsFitAt(textScale),
            textScale: textScale,
          );
        }
      });
    }
  }
}
