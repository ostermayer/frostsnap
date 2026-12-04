import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';

/// Settings that store an appearance when the test completes the write, the
/// way the bridge finishes a call on a worker thread in its own time.
class _SlowSettings implements Settings {
  final writes = <(Appearance, Completer<void>)>[];
  Appearance? stored;

  @override
  Future<void> setAppearance({required Appearance value}) {
    final done = Completer<void>();
    writes.add((value, done));
    return done.future.then((_) => stored = value);
  }

  @override
  Stream<DisplaySettings> subDisplaySettings() => const Stream.empty();

  @override
  Stream<DeveloperSettings> subDeveloperSettings() => const Stream.empty();

  @override
  Stream<ElectrumSettings> subElectrumSettings() => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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
            onChanged: (appearance) async => picked.add(appearance),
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

  testWidgets('a second pick counts before the first one is stored', (
    tester,
  ) async {
    // The stored value lags, as it does while a write is in flight.
    final writes = await _pumpSlowPicker(
      tester,
      ValueNotifier(Appearance.dark),
    );

    await tester.tap(find.text('Light'));
    await tester.pump();
    expect(_shown(tester), {Appearance.light});
    await tester.tap(find.text('Dark'));
    await tester.pump();
    expect(writes, hasLength(2));
    expect(_shown(tester), {Appearance.dark});
  });

