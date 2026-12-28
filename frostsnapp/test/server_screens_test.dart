import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/rust_lib.dart';
import 'support/server_scenes.dart';

/// Every state of the server screens fits a phone and a desktop window, also
/// with text twice as large, and every control has a name and room to tap.
void main() {
  late final ThemeData theme;

  setUpAll(() async {
    await initRustLibForTests();
    theme = await loadAppTheme();
  });

  for (final MapEntry(key: name, value: scene) in serverScenes.entries) {
    for (final textScale in [1.0, 2.0]) {
      testOnScreens('$name with text x$textScale', (tester, size) async {
        final semantics = tester.ensureSemantics();
        // An overflow is an exception, which fails the test.
        await scene.show(
          tester,
          size: size,
          textScale: textScale,
          theme: theme,
        );
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        semantics.dispose();
      });
    }
  }
}
