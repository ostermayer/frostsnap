import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/desktop_files.dart';
import 'package:frostsnap/psbt.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';

import 'support/fake_home.dart';
import 'support/fakes.dart';
import 'support/rust_lib.dart';

final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

/// A transaction spending a made-up coin, in hex. Its txid is no wallet's.
/// A PSBT spending the same made-up coin, in binary.
final strangerPsbt = [
  for (var i = 0; i < psbtHex.length; i += 2)
    int.parse(psbtHex.substring(i, i + 2), radix: 16),
];
final psbtHex =
    '70736274ff01003c0200000001${'11' * 32}0000000000ffffffff01e8030000000000000000000000000000';

final strangerTxHex =
    '0200000001${'11' * 32}0000000000ffffffff01e8030000000000000000000000';

final wallet = FakeHomeWallet(
  'Savings',
  txState: TxState(
    txs: [FakeTx('a', delta: 1000)],
    balance: 1000,
    untrustedPendingBalance: 0,
    synced: true,
  ),
);

Future<void> pumpHome(
  WidgetTester tester, {
  Size size = const Size(1280, 800),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    fakeHome([wallet], theme: appTheme(darkColorScheme())),
  );
  for (var i = 0; i < 3; i++) {
    await tester.pump(Duration.zero);
  }
}

/// Sends [method] from the native runner, as a drop or an opened file does.
Future<void> fromRunner(
  WidgetTester tester,
  String method, [
  Object? arguments,
]) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    desktopFilesChannel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
    (_) {},
  );
  await tester.pump();
}

