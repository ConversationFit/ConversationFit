import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';

import '../comprehension/comprehension_classifier.dart' show Classification;
import '../comprehension/rule_classifier.dart';
import '../settings/app_settings.dart';
import '../settings/settings_service.dart';
import '../storage/analysis_store.dart';
import 'nui_reader.dart';
import 'nui_severity.dart';
import 'nui_writer.dart';
import 'session_recorder.dart';
import 'snippet_encoder.dart';
import 'transcript_format.dart';

/// What a successful [CycleFlagger.flag] produced. Enough for the screen to
/// name the bundle it just wrote and for a test to open it.
class CycleFlagResult {
  /// Bare bundle directory name, `<stamp>-manualflag` (or
  /// `<stamp>-<n>-manualflag` after a same-second collision).
  final String bundleName;

  /// Absolute path of the published bundle directory.
  final String bundleDirPath;

  /// Wall-clock instant the flag refers to: the cycle's window start plus
  /// the playback position, or the window end when playback never started.
  final DateTime pointOfTime;

  const CycleFlagResult({
    required this.bundleName,
    required this.bundleDirPath,
    required this.pointOfTime,
  });
}

/// Turns a stored test-session cycle into an NUI bundle after the fact.
///
/// This is the missed-detection path: a recorded session holds many cycles
/// the app did not fire on, and before this class those could only be
/// marked in a hand-written post-mortem, never in the store the learning
/// path reads.
///
/// Three properties are the whole point of this class:
///
/// * **Capture may be off.** Nothing here touches the detection engine, a
///   ring buffer, or a live analysis outcome; the only inputs are a
///   [RecordedCycle] read off disk and the settings. That is why
///   this does not live on the engine's manual-flag path even though it
///   produces the same artefact.
/// * **The audio is copied byte for byte.** The cycle's own file already
///   holds exactly the audio the operator auditioned, in the format a bundle
///   wants, so it is copied with [File.copy], never decoded and re-encoded.
/// * **The bundle is published atomically.** It is assembled under
///   `incidents_tmp/` and moved into `incidents/` by a single rename, the
///   same convention [NuiWriter] and [SessionRecorder] use, so a failure
///   leaves nothing half-written where a reviewer or a pull script would
///   find it.
///
/// Accepted residual: this writes to the shared `incidents_tmp/` staging
/// root without joining [NuiWriter]'s serial chain (that chain is private to
/// the writer). A concurrent `wipeAll`/retention sweep from another surface
/// could therefore delete a bundle mid-assembly. It cannot happen from the
/// one call site, which is a screen the operator is looking at while capture
/// is off, and a lost assembly fails the flag rather than corrupting
/// anything published.
class CycleFlagger {
  /// `decision.reason` this path writes. A live manual flag omits `decision`
  /// entirely, so this keeps "flagged while listening to the rolling buffer"
  /// and "flagged afterwards from a recording" apart in the bundle itself.
  static const String decisionReason = 'flagged_from_recording';

  /// `decision.reason` of a bundle created after the session by re-running
  /// detection on a recorded cycle. The bundle also carries
  /// `source_cycle`, like a flag made from a recording.
  static const String foundAfterSessionReason = 'found_after_session';

  final Future<Directory> Function() _supportDirResolver;
  final NuiWriter _writer;
  final Future<AppSettings> Function() _settingsLoader;

  /// [writer] is used for the retention pass only. This class writes its own
  /// bundle, because [NuiWriter.capture] encodes PCM and there is no PCM
  /// here, only a file to copy. Left at the default it shares the production
  /// resolver, and therefore the production serial chain, with every other
  /// writer in the app.
  CycleFlagger({
    Future<Directory> Function()? supportDirResolver,
    NuiWriter? writer,
    Future<AppSettings> Function()? settingsLoader,
  })  : _supportDirResolver =
            supportDirResolver ?? getApplicationSupportDirectory,
        _writer = writer ??
            (supportDirResolver == null
                ? NuiWriter()
                : NuiWriter(supportDirResolver: supportDirResolver)),
        _settingsLoader = settingsLoader ?? _defaultSettings;

