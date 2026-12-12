import 'package:conversationfit/features/nuis/transcript_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('TranscriptLog', () {
    // Each line's audio window is [end − 10s, end] (the STT snippet window),
    // added in chronological order of `end` — mirrors the engine's per-cycle
    // stamping.
    void addLine(TranscriptLog log, DateTime end, String text) =>
        log.add(end.subtract(const Duration(seconds: 10)), end, text);

    test('linesWithin returns lines whose window overlaps, in order', () {
      final log = TranscriptLog(maxRetention: const Duration(minutes: 10));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      addLine(log, base.add(const Duration(seconds: 10)), 'a');
      addLine(log, base.add(const Duration(seconds: 20)), 'b');
      addLine(log, base.add(const Duration(seconds: 30)), 'c');
      addLine(log, base.add(const Duration(seconds: 40)), 'd');

      // Query [22s, 25s]: 'b' (window [10,20]) ends before 22 ⇒ out; 'c'
      // (window [20,30]) overlaps ⇒ in; 'd' (window [30,40]) starts after
      // 25 ⇒ out.
      final lines = log.linesWithin(
        base.add(const Duration(seconds: 22)),
        base.add(const Duration(seconds: 25)),
      );
      expect(lines.map((l) => l.text), ['c']);
    });

    test('overlap is inclusive at the low edge (line.end == start)', () {
      final log = TranscriptLog(maxRetention: const Duration(minutes: 10));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      // Window [base, base+10]; query starts exactly at its end.
      log.add(base, base.add(const Duration(seconds: 10)), 'edge-low');

      expect(
        log
            .linesWithin(base.add(const Duration(seconds: 10)),
                base.add(const Duration(seconds: 20)))
            .map((l) => l.text),
        ['edge-low'],
      );
    });

    test('overlap is inclusive at the high edge (line.start == end)', () {
      final log = TranscriptLog(maxRetention: const Duration(minutes: 10));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      // Window [base+10, base+20]; query ends exactly at its start.
      log.add(base.add(const Duration(seconds: 10)),
          base.add(const Duration(seconds: 20)), 'edge-high');

      expect(
        log
            .linesWithin(
                base, base.add(const Duration(seconds: 10)))
            .map((l) => l.text),
        ['edge-high'],
      );
    });

    test('a line whose window contains the query span is included', () {
      final log = TranscriptLog(maxRetention: const Duration(minutes: 10));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      // Wide window [base, base+40] fully contains the narrow query.
      log.add(base, base.add(const Duration(seconds: 40)), 'containing');

      expect(
        log
            .linesWithin(base.add(const Duration(seconds: 15)),
                base.add(const Duration(seconds: 25)))
            .map((l) => l.text),
        ['containing'],
      );
    });

    test('disjoint windows on either side are excluded', () {
      final log = TranscriptLog(maxRetention: const Duration(minutes: 10));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      addLine(log, base.add(const Duration(seconds: 10)), 'before'); // [0,10]
      addLine(log, base.add(const Duration(seconds: 35)), 'inside'); // [25,35]
      addLine(log, base.add(const Duration(seconds: 80)), 'after'); // [70,80]

      // Query [20s, 40s]: 'before' ends at 10 (< 20), 'after' starts at 70
      // (> 40) — both disjoint; only 'inside' overlaps.
      final lines = log.linesWithin(
        base.add(const Duration(seconds: 20)),
        base.add(const Duration(seconds: 40)),
      );
      expect(lines.map((l) => l.text), ['inside']);
    });

    test('add trims lines whose window end is older than maxRetention', () {
      final log = TranscriptLog(maxRetention: const Duration(seconds: 30));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      addLine(log, base, 'stale'); // end = base
      addLine(log, base.add(const Duration(seconds: 20)), 'still-fresh-at-20s');
      // Newest end = base+40s ⇒ cutoff = base+10s. 'stale' (end=base) is
      // before the cutoff and trimmed; 'still-fresh-at-20s' (end=base+20s) is
      // kept.
      addLine(log, base.add(const Duration(seconds: 40)), 'newest');

      final all = log.linesWithin(
        base.subtract(const Duration(days: 1)),
        base.add(const Duration(days: 1)),
      );
      expect(all.map((l) => l.text), ['still-fresh-at-20s', 'newest']);
    });

    test('trim keeps a line whose window end is exactly at the cutoff', () {
      final log = TranscriptLog(maxRetention: const Duration(seconds: 10));
      final base = DateTime.utc(2100, 1, 2, 3, 0, 0);
      addLine(log, base, 'cutoff-edge'); // end = base
      // cutoff = (base+10s) − 10s = base, so 'cutoff-edge' (end=base) is kept.
      addLine(log, base.add(const Duration(seconds: 10)), 'newest');

      final all = log.linesWithin(
        base.subtract(const Duration(days: 1)),
        base.add(const Duration(days: 1)),
      );
      expect(all.map((l) => l.text), ['cutoff-edge', 'newest']);
    });
  });
}