/// Lets real file reads finish, which the test clock doesn't run. Each read step resumes on
/// the next pump, so it takes a few rounds.
Future<void> settleFiles(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

/// A file in a fresh folder, holding [bytes].
Future<String> fileWith(WidgetTester tester, List<int> bytes) async {
  final path = (await tester.runAsync(() async {
    final dir = await Directory.systemTemp.createTemp('desktop_open');
    final file = File('${dir.path}/opened');
    await file.writeAsBytes(bytes);
    return file.path;
  }))!;
  addTearDown(() => File(path).parent.deleteSync(recursive: true));
  return path;
}

void main() {
  setUpAll(initRustLibForTests);

  group('a request', () {
    test('is a link for the bitcoin scheme, in any case', () {
      expect(OpenRequest.of('bitcoin:bc1q?amount=1'), isA<OpenLink>());
      expect(OpenRequest.of('BITCOIN:BC1Q'), isA<OpenLink>());
    });

    test('is a file for a path or a file URI, and nothing for an option', () {
      expect((OpenRequest.of('/tmp/a.psbt') as OpenFile).path, '/tmp/a.psbt');
      expect(
        (OpenRequest.of('file:///tmp/a%20b.psbt') as OpenFile).path,
        '/tmp/a b.psbt',
      );
      expect(OpenRequest.of('--data-dir=/tmp/x'), isNull);
      expect(OpenRequest.of(''), isNull);
      expect(OpenRequest.of('file://other-host/a.psbt'), isNull);
      expect(
        (OpenRequest.of('file://localhost/tmp/a.psbt') as OpenFile).path,
        '/tmp/a.psbt',
      );
    });

    test('from the command line is a link, a file URI or a file that exists', () {
      final dir = Directory.systemTemp.createTempSync('launch');
      addTearDown(() => dir.deleteSync(recursive: true));
      final psbt = File('${dir.path}/a.psbt')..writeAsStringSync('x');
      final requests = launchRequests([
        '--data-dir',
        dir.path,
        'YES',
        psbt.path,
        'bitcoin:bc1q',
      ]);
      String named(OpenRequest r) =>
          r is OpenFile ? r.path : (r as OpenLink).link;
      // A link opens alone: a stray quote in one splits it into more arguments.
      expect(requests.map(named), ['bitcoin:bc1q']);
      expect(launchRequests(['--data-dir=/x', 'YES', psbt.path]).map(named), [
        psbt.path,
      ]);
      // After a `--`, only what follows counts.
      expect(launchRequests([psbt.path, '--', 'bitcoin:a']).map(named), [
        'bitcoin:a',
      ]);
      expect(
        launchRequests([r'\\host\share\a.psbt', '//host/a.psbt']),
        isEmpty,
      );
    });
  });

  group('reading a file', () {
    test('reads only regular files', () async {
      final dir = await Directory.systemTemp.createTemp('read');
      addTearDown(() => dir.delete(recursive: true));
      final (bytes, error) = await readOpenedFileBytes(dir.path);
      expect(bytes, isNull);
      expect(error, 'This isn\'t a file Frostsnap can open.');
    });

    test('stops past the largest PSBT it opens', () async {
      final dir = await Directory.systemTemp.createTemp('read');
      addTearDown(() => dir.delete(recursive: true));
      final big = File('${dir.path}/big.psbt');
      await big.writeAsBytes(Uint8List(maxOpenedFileBytes + 1));
      final (bytes, error) = await readOpenedFileBytes(big.path);
      expect(bytes, isNull);
      expect(error, 'This file is too large to be a PSBT or a transaction.');
      final ok = File('${dir.path}/ok.psbt');
      await ok.writeAsBytes([1, 2, 3]);
      expect((await readOpenedFileBytes(ok.path)).$1, [1, 2, 3]);
    });
  });

  testWidgets('the app tells the runner when it can take files', (
    tester,
  ) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      desktopFilesChannel,
      (call) async {
        calls.add(call.method);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        desktopFilesChannel,
        null,
      ),
    );
    await pumpHome(tester);
    expect(calls, ['ready']);
  }, variant: macOS);

  testWidgets('a dropped PSBT opens Sign PSBT, ready to continue', (
    tester,
  ) async {
    await pumpHome(tester);
    final path = await fileWith(tester, strangerPsbt);
    await fromRunner(tester, 'open', [path]);
    await settleFiles(tester);
    expect(find.byType(LoadPsbtPage), findsOneWidget);
    expect(find.text('Open file'), findsNothing);
    // Signers come first, and then a label, as for a PSBT opened any other way.
    final button = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Continue'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(button.onPressed, isNull);
  }, variant: macOS);

  testWidgets('a file that is neither a PSBT nor a transaction says so', (
    tester,
  ) async {
    await pumpHome(tester);
    await fromRunner(tester, 'open', [
      await fileWith(tester, 'hello'.codeUnits),
    ]);
    await settleFiles(tester);
    expect(
      find.text('This file isn\'t a PSBT or a transaction Frostsnap can read.'),
      findsOneWidget,
    );
  }, variant: macOS);

  testWidgets('a file read while the screen changes waits to open', (
    tester,
  ) async {
    await pumpHome(tester);
    final path = await fileWith(tester, strangerPsbt);
    final home = tester.element(find.byType(DesktopOpenTarget));
    final walletCtx = SuperWalletContext.of(home)!.walletContext(wallet.keyId)!;
    final opened = await tester.runAsync(
      () => openRequest(home, walletCtx, OpenFile(path), () => false),
    );
    await tester.pumpAndSettle();
    expect(opened, isFalse);
    expect(find.byType(LoadPsbtPage), findsNothing);
  }, variant: macOS);

  testWidgets('a transaction the wallet doesn\'t have says so', (tester) async {
    await pumpHome(tester);
    await fromRunner(tester, 'open', [
      await fileWith(tester, strangerTxHex.codeUnits),
    ]);
    await settleFiles(tester);
    expect(
      find.text('This transaction isn\'t in this wallet.'),
      findsOneWidget,
    );
  }, variant: macOS);

  group('with what a request does replaced', () {
    final opened = <String>[];
    late OpenRequestHandler real;

    setUp(() {
      opened.clear();
      real = DesktopOpenTarget.open;
      DesktopOpenTarget.open = (context, walletCtx, request, stillThere) async {
        final name = walletCtx.wallet.frostKey()?.keyName();
        opened.add(switch (request) {
          OpenLink(:final link) => '$name pays $link',
          OpenFile(:final path) => '$name opens $path',
        });
        // As a real request does, it opens a page over the home screen.
        await showDialog<void>(
          context: context,
          builder: (_) => AlertDialog(content: Text('opened ${opened.length}')),
        );
        return true;
      };
    });
    tearDown(() => DesktopOpenTarget.open = real);

    testWidgets('a link opens in the wallet on screen', (tester) async {
      await pumpHome(tester);
      await fromRunner(tester, 'open', ['bitcoin:bc1q']);
      await tester.pumpAndSettle();
      expect(opened, ['Savings pays bitcoin:bc1q']);
    }, variant: macOS);

    testWidgets('a request waits for an open dialog to close', (tester) async {
      await pumpHome(tester);
      final home = tester.element(find.byType(DesktopOpenTarget));
      showDialog<void>(
        context: home,
        builder: (_) => const AlertDialog(content: Text('busy')),
      );
      await tester.pumpAndSettle();
      await fromRunner(tester, 'open', ['/tmp/one.psbt', '/tmp/two.psbt']);
      await tester.pumpAndSettle();
      expect(opened, isEmpty);

      Navigator.of(tester.element(find.text('busy'))).pop();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      // The second waits for the first one's page to close.
      expect(opened, ['Savings opens /tmp/one.psbt']);
      Navigator.of(tester.element(find.text('opened 1'))).pop();
      await tester.pumpAndSettle();
      expect(opened, [
        'Savings opens /tmp/one.psbt',
        'Savings opens /tmp/two.psbt',
      ]);
      expect(tester.takeException(), isNull);
    }, variant: macOS);
  });

  testWidgets('dragging a file over the window says what a drop does', (
    tester,
  ) async {
    await pumpHome(tester);
    const hint = 'Drop a PSBT or a transaction';
    expect(find.text(hint), findsNothing);
    await fromRunner(tester, 'dragEntered');
    expect(find.text(hint), findsOneWidget);
    await fromRunner(tester, 'dragExited');
    expect(find.text(hint), findsNothing);
  }, variant: macOS);

  testWidgets(
    'phones have no drop target at 390x844',
    (tester) async {
      await pumpHome(tester, size: const Size(390, 844));
      expect(find.byType(DesktopOpenTarget), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}
