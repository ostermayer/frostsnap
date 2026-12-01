import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';

void main() {
  test(
    'an unset appearance is dark on phones and follows the system on desktop',
    () {
      expect(resolveAppearance(null, isDesktop: false), Appearance.dark);
      expect(resolveAppearance(null, isDesktop: true), Appearance.system);
      expect(
        resolveAppearance(Appearance.light, isDesktop: false),
        Appearance.light,
      );
    },
  );

  test('only macOS, Windows and Linux are desktop platforms', () {
    expect(isDesktopPlatform(TargetPlatform.macOS), isTrue);
    expect(isDesktopPlatform(TargetPlatform.windows), isTrue);
    expect(isDesktopPlatform(TargetPlatform.linux), isTrue);
    expect(isDesktopPlatform(TargetPlatform.android), isFalse);
    expect(isDesktopPlatform(TargetPlatform.iOS), isFalse);
  });

  testWidgets('the picker shows the current appearance and reports a new one', (
    tester,
  ) async {
    final picked = <Appearance>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AppearancePicker(
            value: Appearance.system,
            onChanged: picked.add,
          ),
        ),
      ),
    );

    final selected = tester.widget<SegmentedButton<Appearance>>(
      find.byType(SegmentedButton<Appearance>),
    );
    expect(selected.selected, {Appearance.system});

    await tester.tap(find.text('Light'));
    expect(picked, [Appearance.light]);
  });
}
