import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/logs.dart';

void main() {
  testWidgets('a log line that lands as the pane closes scrolls nothing', (
    tester,
  ) async {
    final logs = StreamController<String>();
    addTearDown(logs.close);
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: LogPane(logStream: logs.stream))),
    );

    logs.add('a line');
    // Delivered, so the pane has asked to scroll after the next frame.
    await null;
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
