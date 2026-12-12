import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../audio_capture/ring_buffer.dart';
import 'nui_severity.dart';
import 'snippet_encoder.dart';
import 'transcript_format.dart';
import 'transcript_log.dart';

/// How an NUI bundle was triggered (NUI-capture spec): folds
/// into the bundle directory name's suffix and, at the call
/// site, into the analysis event's `source`.
enum NuiTrigger { autodetected, manualflag }

extension NuiTriggerDirSuffix on NuiTrigger {
  /// Exact suffix used in the bundle directory name — a stable wire value,
  /// not just a display label.
  String get dirSuffix => switch (this) {
        NuiTrigger.autodetected => 'autodetected',
        NuiTrigger.manualflag => 'manualflag',
      };
}

/// The span of a bundle's own audio that its trigger refers to,
/// measured from the START of that audio — never wall-clock, never relative
/// to the ring buffer. This is what the review surface needs: the player's
/// position, the seek slider, and the full transcript's `[m:ss–m:ss]` segment
/// stamps are all audio-relative, so storing the offset once here means no
/// consumer re-derives it.
///
/// For an auto-detection this is the classified snippet's window, which sits
/// one retrospect window into the audio with the capture lag's audio behind
/// it. For a manual flag it is a *point*
/// ([start] == [end]) at the confirmed position, which is by construction the
/// audio's end.
///
/// Persisted as `snapshot.json`'s `marked_window: {start_ms, end_ms}`; read
/// back by `NuiReader` into `NuiDetail.markedWindow`.
class MarkedWindow {
  /// Offset of the window's start from the start of the bundle's audio.
  /// Always `>= Duration.zero` — the writer clips before persisting.
  final Duration start;

  /// Offset of the window's end. Always `>= start` and never past the
  /// bundle's covered length.
  final Duration end;

  const MarkedWindow({required this.start, required this.end});

  /// A single marked instant rather than a span — the manual-flag shape.
  bool get isPoint => start == end;

  Duration get length => end - start;

  /// Whether this window overlaps `[from, to]` — the test the review
  /// surface applies per transcript line. A point window counts as
  /// overlapping a line that contains it (boundaries inclusive), so a flag
  /// landing exactly on a segment edge still marks that segment.
  bool overlaps(Duration from, Duration to) => start <= to && end >= from;

  @override
  bool operator ==(Object other) =>
      other is MarkedWindow && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'MarkedWindow($start–$end)';
}

/// Outcome of a successful [NuiWriter.capture] — enough for the
/// caller (engine auto-trigger or manual-flag UI) to
/// record an `incident_ref` alongside its analysis event without
/// re-deriving the bundle's on-disk layout.
class NuiBundleResult {
  final String bundleName;
  final String bundleDirPath;
  final String audioFormat;

  const NuiBundleResult({
    required this.bundleName,
    required this.bundleDirPath,
    required this.audioFormat,
  });
}

/// Bundle directory names: `<UTC yyyyMMdd'T'HHmmss'Z'>-<suffix>`, or, on a
/// same-second collision, `<UTC ...>-<n>-<suffix>` for n = 2, 3, ... — the
/// trigger suffix always stays last. Used by [NuiWriter.listBundleNames]
/// to ignore anything foreign to the tree.
final RegExp _bundleNamePattern =
    RegExp(r'^\d{8}T\d{6}Z(?:-\d+)?-(autodetected|manualflag)$');

/// How an auto-detected bundle's verdict was reached, persisted as
/// `snapshot.json`'s `decision`.
///
/// Before this existed a bundle recorded `difficulty: true` and nothing about
/// what produced it, so every auto-detected bundle was unreviewable: a
/// verdict with no reasoning attached.
///
/// [evidence] is the VERIFIED support: for an LLM verdict the quoted
/// transcript phrase that was checked to occur in the transcript, for a
/// rule-fallback verdict the cue that matched. Never a model claim that failed
/// verification — those are downgraded to not-trouble and never reach a bundle.
class NuiDecision {
  final String source;
  final int latencyMs;
  final String? evidence;

