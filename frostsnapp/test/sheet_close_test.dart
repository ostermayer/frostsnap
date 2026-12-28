import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/servers/explorer_preference.dart';
import 'package:frostsnap/servers/server_choices.dart';
import 'package:frostsnap/theme.dart';

import 'support/rust_lib.dart';
import 'support/server_fakes.dart';

/// The X in the title bar, which only a desktop shows.
void main() {
  setUpAll(initRustLibForTests);

  Future<FakeSettings> open(
    WidgetTester tester,
    void Function(BuildContext) show,
  ) async {
    final settings = FakeSettings(ownNode);
    await pumpPage(
      tester,
      settings,
      Builder(
        builder: (context) => TextButton(
          onPressed: () => show(context),
          child: const Text('open'),
        ),
      ),
      size: desktop,
    );
    await tester.tapText('open');
    return settings;
  }

  Future<void> tapX(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Close'));
    await settle(tester);
  }

  testWidgets('a question about servers waits for its answer', (tester) async {
    final settings = await open(
      tester,
      (context) => confirmPublicServers(context, ownNode),
    );
    await tester.tapText('Use public servers');
    await tapX(tester);
    expect(find.text('Use public servers?'), findsOneWidget);
    settings.answers.last.completeError('disk full');
    await settle(tester);
    expect(find.text('disk full'), findsOneWidget);
    await tapX(tester);
    expect(find.text('Use public servers?'), findsNothing);
  });

  testWidgets('the choice of an explorer waits for its save', (tester) async {
    final settings = await open(
      tester,
      (context) => showBottomSheetOrDialog(
        context,
        builder: (context, c) => ExplorerChoice(
          network: ownNode.network,
          saved: ownNode.explorer,
          scrollController: c,
        ),
      ),
    );
    await tester.tapText('mempool.space');
    await tester.tapText('Save');
    await tapX(tester);
    expect(find.byType(ExplorerChoice), findsOneWidget);
    await tester.answer(settings.answers.last, null);
    expect(find.byType(ExplorerChoice), findsNothing);
  });

  for (final (name, show, save)
      in <(String, void Function(BuildContext), String)>[
        (
          'a question',
          (context) => confirmPublicServers(context, ownNode),
          'Use public servers',
        ),
        (
          'the choice of an explorer',
          (context) => showBottomSheetOrDialog(
            context,
            builder: (context, scrollController) => ExplorerChoice(
              network: ownNode.network,
              saved: ownNode.explorer,
              scrollController: scrollController,
            ),
          ),
          'Save',
        ),
      ]) {
    for (final fails in [true, false]) {
      testWidgets('$name that ${fails ? 'fails' : 'saves'} under another page '
          'can be closed', (tester) async {
        final settings = await open(tester, show);
        await tester.tapText(save);
        final navigator = rootNavKey.currentState!;
        navigator.push(
          MaterialPageRoute<void>(builder: (_) => const Text('on top')),
        );
        await settle(tester);
        fails
            ? settings.answers.last.completeError('disk full')
            : settings.answers.last.complete(null);
        await settle(tester);
        expect(find.text('on top'), findsOneWidget);
        navigator.pop();
        await tester.pump(const Duration(seconds: 5));
        await settle(tester);
        expect(find.text(save), findsOneWidget);
        await tapX(tester);
        expect(find.text(save), findsNothing);
      });
    }
  }

  testWidgets('a page with steps closes from any step', (tester) async {
    await open(
      tester,
      (context) => showBottomSheetOrDialog(
        context,
        closesFromAnyStep: true,
        builder: (_, _) => const PopScope(canPop: false, child: Text('step')),
      ),
    );
    await tapX(tester);
    expect(find.text('step'), findsNothing);
  });

  testWidgets('any other sheet closes', (tester) async {
    await open(
      tester,
      (context) => showBottomSheetOrDialog(
        context,
        builder: (_, _) => const Text('content'),
      ),
    );
    await tapX(tester);
    expect(find.text('content'), findsNothing);
  });
}
