import 'package:conversationfit/features/nuis/snr_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SnrLog', () {
    test('entriesWithin returns entries inside inclusive bounds, in order',
        () {
      final log = SnrLog(maxRetention: const Duration(minutes: 10));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      log.add(base, [0, 1, 2, 3, 4, 5, 6, 7]);
      log.add(base.add(const Duration(seconds: 10)), [1, 1, 1, 1, 1, 1, 1, 1]);
      log.add(base.add(const Duration(seconds: 20)), [2, 2, 2, 2, 2, 2, 2, 2]);
      log.add(base.add(const Duration(seconds: 30)), [3, 3, 3, 3, 3, 3, 3, 3]);

      final entries = log.entriesWithin(
        base.add(const Duration(seconds: 10)),
        base.add(const Duration(seconds: 20)),
      );

      expect(entries.map((e) => e.snrDb.first), [1, 2]);
    });

    test('entriesWithin bounds are inclusive at exact timestamps', () {
      final log = SnrLog(maxRetention: const Duration(minutes: 10));
      final t = DateTime.utc(2100, 1, 2, 3, 0, 0);
      log.add(t, [9, 9, 9, 9, 9, 9, 9, 9]);

      expect(log.entriesWithin(t, t).map((e) => e.snrDb.first), [9]);
      expect(
        log.entriesWithin(t.subtract(const Duration(seconds: 1)),
            t.subtract(const Duration(milliseconds: 1))),
        isEmpty,
      );
    });

    test('entriesWithin excludes entries strictly outside the range', () {
      final log = SnrLog(maxRetention: const Duration(minutes: 10));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      log.add(base, [0, 0, 0, 0, 0, 0, 0, 0]);
      log.add(base.add(const Duration(seconds: 5)),
          [1, 1, 1, 1, 1, 1, 1, 1]);
      log.add(base.add(const Duration(seconds: 100)),
          [2, 2, 2, 2, 2, 2, 2, 2]);

      final entries = log.entriesWithin(
        base.add(const Duration(seconds: 1)),
        base.add(const Duration(seconds: 10)),
      );

      expect(entries.map((e) => e.snrDb.first), [1]);
    });

    test('add trims entries older than maxRetention relative to the newest ts',
        () {
      final log = SnrLog(maxRetention: const Duration(seconds: 30));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      log.add(base, [0, 0, 0, 0, 0, 0, 0, 0]);
      log.add(base.add(const Duration(seconds: 20)),
          [1, 1, 1, 1, 1, 1, 1, 1]);
      // Pushes the retention window to [t+40 - 30s, t+40]; the t=0 and t=20
      // entries both fall before the new cutoff (t=10) once far enough
      // forward — trim happens on this add.
      log.add(base.add(const Duration(seconds: 40)),
          [2, 2, 2, 2, 2, 2, 2, 2]);

      final all = log.entriesWithin(
        base.subtract(const Duration(days: 1)),
        base.add(const Duration(days: 1)),
      );
      expect(all.map((e) => e.snrDb.first), [1, 2]);
    });

    test('trim keeps an entry exactly at the retention cutoff', () {
      final log = SnrLog(maxRetention: const Duration(seconds: 10));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      log.add(base, [0, 0, 0, 0, 0, 0, 0, 0]);
      // cutoff = (t+10s) - 10s = t, so the t=0 entry is retained.
      log.add(base.add(const Duration(seconds: 10)),
          [1, 1, 1, 1, 1, 1, 1, 1]);

      final all = log.entriesWithin(
        base.subtract(const Duration(days: 1)),
        base.add(const Duration(days: 1)),
      );
      expect(all.map((e) => e.snrDb.first), [0, 1]);
    });

    test('add stores an unmodifiable copy of the snrDb list', () {
      final log = SnrLog(maxRetention: const Duration(minutes: 1));
      final t = DateTime.utc(2100, 1, 2, 3, 0, 0);
      final mutable = <double>[0, 1, 2, 3, 4, 5, 6, 7];
      log.add(t, mutable);
      mutable[0] = 999;

      expect(log.entriesWithin(t, t).single.snrDb.first, 0.0);
      expect(() => log.entriesWithin(t, t).single.snrDb.add(1),
          throwsUnsupportedError);
    });
  });
}