  /// Best-effort settings read: `SettingsService.load` already answers
  /// defaults for a missing or corrupt file, so the catch only covers the
  /// platform-channel case. A retention cap that fell back to the default
  /// must never cost the operator the flag they just asked for.
  static Future<AppSettings> _defaultSettings() async {
    try {
      return await SettingsService().load();
    } catch (e) {
      debugPrint('CycleFlagger: settings unavailable, using defaults: $e');
      return const AppSettings();
    }
  }

  /// Flags [cycle] as an NUI and returns the bundle it wrote.
  ///
  /// [position] is where the operator was listening, measured from the start
  /// of the cycle's audio; null (never played, never scrubbed) means the
  /// cycle as a whole, whose instant is its window end. It is
  /// clamped into the window, so a stray position from a decoder reporting a
  /// duration longer than the judged window cannot push the point of time
  /// past the cycle.
  ///
  /// Order matters: the bundle is published first and the analysis event
  /// written second, so a failed write leaves no event pointing at a bundle
  /// that does not exist. A failure propagates to the caller, which reports
  /// it, rather than being swallowed the way the engine's
  /// capture-during-a-cycle path swallows its own.
  Future<CycleFlagResult> flag({
    required RecordedCycle cycle,
    required AnalysisStore store,
    Duration? position,
  }) async {
    final settings = await _settingsLoader();
    final offset = _clampOffset(position, cycle.windowLength);
    final pointOfTime = cycle.windowStart.add(offset);

    final result = await _writeBundle(
      cycle: cycle,
      pointOfTime: pointOfTime,
      offset: offset,
    );

    await store.addEvent(AnalysisEvent(
      tsMillis: pointOfTime.millisecondsSinceEpoch,
      difficulty: true,
      rmsDbfs: cycle.rmsDbfs,
      // The cycle record carries no SNR series: a cycle is not
      // an NUI bundle and never held one. Zeros are the honest filler for a
      // column the store requires, not a re-analysis of the audio.
      freqSummaryDb: List<double>.filled(8, 0),
      source: EventSource.user,
      nuiRef: result.bundleName,
    ));

    await _enforceRetention(
      store: store,
      cap: settings.nuiRetentionMaxBundles,
      keepBundle: result.bundleName,
    );

    return result;
  }

  /// Creates the NUI for a cycle whose review transcript the detector judged
  /// as trouble after the session. The bundle is an
  /// `autodetected` one named at the cycle's window end, which is what makes
  /// [CycleNuiLinker] answer "this cycle has an NUI" for it, holds the
  /// cycle's own audio byte for byte and the cycle's review transcript as its
  /// full transcript, and says `decision.reason: found_after_session`.
  ///
  /// The cycle's detector event row is updated to point at the bundle; when
  /// the cycle has no row a new one is added. Null (nothing written) when
  /// saving NUIs is off.
  Future<CycleFlagResult?> flagRedetected({
    required RecordedCycle cycle,
    required Classification classification,
    required String transcript,
    required AnalysisStore store,
  }) async {
    final settings = await _settingsLoader();
    if (!settings.nuiPersistenceEnabled) return null;
    final result = await _writeBundle(
      cycle: cycle,
      pointOfTime: cycle.windowEnd,
      offset: cycle.windowLength,
      found: classification,
      transcript: transcript,
    );
    final end = cycle.windowEnd.millisecondsSinceEpoch;
    final changed = await store.attachNuiToCycle(
        end - end % 1000, end - end % 1000 + 999, result.bundleName);
    if (changed == 0) {
      await store.addEvent(AnalysisEvent(
        tsMillis: end,
        difficulty: true,
        rmsDbfs: cycle.rmsDbfs,
        freqSummaryDb: List<double>.filled(8, 0),
        source: EventSource.detector,
        nuiRef: result.bundleName,
      ));
    }
    await _enforceRetention(
      store: store,
      cap: settings.nuiRetentionMaxBundles,
      keepBundle: result.bundleName,
    );
    return result;
  }

