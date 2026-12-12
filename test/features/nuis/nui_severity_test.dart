import 'package:conversationfit/features/comprehension/rule_classifier.dart';
import 'package:conversationfit/features/nuis/nui_severity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('nuiSeverityOf', () {
    // -50 quiet, -40 moderate, -20 loud (noise_level.dart bands).
    test('maps the hit count without a raise below loud', () {
      expect(nuiSeverityOf(0, -50), NuiSeverity.low);
      expect(nuiSeverityOf(1, -50), NuiSeverity.low);
      expect(nuiSeverityOf(2, -40), NuiSeverity.medium);
      expect(nuiSeverityOf(3, -40), NuiSeverity.high);
      expect(nuiSeverityOf(7, -50), NuiSeverity.high);
    });

    test('a loud window raises one step, capped at high', () {
      expect(nuiSeverityOf(0, -20), NuiSeverity.medium);
      expect(nuiSeverityOf(1, -20), NuiSeverity.medium);
      expect(nuiSeverityOf(2, -20), NuiSeverity.high);
      expect(nuiSeverityOf(3, -20), NuiSeverity.high);
      expect(nuiSeverityOf(1, -30), NuiSeverity.medium);
    });

    test('no stored level means no raise', () {
      expect(nuiSeverityOf(1, null), NuiSeverity.low);
      expect(nuiSeverityOf(2, null), NuiSeverity.medium);
    });
  });

  group('snapshotSeverity', () {
    test('reads each known value', () {
      for (final s in NuiSeverity.values) {
        expect(snapshotSeverity({'severity': s.name}), s);
      }
    });

    test('missing, unknown or non-string reads as none', () {
      expect(snapshotSeverity({}), isNull);
      expect(snapshotSeverity({'severity': 'critical'}), isNull);
      expect(snapshotSeverity({'severity': 'HIGH'}), isNull);
      expect(snapshotSeverity({'severity': 2}), isNull);
      expect(snapshotSeverity({'severity': null}), isNull);
    });
  });

  group('RuleClassifier.cueHitCount', () {
    final cues = RuleClassifier();

    test('no cue counts zero', () {
      expect(cues.cueHitCount(['Wir gehen morgen essen.']), 0);
      expect(cues.cueHitCount(const []), 0);
    });

    test('counts distinct cue-bearing clauses', () {
      expect(cues.cueHitCount(['Hä? Okay.']), 1);
      expect(cues.cueHitCount(['Hä? Was hast du gesagt?']), 2);
      expect(
          cues.cueHitCount(
              ['Hä? Was hast du gesagt? Kannst du das bitte wiederholen?']),
          3);
    });

    test('nested cues in one clause count once', () {
      expect(cues.cueHitCount(['Kannst du das bitte wiederholen?']), 1);
      expect(cues.cueHitCount(['Ich hab dich nicht verstanden.']), 1);
    });

    test('a repeated clause counts once', () {
      expect(cues.cueHitCount(['Hä? Hä? Hä?']), 1);
      expect(cues.cueHitCount(['Wie bitte?', 'Wie bitte?']), 1);
    });

    test('sums distinct clauses across several transcripts', () {
      expect(cues.cueHitCount(['Hä?', 'Wie bitte?', 'Was meinst du?']), 3);
    });

    test('a split question does not count, as in the rule path', () {
      const split = 'Was? Was machst du morgen?';
      expect(cues.matchedCue(split), isNull);
      expect(cues.cueHitCount([split]), 0);
    });

    test('a non-speech annotation is not a clause', () {
      expect(cues.cueHitCount(['[Wie bitte?] Okay.']), 0);
      expect(cues.cueHitCount(['[Musik] Hä?']), 1);
    });
  });
}