  /// Why a `rule_fallback` verdict was not an LLM one (`llm_busy`,
  /// `llm_timeout`, `llm_unparseable`),
  /// null for an LLM verdict.
  ///
  /// [source] alone cannot separate "the LLM was still busy with an earlier
  /// cycle and was never asked" from "the LLM was asked and ran out of time",
  /// so a run of fallback bundles could not be diagnosed from the bundles
  /// themselves. Written only when present, the same way the whole decision
  /// block is omitted for a manual flag: a bundle from before this existed
  /// stays byte-identical rather than gaining a null.
  final String? reason;

  const NuiDecision({
    required this.source,
    required this.latencyMs,
    this.evidence,
    this.reason,
  });

  Map<String, Object?> toJson() => {
        'source': source,
        'latency_ms': latencyMs,
        'evidence': evidence,
        if (reason != null) 'reason': reason,
      };
}

/// Writes NUI bundles to app-private storage.
///
/// Every bundle is assembled in a temp directory *outside* `incidents/`
/// (`<appSupport>/incidents_tmp/<name>/`) and only made visible by a single
/// `Directory.rename` into `incidents/<name>/` once every file has been
/// written. Any failure along the way deletes the temp tree and rethrows,
/// so `incidents/` can never contain a partially written bundle (spec:
/// "a bundle that fails mid-write SHALL leave no partial directory").
///
/// Serialization invariant: [capture], [enforceRetention], [deleteBundle],
/// [wipeAll], and [sweepStaleTmp] all run on a serial chain keyed by the
/// writer's `supportDirResolver` (see `_serialTails`, `_serialized`) —
/// shared by every `NuiWriter` instance built with that same
/// resolver, not just one. That's deliberate: an instance is a stateless
/// view over the on-disk `incidents/` + `incidents_tmp/` tree the resolver
/// points at, and in production `DetectionEngine`, `HistoryScreen`,
/// `NuisScreen`, and `demo_seed` each construct their own
/// `NuiWriter()` — all left at the default resolver, so all backed by
/// the same tree and the same chain. This matters because
/// [enforceRetention] — which every successful [capture] triggers via the
/// engine's retention pass — calls [sweepStaleTmp], and [sweepStaleTmp]
/// deletes the *entire* shared `incidents_tmp/` root. Without cross-
/// instance serialization, a sweep from one writer's retention pass (or a
/// `wipeAll` from a UI screen's own writer) could delete another writer's
/// still-being-assembled `incidents_tmp/<bundleName>/`, corrupting or
/// losing that bundle. These mutating operations therefore always execute
/// in the order they were called, across every instance sharing a
/// resolver, never overlapping. [listBundleNames] is read-only and is
/// deliberately left off the chain.
class NuiWriter {
  static const String nuisDirName = 'incidents';
  static const String tmpDirName = 'incidents_tmp';

  /// `snapshot.json`'s `schema_version` (NUI-capture spec). v3 adds
  /// `decision` (source / latency / verified evidence), whose optional `reason`
  /// key is additive within v3: absent on
  /// an LLM verdict and on every bundle written before it existed, which
  /// reads the same way and needs no version to tell apart. v2 added
  /// `marked_window`; a v1 bundle simply lacks the key and
  /// reads back as an unknown window — never as a guessed one.
  static const int schemaVersion = 3;

  final Future<Directory> Function() _supportDirResolver;
  final SnippetEncoder _encoder;

  /// Serial chain tails (class doc), keyed by `supportDirResolver`
  /// FUNCTION IDENTITY — not by writer instance, and not by the app-
  /// support path it resolves to (that needs an `await`, which would
  /// reopen the very race this closes). `static` so it's shared across
  /// every `NuiWriter` instance built with a given resolver.
  ///
  /// In production every call site (`DetectionEngine`, `HistoryScreen`,
  /// `NuisScreen`, `demo_seed`) leaves `supportDirResolver` at its
  /// default, `getApplicationSupportDirectory` — a top-level function
  /// tear-off, which Dart canonicalizes to the exact same object on every
  /// reference — so they all land on one map entry and share one chain,
  /// same as a single process-wide chain would. Tests inject their own
  /// resolver closures instead, so each test's writer(s) get an
  /// independent chain unless a test deliberately shares one closure
  /// across instances (as the cross-instance regression test does, to
  /// model production's shared default). That independence is what keeps
  /// `flutter_test`'s per-test `FakeAsync` zones safe: a genuinely global
  /// `static Future` chain left mid-flight when one test ends (e.g. a
  /// widget test that never pumps its dangling continuation) would wedge
  /// every later test's mutating calls in the same isolate waiting on a
  /// tail that can never advance — this happened and is why this is a map
  /// keyed per resolver instead of one shared field.
  ///
  /// Residual, accepted gap: two writers built with two *different*
  /// custom resolvers that happen to point at the same on-disk tree won't
  /// serialize with each other. No production call site does this.
  static final Map<Object, Future<void>> _serialTails = {};

