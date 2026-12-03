import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

/// A label far longer than any column, so the cell has to cut it short.
const longLabel =
    'Deposit from the sale of the old car, paid in three parts over the '
    'summer, the last of them late';

/// The cell for `label` shows it on one line, cut short with an ellipsis,
/// and the tooltip holds all of it.
void expectLabelCell(WidgetTester tester, String label) {
  final text = find.text(label);
  expect(text, findsOneWidget);
  final paragraph = tester.renderObject<RenderParagraph>(text);
  expect(paragraph.maxLines, 1);
  expect(paragraph.overflow, TextOverflow.ellipsis);
  expect(paragraph.didExceedMaxLines, isTrue, reason: 'cut short');
  final tooltip = tester.widget<Tooltip>(
    find.ancestor(of: text, matching: find.byType(Tooltip)),
  );
  expect(tooltip.message, label);
  expect(tooltip.excludeFromSemantics, isTrue, reason: 'read once, by the row');
}
