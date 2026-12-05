import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rxdart/rxdart.dart';
import 'package:frostsnap/copy_feedback.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_tx_details.dart';

import 'support/fakes.dart';

/// The app with amounts hidden, showing [amount] once [shown] is set, as a
/// dialog or a tab shows one after the app started.
Widget app(ValueNotifier<bool> shown, Widget amount) => SettingsContext(
  settings: FakeSettings(
    displaySettings: Stream.value(const DisplaySettings(hideBalance: true)),
  ),
  child: MaterialApp(
    home: Scaffold(
      body: ValueListenableBuilder(
        valueListenable: shown,
        builder: (context, shown, _) => shown ? amount : const SizedBox(),
      ),
    ),
  ),
);

final digits = find.textContaining(RegExp('[0-9]'), findRichText: true);
final masked = find.textContaining('*', findRichText: true);

/// Amounts stored as hidden, with display settings that haven't arrived.
class _StoredHidden extends FakeSettings {
  _StoredHidden(Stream<DisplaySettings> display)
    : super(displaySettings: display);

  @override
  bool hideBalance() => true;
}

void main() {
  testWidgets('an amount shown later hides its digits from its first frame', (
    tester,
  ) async {
    final shown = ValueNotifier(false);
    await tester.pumpWidget(app(shown, const SatoshiText(value: 123456789)));
    await tester.pump();

    shown.value = true;
    await tester.pump();
    expect(find.byType(SatoshiText), findsOneWidget);
    expect(digits, findsNothing);
    expect(masked, findsWidgets);
  });

  testWidgets('an amount in sat hides its digits and its length', (
    tester,
  ) async {
    final shown = ValueNotifier(false);
    await tester.pumpWidget(app(shown, const SatsText(123456789)));
    await tester.pump();

    shown.value = true;
    await tester.pump();
    expect(find.text('${SatsText.hidden} sat'), findsOneWidget);
    expect(digits, findsNothing);
    expect(masked, findsWidgets);
  });

  testWidgets('an amount in sat shows while amounts show', (tester) async {
    await tester.pumpWidget(
      SettingsContext(
        settings: FakeSettings(),
        child: const MaterialApp(home: SatsText(12345)),
      ),
    );
    await tester.pump();
    expect(find.text('12345 sat'), findsOneWidget);
  });

  testWidgets('an amount built before the first setting arrives stays hidden', (
    tester,
  ) async {
    final quiet = StreamController<DisplaySettings>();
    addTearDown(quiet.close);
    await tester.pumpWidget(
      SettingsContext(
        settings: _StoredHidden(quiet.stream),
        child: const MaterialApp(
          home: Column(
            children: [SatoshiText(value: 123456789), SatsText(123456789)],
          ),
        ),
      ),
    );
    expect(find.byType(SatoshiText), findsOneWidget);
    expect(digits, findsNothing);
    expect(masked, findsWidgets);
  });

  testWidgets('a hidden amount looks the same whatever its size', (
    tester,
  ) async {
    String hidden(String key) {
      final text = tester.widget<Text>(
        find.descendant(
          of: find.byKey(ValueKey(key)),
          matching: find.byType(Text),
        ),
      );
      return text.textSpan!.toPlainText();
    }

    final shown = ValueNotifier(false);
    await tester.pumpWidget(
      app(
        shown,
        const Column(
          children: [
            SatoshiText(key: ValueKey('small'), value: 1),
            SatoshiText(key: ValueKey('large'), value: 1234567890123),
          ],
        ),
      ),
    );
    await tester.pump();
    shown.value = true;
    await tester.pump();
    expect(hidden('small'), hidden('large'));
  });

  testWidgets('hiding amounts takes effect before the write lands, and an '
      'older write never shows them again', (tester) async {
    final settings = _SlowWrites();
    final shown = ValueNotifier(false);
    late SettingsContext context;
    await tester.pumpWidget(
      SettingsContext(
        settings: settings,
        child: MaterialApp(
          home: Builder(
            builder: (c) {
              context = SettingsContext.of(c)!;
              return ValueListenableBuilder(
                valueListenable: shown,
                builder: (_, shown, _) => shown
                    ? const SatoshiText(value: 123456789)
                    : const SizedBox(),
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();

    final writes = [
      context.setHideBalance(true),
      context.setHideBalance(false),
      context.setHideBalance(true),
    ];
    shown.value = true;
    await tester.pump();
    expect(digits, findsNothing);

    // The writes land one at a time, in the order they were made, and each
    // sends the stored settings back, as Rust does. The second one's "show"
    // comes while the last "hide" is still on the way.
    for (final landed in [
      [true],
      [true, false],
      [true, false, true],
    ]) {
      expect(settings.writes, landed);
      settings.land();
      await tester.pumpAndSettle();
      expect(digits, findsNothing);
    }
    await Future.wait(writes);
  });

  testWidgets('hiding before Rust sends any display settings takes effect '
      'at once', (tester) async {
    // Rust hasn't sent its first value yet, and amounts are shown.
    final quiet = StreamController<DisplaySettings>();
    addTearDown(quiet.close);
    final settings = _SlowWrites(display: quiet.stream);
    late SettingsContext context;
    await tester.pumpWidget(
      SettingsContext(
        settings: settings,
        child: MaterialApp(
          home: Builder(
            builder: (c) {
              context = SettingsContext.of(c)!;
              return const SatoshiText(value: 123456789);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(digits, findsWidgets);

    final write = context.setHideBalance(true);
    await tester.pumpAndSettle();
    expect(digits, findsNothing);
    settings.land();
    await write;
  });
  testWidgets('an amount row copies nothing while amounts are hidden', (
    tester,
  ) async {
    Future<String?> copied(bool hidden) async {
      // A fresh app each time, with its own settings.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        SettingsContext(
          settings: FakeSettings(
            displaySettings: Stream.value(DisplaySettings(hideBalance: hidden)),
          ),
          child: const MaterialApp(
            home: Scaffold(
              body: AmountCopyTile(
                data: '123456789',
                dense: true,
                contentPadding: null,
                leading: Text('Amount'),
                title: SatoshiText(value: 123456789),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return tester.widget<CopyListTile>(find.byType(CopyListTile)).data;
    }

    expect(await copied(false), '123456789');
    expect(await copied(true), isNull);
  });
}

/// Display settings that arrive, and hide writes that each wait for
/// [land], as a slow database would. Each write sends the stored settings
/// back, as Rust does.
class _SlowWrites extends FakeSettings {
  final BehaviorSubject<DisplaySettings> stored;
  final writes = <bool>[];
  final _gates = <Completer<void>>[];

  // A subject, like the app's stream, never closes.
  _SlowWrites._(this.stored, Stream<DisplaySettings>? display)
    : super(displaySettings: display ?? stored);

  /// [display] stands in for the stream Rust sends, if given.
  _SlowWrites({Stream<DisplaySettings>? display})
    : this._(
        BehaviorSubject.seeded(const DisplaySettings(hideBalance: false)),
        display,
      );

  /// Lets the oldest waiting write land.
  void land() => _gates.removeAt(0).complete();

  @override
  bool hideBalance() => stored.value.hideBalance;

  @override
  Future<void> setHideBalance({required bool value}) async {
    writes.add(value);
    final gate = Completer<void>();
    _gates.add(gate);
    await gate.future;
    stored.add(DisplaySettings(hideBalance: value));
  }
}