  /// [supportDirResolver] defaults to the real app-support directory (same
  /// pattern as `SettingsService`/`SttInbox`); [encoder] defaults to the
  /// production AAC/WAV-fallback channel.
  ///
  /// There is deliberately no clock seam: the writer reads no wall clock at
  /// all. The one thing it used a clock for was the bundle directory name,
  /// which is now derived from the [capture] call's own `pointOfTime` (see
  /// [_uniqueBundleName]), so a test pins the name by passing the point of
  /// time it already has to pass.
  NuiWriter({
    Future<Directory> Function()? supportDirResolver,
    SnippetEncoder? encoder,
  })  : _supportDirResolver =
            supportDirResolver ?? getApplicationSupportDirectory,
        _encoder = encoder ?? AacMethodChannelEncoder();

  Future<Directory> _nuisDir() async {
    final support = await _supportDirResolver();
    return Directory('${support.path}/$nuisDirName');
  }

  Future<Directory> _tmpRoot() async {
    final support = await _supportDirResolver();
    return Directory('${support.path}/$tmpDirName');
  }

  /// Async mutex over [_serialTails] (class doc): every `NuiWriter`
  /// instance sharing this writer's `supportDirResolver` appends [work] to
  /// the same chain, so [work] only starts once everything submitted
  /// before it — from any instance sharing that resolver — has finished,
  /// and nothing submitted after it starts until it finishes.
  ///
  /// The chain's tail is swapped in *synchronously*, before [work] itself
  /// runs — so ordering is fixed by call order, not by scheduling luck.
  /// It's advanced via a [Completer] that always completes (through
  /// [whenComplete], on success or failure alike) rather than by chaining
  /// directly off [work]'s result, so one failed operation still lets
  /// whatever was queued behind it proceed. The original result or error
  /// from [work] is untouched and propagates to this call's caller.
  Future<T> _serialized<T>(Future<T> Function() work) {
    final key = _supportDirResolver;
    final previous = _serialTails[key] ?? Future.value();
    final completer = Completer<void>();
    _serialTails[key] = completer.future;
    return previous.then((_) => work()).whenComplete(completer.complete);
  }

  /// Captures one NUI bundle: encodes [span]'s PCM to audio, writes the
  /// *provisional* `transcript.txt` — a `# provisional: per-cycle
  /// transcript` header followed by the per-cycle log lines whose audio window
  /// overlaps the covered span, each stamped with its audio-window START and
  /// sorted by start — and writes `snapshot.json`, then
  /// atomically publishes the bundle under `incidents/`. The provisional
  /// transcript is later replaced by a full audio transcription when the
  /// NUI is reviewed; the header marks which
  /// state the file is in (see `transcript_format.dart`).
  ///
  /// [pointOfTime] is the instant the trigger refers to: the classified
  /// snippet's end for an auto-trigger, the
  /// confirmed position for a manual flag. It is written as
  /// `point_of_time` and it names the bundle: the directory's timestamp is
  /// [pointOfTime] for every trigger (see [_uniqueBundleName]), so the NUIs
  /// list and the NUI detail cannot report two different times for one
  /// trigger.
  ///
  /// [spanEndAt] is the wall-clock instant [span]'s *requested* end
  /// (`offsetFromNewest` as asked for, before any clamping) corresponds to.
  /// Combined with [span]'s covered vs. requested offsets, this anchors the
  /// covered span in wall-clock time so [transcriptLines] can be filtered to
  /// exactly what the bundle's audio covers. It is a separate parameter
  /// because an auto bundle's audio can extend beyond its point of time:
  /// the span runs on into the audio
  /// that followed the judged window, so its end is `pointOfTime + post`.
  /// Omitted means the two coincide, which is the manual-flag case and every
  /// caller written before the post-context existed.
  ///
  /// [markedStart]/[markedEnd] are the wall-clock bounds of what the trigger
  /// actually refers to — the classified snippet's audio window for an
  /// auto-detection, `pointOfTime` twice for a manual flag's point mark.
  /// They are converted here, against the same covered
  /// window this method already derives, into the audio-relative
  /// [MarkedWindow] persisted as `marked_window`; passing wall-clock in and
  /// converting here keeps the covered-window anchor's arithmetic in one
  /// file. Both are optional so existing callers and tests that don't care
  /// about the marker stay unchanged — omitting either simply writes no
  /// `marked_window` key, exactly as a pre-v2 bundle has none. Both
  /// production trigger paths pass them.
  ///
  /// [severity] is written as `severity`; both
  /// production trigger paths pass it, omitted writes no key.
  Future<NuiBundleResult> capture({
    required NuiTrigger trigger,
    required SpanRead span,
    required DateTime pointOfTime,
    required List<TranscriptLine> transcriptLines,
    double? rmsDbfs,
    required bool difficulty,
    required List<List<double>> snrSeries,
    DateTime? spanEndAt,
    DateTime? markedStart,
    DateTime? markedEnd,
    NuiDecision? decision,
    NuiSeverity? severity,
    String? mic,
  }) {
    return _serialized(() => _captureLocked(
          trigger: trigger,
          span: span,
          pointOfTime: pointOfTime,
          transcriptLines: transcriptLines,
          rmsDbfs: rmsDbfs,
          difficulty: difficulty,
          snrSeries: snrSeries,
          spanEndAt: spanEndAt,
          markedStart: markedStart,
          markedEnd: markedEnd,
          decision: decision,
          severity: severity,
          mic: mic,
        ));
  }

