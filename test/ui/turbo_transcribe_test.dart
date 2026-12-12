import 'package:conversationfit/ui/turbo_transcribe.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget row({required bool busy, String? progress}) => MaterialApp(
        home: Scaffold(
          body: TurboTranscribeRow(
            busy: busy,
            progress: progress,
            error: null,
            onPressed: () {},
          ),
        ),
      );

  String line(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const Key('turbo-progress'))).data!;

  testWidgets('the running line shows the measured elapsed time',
      (tester) async {
    await tester.pumpWidget(row(busy: false));
    await tester.pumpWidget(row(busy: true));
    expect(line(tester), 'Transcribing with Turbo, 0:00');
    // The stopwatch reads the real clock; the ticker is fake-timed.
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1300)));
    await tester.pump(const Duration(seconds: 1));
    expect(line(tester), 'Transcribing with Turbo, 0:01');
    await tester.pumpWidget(row(busy: false));
  });

  testWidgets('a download line wins over the elapsed time', (tester) async {
    await tester
        .pumpWidget(row(busy: true, progress: 'Downloading Turbo model, 5%'));
    expect(line(tester), 'Downloading Turbo model, 5%');
    await tester.pumpWidget(row(busy: false));
  });
}
