/// Insights "Mics" row.
library;

import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/ui/overview_screen.dart';
import 'package:flutter_test/flutter_test.dart';

AnalysisEvent _e(String? mic, {EventSource source = EventSource.detector}) =>
    AnalysisEvent(
      tsMillis: 1,
      difficulty: false,
      freqSummaryDb: List<double>.filled(8, 1),
      source: source,
      mic: mic,
    );

void main() {
  test('counts cycles per mic, phone reasons as one, most used first', () {
    expect(
        micCounts([
          _e('Bluetooth headset (Jabra)'),
          _e('phone'),
          _e('phone (Bluetooth off)'),
          _e('phone (Bluetooth permission refused)'),
          _e(null),
          _e('hearing aid (Phonak)', source: EventSource.user),
        ]),
        'phone 3 · Bluetooth headset (Jabra) 1 · not recorded 1');
  });

  test('no cycles reads none yet', () {
    expect(micCounts(const []), 'none yet');
  });
}