  /// The actual capture body — only ever entered through [capture]'s
  /// [_serialized] call, so it never overlaps with another mutating
  /// operation on this or any other `NuiWriter` instance sharing this
  /// writer's `supportDirResolver` (class doc).
  Future<NuiBundleResult> _captureLocked({
    required NuiTrigger trigger,
    required SpanRead span,
    required DateTime pointOfTime,
    required List<TranscriptLine> transcriptLines,
    double? rmsDbfs,
    required bool difficulty,
    required List<List<double>> snrSeries,
    DateTime? spanEndAt,
    DateTime? markedStart,
    DateTime? markedEnd,
    NuiDecision? decision,
    NuiSeverity? severity,
    String? mic,
  }) async {
    final nuisDir = await _nuisDir();
    final tmpRoot = await _tmpRoot();
    await nuisDir.create(recursive: true);
    await tmpRoot.create(recursive: true);

    final bundleName =
        await _uniqueBundleName(nuisDir, trigger, pointOfTime);
    final tmpBundleDir = Directory('${tmpRoot.path}/$bundleName');

    try {
      await tmpBundleDir.create(recursive: true);

      final encodeResult = await _encoder.encodeToFile(
        samples: span.samples,
        sampleRateHz: span.sampleRateHz,
        outPathWithoutExtension: '${tmpBundleDir.path}/audio',
      );

      // Anchored on the span's own end, which is `pointOfTime` only when the
      // caller passed no separate one.
      // Clamping only ever pulls the offset edge *later* (coveredOffset >=
      // requestedOffset, see RingBuffer.readSpan), so this reduces to the
      // anchor whenever the offset edge wasn't itself clamped.
      final anchor = spanEndAt ?? pointOfTime;
      final coveredEnd =
          anchor.add(span.requestedOffset - span.coveredOffset);
      final coveredStart = coveredEnd.subtract(span.coveredLength);
      await _writeTranscript(tmpBundleDir, transcriptLines, coveredStart, coveredEnd);

      await _writeSnapshot(
        tmpBundleDir,
        trigger: trigger,
        pointOfTime: pointOfTime,
        rmsDbfs: rmsDbfs,
        difficulty: difficulty,
        span: span,
        audioFormat: encodeResult.format,
        snrSeries: snrSeries,
        markedWindow: markedWindowWithin(
          markedStart: markedStart,
          markedEnd: markedEnd,
          coveredStart: coveredStart,
          coveredLength: span.coveredLength,
        ),
        decision: decision,
        severity: severity,
        mic: mic,
      );

      final finalDir = Directory('${nuisDir.path}/$bundleName');
      await tmpBundleDir.rename(finalDir.path);

      return NuiBundleResult(
        bundleName: bundleName,
        bundleDirPath: finalDir.path,
        audioFormat: encodeResult.format,
      );
    } catch (_) {
      if (await tmpBundleDir.exists()) {
        await tmpBundleDir.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<void> _writeTranscript(
    Directory tmpBundleDir,
    List<TranscriptLine> transcriptLines,
    DateTime coveredStart,
    DateTime coveredEnd,
  ) async {
    // Overlap semantics, matching `TranscriptLog.linesWithin`: a
    // line whose audio window touches the covered span is kept even if it
    // starts before `coveredStart` or ends after `coveredEnd`. Re-filtered
    // here (not only at the call site) so the persisted file is correct
    // regardless of what slice a caller hands in. Sorted and stamped by the
    // audio-window START — the true time of the audio, not the late post-STT
    // recognition instant.
    final inSpan = transcriptLines
        .where(
            (l) => !l.end.isBefore(coveredStart) && !l.start.isAfter(coveredEnd))
        .toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    final buffer = StringBuffer()..writeln(provisionalTranscriptHeader);
    for (final line in inSpan) {
      buffer.writeln('${line.start.toUtc().toIso8601String()} ${line.text}');
    }
    await File('${tmpBundleDir.path}/transcript.txt').writeAsString(buffer.toString());
  }

  Future<void> _writeSnapshot(
    Directory tmpBundleDir, {
    required NuiTrigger trigger,
    required DateTime pointOfTime,
    double? rmsDbfs,
    required bool difficulty,
    required SpanRead span,
    required String audioFormat,
    required List<List<double>> snrSeries,
    MarkedWindow? markedWindow,
    NuiDecision? decision,
    NuiSeverity? severity,
    String? mic,
  }) async {
    final snapshot = <String, Object?>{
      'schema_version': schemaVersion,
      'trigger': trigger.dirSuffix,
      'point_of_time': pointOfTime.toUtc().toIso8601String(),
      // No `env_label` / `env_source`;
      // readers ignore both in older bundles.
      if (rmsDbfs != null) 'rms_dbfs': rmsDbfs,
      'difficulty': difficulty,
      'audio_format': audioFormat,
      'span': {
        'requested_offset_ms': span.requestedOffset.inMilliseconds,
        'requested_length_ms': span.requestedLength.inMilliseconds,
        'covered_offset_ms': span.coveredOffset.inMilliseconds,
        'covered_length_ms': span.coveredLength.inMilliseconds,
        'clamped': span.clamped,
      },
      // Omitted entirely when unknown or fully outside the covered audio —
      // a v1 bundle and a bundle whose marked window missed the audio read
      // back identically (unknown), which is the honest answer in both cases.
      if (markedWindow != null)
        'marked_window': {
          'start_ms': markedWindow.start.inMilliseconds,
          'end_ms': markedWindow.end.inMilliseconds,
        },
      // Omitted entirely for a manual flag (no classifier decided it) and for
      // any caller that has none — "the user marked this" and "the classifier
      // decided and we did not record how" must stay distinguishable.
      if (decision != null) 'decision': decision.toJson(),
      // Additive within schema 3; a bundle without
      // it shows no severity.
      if (severity != null) 'severity': severity.name,
      // The microphone in use; a bundle without
      // it reads "Mic: not recorded".
      if (mic != null) 'mic': mic,
      'freq_summary_series_db': snrSeries,
    };
    const jsonEnc = JsonEncoder.withIndent('  ');
    await File('${tmpBundleDir.path}/snapshot.json')
        .writeAsString(jsonEnc.convert(snapshot));
  }

  /// Converts a wall-clock marked window into the audio-relative
  /// [MarkedWindow] persisted for a bundle whose audio starts at
  /// [coveredStart] and runs for [coveredLength].
  ///
  /// Returns null — meaning "no marker", written as an absent
  /// `marked_window` key — when the window is unknown ([markedStart] or
  /// [markedEnd] omitted), inverted, or does not overlap the covered audio at
  /// all. Otherwise the window is clipped into `[0, coveredLength]`, so a
  /// capture whose span clamped against the ring buffer's start records the
  /// truncated window its audio actually contains rather than an offset
  /// pointing outside the file.
  ///
  /// A *span* that survives clipping only as a zero-length touch at an edge
  /// is treated as no overlap (the audio contains none of it); a *point*
  /// mark, whose length is legitimately zero, is kept.
  ///
  /// Visible for testing — the conversion is the one piece of geometry here
  /// worth exercising directly, without assembling a whole bundle.
  static MarkedWindow? markedWindowWithin({
    required DateTime? markedStart,
    required DateTime? markedEnd,
    required DateTime coveredStart,
    required Duration coveredLength,
  }) {
    if (markedStart == null || markedEnd == null) return null;
    if (markedEnd.isBefore(markedStart)) return null;

    final rawStart = markedStart.difference(coveredStart);
    final rawEnd = markedEnd.difference(coveredStart);
    // No overlap at all: entirely before the audio, or entirely after it.
    if (rawEnd < Duration.zero || rawStart > coveredLength) return null;

    final start = rawStart < Duration.zero ? Duration.zero : rawStart;
    final end = rawEnd > coveredLength ? coveredLength : rawEnd;
    final wasPoint = markedStart == markedEnd;
    if (!wasPoint && end <= start) return null;

    return MarkedWindow(start: start, end: end);
  }

  /// Picks the bundle name for [trigger] at [pointOfTime], appending `-2`,
  /// `-3`, ... ahead of the trigger suffix on a same-second collision against
  /// what's already in [nuisDir].
  ///
  /// The name's timestamp IS the trigger's point of time, for every trigger.
  /// It used to be the writer's own "now" at write time, which was the same
  /// instant back when an auto-trigger's point of time was literally "now".
  /// It stopped being the same instant when the auto trigger's span was
  /// re-anchored on the classified snippet: the two then
  /// differed by the STT+classify lag, so the NUIs
  /// LIST, whose rows derive their time from the directory name, disagreed
  /// with the DETAIL view, which reads `point_of_time` out of
  /// `snapshot.json`. One trigger, one instant, both surfaces.
  Future<String> _uniqueBundleName(
    Directory nuisDir,
    NuiTrigger trigger,
    DateTime pointOfTime,
  ) async {
    final base = _formatTimestamp(pointOfTime.toUtc());
    var candidate = '$base-${trigger.dirSuffix}';
    var n = 2;
    while (await Directory('${nuisDir.path}/$candidate').exists()) {
      candidate = '$base-$n-${trigger.dirSuffix}';
      n++;
    }
    return candidate;
  }

  static String _formatTimestamp(DateTime utc) {
    String pad(int v) => v.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}${pad(utc.month)}${pad(utc.day)}'
        'T${pad(utc.hour)}${pad(utc.minute)}${pad(utc.second)}Z';
  }

  /// Bare bundle directory names under `incidents/`, sorted with the
  /// newest last (the fixed-width zero-padded timestamp prefix makes
  /// lexicographic order match chronological order). Anything not matching
  /// the bundle-name pattern (foreign files/directories) is ignored.
  /// Retention builds its oldest-first prune on this.
  Future<List<String>> listBundleNames() async {
    final dir = await _nuisDir();
    if (!await dir.exists()) return const [];
    final names = <String>[];
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is! Directory) continue;
      final name = entry.path.split('/').last;
      if (_bundleNamePattern.hasMatch(name)) names.add(name);
    }
    names.sort();
    return names;
  }