  testWidgets('a pick that fails goes back to the stored one and says so', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: rootNavKey,
        home: Scaffold(
          body: AppearancePicker(
            value: Appearance.dark,
            onChanged: (_) async => throw Exception('disk full'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Light'));
    await tester.pump();
    expect(_shown(tester), {Appearance.dark});
    expect(find.textContaining("couldn't save the appearance"), findsOneWidget);
    // The failed segment can be picked again.
    await tester.tap(find.text('Light'));
    await tester.pump();
    expect(
      find.textContaining("couldn't save the appearance"),
      findsNWidgets(2),
    );
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets('a failed pick leaves a newer pick showing', (tester) async {
    final writes = <Completer<void>>[];
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: rootNavKey,
        home: Scaffold(
          body: AppearancePicker(
            value: Appearance.dark,
            onChanged: (_) {
              final write = Completer<void>();
              writes.add(write);
              return write.future;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.text('Light'));
    await tester.pump();
    await tester.tap(find.text('System'));
    await tester.pump();
    writes.first.completeError(Exception('disk full'));
    await tester.pump();
    expect(_shown(tester), {Appearance.system});
    expect(find.textContaining("couldn't save the appearance"), findsNothing);

    writes.last.completeError(Exception('disk full'));
    await tester.pump();
    expect(_shown(tester), {Appearance.dark});
    expect(find.textContaining("couldn't save the appearance"), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets('the latest pick shows until it is stored', (tester) async {
    final stored = ValueNotifier(Appearance.dark);
    final writes = await _pumpSlowPicker(tester, stored);

    await tester.tap(find.text('Light'));
    await tester.pump();
    await tester.tap(find.text('Dark'));
    await tester.pump();
    await tester.tap(find.text('Light'));
    await tester.pump();
    // Each write lands in turn, and the stored value follows.
    for (final (i, value) in [
      Appearance.light,
      Appearance.dark,
      Appearance.light,
    ].indexed) {
      writes[i].complete();
      stored.value = value;
      await tester.pump();
      expect(_shown(tester), {Appearance.light});
    }

    // Stored from elsewhere.
    stored.value = Appearance.system;
    await tester.pump();
    expect(_shown(tester), {Appearance.system});
  });

  testWidgets('a pick the stored value already holds stops showing', (
    tester,
  ) async {
    final stored = ValueNotifier(Appearance.dark);
    final writes = await _pumpSlowPicker(tester, stored);

    await tester.tap(find.text('Light'));
    await tester.pump();
    await tester.tap(find.text('Dark'));
    await tester.pump();
    writes.first.completeError(Exception('disk full'));
    await tester.pump();
    // Dark was stored all along, so no new value comes.
    writes.last.complete();
    await tester.pump();
    expect(_shown(tester), {Appearance.dark});

    // Stored from elsewhere.
    stored.value = Appearance.system;
    await tester.pump();
    expect(_shown(tester), {Appearance.system});
  });

  testWidgets('a written pick gives way to what another writer stored', (
    tester,
  ) async {
    final stored = ValueNotifier(Appearance.dark);
    final writes = await _pumpSlowPicker(tester, stored);

    await tester.tap(find.text('Light'));
    await tester.pump();
    // Another picker stores System after the Light write.
    stored.value = Appearance.light;
    stored.value = Appearance.system;
    writes.single.complete();
    await tester.pump();
    expect(_shown(tester), {Appearance.system});
  });

  test('a write after a failed write still runs', () async {
    final settings = _SlowSettings();
    final ctx = SettingsContext(settings: settings, child: const SizedBox());
    final light = ctx.setAppearance(Appearance.light);
    final dark = ctx.setAppearance(Appearance.dark);
    await pumpEventQueue();

    settings.writes.single.$2.completeError(Exception('disk full'));
    await expectLater(light, throwsException);
    await pumpEventQueue();
    settings.writes.last.$2.complete();
    await dark;
    expect(settings.stored, Appearance.dark);
  });

  test('quick picks are stored in the order they were made', () async {
    final settings = _SlowSettings();
    final ctx = SettingsContext(settings: settings, child: const SizedBox());
    final light = ctx.setAppearance(Appearance.light);
    final dark = ctx.setAppearance(Appearance.dark);
    await pumpEventQueue();

    // Dark waits for Light, so it can never land first.
    expect(
      [for (final (value, _) in settings.writes) value],
      [Appearance.light],
    );
    settings.writes.single.$2.complete();
    await light;
    await pumpEventQueue();
    settings.writes.last.$2.complete();
    await dark;
    expect(settings.stored, Appearance.dark);
  });

  test('the appearance stream is made once', () {
    final ctx = SettingsContext(
      settings: _SlowSettings(),
      child: const SizedBox(),
    );
    expect(identical(ctx.appearance, ctx.appearance), isTrue);
  });

  for (final (scale, width, direction) in [
    (1.0, 360.0, Axis.horizontal),
    (2.0, 248.0, Axis.vertical),
  ]) {
    testWidgets(
      'the picker lays out ${direction.name}ly at ${scale}x text in $width px',
      (tester) async {
        final semantics = tester.ensureSemantics();
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: AppearancePicker(
                    value: Appearance.system,
                    onChanged: (_) async {},
                  ),
                ),
              ),
            ),
          ),
        );

        expect(tester.takeException(), isNull);
        final picker = tester.widget<SegmentedButton<Appearance>>(
          find.byType(SegmentedButton<Appearance>),
        );
        expect(picker.direction, direction);
        for (final label in ['System', 'Light', 'Dark']) {
          final text = tester.renderObject<RenderParagraph>(find.text(label));
          expect(
            text.size.width + 0.5,
            greaterThanOrEqualTo(text.getMaxIntrinsicWidth(double.infinity)),
            reason: '$label is cut or wrapped',
          );
        }
        expect(
          tester.getSemantics(find.byType(AppearancePicker)).label,
          'Appearance',
        );
        semantics.dispose();
      },
    );
  }

  for (final (scale, width) in [(1.0, 360.0), (2.0, 248.0)]) {
    testWidgets('the Appearance picker keeps its labels inside its outline at '
        '${scale}x text', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: AppearancePicker(
                  value: Appearance.system,
                  onChanged: (_) async {},
                ),
              ),
            ),
          ),
        ),
      );
      final picker = tester.widget<SegmentedButton<Appearance>>(
        find.byType(SegmentedButton<Appearance>),
      );
      final shape = picker.style?.shape?.resolve({});
      if (picker.direction == Axis.horizontal) {
        // The default pill, whose round ends sit beside the labels.
        expect(shape, isNull);
      } else {
        // A pill as narrow as this one rounds its ends past the first and
        // last labels, and the outline clips them.
        expect(shape, isA<RoundedRectangleBorder>());
      }
    });
  }
}

Set<Appearance> _shown(WidgetTester tester) => tester
    .widget<SegmentedButton<Appearance>>(
      find.byType(SegmentedButton<Appearance>),
    )
    .selected;

/// Pumps a picker over [stored] whose writes finish when the test completes
/// them, and returns the writes in the order they were made.
Future<List<Completer<void>>> _pumpSlowPicker(
  WidgetTester tester,
  ValueNotifier<Appearance> stored,
) async {
  final writes = <Completer<void>>[];
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: rootNavKey,
      home: Scaffold(
        body: ValueListenableBuilder(
          valueListenable: stored,
          builder: (context, value, _) => AppearancePicker(
            value: value,
            onChanged: (_) {
              final write = Completer<void>();
              writes.add(write);
              return write.future;
            },
          ),
        ),
      ),
    ),
  );
  return writes;
}
