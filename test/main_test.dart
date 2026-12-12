import 'package:conversationfit/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shell boots and shows exactly the three product tabs',
      (tester) async {
    await tester.pumpWidget(const MainApp());
    await tester.pump();

    expect(find.text('Record'), findsOneWidget);
    expect(find.text('NUIs'), findsOneWidget);
    expect(find.text('Insights'), findsOneWidget);
    // Record first, Insights last.
    expect(tester.getTopLeft(find.text('Record')).dx,
        lessThan(tester.getTopLeft(find.text('NUIs')).dx));
    expect(tester.getTopLeft(find.text('NUIs')).dx,
        lessThan(tester.getTopLeft(find.text('Insights')).dx));
  });

  testWidgets('the stub-pipeline affordance is gone', (tester) async {
    // It printed a hardcoded trouble phrase next to a `Trouble: false`
    // verdict — a working screen that read as a broken one. Removed with
    // its whole dead loop (DetectionPipeline + the three Stub* classes).
    await tester.pumpWidget(const MainApp());
    await tester.pump();

    expect(find.text('Stub pipeline'), findsNothing);
    expect(find.text('Run fake pipeline'), findsNothing);
    expect(find.textContaining('Source: stub'), findsNothing);
  });

  // The picker's AM/PM selection in the app's palette.
  test('the time picker selects AM or PM in the primary container', () {
    final theme = appTheme();
    expect(
        WidgetStateProperty.resolveAs(theme.timePickerTheme.dayPeriodColor,
            {WidgetState.selected}),
        theme.colorScheme.primaryContainer);
    expect(
        WidgetStateProperty.resolveAs(theme.timePickerTheme.dayPeriodTextColor,
            {WidgetState.selected}),
        theme.colorScheme.onPrimaryContainer);
  });
}