  /// Deletes oldest bundles until at most [cap] remain (NUI-capture
  /// spec: "cap the number of retained bundles ... pruning oldest-first on
  /// new writes" — guards against auto-trigger storms filling the disk).
  /// [listBundleNames] already sorts oldest-first, so the prune is a plain
  /// prefix of that list. Also sweeps `incidents_tmp/` while it's here.
  /// Returns the deleted bundle names; callers null the matching store refs
  /// — this writer doesn't
  /// know about the store. Idempotent: a second call with the same [cap]
  /// finds nothing left to prune and returns an empty list.
  ///
  /// [keepBundle] names the bundle a write's own retention pass must never
  /// delete: the one that write just produced. Since a bundle is named by its
  /// POINT OF TIME (see [_uniqueBundleName]), "oldest" is no longer "least
  /// recently written": a manual flag confirmed at a position minutes back in
  /// the rolling buffer sorts LEXICOGRAPHICALLY OLDEST the moment it lands, so
  /// the retention pass the engine runs inside that very capture would delete
  /// it and hand the caller a bundle name whose directory is already gone,
  /// leaving a dangling `incident_ref` on the analysis event. Excluded from
  /// the prune, it costs nothing else: when the count still exceeds [cap] the
  /// oldest OTHER bundle goes instead, and the kept bundle is an ordinary
  /// prune candidate from the next write on. Null (the default) protects
  /// nothing, which is right for a retention pass that is not part of a write.
  Future<List<String>> enforceRetention({
    int cap = 50,
    String? keepBundle,
  }) async {
    if (cap < 1) {
      throw ArgumentError.value(cap, 'cap', 'must be at least 1');
    }
    return _serialized(
        () => _enforceRetentionLocked(cap: cap, keepBundle: keepBundle));
  }