  /// The cycle a bundle was flagged from, from its `snapshot.json`, or null
  /// when the bundle names none (bundles from any other path, and older
  /// bundles without the link).
  ///
  /// Both names must be present and non-empty: half a link is not a link,
  /// and a malformed value reads as absent rather than throwing, the same
  /// tolerance `NuiReader` applies to a snapshot's other fields.
  static ({String session, String cycle})? sourceCycleOf(
      Map<String, Object?> snapshot) {
    final raw = snapshot['source_cycle'];
    if (raw is! Map) return null;
    final session = raw['session'];
    final cycle = raw['cycle'];
    if (session is! String || cycle is! String) return null;
    if (session.isEmpty || cycle.isEmpty) return null;
    return (session: session, cycle: cycle);
  }

  /// Clamps into `[0, windowLength]`. A zero-length window (an unreadable
  /// cycle snapshot, see [RecordedCycle.windowStart]) collapses every
  /// position onto the window's one instant, which is all that window says.
  static Duration _clampOffset(Duration? position, Duration windowLength) {
    if (position == null || position > windowLength) return windowLength;
    if (position < Duration.zero) return Duration.zero;
    return position;
  }

  Future<CycleFlagResult> _writeBundle({
    required RecordedCycle cycle,
    required DateTime pointOfTime,
    required Duration offset,
    Classification? found,
    String? transcript,
  }) async {
    final support = await _supportDirResolver();
    final nuisDir = Directory('${support.path}/${NuiWriter.nuisDirName}');
    final tmpRoot = Directory('${support.path}/${NuiWriter.tmpDirName}');
    await nuisDir.create(recursive: true);
    await tmpRoot.create(recursive: true);

    final bundleName = await _uniqueBundleName(nuisDir, pointOfTime,
        suffix: found == null ? 'manualflag' : 'autodetected');
    final tmpBundleDir = Directory('${tmpRoot.path}/$bundleName');

    try {
      await tmpBundleDir.create(recursive: true);

      final audioName = cycle.audioFormat == EncodeResult.formatWav
          ? 'audio.wav'
          : 'audio.m4a';
      await File(cycle.audioPath).copy('${tmpBundleDir.path}/$audioName');

      // A re-detected cycle carries its review transcript as the bundle's
      // full transcript, so the review pass never decodes the bundle again.
      final reviewFile =
          File('${cycle.ref.dirPath}/${RecordedCycle.reviewTranscriptName}');
      final turboFile =
          File('${cycle.ref.dirPath}/${RecordedCycle.turboTranscriptName}');
      final hasReview = await reviewFile.exists();
      final hasTurbo = await turboFile.exists();
      if (found != null && hasTurbo) {
        await turboFile
            .copy('${tmpBundleDir.path}/${NuiReader.turboTranscriptName}');
      }
      if (found != null && (hasReview || hasTurbo)) {
        await (hasReview ? reviewFile : turboFile)
            .copy('${tmpBundleDir.path}/transcript.txt');
      } else {
        await File('${tmpBundleDir.path}/transcript.txt')
            .writeAsString(_provisionalTranscript(cycle), flush: true);
      }

      await File('${tmpBundleDir.path}/snapshot.json').writeAsString(
        const JsonEncoder.withIndent('  ').convert(
          _snapshot(
            cycle: cycle,
            pointOfTime: pointOfTime,
            offset: offset,
            found: found,
            transcript: transcript,
          ),
        ),
        flush: true,
      );

      final finalDir = Directory('${nuisDir.path}/$bundleName');
      await tmpBundleDir.rename(finalDir.path);

      return CycleFlagResult(
        bundleName: bundleName,
        bundleDirPath: finalDir.path,
        pointOfTime: pointOfTime,
      );
    } catch (_) {
      if (await tmpBundleDir.exists()) {
        await tmpBundleDir.delete(recursive: true);
      }
      rethrow;
    }
  }

