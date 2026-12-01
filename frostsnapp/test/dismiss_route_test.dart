import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/device_action_fullscreen_dialog.dart';

void main() {
  Future<NavigatorState> pumpNavigator(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    return tester.state<NavigatorState>(find.byType(Navigator));
  }

  testWidgets('a dialog under another one is taken out from underneath it', (
    tester,
  ) async {
    final navigator = await pumpNavigator(tester);
    final dialog = MaterialPageRoute<void>(
      builder: (_) => const Text('action dialog'),
    );
    var dialogClosed = false;
    navigator.push(dialog).then((_) => dialogClosed = true);
    await tester.pumpAndSettle();
    // Like the warning a back gesture brings up over the action dialog.
    navigator.push(
      MaterialPageRoute<void>(builder: (_) => const Text('cannot dismiss')),
    );
    await tester.pumpAndSettle();

    dismissRoute(navigator, dialog);
    await tester.pumpAndSettle();

    expect(dialogClosed, isTrue, reason: 'whoever awaits the dialog must hear');
    expect(find.text('action dialog', skipOffstage: false), findsNothing);
    expect(find.text('cannot dismiss'), findsOneWidget);
  });

  testWidgets('a dialog on top is popped', (tester) async {
    final navigator = await pumpNavigator(tester);
    final dialog = MaterialPageRoute<void>(
      builder: (_) => const Text('action dialog'),
    );
    var dialogClosed = false;
    navigator.push(dialog).then((_) => dialogClosed = true);
    await tester.pumpAndSettle();

    dismissRoute(navigator, dialog);
    await tester.pumpAndSettle();

    expect(dialogClosed, isTrue);
    expect(find.text('action dialog', skipOffstage: false), findsNothing);
  });

  testWidgets('leaving a page closes a warning left on top of it', (
    tester,
  ) async {
    final navigator = await pumpNavigator(tester);
    final page = MaterialPageRoute<void>(
      builder: (_) => const Text('device page'),
    );
    navigator.push(page);
    await tester.pumpAndSettle();
    navigator.push(
      MaterialPageRoute<void>(builder: (_) => const Text('cannot dismiss')),
    );
    await tester.pumpAndSettle();

    leaveRoute(navigator, page);
    await tester.pumpAndSettle();

    expect(find.text('device page', skipOffstage: false), findsNothing);
    expect(find.text('cannot dismiss', skipOffstage: false), findsNothing);
    expect(navigator.canPop(), isFalse, reason: 'back where we started');
  });

  testWidgets('leaving a page that is gone already leaves everything else', (
    tester,
  ) async {
    final navigator = await pumpNavigator(tester);
    final page = MaterialPageRoute<void>(
      builder: (_) => const Text('device page'),
    );
    navigator.push(page);
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    navigator.push(
      MaterialPageRoute<void>(builder: (_) => const Text('another page')),
    );
    await tester.pumpAndSettle();

    leaveRoute(navigator, page);
    await tester.pumpAndSettle();

    expect(find.text('another page'), findsOneWidget);
  });
}