  /// The actual retention body. Calls [_sweepStaleTmpLocked] and
  /// [_deleteBundleLocked] directly rather than through their public,
  /// [_serialized] wrappers — this already runs *inside* the serial chain
  /// (via [enforceRetention]'s call), so going through the chain again
  /// would deadlock waiting on itself.
  Future<List<String>> _enforceRetentionLocked({
    required int cap,
    String? keepBundle,
  }) async {
    await _sweepStaleTmpLocked();
    final names = await listBundleNames();
    final excess = names.length - cap;
    if (excess <= 0) return const [];
    // Oldest-first still, just never [keepBundle]. `take` rather than
    // `sublist`: with `cap >= 1` the excess can never outrun what is left
    // after the exclusion, and `take` keeps that true by construction instead
    // of by argument.
    final toDelete =
        names.where((name) => name != keepBundle).take(excess).toList();
    for (final name in toDelete) {
      await _deleteBundleLocked(name);
    }
    return toDelete;
  }

  /// Deletes bundle [bundleName]'s directory under `incidents/`, recursively.
  /// Rejects anything not matching [_bundleNamePattern] *before* touching the
  /// filesystem — a bare-name pattern with no `/`, `\`, or `..` means a bad
  /// name (path escape attempt) is never joined into a path that could
  /// resolve outside `incidents/`. Returns whether the bundle existed.
  Future<bool> deleteBundle(String bundleName) async {
    if (!_bundleNamePattern.hasMatch(bundleName)) {
      throw ArgumentError.value(
          bundleName, 'bundleName', 'not a valid bundle name');
    }
    return _serialized(() => _deleteBundleLocked(bundleName));
  }

