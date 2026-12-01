import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';

/// WCAG contrast ratio between two opaque colours.
double contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  final (hi, lo) = la > lb ? (la, lb) : (lb, la);
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  test('light and dark schemes come from the seed', () {
    final light = lightColorScheme();
    final dark = darkColorScheme();

    expect(light.brightness, Brightness.light);
    expect(dark.brightness, Brightness.dark);
    expect(
      light,
      ColorScheme.fromSeed(seedColor: seedColor, brightness: Brightness.light),
    );
    expect(
      dark,
      ColorScheme.fromSeed(seedColor: seedColor, brightness: Brightness.dark),
    );
  });

  test('theme mode follows the appearance setting', () {
    expect(themeModeFor(null, isDesktop: true), ThemeMode.system);
    expect(themeModeFor(null, isDesktop: false), ThemeMode.dark);
    expect(themeModeFor(Appearance.light, isDesktop: false), ThemeMode.light);
    expect(themeModeFor(Appearance.light, isDesktop: true), ThemeMode.light);
    expect(themeModeFor(Appearance.dark, isDesktop: true), ThemeMode.dark);
    expect(themeModeFor(Appearance.system, isDesktop: false), ThemeMode.system);
  });

  test('accents keep their dark-theme colour and are legible on light', () {
    final dark = ThemeData(colorScheme: darkColorScheme());
    final light = ThemeData(colorScheme: lightColorScheme());

    for (final accent in [
      cautionColor,
      Colors.orange,
      Colors.green,
      Colors.redAccent,
    ]) {
      expect(legibleAccent(dark, accent), accent);
      expect(
        contrast(legibleAccent(light, accent), light.colorScheme.surface),
        greaterThanOrEqualTo(4.5),
        reason: '$accent on the light surface',
      );
    }
  });

  testWidgets('device prompts keep their dark look in the light theme', (
    tester,
  ) async {
    late ThemeData inside;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(colorScheme: lightColorScheme()),
        home: DevicePromptTheme(
          child: Builder(
            builder: (context) {
              inside = Theme.of(context);
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    expect(inside.brightness, Brightness.dark);
    expect(inside.colorScheme, darkColorScheme());
    expect(
      contrast(inside.textTheme.bodyLarge!.color!, Colors.black),
      greaterThanOrEqualTo(4.5),
    );
  });
}
