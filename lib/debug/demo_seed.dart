import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../features/analysis/analysis_service.dart';
import '../features/audio_capture/ring_buffer.dart';
import '../features/comprehension/rule_classifier.dart';
import '../features/nuis/nui_severity.dart';
import '../features/nuis/nui_writer.dart';
import '../features/nuis/snippet_encoder.dart';
import '../features/nuis/transcript_format.dart';
import '../features/nuis/transcript_log.dart';
import '../features/storage/analysis_store.dart';
import '../features/stt/wav_writer.dart';

/// Debug-only demo-data seeding, used by emulator UI validation and demo
/// recordings. Never active in release builds. Trigger from the host:
///
///   adb shell run-as org.openlabs.conversationfit \
///     touch files/seed_demo_marker
///
/// On next launch the app replaces the store contents with a deterministic
/// demo set and deletes the marker. No-op when the marker is absent.
///
/// Also seeds two NUI bundles ([_seedNuis]) through the real
/// [NuiWriter], so their on-disk shape is identical to a production
/// capture. This exists because production capture can't run on the x86_64
/// emulator (flutter_gemma's `.litertlm` model is arm64-only) — seeding is
/// the only way to exercise the NUI review/playback/export surfaces
/// there.
///
/// [supportDirResolver] and [store] are test seams only — production always
/// uses the app-private support directory and an [AnalysisService.production]
/// store; host tests (`test/debug/demo_seed_test.dart`) point both at a temp
/// dir + FFI-backed store instead.
Future<void> maybeSeedDemoData({
  Future<Directory> Function()? supportDirResolver,
  AnalysisStore? store,
}) async {
  if (!kDebugMode) return;
  final resolveDir = supportDirResolver ?? getApplicationSupportDirectory;
  final dir = await resolveDir();
  final marker = File('${dir.path}/seed_demo_marker');
  if (!marker.existsSync()) return;

  // A caller-supplied [store] is caller-owned (not disposed here); absent
  // one, this opens (and later disposes) the production service itself,
  // same as before this seam existed.
  final ownsService = store == null;
  final service = ownsService ? await AnalysisService.production() : null;
  final analysisStore = store ?? service!.store;

  await analysisStore.wipe();
  final rng = math.Random(42);
  // Nominal levels, so every noise level shows: three loud, three
  // moderate, one quiet. Loud events are the hard ones.
  const levels = [-22.0, -22.0, -22.0, -31.0, -31.0, -38.0, -52.0];
  var ts = DateTime.now().millisecondsSinceEpoch - levels.length * 3600 * 1000;
  for (final level in levels) {
    final loud = level == -22.0;
    final base = loud ? 9.0 : 28.0;
    await analysisStore.addEvent(AnalysisEvent(
      tsMillis: ts,
      difficulty: loud || rng.nextDouble() < 0.3,
      rmsDbfs: level + rng.nextDouble() * 2,
      freqSummaryDb:
          List<double>.generate(8, (b) => base + rng.nextDouble() * 6),
    ));
    ts += 3600 * 1000;
  }

  await _seedNuis(analysisStore, rng, supportDirResolver: resolveDir);

  if (ownsService) await service!.dispose();
  marker.deleteSync();
  debugPrint('demo_seed: seeded ${levels.length} events');
}

