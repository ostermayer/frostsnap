import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/maybe_fullscreen_dialog.dart';
import 'package:frostsnap/nonce_replenish.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/coordinator.dart';
import 'package:frostsnap/src/rust/api/nonce_replenish.dart';
import 'package:frostsnap/src/rust/frb_generated.dart';
import 'package:frostsnap/src/rust/lib.dart';
import 'package:rxdart/rxdart.dart';

class _Stub {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeRustApi extends _Stub implements RustLibApi {
  @override
  bool crateApiNonceReplenishNonceReplenishStateIsFinished({
    required NonceReplenishState that,
  }) => !that.abort && that.ready.length == that.devices.length;
}

DeviceId deviceId(int seed) =>
    DeviceId(field0: U8Array33(Uint8List(33)..[0] = seed));

final device = deviceId(1);
final other = deviceId(2);

class FakeCoordinator extends _Stub implements Coordinator {
  @override
  String? getDeviceName({required DeviceId id}) =>
      id == device ? 'Alpha' : 'Bravo';
}

NonceReplenishState preparing({
  List<DeviceId> devices = const [],
  List<DeviceId> ready = const [],
  List<DeviceId> working = const [],
  List<DeviceId> unplugged = const [],
  List<DeviceId> held = const [],
  List<DeviceId> notResponding = const [],
  List<DeviceId> unnamed = const [],
}) => NonceReplenishState(
  devices: devices.isEmpty ? [device] : devices,
  ready: ready,
  working: working,
  unplugged: unplugged,
  short: const [],
  held: held,
  notResponding: notResponding,
  unnamed: unnamed,
  abort: false,
);

/// A screen that opens "Preparing signature…" over itself, and remembers what it returned.
class Beneath extends StatefulWidget {
  const Beneath({super.key, required this.states});

  final ValueStream<NonceReplenishState> states;

  @override
  State<Beneath> createState() => BeneathState();
}

class BeneathState extends State<Beneath> {
  bool? result;
  bool closed = false;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: TextButton(
      onPressed: () async {
        result = await MaybeFullscreenDialog.show<bool>(
          context: context,
          child: NonceReplenishDialog(stream: widget.states, inputs: 1),
        );
        closed = true;
      },
      child: const Text('beneath'),
    ),
  );
}

Future<BehaviorSubject<NonceReplenishState>> open(WidgetTester tester) async {
  final states = BehaviorSubject.seeded(preparing(working: [device]));
  await tester.pumpWidget(const MaterialApp(home: Text('home')));
  final navigator = tester.state<NavigatorState>(find.byType(Navigator));
  navigator.push(MaterialPageRoute(builder: (_) => Beneath(states: states)));
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  await tester.tap(find.text('beneath'));
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  expect(find.text('Preparing signature…'), findsOneWidget);
  return states;
}

void main() {
  setUpAll(() {
    RustLib.initMock(api: FakeRustApi());
    coord = FakeCoordinator();
  });

  testWidgets('closes by itself once every device is ready', (tester) async {
    final states = await open(tester);

    states.add(preparing(ready: [device]));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    final beneath = tester.state<BeneathState>(find.byType(Beneath));
    expect(beneath.closed, isTrue);
    expect(beneath.result, isTrue);
    expect(find.text('Preparing signature…'), findsNothing);
    await states.close();
  });

  testWidgets('back while it closes leaves the screen beneath', (tester) async {
    final states = await open(tester);

    states.add(preparing(ready: [device]));
    await tester.idle();
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('beneath'), findsOneWidget);
    expect(find.text('home'), findsNothing, reason: 'still covered');
    final beneath = tester.state<BeneathState>(find.byType(Beneath));
    expect(beneath.result, isNot(isTrue));
    await states.close();
  });

  testWidgets('closes even with another screen on top of it', (tester) async {
    final states = await open(tester);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(
      MaterialPageRoute(builder: (_) => const Scaffold(body: Text('on top'))),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    states.add(preparing(ready: [device]));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    final beneath = tester.state<BeneathState>(
      find.byType(Beneath, skipOffstage: false),
    );
    expect(beneath.result, isTrue);
    expect(find.text('on top'), findsOneWidget);
    expect(
      find.text('Preparing signature…', skipOffstage: false),
      findsNothing,
    );
    await states.close();
  });

  testWidgets('asks to keep a working device plugged in before the next', (
    tester,
  ) async {
    final states = await open(tester);
    states.add(
      preparing(
        devices: [device, other],
        working: [device],
        unplugged: [other],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Keep Alpha plugged in…'), findsOneWidget);

    states.add(
      preparing(devices: [device, other], ready: [device], unplugged: [other]),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Plug in Bravo'), findsOneWidget);
    await states.close();
  });

  testWidgets('a device that doesn\'t answer ends it with what to do', (
    tester,
  ) async {
    final states = await open(tester);
    states.add(preparing(notResponding: [device]));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.text("Alpha isn't responding. Unplug it and plug it back in."),
      findsOneWidget,
    );

    await tester.tap(find.text('Close'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final beneath = tester.state<BeneathState>(find.byType(Beneath));
    expect(beneath.closed, isTrue);
    expect(beneath.result, isFalse);
    await states.close();
  });

  testWidgets('says when unfinished signing holds a device', (tester) async {
    final states = await open(tester);
    states.add(preparing(held: [device]));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.text("Alpha can't sign until its unfinished signing ends"),
      findsOneWidget,
    );
    await states.close();
  });

  testWidgets('a device without a name ends it with what to do', (
    tester,
  ) async {
    final states = await open(tester);
    states.add(preparing(unnamed: [device]));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.text("Alpha has no name on the device, so it can't sign."),
      findsOneWidget,
    );
    expect(find.text('Close'), findsOneWidget);
    await states.close();
  });
}
