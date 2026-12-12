import 'package:flutter_test/flutter_test.dart';

import 'package:conversationfit/features/analysis/noise_level.dart';

void main() {
  test('noise level boundaries: quiet below -45, loud from -30', () {
    expect(noiseLevelOf(null), isNull);
    expect(noiseLevelOf(-120), NoiseLevel.quiet);
    expect(noiseLevelOf(-45.1), NoiseLevel.quiet);
    expect(noiseLevelOf(-45), NoiseLevel.moderate);
    expect(noiseLevelOf(-30.1), NoiseLevel.moderate);
    expect(noiseLevelOf(-30), NoiseLevel.loud);
    expect(noiseLevelOf(0), NoiseLevel.loud);
  });

  test('noiseLevelText names the level, or says none was measured', () {
    expect(noiseLevelText(-20), 'loud');
    expect(noiseLevelText(-35), 'moderate');
    expect(noiseLevelText(-60), 'quiet');
    expect(noiseLevelText(null), 'not measured');
  });

  test('snapshotRmsDbfs reads the level and ignores old env keys', () {
    expect(
        snapshotRmsDbfs(
            {'env_label': 'Restaurant', 'env_source': 'user', 'rms_dbfs': -24}),
        -24.0);
    expect(snapshotRmsDbfs({'env_label': 'Telefon'}), isNull);
    expect(snapshotRmsDbfs({'rms_dbfs': 'loud'}), isNull);
    expect(snapshotRmsDbfs(const {}), isNull);
  });
}