  /// The actual delete body — [bundleName] is assumed already validated by
  /// [deleteBundle] (the only public entry point) or to have come from
  /// [listBundleNames] (as [_enforceRetentionLocked] does), which only ever
  /// returns names matching [_bundleNamePattern].
  Future<bool> _deleteBundleLocked(String bundleName) async {
    final nuisDir = await _nuisDir();
    final bundleDir = Directory('${nuisDir.path}/$bundleName');
    if (!await bundleDir.exists()) return false;
    await bundleDir.delete(recursive: true);
    return true;
  }

  /// Deletes the entire `incidents/` tree (tolerant of it already being
  /// absent) and sweeps `incidents_tmp/` — the NUI-bundle half of the
  /// app's wipe operation (results-ui spec: wipe "empties the store, the
  /// `incidents/` tree is emptied").
  Future<void> wipeAll() {
    return _serialized(_wipeAllLocked);
  }

  /// The actual wipe body — calls [_sweepStaleTmpLocked] directly rather
  /// than the public [sweepStaleTmp], for the same reentrancy reason as
  /// [_enforceRetentionLocked].
  Future<void> _wipeAllLocked() async {
    final nuisDir = await _nuisDir();
    if (await nuisDir.exists()) {
      await nuisDir.delete(recursive: true);
    }
    await _sweepStaleTmpLocked();
  }

  /// Clears anything left under `incidents_tmp/`. The temp-dir +
  /// atomic-rename design (see class doc) means a bundle only ever lives
  /// there transiently during [capture]; anything still present is a crash
  /// leftover, not a bundle awaiting publish.
  Future<void> sweepStaleTmp() {
    return _serialized(_sweepStaleTmpLocked);
  }

  /// The actual sweep body — see [_enforceRetentionLocked] and
  /// [_wipeAllLocked], which both call this directly to stay inside the
  /// serial chain instead of re-entering it.
  Future<void> _sweepStaleTmpLocked() async {
    final tmpRoot = await _tmpRoot();
    if (await tmpRoot.exists()) {
      await tmpRoot.delete(recursive: true);
    }
  }
}
