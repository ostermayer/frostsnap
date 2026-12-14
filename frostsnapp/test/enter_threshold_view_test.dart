import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/restoration/enter_threshold_view.dart';

void main() {
  testWidgets('a threshold still in the field after "I\'m not sure" is sent', (
    tester,
  ) async {
    final key = GlobalKey<EnterThresholdViewState>();
    final submitted = <int?>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EnterThresholdView(key: key, onSubmit: submitted.add),
        ),
      ),
    );

    await tester.tap(find.text('I know the threshold'));
    await tester.pump();
    await tester.enterText(find.byType(TextFormField), '2');
    await tester.tap(find.text("I'm not sure"));
    await tester.pump();
    await tester.tap(find.text('I know the threshold'));
    await tester.pump();
    expect(find.text('2'), findsOneWidget);

    key.currentState!.submit();
    expect(submitted, [2]);
  });
}