  /// The provisional per-cycle format: the shared header, then
  /// the cycle's live transcript as one line stamped with the window START,
  /// the true time of the audio, the same convention `NuiWriter` uses.
  ///
  /// Newlines inside the transcript collapse to spaces so the file keeps one
  /// line per cycle; an empty transcript (a gated cycle) writes the header
  /// alone, which is what the writer produces when no cycle line overlaps a
  /// bundle's span.
  static String _provisionalTranscript(RecordedCycle cycle) {
    final buffer = StringBuffer()..writeln(provisionalTranscriptHeader);
    final text = cycle.transcript.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isNotEmpty) {
      buffer.writeln('${cycle.windowStart.toUtc().toIso8601String()} $text');
    }
    return buffer.toString();
  }

  /// Schema 3, the same document [NuiWriter] writes, with the two things
  /// this path knows differently: the span describes the whole copied file
  /// and `decision` names the flag as one made from a recording.
  static Map<String, Object?> _snapshot({
    required RecordedCycle cycle,
    required DateTime pointOfTime,
    required Duration offset,
    Classification? found,
    String? transcript,
  }) {
    final lengthMs = cycle.windowLength.inMilliseconds;
    return <String, Object?>{
      'schema_version': NuiWriter.schemaVersion,
      'trigger': (found == null ? NuiTrigger.manualflag : NuiTrigger.autodetected)
          .dirSuffix,
      'point_of_time': pointOfTime.toUtc().toIso8601String(),
      if (cycle.rmsDbfs != null) 'rms_dbfs': cycle.rmsDbfs,
      // The cycle's transcript is its judged window.
      'severity': nuiSeverityOf(
              RuleClassifier().cueHitCount([transcript ?? cycle.transcript]),
              cycle.rmsDbfs)
          .name,
      'difficulty': true,
      'audio_format': cycle.audioFormat,
      // Nothing was read out of a ring buffer here, so nothing was clipped:
      // the bundle's audio IS the cycle's audio, start to end.
      'span': {
        'requested_offset_ms': 0,
        'requested_length_ms': lengthMs,
        'covered_offset_ms': 0,
        'covered_length_ms': lengthMs,
        'clamped': false,
      },
      // A point mark at the position the operator reached, the same shape a
      // live manual flag records.
      // A re-detected cycle marks the whole judged window, like a live
      // auto-detection does.
      'marked_window': {
        'start_ms': found == null ? offset.inMilliseconds : 0,
        'end_ms': offset.inMilliseconds,
      },
      'decision': found == null
          ? {'source': EventSource.user.label, 'reason': decisionReason}
          : {
              'source': found.source,
              'latency_ms': found.latencyMs,
              'evidence': found.evidence,
              'reason': foundAfterSessionReason,
            },
      // The recording this bundle was made from, by directory name. Additive
      // within schema 3, like `decision.reason` before it: no other path writes
      // it, and a bundle without it is simply one that came from somewhere
      // else. It is what lets the review surfaces show the cycles around an NUI
      // exactly, rather than guessing from the timestamp.
      'source_cycle': {
        'session': cycle.ref.sessionName,
        'cycle': cycle.ref.cycleName,
      },
      // A cycle record holds no per-band series. An empty list
      // reads back as "none recorded", never as a fabricated flat spectrum.
      'freq_summary_series_db': const <List<double>>[],
    };
  }

  /// `<stamp>-manualflag`, or `<stamp>-<n>-manualflag` on a same-second
  /// collision, with the trigger suffix always last, matching the name pattern
  /// `NuiWriter`/`NuiReader` both parse. Reimplemented here rather than
  /// reused because the writer's version is private to its own file; the
  /// pattern it produces is the contract, and the reader's tests pin it.
  Future<String> _uniqueBundleName(Directory nuisDir, DateTime pointOfTime,
      {String suffix = 'manualflag'}) async {
    final base = SessionRecorder.stamp(pointOfTime);
    var candidate = '$base-$suffix';
    var n = 2;
    while (await Directory('${nuisDir.path}/$candidate').exists()) {
      candidate = '$base-$n-$suffix';
      n++;
    }
    return candidate;
  }

  /// The ordinary retention pass, through the writer's public API, with the
  /// bundle just written excluded: it is named by its point of time, which
  /// lies in the past, so it sorts oldest the instant it lands and its own
  /// pass would otherwise delete it (the same trap the engine's manual-flag
  /// path documents). Pruned names have their store references nulled so no
  /// row points at a directory that is gone.
  ///
  /// A retention failure is logged, not thrown: the flag has already landed
  /// and is what the operator asked for.
  Future<void> _enforceRetention({
    required AnalysisStore store,
    required int cap,
    required String keepBundle,
  }) async {
    try {
      final pruned =
          await _writer.enforceRetention(cap: cap, keepBundle: keepBundle);
      for (final name in pruned) {
        await store.nullNuiRef(name);
      }
    } catch (e, s) {
      debugPrint('CycleFlagger: retention pass failed after $keepBundle: '
          '$e\n$s');
    }
  }
}

