import 'package:conversationfit/features/settings/feature_flags.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every flag defaults to `true` except `reminderHintsReady`. A deliberate
/// flip for a special build fails this test.
void main() {
  test('every flag has its documented default', () {
    const offByRuling = <String>{
      'reminderHintsReady',
    };
    const flags = <String, bool>{
      'overviewTab': FeatureFlags.overviewTab,
      'historyTab': FeatureFlags.historyTab,
      'cycleHistoryTab': FeatureFlags.cycleHistoryTab,
      'productionTab': FeatureFlags.productionTab,
      'overviewRecommendations': FeatureFlags.overviewRecommendations,
      'overviewFrequencyProfile': FeatureFlags.overviewFrequencyProfile,
      'overviewLearningCard': FeatureFlags.overviewLearningCard,
      'manualFlagging': FeatureFlags.manualFlagging,
      'debugRunSnippet': FeatureFlags.debugRunSnippet,
      'testSessionRecording': FeatureFlags.testSessionRecording,
      'settingsScreen': FeatureFlags.settingsScreen,
      'speechGate': FeatureFlags.speechGate,
      'slmClassification': FeatureFlags.slmClassification,
      'analysisStage': FeatureFlags.analysisStage,
      'difficultyFineTune': FeatureFlags.difficultyFineTune,
      'autoNUICapture': FeatureFlags.autoNuiCapture,
      'settingsCaptureSection': FeatureFlags.settingsCaptureSection,
      'settingsModelsSection': FeatureFlags.settingsModelsSection,
      'settingsPrivacySection': FeatureFlags.settingsPrivacySection,
      'NUIReviewTranscription': FeatureFlags.nuiReviewTranscription,
      'historyExport': FeatureFlags.historyExport,
      'dataDeletion': FeatureFlags.dataDeletion,
      'autoDetectionCycles': FeatureFlags.autoDetectionCycles,
      'reminderTurnOn': FeatureFlags.reminderTurnOn,
      'reminderHintsReady': FeatureFlags.reminderHintsReady,
      'nuiSeverityTag': FeatureFlags.nuiSeverityTag,
      'preferHeadsetMic': FeatureFlags.preferHeadsetMic,
    };
    for (final entry in flags.entries) {
      final expected = !offByRuling.contains(entry.key);
      expect(entry.value, expected,
          reason: '${entry.key} must default to $expected');
    }
  });

  test('enabledTabCount matches the tab flags', () {
    const expected = (FeatureFlags.overviewTab ? 1 : 0) +
        (FeatureFlags.historyTab ? 1 : 0) +
        (FeatureFlags.cycleHistoryTab ? 1 : 0) +
        (FeatureFlags.productionTab ? 1 : 0);
    expect(FeatureFlags.enabledTabCount, expected);
    // Guard rail: a build with every tab off must not ship.
    expect(FeatureFlags.enabledTabCount, greaterThanOrEqualTo(1));
  });
}