/// Seeds two NUI bundles through the real [NuiWriter] — bit-for-
/// bit the production write path, not a fixture — plus their matching event
/// rows in [store]. Idempotent: a no-op when the `incidents/` tree already
/// has a bundle in it, so re-touching the marker after a prior seed run
/// doesn't pile up duplicate bundles. [supportDirResolver] is threaded
/// through from [maybeSeedDemoData] so every [NuiWriter] instance here
/// resolves to the same tree that call's [store] belongs to.
Future<void> _seedNuis(
  AnalysisStore store,
  math.Random rng, {
  required Future<Directory> Function() supportDirResolver,
}) async {
  final probe = NuiWriter(supportDirResolver: supportDirResolver);
  if ((await probe.listBundleNames()).isNotEmpty) return;

  const sampleRateHz = 16000;
  const spanDuration = Duration(seconds: 3);
  final now = DateTime.now();
  final bundleATime = now;
  final bundleBTime = now.subtract(const Duration(minutes: 5));
  const linesA = [
    'Hä? Was hast du gesagt?',
    'Ich versteh dich schlecht, hier ist es so laut.',
    'Kannst du das nochmal wiederholen?',
  ];
  const linesB = [
    'Hallo? Ich kann dich kaum hören.',
    'Warte, die Verbindung ist schlecht.',
    'Sag das bitte nochmal langsamer.',
  ];
  final cues = RuleClassifier();

  SpanRead sineSpan(double frequencyHz) => SpanRead(
        samples: _sinePcm16(
          frequencyHz: frequencyHz,
          sampleRateHz: sampleRateHz,
          duration: spanDuration,
        ),
        sampleRateHz: sampleRateHz,
        requestedOffset: Duration.zero,
        requestedLength: spanDuration,
        coveredOffset: Duration.zero,
        coveredLength: spanDuration,
        clamped: false,
      );

  // Bundle A: autodetected, default (AAC-with-WAV-fallback) encoder — on
  // the emulator the platform channel is live, so this typically produces
  // a real `.m4a`.
  //
  // Its marked window is the last 1.2 s of the 3 s span — the same shape a
  // real auto-detection has (the classified snippet is a suffix of the
  // longer retrospect window), scaled to the compact demo span. This is what
  // makes the demo set exercise the review surface's marker.
  final resultA = await NuiWriter(
    supportDirResolver: supportDirResolver,
  ).capture(
    trigger: NuiTrigger.autodetected,
    span: sineSpan(440),
    pointOfTime: bundleATime,
    transcriptLines: _transcriptLines(bundleATime, linesA),
    rmsDbfs: -21.5,
    difficulty: true,
    snrSeries: _snrSeries(rng, base: 9.0, entries: 2),
    severity: nuiSeverityOf(cues.cueHitCount(linesA), -21.5),
    markedStart: bundleATime.subtract(const Duration(milliseconds: 1200)),
    markedEnd: bundleATime,
  );

  // Stand bundle A in as an *already reviewed* NUI: replace its
  // provisional transcript with a full, audio-relative one. Without this the
  // demo set can't show marked transcript lines at all — the review-time
  // transcription this would otherwise wait for finds nothing in a sine
  // tone, and provisional lines carry UTC stamps the marker can't match.
  await File('${resultA.bundleDirPath}/transcript.txt').writeAsString(
    '$fullTranscriptHeaderPrefix demo-seed '
    '${bundleATime.toUtc().toIso8601String()}\n'
    '[0:00–0:01] Können wir uns kurz setzen?\n'
    '[0:01–0:02] Hä? Was hast du gesagt?\n'
    '[0:02–0:03] Kannst du das nochmal wiederholen?\n',
  );

  // Bundle B: manual flag, forced through the PCM16-WAV fallback — the
  // demo set always has one guaranteed `audio.wav` bundle for the
  // "playback via fallback WAV" validation item, regardless of whether the
  // AAC channel happens to be live on this emulator.
  final resultB = await NuiWriter(
    supportDirResolver: supportDirResolver,
    encoder: _AlwaysWavEncoder(),
  ).capture(
    trigger: NuiTrigger.manualflag,
    span: sineSpan(660),
    pointOfTime: bundleBTime,
    transcriptLines: _transcriptLines(bundleBTime, linesB),
    rmsDbfs: -37.0,
    difficulty: true,
    snrSeries: _snrSeries(rng, base: 28.0, entries: 3),
    severity: nuiSeverityOf(cues.cueHitCount(linesB), -37.0),
    // A manual flag marks the confirmed instant — the end of what was
    // auditioned — so both bounds are the point of time.
    markedStart: bundleBTime,
    markedEnd: bundleBTime,
  );

  await store.addEvent(AnalysisEvent(
    tsMillis: bundleATime.millisecondsSinceEpoch,
    difficulty: true,
    rmsDbfs: -21.5,
    freqSummaryDb: List<double>.generate(8, (b) => 9.0 + rng.nextDouble() * 6),
    source: EventSource.detector,
    nuiRef: resultA.bundleName,
  ));
  await store.addEvent(AnalysisEvent(
    tsMillis: bundleBTime.millisecondsSinceEpoch,
    difficulty: true,
    rmsDbfs: -37.0,
    freqSummaryDb:
        List<double>.generate(8, (b) => 28.0 + rng.nextDouble() * 6),
    source: EventSource.user,
    nuiRef: resultB.bundleName,
  ));
}

/// Synthesizes [duration] of a [frequencyHz] sine tone as signed 16-bit PCM
/// mono at [sampleRateHz] — the same sample convention `RingBuffer`/
/// `SnippetEncoder` use, just generated instead of captured.
List<int> _sinePcm16({
  required double frequencyHz,
  required int sampleRateHz,
  required Duration duration,
}) {
  final n = (duration.inMilliseconds * sampleRateHz) ~/ 1000;
  const amplitude = 0.6 * 32767;
  return List<int>.generate(n, (i) {
    final t = i / sampleRateHz;
    return (amplitude * math.sin(2 * math.pi * frequencyHz * t)).round();
  });
}

/// Spreads [lines] across the 3 s span ending at [pointOfTime] (the same
/// covered window [_seedNuis]'s `SpanRead`s report), so every line's
/// audio window overlaps what `NuiWriter._writeTranscript` keeps. Each
/// line is given a short 1 s audio window ending at its offset, so its
/// written window-start stamp lands inside the covered span.
/// Callers here always pass exactly 3 lines.
List<TranscriptLine> _transcriptLines(
    DateTime pointOfTime, List<String> lines) {
  final coveredStart = pointOfTime.subtract(const Duration(seconds: 3));
  const offsets = [
    Duration(milliseconds: 1000),
    Duration(milliseconds: 1800),
    Duration(milliseconds: 2600),
  ];
  const window = Duration(seconds: 1);
  return [
    for (var i = 0; i < lines.length; i++)
      TranscriptLine(
        coveredStart.add(offsets[i]).subtract(window),
        coveredStart.add(offsets[i]),
        lines[i],
      ),
  ];
}

/// [entries] rows of 8 plausible per-band dB values, same perturbation
/// shape as the event-seeding loop above.
List<List<double>> _snrSeries(
  math.Random rng, {
  required double base,
  required int entries,
}) =>
    List.generate(
        entries, (_) => List<double>.generate(8, (b) => base + rng.nextDouble() * 6));

/// Encoder that always writes the PCM16-WAV fallback, regardless of the
/// platform AAC channel's availability — guarantees bundle B is a real
/// `audio.wav` file for the "playback via fallback WAV" validation item.
class _AlwaysWavEncoder implements SnippetEncoder {
  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final path = '$outPathWithoutExtension.wav';
    final bytes =
        buildPcm16WavBytes(samples: samples, sampleRateHz: sampleRateHz);
    await File(path).writeAsBytes(bytes, flush: true);
    return EncodeResult(path: path, format: EncodeResult.formatWav);
  }
}