/// The NUI bundle that refers to a recorded cycle, for the one line the cycle
/// surface shows about it.
class CycleNuiLink {
  final String bundleName;
  final NuiTrigger trigger;

  /// True when this bundle was flagged FROM this recording (it carries a
  /// `source_cycle` naming the cycle), false when the cycle simply fired it
  /// live. The two read differently to an operator: one is their own mark,
  /// the other is the detector's.
  final bool fromRecording;

  const CycleNuiLink({
    required this.bundleName,
    required this.trigger,
    required this.fromRecording,
  });
}

/// Answers "did anything get recorded as an NUI for this cycle", the reverse
/// of the link [CycleFlagger] writes.
///
/// Two ways a bundle can belong to a cycle, and only these two:
///
/// * An AUTO-DETECTED bundle named at the cycle's window end. An auto
///   trigger's point of time is the classified snippet's end, which is the
///   judged window's end, so the stamps are equal by construction.
/// * A MANUAL FLAG whose snapshot names this cycle in `source_cycle`, which
///   only the flag-from-a-recording path writes.
///
/// A live manual flag that happens to fall inside the cycle's window is
/// deliberately NOT claimed: it was made against the rolling buffer while
/// capture ran, and saying "this recording was flagged" about it would put a
/// statement in the operator's mouth that they did not make.
class CycleNuiLinker {
  final NuiReader _reader;

  CycleNuiLinker({NuiReader? reader}) : _reader = reader ?? NuiReader();

  /// The bundle referring to [cycle], preferring the auto-detected one when
  /// both exist (that is the fact the operator is looking at the cycle to
  /// understand). Null when nothing refers to it.
  ///
  /// Only bundles whose own stamp falls inside the cycle's window are opened,
  /// so the snapshot reads are bounded by how many triggers landed in one
  /// 30 to 60 second window rather than by how many bundles the phone holds.
  Future<CycleNuiLink?> findFor(RecordedCycle cycle) async {
    final List<NuiSummary> bundles;
    try {
      bundles = await _reader.listNuis();
    } catch (e) {
      debugPrint('CycleNuiLinker: listing bundles failed: $e');
      return null;
    }

    CycleNuiLink? flagged;
    for (final bundle in bundles) {
      if (bundle.bundleName.length < SessionRecorder.stampLength) continue;
      final stamp =
          bundle.bundleName.substring(0, SessionRecorder.stampLength);
      if (bundle.trigger == NuiTrigger.autodetected) {
        if (stamp == cycle.ref.stamp) {
          return CycleNuiLink(
            bundleName: bundle.bundleName,
            trigger: bundle.trigger,
            fromRecording: false,
          );
        }
        continue;
      }
      if (flagged != null) continue;
      if (!_withinWindow(stamp, cycle)) continue;
      try {
        final detail = await _reader.readNui(bundle.bundleName);
        final source = CycleFlagger.sourceCycleOf(detail.snapshot);
        if (source == null) continue;
        if (source.session != cycle.ref.sessionName) continue;
        if (source.cycle != cycle.ref.cycleName) continue;
        flagged = CycleNuiLink(
          bundleName: bundle.bundleName,
          trigger: bundle.trigger,
          fromRecording: true,
        );
      } catch (e) {
        debugPrint('CycleNuiLinker: unreadable bundle ${bundle.bundleName}: '
            '$e');
      }
    }
    return flagged;
  }

  /// Whether a bundle stamped [stamp] could have been made from [cycle]:
  /// its instant lies inside the judged window, compared at the stamp's own
  /// second resolution.
  static bool _withinWindow(String stamp, RecordedCycle cycle) {
    final DateTime at;
    try {
      at = SessionRecorder.instantOf(stamp);
    } catch (_) {
      return false;
    }
    final start = DateTime.utc(
      cycle.windowStart.year,
      cycle.windowStart.month,
      cycle.windowStart.day,
      cycle.windowStart.hour,
      cycle.windowStart.minute,
      cycle.windowStart.second,
    );
    return !at.isBefore(start) && !at.isAfter(cycle.windowEnd);
  }
}
