import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../audio_capture/cfit_log.dart';
import '../audio_capture/processing_keeper.dart';
import '../stt/whisper_stt_engine.dart' show whisperThreads;
import 'cycle_redetector.dart';
import 'nui_reader.dart';
import 'nui_transcription_service.dart';
import 'pending_pass_store.dart';
import 'session_recorder.dart';

/// Leading UTC stamp of a bundle directory name, as `NuiWriter` writes it:
/// `yyyyMMddTHHmmssZ`, optionally followed by a same-second collision
/// counter, then the trigger suffix.
final RegExp _bundleStampPattern =
    RegExp(r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z');

/// The UTC instant [bundleName] is stamped with, or null when the name
/// carries no parseable stamp (a foreign directory; `NuiReader` already
/// filters those out, so this is a guard rather than a live case).
DateTime? _bundleStampOf(String bundleName) {
  final match = _bundleStampPattern.firstMatch(bundleName);
  if (match == null) return null;
  int part(int group) => int.parse(match.group(group)!);
  return DateTime.utc(part(1), part(2), part(3), part(4), part(5), part(6));
}

/// Progress of one [PendingReviewRunner.runPending] pass. Immutable so a listener always
/// reads a consistent snapshot: [total] and [done] never change under it.
///
/// [idle] is the value between passes and before the first one ever runs.
/// While [running] is true, [current] names the bundle the pass is on (the
/// one about to run, or the one that just finished, depending on which of
/// the two per-bundle updates a listener observes).
@immutable
class ReviewProgress {
  final bool running;
  final int total;
  final int done;
  final String? current;

  const ReviewProgress({
    required this.running,
    required this.total,
    required this.done,
    this.current,
  });

  static const idle =
      ReviewProgress(running: false, total: 0, done: 0, current: null);

  @override
  bool operator ==(Object other) =>
      other is ReviewProgress &&
      other.running == running &&
      other.total == total &&
      other.done == done &&
      other.current == current;

  @override
  int get hashCode => Object.hash(running, total, done, current);

  @override
  String toString() =>
      'ReviewProgress(running: $running, total: $total, done: $done, '
      'current: $current)';
}

/// Runs [NuiTranscriptionService.transcribeBundle] over every bundle still
/// carrying a provisional transcript, one at a time, in the background.
///
/// Callers decide WHEN to trigger a pass (the production wiring calls
/// [runPending] once a capture session ends, see `lib/main.dart`'s
/// `_ProductionScreenState._stop`); this class owns HOW a pass runs:
///
/// * Sequential, one bundle at a time, on whatever serial chain
///   [service] itself already shares with the live capture pipeline
///   This class does not touch the chain directly; it simply
///   never starts a second [NuiTranscriptionService.transcribeBundle] call
///   before the previous one returns.
/// * Single-flight: a second [runPending] call while a pass is
///   already running joins the same run instead of starting a parallel one,
///   by returning the SAME `Future` the first call is holding.
/// * Fail-soft: a bundle whose transcription throws is logged
///   and skipped; the pass continues with the next bundle. [runPending]
///   itself never throws.
/// * Newest first: bundles are processed in the order
///   [NuiReader.listNuis] already returns them, which is newest first, so
///   the most recent (and most likely still-relevant) NUI gets a readable
///   transcript before older ones.
/// * Bounded by the caller: [runPending]'s `since` keeps only bundles stamped at or after a
///   given instant. The production shell passes the instant capture
///   started, so a pass covers the session that just ended rather than the
///   whole store. An unbounded pass can queue every provisional bundle on
///   the one serial STT chain, and a request to open the newest bundle
///   then waits behind all of them.
class PendingReviewRunner {
  final NuiReader _reader;
  final NuiTranscriptionService _service;
  final Future<bool> Function() _canRun;
  final void Function(String)? _log;
  final Future<List<RecordedCycleRef>> Function() _cycleLister;
  final Future<RecordedCycle> Function(RecordedCycleRef) _cycleReader;
  final CycleRedetector? _redetector;

  /// Sink of the `cfit: after-stop ...` lines (device log); injectable so a
  /// test can read them. Defaults to [cfitLog].
  final void Function(String) _cfit;

  /// Why cycles were left out of the current pass, by class, for the start
  /// line: fired live, gated, no stored audio, too little speech.
  int _skipFired = 0, _skipGated = 0, _skipNoAudio = 0, _skipShortSpeech = 0;

  /// Holds a foreground service for the length of a pass that has work, so
  /// the process stays on the big cores with the screen off. The lease ends
  /// when the pass finishes, yields or fails.
  final ProcessingKeeper? _keeper;

  /// Called at the end of a pass that ran to completion with the cycles that
  /// are final (every cycle of the session except those whose step failed),
  /// so the owner can delete their audio. Also the place for an age sweep.
  /// Never called for a pass that yielded or never started, so a cycle still
  /// queued for the pass is never offered. Errors are logged.
  final Future<void> Function(List<RecordedCycleRef> finished)? _cycleCleanup;

  /// Whether live capture is running right now. The pass checks it before
  /// every step and yields when it is true: live capture has priority.
  /// Set by the shell, which owns the engine; defaults to never capturing.
  bool Function() captureActive = () => false;

  /// Whisper threads of every after-stop transcription: as many as the live
  /// path. The vendor's background CPU watchdog kills a long pass even at 2
  /// threads with a 50 percent duty pause, so the pass runs at full speed
  /// and relies on resuming after a kill instead (pending_pass.json, reused
  /// transcripts).
  static final int afterStopThreads = whisperThreads;

  /// Most re-detection candidates a pass decodes with Turbo (about 5 min
  /// per cycle with the screen off). A pass with more candidates uses the
  /// review model for all of them, so a long session still finishes in a
  /// few hours; "Transcribe with Turbo" stays available per cycle.
  static const int turboMaxCycles = 12;

  /// Where the bound of an unfinished pass lives, null for none (tests).
  final PendingPassStore? _pendingStore;

  /// Set by [resumePending]: the pass runs in a process that inherited a
  /// processing service from the one that was killed, and adopts it.
  bool _adoptService = false;

  /// Earliest bound of a pass that yielded to capture, so the next pass
  /// also covers the sessions the yielded one left unfinished.
  DateTime? _resumeSince;

  /// Progress of the current (or most recent) pass. [ReviewProgress.idle]
  /// when no pass has ever run, or none is running right now.
  final ValueNotifier<ReviewProgress> progress =
      ValueNotifier<ReviewProgress>(ReviewProgress.idle);

  Future<void>? _inFlight;

  /// [canRun] is a predicate checked once at the start of every pass. Omitted
  /// (the default) always allows a pass. [log] receives one line per
  /// skipped bundle and per pass-level skip; omitted, those are silent.
  ///
  /// [cycleLister] lists the stored test-session cycles: a bounded pass also
  /// transcribes, with the review model, each cycle of the session whose live
  /// transcript was rejected as unreliable and that has no review transcript
  /// yet. [cycleReader] reads one listed cycle. Omitted, no cycle is listed and
  /// a pass covers bundles only.
  ///
  /// [redetector], when given, widens a bounded pass from the unreliable
  /// cycles to every recorded cycle of the session that holds speech and has
  /// stored audio: each is transcribed with the Turbo model when it is
  /// already on the device (the review model otherwise; a download is never
  /// started here) and judged again by the live detection, and a cycle found
  /// to be trouble becomes an NUI.
  PendingReviewRunner({
    required NuiReader reader,
    required NuiTranscriptionService service,
    Future<bool> Function()? canRun,
    void Function(String)? log,
    Future<List<RecordedCycleRef>> Function()? cycleLister,
    Future<RecordedCycle> Function(RecordedCycleRef)? cycleReader,
    CycleRedetector? redetector,
    Future<void> Function(List<RecordedCycleRef> finished)? cycleCleanup,
    ProcessingKeeper? keeper,
    void Function(String)? cfit,
    PendingPassStore? pendingStore,
  })  : _keeper = keeper,
        _pendingStore = pendingStore,
        _cfit = cfit ?? cfitLog,
        _redetector = redetector,
        _cycleCleanup = cycleCleanup,
        _reader = reader,
        _service = service,
        _canRun = canRun ?? (() async => true),
        _log = log,
        _cycleLister = cycleLister ?? (() async => const <RecordedCycleRef>[]),
        _cycleReader = cycleReader ?? RecordedCycle.read;

  bool get isRunning => progress.value.running;

  /// Starts a pass, or joins the one already running. The returned future
  /// completes when the pass this call joined finishes; it never throws
  /// (every per-bundle failure is caught and logged, and a `canRun` skip is
  /// not an error).
  ///
  /// [since] bounds the pass to bundles stamped at or after that instant
  /// so a bundle named earlier than the session is left for the
  /// on-open path, which is where a bundle nobody asked about belongs. Null
  /// covers every provisional bundle in the store, which is what a manual
  /// "transcribe everything" caller and this class's own tests want.
  ///
  /// A pass already in flight is JOINED, so the joining call's [since] does
  /// not widen or narrow it. That is the single-flight rule this class has
  /// always had, and the shell triggers exactly one pass per stop.
  Future<void> runPending({DateTime? since}) {
    final existing = _inFlight;
    if (existing != null) return existing;
    // A pass that yielded to capture left older work behind: widen this one
    // to cover it.
    final resume = _resumeSince;
    _resumeSince = null;
    if (since != null && resume != null && resume.isBefore(since)) {
      since = resume;
    }
    final future = _runOnePass(since);
    _inFlight = future;
    future.whenComplete(() => _inFlight = null);
    return future;
  }

  /// App start: finishes a pass an earlier process left unfinished (killed
  /// by the OS, say) and returns whether one was resumed. When none is
  /// pending and no capture runs, a foreground service left running by the
  /// killed process (it has no work behind it) is stopped. The cycles the
  /// earlier pass finished keep their review transcripts, so the resumed pass
  /// reuses them.
  Future<bool> resumePending() async {
    final since = await _pendingStore?.read();
    if (since != null) {
      _adoptService = true;
      unawaited(runPending(since: since));
      return true;
    }
    if (!captureActive()) {
      final stopped = await _keeper?.stopOrphan() ?? false;
      if (stopped) _cfit('after-stop orphan service stopped');
    }
    return false;
  }

  Future<void> _runOnePass(DateTime? since) async {
    if (since != null) await _pendingStore?.mark(since);
    if (captureActive()) {
      _yielded(since);
      return;
    }
    if (!await _canRun()) {
      _log?.call('pending review pass skipped: canRun() returned false');
      return;
    }

    _sessionRefs = const [];
    _skipFired = _skipGated = _skipNoAudio = _skipShortSpeech = 0;
    final pending = <String>[];
    List<NuiSummary> summaries;
    try {
      summaries = await _reader.listNuis();
    } catch (e) {
      _log?.call('pending review pass: could not list bundles: $e');
      return;
    }
    // A bundle stamp has one-second resolution, so the bound is compared at
    // that resolution: a bundle written in the same second capture started
    // in belongs to the session, and truncating `since` keeps it.
    final DateTime? floor;
    if (since == null) {
      floor = null;
    } else {
      final utc = since.toUtc();
      floor = DateTime.utc(
          utc.year, utc.month, utc.day, utc.hour, utc.minute, utc.second);
    }

    for (final summary in summaries) {
      if (floor != null) {
        final stamp = _bundleStampOf(summary.bundleName);
        // An unstampable name cannot prove it belongs to the session, so a
        // bounded pass leaves it alone rather than decoding it on every
        // stop forever. Filtering on the NAME also means an out-of-session
        // bundle is never even read from disk.
        if (stamp == null || stamp.isBefore(floor)) continue;
      }
      try {
        final detail = await _reader.readNui(summary.bundleName);
        if (detail.transcriptIsProvisional) pending.add(summary.bundleName);
      } catch (e) {
        _log?.call(
            'pending review pass: could not read "${summary.bundleName}", '
            'skipping it: $e');
      }
    }

    final redetect = _redetector != null && floor != null;
    final cycles = floor == null
        ? const <RecordedCycle>[]
        : redetect
            ? await _sessionCycles(floor)
            : await _unreliable(floor);
    var turbo = false;
    if (redetect && cycles.isNotEmpty) {
      try {
        turbo = await _service.isTurboModelStaged();
      } catch (e) {
        _log?.call('pending review pass: turbo check failed, using the '
            'review model: $e');
      }
      if (turbo && cycles.length > turboMaxCycles) turbo = false;
    }

    final total = pending.length + cycles.length;
    _cfit('after-stop start bundles=${pending.length} '
        '${redetect ? 'cycles=${_sessionRefs.length} '
            'redetect_candidates=${cycles.length}' : 'unreliable_cycles=${cycles.length}'} '
        'skipped_fired=$_skipFired skipped_gated=$_skipGated '
        'skipped_no_audio=$_skipNoAudio '
        'skipped_short_speech=$_skipShortSpeech');
    if (total == 0) {
      await _finish(floor, const {});
      return;
    }

    final kinds = <String, String>{
      for (final n in pending) n: 'bundle',
      for (final c in cycles)
        c.ref.cycleName: redetect ? 'redetect' : 'unreliable',
    };
    var done = 0;
    var yielded = false;
    final failed = <String>{};
    Future<void> step(String name, Future<Object?> Function() work) async {
      if (yielded) return;
      if (captureActive()) {
        yielded = true;
        return;
      }
      progress.value = ReviewProgress(
          running: true, total: total, done: done, current: name);
      unawaited(_keeper?.updateText(_keeperText(done, total)));
      try {
        await work();
      } catch (e) {
        _cfit('after-stop step=${kinds[name] ?? 'step'} failed');
        _log?.call('pending review pass: "$name" failed, skipping it: $e');
        failed.add(name);
      }
      done++;
      progress.value = ReviewProgress(
          running: true, total: total, done: done, current: name);
    }

    await _keeper?.acquire(_keeperText(0, total), adoptRunning: _adoptService);
    _adoptService = false;
    try {
      for (final name in pending) {
        await step(name, () async {
          final watch = Stopwatch()..start();
          await _service.transcribeBundle(name,
              threads: afterStopThreads);
          _cfit('after-stop kind=bundle model=review '
              'transcribe_ms=${watch.elapsedMilliseconds} detected=n/a');
          return null;
        });
      }
      for (final cycle in cycles) {
        await step(
          cycle.ref.cycleName,
          redetect
              ? () => _redetectCycle(cycle, turbo: turbo)
              : () async {
                  final watch = Stopwatch()..start();
                  await _service.transcribeCycle(
                    cycleDirPath: cycle.ref.dirPath,
                    audioPath: cycle.audioPath,
                    audioFormat: cycle.audioFormat,
                    threads: afterStopThreads,
                  );
                  _cfit('after-stop kind=unreliable model=review '
                      'transcribe_ms=${watch.elapsedMilliseconds} '
                      'detected=n/a');
                  return null;
                },
        );
      }
    } finally {
      await _keeper?.release();
    }
    progress.value = ReviewProgress.idle;
    if (yielded) {
      _yielded(since);
    } else {
      await _finish(floor, failed);
    }
  }

  /// Notification text of the processing service, e.g. "Checking the
  /// recording (3 of 12)": the step being worked on.
  static String _keeperText(int done, int total) =>
      'Checking the recording (${done + 1 > total ? total : done + 1} of $total)';

  /// Hands the session's final cycles to the cleanup hook. A cycle whose step
  /// failed stays (it is deleted by the age sweep at the latest).
  Future<void> _finish(DateTime? floor, Set<String> failed) async {
    if (floor != null) await _pendingStore?.clear();
    final cleanup = _cycleCleanup;
    if (cleanup == null) return;
    try {
      final refs = floor == null ? const <RecordedCycleRef>[] : _sessionRefs;
      await cleanup([
        for (final r in refs)
          if (!failed.contains(r.cycleName)) r,
      ]);
    } catch (e) {
      _log?.call('pending review pass: cleanup failed: $e');
    }
  }

  /// Notes that a pass stopped for live capture, so the next pass after a
  /// stop covers its work too.
  void _yielded(DateTime? since) {
    _log?.call('pending review pass yielded to live capture');
    final earlier = _resumeSince;
    if (since == null) {
      _resumeSince = null;
    } else if (earlier == null || since.isBefore(earlier)) {
      _resumeSince = since;
    }
  }

  /// One cycle of a re-detecting pass: transcribe (Turbo when staged, else
  /// the review model; a Turbo transcript already there is reused, and a
  /// review one too unless Turbo is staged), then judge it again.
  Future<void> _redetectCycle(RecordedCycle cycle,
      {required bool turbo}) async {
    final watch = Stopwatch()..start();
    // The Turbo transcript, when there is one, is the one to judge; a review
    // transcript is reused unless a staged Turbo should make its own.
    final existing =
        cycle.turboTranscript ?? (turbo ? null : cycle.reviewTranscript);
    final reused = existing != null;
    final body = existing ??
        (turbo
            ? await _service.transcribeCycleWithTurbo(
                cycleDirPath: cycle.ref.dirPath,
                audioPath: cycle.audioPath,
                audioFormat: cycle.audioFormat,
                threads: afterStopThreads,
              )
            : await _service.transcribeCycle(
                cycleDirPath: cycle.ref.dirPath,
                audioPath: cycle.audioPath,
                audioFormat: cycle.audioFormat,
                threads: afterStopThreads,
              ));
    final transcribedMs = watch.elapsedMilliseconds;
    final bundle = await _redetector!.redetect(cycle, body);
    _cfit('after-stop kind=redetect '
        'model=${turbo ? 'turbo' : 'review'} '
        '${reused ? 'transcript=reused' : 'transcribe_ms=$transcribedMs'} '
        'total_ms=${watch.elapsedMilliseconds} '
        'detected=${bundle != null ? 'yes' : 'no'}');
  }

  /// The cycles of the session being passed over, listed by name.
  List<RecordedCycleRef> _sessionRefs = const [];

  /// Every cycle of the session (window end at or after [floor]) that holds
  /// speech, has stored audio and did not fire live, newest first.
  Future<List<RecordedCycle>> _sessionCycles(DateTime floor) async {
    List<RecordedCycleRef> refs;
    try {
      refs = await _cycleLister();
    } catch (e) {
      _log?.call('pending review pass: could not list cycles: $e');
      return const [];
    }
    _sessionRefs = [
      for (final ref in refs)
        if (!ref.windowEndFromName.isBefore(floor)) ref,
    ];
    final candidates = <RecordedCycleRef>[];
    for (final ref in refs) {
      if (ref.windowEndFromName.isBefore(floor)) continue;
      if (ref.outcome == SessionRecorder.outcomeFired) {
        _skipFired++;
      } else if (ref.outcome == SessionRecorder.outcomeSpeechGated) {
        _skipGated++;
      } else {
        candidates.add(ref);
      }
    }
    candidates.sort((a, b) => b.cycleName.compareTo(a.cycleName));
    final cycles = <RecordedCycle>[];
    for (final ref in candidates) {
      try {
        final cycle = await _cycleReader(ref);
        if (!CycleRedetector.isCandidate(cycle)) {
          _skipShortSpeech++;
          continue;
        }
        if (!await File(cycle.audioPath).exists()) {
          _skipNoAudio++;
          continue;
        }
        cycles.add(cycle);
      } catch (e) {
        // Not final: kept for a later pass, deleted by the age sweep.
        _sessionRefs = [
          for (final r in _sessionRefs)
            if (r.cycleName != ref.cycleName) r,
        ];
        _log?.call('pending review pass: could not read cycle '
            '"${ref.cycleName}", skipping it: $e');
      }
    }
    return cycles;
  }

  /// Cycles of the session (window end at or after [floor]) whose live
  /// transcript was rejected as unreliable and that have no review
  /// transcript yet, newest first. Fail-soft: a cycle that cannot be read
  /// is logged and left out. Only bounded passes look at cycles; an
  /// unbounded pass would queue every stored one.
  Future<List<RecordedCycle>> _unreliable(DateTime floor) async {
    List<RecordedCycleRef> refs;
    try {
      refs = await _cycleLister();
    } catch (e) {
      _log?.call('pending review pass: could not list cycles: $e');
      return const [];
    }
    final candidates = [
      for (final ref in refs)
        if (ref.outcome == SessionRecorder.outcomeTranscriptUnreliable &&
            !ref.windowEndFromName.isBefore(floor))
          ref,
    ]..sort((a, b) => b.cycleName.compareTo(a.cycleName));
    final cycles = <RecordedCycle>[];
    for (final ref in candidates) {
      try {
        final cycle = await _cycleReader(ref);
        if (cycle.reviewTranscript == null && cycle.turboTranscript == null) {
          cycles.add(cycle);
        }
      } catch (e) {
        _log?.call('pending review pass: could not read cycle '
            '"${ref.cycleName}", skipping it: $e');
      }
    }
    return cycles;
  }

  void dispose() {
    progress.dispose();
  }
}
