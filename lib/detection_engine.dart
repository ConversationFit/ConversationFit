import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'features/analysis/analysis_service.dart';
import 'features/audio_capture/audio_buffer.dart';
import 'features/audio_capture/cfit_log.dart';
import 'features/audio_capture/test_audio_source.dart';
import 'features/audio_capture/capture_service.dart';
import 'features/audio_capture/mic_permission.dart';
import 'features/audio_capture/mic_recorder.dart';
import 'features/audio_capture/processing_keeper.dart';
import 'features/audio_capture/ring_buffer.dart';
import 'features/battery/battery_reader.dart';
import 'features/comprehension/comprehension_classifier.dart';
import 'features/comprehension/comprehension_dispatcher.dart';
import 'features/comprehension/gemma_classifier.dart';
import 'features/comprehension/llm_model_config.dart';
import 'features/comprehension/llm_model_store.dart';
import 'features/comprehension/transcript_reliability.dart';
import 'features/nuis/nui_severity.dart';
import 'features/nuis/nui_writer.dart';
import 'features/nuis/session_recorder.dart';
import 'features/nuis/snr_log.dart';
import 'features/nuis/transcript_log.dart';
import 'features/learning/difficulty_trainer.dart';
import 'features/settings/app_settings.dart';
import 'features/settings/feature_flags.dart';
import 'features/storage/analysis_store.dart';
import 'features/stt/speech_region_detector.dart';
import 'features/stt/stt_config.dart';
import 'features/stt/stt_engine.dart';
import 'features/audio_capture/mic_route.dart';
import 'features/audio_capture/mic_router.dart';
import 'features/stt/stt_inbox.dart';
import 'features/stt/stt_model_store.dart';
import 'features/stt/stt_serial.dart';
import 'features/stt/wav_writer.dart';
import 'features/stt/whisper_stt_engine.dart';
import 'pipeline.dart';

/// Outcome of [DetectionEngine.start].
sealed class StartOutcome {
  const StartOutcome();
}

class StartedOk extends StartOutcome {
  const StartedOk();
}

class StartedPermissionDenied extends StartOutcome {
  final MicPermissionStatus status;
  const StartedPermissionDenied(this.status);
}

class StartedFailed extends StartOutcome {
  final Object error;
  final StackTrace stackTrace;
  const StartedFailed(this.error, this.stackTrace);
}

/// Why a capture session ended.
///
/// Before this existed the master switch read `isRunning` and nothing else,
/// which is enough while only the operator can stop a session: they already
/// know why the switch is off. A session that ends by itself and flips the
/// switch with no explanation reads as a bug.
///
/// Three members, and the battery is not one of them: nothing about the power
/// state may end a session.
enum EngineStopReason {
  /// [DetectionEngine.stop] was called from outside: the master switch.
  operator,

  /// Teardown after an unrecoverable capture error, today the mic stream that
  /// could not be restarted.
  error,

  /// A speech or text model could not be staged or loaded after recording had
  /// already started. The error is
  /// on [DetectionEngine.modelError].
  modelUnavailable,
}

/// The step [DetectionEngine] is on while it prepares the models, so the
/// capture surface can name it instead of showing a bare spinner through a
/// first-run download. The models prepare in the background of a running
/// session, so a step is published with `running: true`.
enum StartStep {
  /// Staging the speech model when it is already on disk.
  speechModel,

  /// Downloading the speech model (first start, or a newly picked one).
  speechDownload,

  /// Staging the text model and loading it into the on-device runtime.
  textModel,

  /// Downloading the text model (first start only).
  textDownload,
}

/// What the engine is doing and, when it is not running, why it stopped.
///
/// Published through [DetectionEngine.status], a [ValueNotifier] rather than
/// a stream: the UI wants the current value on every rebuild as
/// much as it wants the change, and the interesting moment is exactly the one
/// nobody is polling.
@immutable
class EngineStatus {
  /// Mirrors [DetectionEngine.isRunning], which stays the authority on
  /// whether cycles run. This is the readable copy, carried alongside the
  /// reason so a listener gets both in one consistent snapshot.
  final bool running;

  /// Why the session ended, or null while it is running and before the first
  /// session of the process.
  final EngineStopReason? stopReason;

  /// The last battery level a cycle read, 0 to 100, or null when there is
  /// none: no reader wired, or the platform had nothing to give. Carried so the capture
  /// surface can warn with the real number; nothing in the engine reads it.
  final int? batteryLevel;

  /// Whether the device was charging at that same reading. Null exactly when
  /// [batteryLevel] is null, so a surface can tell "not charging" apart from
  /// "no reading at all".
  final bool? charging;

  /// Audio this session could not judge, accumulated across the session. Grows where
  /// more time passed than [DetectionEngine.maxJudgedWindow] allows a single
  /// cycle to cover, which is a suspended flag review or a stall. Session
  /// scoped and not persisted: it answers "how much did this session cover"
  /// while the session is in front of you.
  final Duration coverageGapTotal;

  /// True while [DetectionEngine.stop] runs its final phase: the cycle in
  /// flight finishing and the audio since the last judged window being judged.
  /// [running] stays true for that
  /// stretch; the not-running status that ends the stop clears this. Carried
  /// so a surface can show that stop is finishing work rather than hanging.
  final bool finishing;

  /// The step [DetectionEngine.start] is on, or null outside start.
  final StartStep? startStep;

  /// Whole megabytes received by the download [startStep] names, and the
  /// download's size in megabytes when known; null outside a download.
  /// Megabytes, not a percentage: on a slow link one percent of a 2.6 GB
  /// model takes minutes, and a number that does not move reads as a hang.
  final int? downloadedMb;
  final int? downloadTotalMb;

  const EngineStatus({
    required this.running,
    this.stopReason,
    this.batteryLevel,
    this.charging,
    this.coverageGapTotal = Duration.zero,
    this.finishing = false,
    this.startStep,
    this.downloadedMb,
    this.downloadTotalMb,
  });

  /// Before the first start of the process: not running, and nothing to
  /// explain.
  static const idle = EngineStatus(running: false);

  EngineStatus copyWith({
    bool? running,
    EngineStopReason? stopReason,
    int? batteryLevel,
    bool? charging,
    Duration? coverageGapTotal,
    bool? finishing,
  }) =>
      EngineStatus(
        running: running ?? this.running,
        stopReason: stopReason ?? this.stopReason,
        batteryLevel: batteryLevel ?? this.batteryLevel,
        charging: charging ?? this.charging,
        coverageGapTotal: coverageGapTotal ?? this.coverageGapTotal,
        finishing: finishing ?? this.finishing,
        startStep: startStep,
        downloadedMb: downloadedMb,
        downloadTotalMb: downloadTotalMb,
      );

  @override
  bool operator ==(Object other) =>
      other is EngineStatus &&
      other.running == running &&
      other.stopReason == stopReason &&
      other.batteryLevel == batteryLevel &&
      other.charging == charging &&
      other.coverageGapTotal == coverageGapTotal &&
      other.finishing == finishing &&
      other.startStep == startStep &&
      other.downloadedMb == downloadedMb &&
      other.downloadTotalMb == downloadTotalMb;

  @override
  int get hashCode =>
      Object.hash(running, stopReason, batteryLevel, charging,
          coverageGapTotal, finishing, startStep, downloadedMb, downloadTotalMb);

  @override
  String toString() => 'EngineStatus(running: $running, '
      'stopReason: $stopReason, batteryLevel: $batteryLevel, '
      'charging: $charging, coverageGapTotal: $coverageGapTotal, '
      'finishing: $finishing, startStep: $startStep, '
      'downloaded: $downloadedMb of $downloadTotalMb MB)';
}

/// How a mic stream died, for the log line [DetectionEngine] writes when it
/// notices. The two modes have different
/// triggers, and only one is visible to the stream's own state events.
enum _MicFailureMode {
  /// The recording source reports it is no longer recording, because the
  /// stream errored or closed.
  flagDead('flag-dead'),

  /// The source still reports recording and no stream event ever fired, but no
  /// PCM has arrived for longer than [DetectionEngine.maxSilentStreamGap].
  dataStale('data-stale');

  const _MicFailureMode(this.label);

  final String label;
}

/// Top-level lifecycle for the production detection pipeline. Owns the
/// foreground service, mic permission, recorder, STT engine, and
/// classifier dispatcher; wires every piece so callers only need
/// [start], [stop], [runOnce], and [dispose].
///
/// Spec coverage:
/// * audio-capture Req 1–3 (RAM buffer + permission gate + foreground
///   service)
/// * speech-to-text Req 1–3 (on-device transcription, model staging,
///   snippet windowing)
/// * comprehension-detection Req 1–3 (LLM + rule fallback + result
///   shape)
/// * relax-stt-no-disk-invariant §3.2 (clearStaleInbox at start + stop)
class DetectionEngine {
  final MicPermission _permission;
  final CaptureService _capture;

  /// Holds the foreground service across stop: when given, [stop] takes a
  /// processing lease in place of ending capture's service, so the final
  /// cycle and the after-stop pass run under a foreground service with no gap
  /// (a gap sent the process to the background cpuset and the OS froze it).
  /// Null (tests, the raw constructor) stops the service as before.
  final ProcessingKeeper? _keeper;
  bool _leaseHeld = false;
  final SttInbox _sttInbox;
  final RecordingSource _recorder;
  final WhisperSttEngine _stt;

  /// Chooses and routes the microphone, or null
  /// for the platform default with no microphone recorded. The production
  /// factory wires [MicRouter.shared], the router the Record tab shows.
  final MicRouter? _micRouter;

  /// The microphone this session records from, kept after stop so the
  /// final cycle and a late bundle still name it.
  MicChoice? _micInUse;

  /// Serialises recorder input switches.
  Future<void> _micSwitch = Future<void>.value();

  /// The SLM classifier, or null when `FeatureFlags.slmClassification` gated
  /// it off at the production wiring seam. Null means the model is never constructed, staged, or warmed
  /// (no download, no GPU/RAM footprint) and the dispatcher was built with
  /// `llmClassify: null`, the same null seam one layer on, so its existing
  /// rule fallback classifies every cycle, recorded as `reason: llm_disabled`.
  /// Every use here is null-aware; nothing else changes.
  final GemmaClassifier? _gemma;

  final ComprehensionDispatcher _dispatcher;

  /// Battery percentage under which the capture surface warns, while the
  /// device is not charging. A constant rather than a setting: the number only
  /// decides whether a sentence is on screen, which does not warrant a
  /// configuration knob. Strictly under, so exactly 10 percent says nothing.
  static const int lowBatteryWarningPercent = 10;

  /// Reads the device's power state once per cycle, or null when no reader is
  /// wired. Null and
  /// a reader that answers null are the same thing to every caller: no
  /// reading, so [EngineStatus.batteryLevel] stays null and capture is
  /// unaffected either way. The raw constructor's default is null; the
  /// production factories wire [MethodChannelBatteryReader].
  final BatteryReader? _battery;

  /// Records judged cycles for the after-stop pass, or null when nothing is
  /// wired. The test-session setting decides whether recordings are retained.
  /// Writes are fire-and-forget onto the recorder's own serial queue, so this
  /// can never add latency to a cycle or throw into one.
  final SessionRecorder? _sessionRecorder;

  /// Whether this session retains cycle recordings, from
  /// `settings.testSessionRecordingEnabled`.
  final bool testSessionRecordingEnabled;

  /// What the engine is doing and, when it stopped, why. Written
  /// only by [start] and [stop], which are the two places `_running` changes.
  final ValueNotifier<EngineStatus> status =
      ValueNotifier<EngineStatus>(EngineStatus.idle);

  /// Live-path speech gate detector: [runOnce] runs it over each cycle's snippet before STT and
  /// skips transcription + classification when the window holds less than
  /// [minSpeechForClassify] of detected speech. Null disables the gate — the
  /// raw constructor's default, so every existing test stays byte-identical;
  /// the production factories wire [SileroSpeechRegionDetector]. Mirrors the
  /// review path's detector seam (`NuiTranscriptionService._detector`).
  /// A detector failure fails OPEN: the cycle proceeds ungated so
  /// detection never dies with the gate.
  final SpeechRegionDetector? _speechDetector;

  /// The STT serial chain the speech gate's WAV handoff runs on.
  /// MUST be the same instance [_sttInbox] and [_stt] hold: the gate stages
  /// into the same single `stt_inbox/audio.wav` slot whisper reads, so its
  /// stage → detect → clear sequence has to queue behind (and ahead of) every
  /// transcription rather than race one. Production defaults everywhere to
  /// [SttSerialChain.shared], which is what all three get when
  /// [DetectionEngine.production] builds them; tests inject one fresh chain
  /// into all three (see [SttSerialChain]'s doc on the FakeAsync hazard).
  final SttSerialChain _sttChain;

  /// Optional analysis stage; null disables analysis.
  final AnalysisService? _analysis;

  /// Whether [dispose] may close [_analysis]. False for injected services
  /// (the injector owns the store — sqflite shares one native handle per
  /// db path, so closing an injected service affects every other holder).
  final bool _ownsAnalysis;

  /// Settings snapshot this engine was built from. Captured
  /// once at construction and never re-read afterwards — a settings
  /// change while this engine is running has no effect on it; the caller
  /// (main.dart's production screen) must construct a fresh
  /// [DetectionEngine] on the next capture start to pick up the change.
  final AppSettings settings;

  /// Auto-trigger NUI capture seam: writes a
  /// bundle from [runOnce] when a cycle classifies difficult and
  /// `settings.nuiPersistenceEnabled`. Defaults to a real
  /// [NuiWriter]; tests inject a fake/spy.
  final NuiWriter _nuiWriter;

  /// Difficulty fine-tune seam: [stop] fires this
  /// after capture teardown when an [AnalysisService] with a model store is
  /// wired, so the accumulated events fine-tune the model at a natural quiet
  /// moment. Defaults to [DifficultyTrainer.train]; tests inject a spy/thrower
  /// to assert the stop-hook fires exactly once and that a training failure
  /// never breaks [stop].
  final DifficultyTrainerHook _trainDifficulty;

  /// `FeatureFlags.autoNuiCapture` as of construction. False makes [runOnce] skip
  /// [_captureNui] entirely: a difficult cycle still persists its event,
  /// it just gets no auto bundle. Manual flagging ([beginFlagReview] /
  /// [_captureManualFlag]) is untouched, as is the user-facing
  /// `settings.nuiPersistenceEnabled`. A defaulted param rather than a
  /// direct const read so tests can exercise both states.
  final bool _autoNuiCapture;

  /// `FeatureFlags.difficultyFineTune` as of construction.
  /// Per-step wait ceiling for [stop]'s teardown, see
  /// [defaultTeardownStepTimeout]. Injectable so tests can use a short one.
  final Duration _teardownStepTimeout;

  /// Ceiling on [stop]'s final phase as a whole, see
  /// [defaultFinalPhaseTimeout]. Injectable so tests can use a short one.
  final Duration _finalPhaseTimeout;

  /// False makes [stop] skip [_fineTuneOnStop]; teardown is otherwise
  /// identical and the persisted checkpoint is left untouched.
  final bool _difficultyFineTune;

  /// Clock seam so tests can pin the timestamp a cycle's transcript/SNR
  /// log entries and NUI bundle are recorded against.
  final DateTime Function() _now;

  /// Per-cycle transcript history covering the same window an NUI
  /// bundle's retrospect span can reach — the engine appends
  /// one line per successful [runOnce] cycle; [NuiWriter] reads the
  /// lines covering a trigger's span at capture time.
  final TranscriptLog _transcriptLog;

  /// Per-cycle 8-band SNR-series history, sized identically to
  /// [_transcriptLog] — same role, for `snapshot.json`'s SNR series.
  final SnrLog _snrLog;

  /// The most recently completed [runOnce] cycle's analysis outcome (task
  /// 6.1). A manual flag doesn't itself run a fresh snippet/analysis
  /// cycle, so [_captureManualFlag] backfills its event's RMS level and
  /// SNR series from here rather than re-analysing. Null until the first
  /// cycle with the analysis seam wired completes.
  AnalysisOutcome? _lastOutcome;

  /// Cadence for automatic [runOnce] cycles after [start]. Null schedules no
  /// timer; production defaults to `settings.cycleIntervalSeconds` (30 s).
  /// A tick missed during a cycle triggers a catch-up cycle. Catch-up is
  /// bounded by [maxJudgedWindow] and available buffered audio; unjudged
  /// audio is accounted for in [coverageGapTotal].
  final Duration? cycleInterval;

  /// The running [Timer.periodic] driving automatic cycles, or null when
  /// [cycleInterval] is null or the engine isn't started.
  Timer? _cycleTimer;

  /// Reentrancy guard for the periodic timer callback: true while a
  /// tick-triggered [runOnce] is still in flight, so a cycle slower than
  /// [cycleInterval] doesn't pile up overlapping runs.
  bool _cycleInFlight = false;

  /// A tick arrived while [_cycleInFlight] was set. The tick loop reads it
  /// when the running cycle ends and immediately runs one more, so under
  /// sustained load cycles run back to back rather than on every second tick.
  ///
  /// A flag, not a counter, deliberately: at most one catch-up is ever
  /// outstanding. Its window is derived from elapsed time rather than tick
  /// count, subject to the catch-up and buffer limits.
  bool _tickMissed = false;

  /// End of the window the previous cycle judged, or null before the first
  /// cycle of a session.
  /// The next cycle asks the recorder for the stretch since this instant, so
  /// contiguity is a property of the arithmetic rather than of the timer being
  /// on schedule.
  DateTime? _lastJudgedEnd;

  /// Audio this session could not judge, accumulated. Surfaced on
  /// [status]; never persisted.
  Duration _coverageGapTotal = Duration.zero;

  /// The [runOnce] cycles currently judging, each tracked from its snippet
  /// read to its return. [stop]
  /// awaits them in its final phase so a cycle in flight persists its event
  /// and its session recording before the classifier and the inbox are
  /// released.
  ///
  /// A set rather than a single slot: a manual "Run snippet" cycle can
  /// overlap a timer cycle ([runOnce] carries no tick guard of its own), and
  /// both must land. A cycle joins only AFTER its mic liveness check, so the
  /// mic-loss path, which calls [stop] from inside that check, never waits on
  /// itself.
  final Set<Future<PipelineResult>> _activeCycles = <Future<PipelineResult>>{};

  /// The ring buffer as it stood when [stop] released the mic, and the
  /// instant its newest sample was taken. The recorder's stop clears the ring, so every span read
  /// the final phase makes (the auto bundle of a cycle in flight, or of the
  /// final cycle) is served from this copy instead. Null outside the final
  /// phase.
  SpanRead? _frozenSpan;
  DateTime? _frozenAt;

  /// Re-entrancy guard for [stop].
  ///
  /// `!_running` alone was not enough: `_running` is only cleared in [stop]'s
  /// own `finally`, so two overlapping calls both got past the early return
  /// and both ran teardown. Reachable today from the mic-loss path and from
  /// an operator stop landing on top of it.
  bool _stopping = false;

  /// The reason the NEXT [stop] should record. Set by whatever decided to
  /// stop, read and reset by [stop] itself, so the ordinary operator path
  /// needs no new argument and every existing caller keeps working.
  EngineStopReason _pendingStopReason = EngineStopReason.operator;

  bool _running = false;

  /// Bumped by every [start]; the background model warmup of an older
  /// session sees the change and drops out.
  int _session = 0;

  /// Completes when the speech and text models are ready, or with the
  /// error that made them unavailable. Cycles wait on it; null outside a
  /// session.
  Completer<void>? _modelsGate;
  bool _modelsReady = false;

  /// Why the models are unavailable, set with [EngineStopReason.modelUnavailable].
  Object? get modelError => _modelError;
  Object? _modelError;

  /// When the session began; the judged end a first cycle takes after
  /// waiting for the models, so the audio that scrolled out of the ring in
  /// the meantime is counted as a gap.
  DateTime? _sessionStartedAt;

  /// True while a [FlagReviewSession] is open: the periodic
  /// cycle timer keeps ticking but [_onCycleTick] returns early, so replayed
  /// speech leaking from the speaker into the mic can't fire a bogus
  /// auto-trigger while the user reviews. Set by [beginFlagReview], cleared
  /// by the session's close (confirm or cancel) via [_endFlagReview]. The
  /// mic/recorder are deliberately untouched — capture continuity and the
  /// honest recording indicator are preserved; only classification pauses.
  bool _cyclesSuspended = false;

  /// The currently open flag-review session, or null. At most one is open at
  /// a time — [beginFlagReview] throws on a second; [stop]/[dispose]
  /// force-close it defensively so its frozen snapshot is always released.
  FlagReviewSession? _activeSession;

  DetectionEngine({
    required MicPermission permission,
    required CaptureService capture,
    ProcessingKeeper? keeper,
    required SttInbox sttInbox,
    required RecordingSource recorder,
    required WhisperSttEngine stt,
    // Stays `required` while the type widens to nullable: a caller must still
    // state what it wires, and no existing call site churns. Null = SLM
    // classification off (see [_gemma]).
    required GemmaClassifier? gemma,
    required ComprehensionDispatcher dispatcher,
    SpeechRegionDetector? speechDetector,
    // The gate's serial chain (see [_sttChain]). Defaults to the process-wide
    // chain, the same one an unconfigured [SttInbox]/[WhisperSttEngine] takes.
    SttSerialChain? sttChain,
    AnalysisService? analysis,
    bool ownsAnalysis = false,
    this.settings = const AppSettings(),
    NuiWriter? nuiWriter,
    DifficultyTrainerHook? trainDifficulty,
    // Engine feature flags: defaulted to the central consts, so
    // production call sites pass nothing and tests flip either state.
    bool autoNuiCapture = FeatureFlags.autoNuiCapture,
    bool difficultyFineTune = FeatureFlags.difficultyFineTune,
    // Injectable for tests only: production
    // call sites pass nothing and get [defaultTeardownStepTimeout].
    Duration teardownStepTimeout = defaultTeardownStepTimeout,
    // Same seam, same reason:
    // production passes nothing and gets [defaultFinalPhaseTimeout].
    Duration finalPhaseTimeout = defaultFinalPhaseTimeout,
    DateTime Function()? now,
    this.cycleInterval,
    // Battery reader seam.
    // Omitted here means no reading is ever taken, which is what every
    // pre-existing test gets.
    BatteryReader? battery,
    // Test-session recording seams.
    SessionRecorder? sessionRecorder,
    this.testSessionRecordingEnabled = false,
    MicRouter? micRouter,
  })  : _permission = permission,
        _micRouter = micRouter,
        _battery = battery,
        _sessionRecorder = sessionRecorder,
        _capture = capture,
        _keeper = keeper,
        _sttInbox = sttInbox,
        _recorder = recorder,
        _stt = stt,
        _gemma = gemma,
        _dispatcher = dispatcher,
        _speechDetector = speechDetector,
        _sttChain = sttChain ?? SttSerialChain.shared,
        _analysis = analysis,
        _ownsAnalysis = ownsAnalysis,
        _nuiWriter = nuiWriter ?? NuiWriter(),
        _trainDifficulty = trainDifficulty ?? DifficultyTrainer.train,
        _autoNuiCapture = autoNuiCapture,
        _difficultyFineTune = difficultyFineTune,
        _teardownStepTimeout = teardownStepTimeout,
        _finalPhaseTimeout = finalPhaseTimeout,
        _now = now ?? DateTime.now,
        _transcriptLog =
            TranscriptLog(maxRetention: bufferWindowFor(settings)),
        _snrLog = SnrLog(maxRetention: bufferWindowFor(settings));

  /// The operator-facing history window: the larger of the rolling and
  /// retrospect windows in [settings]. This is how far back a manual flag
  /// review can scrub (see [beginFlagReview]), which is the operator's own
  /// setting and nothing else.
  ///
  /// It is NOT the buffer's capacity any more: see [bufferWindowFor].
  static Duration _historyWindowFor(AppSettings settings) => Duration(
        seconds: math.max(
          settings.rollingWindowSeconds,
          settings.retrospectWindowSeconds,
        ),
      );

  /// Ring-buffer capacity:
  /// large enough that a trigger's whole bundle span is still in RAM when the
  /// cycle that judged it finally gets around to reading it.
  ///
  /// The arithmetic, counted back from the newest sample at capture time:
  ///
  ///   capture lag (up to [captureLatencyHeadroom])
  ///   + the judged window (up to [maxJudgedWindow])
  ///   + the retrospect window of pre-context
  ///
  /// so the floor is `retrospect + maxJudged + headroom`, and the operator's
  /// rolling-window setting raises it when that is larger. At rolling 120,
  /// retrospect 60 and chunk 30 this is 60 + 60 + 120 = 240 s: 240 s of
  /// 16 kHz mono int16 is 7.68 MB, a RAM cost worth paying for a bundle that
  /// still holds its whole judged window.
  ///
  /// [captureLatencyHeadroom] is 120 s to accommodate transcription and
  /// classification latency before reading the bundle audio from the buffer.
  ///
  /// Clamped into [RingBuffer]'s accepted range, because the settings bounds
  /// alone (rolling 600, retrospect up to rolling, chunk 60) can produce
  /// 840 s, and a buffer that throws at capture start is worse than one that
  /// holds the ceiling.
  static Duration bufferWindowFor(AppSettings settings) {
    final needed = Duration(seconds: settings.retrospectWindowSeconds) +
        _maxJudgedWindowFor(settings) +
        captureLatencyHeadroom;
    final history = _historyWindowFor(settings);
    final window = needed > history ? needed : history;
    if (window > RingBuffer.maxWindow) return RingBuffer.maxWindow;
    if (window < RingBuffer.minWindow) return RingBuffer.minWindow;
    return window;
  }

  /// How much lag [bufferWindowFor] budgets between the end of a judged
  /// window and the capture that reads it back.
  static const Duration captureLatencyHeadroom = Duration(seconds: 120);

  /// The STT model spec actually wired into this engine — derived from
  /// `settings.sttVariant` unless an explicit `sttSpec` param overrode it
  /// at construction. Test/introspection seam.
  SttModelSpec get sttSpec => _stt.spec;

  /// The rolling-buffer window actually wired into this engine's
  /// recorder, or
  /// `null` if the wired [RecordingSource] doesn't expose one — a fake
  /// test double may not. Test/introspection seam.
  Duration? get bufferWindow {
    final recorder = _recorder;
    return recorder is MicRecorder ? recorder.bufferWindow : null;
  }

  /// The STT/SLM snippet window actually wired into this engine's
  /// recorder, threaded from `settings.chunkWindowSeconds`,
  /// or `null` if the wired [RecordingSource] doesn't expose one.
  /// Test/introspection seam.
  Duration? get snippetWindow {
    final recorder = _recorder;
    return recorder is MicRecorder ? recorder.snippetWindow : null;
  }

  /// Whether an SLM classifier is wired at all — false when
  /// `FeatureFlags.slmClassification` gated it off. The flag's "the Gemma model
  /// is never staged or warmed" guarantee is exactly this being false, so it is
  /// assertable at the wiring seam rather than by watching for a load that
  /// can't happen. Test/introspection seam.
  bool get hasSlmClassifier => _gemma != null;

  /// Whether the live speech gate is wired — false when
  /// `FeatureFlags.speechGate` gated it off, which is the raw constructor's
  /// pre-existing `speechDetector: null` (gate disabled) state.
  /// Test/introspection seam.
  bool get hasSpeechGate => _speechDetector != null;

  /// Production wiring including the analysis stage (encrypted store +
  /// difficulty model in the app support directory).
  static Future<DetectionEngine> productionWithAnalysis({
    SttModelSpec? sttSpec,
    LlmModelSpec? llmSpec,
    // Settings snapshot: buffer/snippet/STT-variant sizing all
    // derive from this unless explicitly overridden below.
    AppSettings settings = const AppSettings(),
    Duration? bufferWindow,
    // Auto-cycle cadence (see [cycleInterval] doc) — defaults to
    // `settings.cycleIntervalSeconds` (30 s default) in
    // [DetectionEngine.production] when omitted here.
    Duration? cycleInterval,
    // Live speech gate detector — defaults to [SileroSpeechRegionDetector]
    // in [DetectionEngine.production] when omitted.
    SpeechRegionDetector? speechDetector,
    // `FeatureFlags.analysisStage`: OFF reuses the nullable `_analysis` seam: the
    // analysis store is never opened, cycles classify but persist no analysis
    // event, and existing store data is left untouched on disk. Threaded as a
    // defaulted param so tests can flip the compile-time const.
    bool analysisStage = FeatureFlags.analysisStage,
    // Battery reader and
    // test-session recorder: omitted
    // wires the real ones in [DetectionEngine.production].
    BatteryReader? battery,
    SessionRecorder? sessionRecorder,
  }) async {
    // Skip `AnalysisService.production()` outright when the stage is off —
    // not just its wiring: opening the encrypted store is the cost, and a
    // disabled stage must not pay it (nor own a service nobody uses).
    final analysis = analysisStage ? await AnalysisService.production() : null;
    return DetectionEngine.production(
      sttSpec: sttSpec,
      llmSpec: llmSpec,
      settings: settings,
      bufferWindow: bufferWindow,
      analysis: analysis,
      ownsAnalysis: analysis != null,
      cycleInterval: cycleInterval,
      speechDetector: speechDetector,
      battery: battery,
      sessionRecorder: sessionRecorder,
    );
  }

  /// Production wiring: speech and text models sized from [settings]. Caller
  /// may override any seam; an explicit [sttSpec] or [bufferWindow] wins
  /// over the value [settings] would otherwise produce.
  factory DetectionEngine.production({
    SttModelSpec? sttSpec,
    LlmModelSpec? llmSpec,
    AppSettings settings = const AppSettings(),
    // When omitted, the capacity is derived from `settings` by bufferWindowFor.
    Duration? bufferWindow,
    AnalysisService? analysis,
    bool ownsAnalysis = false,
    // Auto-cycle cadence (see [cycleInterval] doc) — defaults to
    // `settings.cycleIntervalSeconds` (30 s default). An explicit value
    // overrides the default.
    Duration? cycleInterval,
    // Live speech gate: an omitted detector wires the real
    // [SileroSpeechRegionDetector]. A caller may inject an alternative; the
    // raw constructor's null (gate disabled) is reachable only by turning
    // [speechGate] off — a build-time decision, never an accident
    // of omitting this param.
    SpeechRegionDetector? speechDetector,
    // Engine feature flags,
    // defaulted to the central consts so every production call site passes
    // nothing and tests can flip either state.
    //
    // [speechGate] OFF wires `speechDetector: null` — the raw constructor's
    // pre-existing "gate disabled" state, so every cycle proceeds ungated
    // straight to transcription.
    bool speechGate = FeatureFlags.speechGate,
    // [slmClassification] OFF constructs neither [GemmaClassifier] nor
    // [LlmModelStore] (nothing can download, stage, or warm a model that was
    // never built) and hands the dispatcher `llmClassify: null`, so its
    // existing rule-based fallback classifies every cycle and says WHY.
    bool slmClassification = FeatureFlags.slmClassification,
    // [autoDetectionCycles] OFF schedules no periodic timer at all — the raw
    // constructor's pre-existing `cycleInterval: null` state, and it wins
    // over an explicitly passed [cycleInterval]: the flag is the operator's
    // build-time decision that nothing runs on its own. Capture still fills
    // the buffer; manual flagging and the debug run-snippet path still work.
    bool autoDetectionCycles = FeatureFlags.autoDetectionCycles,
    // Battery reader: omitted wires [MethodChannelBatteryReader], which answers null on
    // any platform failure, so the warning is simply never shown where the
    // channel is missing.
    BatteryReader? battery,
    // Session recorder: used for the after-stop pass regardless of retention.
    SessionRecorder? sessionRecorder,
    // Microphone router: omitted wires the
    // shared one the Record tab shows.
    MicRouter? micRouter,
    // Foreground-service lease across stop; omitted wires the shared keeper.
    ProcessingKeeper? keeper,
  }) {
    final resolvedBufferWindow = bufferWindow ?? bufferWindowFor(settings);
    final resolvedSttSpec = sttSpec ??
        SttModelSpec(
          model: settings.sttModel,
          quantization: settings.sttVariant,
          source: SttModelSource.publicDownload,
        );
    final inbox = SttInbox();
    final buffer = RingBuffer(
      windowSize: resolvedBufferWindow,
      sampleRateHz: micSampleRateHz,
    );
    final sttStore = SttModelStore();
    final stt = WhisperSttEngine(
      spec: resolvedSttSpec,
      store: sttStore,
      inbox: inbox,
    );
    final gemma = slmClassification
        ? GemmaClassifier(
            spec: llmSpec ?? defaultLlmModel,
            store: LlmModelStore(),
          )
        : null;
    // The gating is the null: no classifier wired
    // means no call to hand the dispatcher, and its first branch answers from
    // the rule classifier with `reason: llm_disabled`.
    final dispatcher = ComprehensionDispatcher(
      llmClassify:
          gemma == null ? null : buildLlmClassifyCall(gemma.classifyRaw),
    );
    return DetectionEngine(
      permission: MicPermission(),
      capture: CaptureService(),
      keeper: keeper ?? ProcessingKeeper.shared,
      sttInbox: inbox,
      recorder: MicRecorder(
        buffer: buffer,
        snippetWindow: Duration(seconds: settings.chunkWindowSeconds),
        testInput: TestInputProbe.production(),
      ),
      stt: stt,
      gemma: gemma,
      dispatcher: dispatcher,
      speechDetector:
          speechGate ? (speechDetector ?? SileroSpeechRegionDetector()) : null,
      analysis: analysis,
      ownsAnalysis: ownsAnalysis,
      settings: settings,
      cycleInterval: autoDetectionCycles
          ? cycleInterval ?? Duration(seconds: settings.cycleIntervalSeconds)
          : null,
      battery: battery ?? MethodChannelBatteryReader(),
      sessionRecorder: sessionRecorder ??
          SessionRecorder(maxSessions: settings.testSessionMaxSessions),
      testSessionRecordingEnabled: settings.testSessionRecordingEnabled,
      micRouter: micRouter ?? MicRouter.shared,
    );
  }

  bool get isRunning => _running;

  /// The label of the microphone in use, stored with every cycle and
  /// bundle; null without a router.
  String? get micLabel => _micInUse?.label;

  /// Holds the best microphone route and points the recorder at it. The router
  /// answers the phone microphone when it cannot route.
  Future<void> _acquireMic() async {
    final router = _micRouter;
    if (router == null) return;
    MicChoice choice;
    try {
      choice = await router.acquire();
    } catch (e) {
      debugPrint('DetectionEngine: mic route unavailable: $e');
      choice = MicChoice.phone;
    }
    _micInUse = choice;
    final recorder = _recorder;
    if (recorder is MicInputSource) {
      (recorder as MicInputSource).useInput(choice);
    }
    if (recorder is NoAudioReportingSource) {
      (recorder as NoAudioReportingSource).onNoAudio = _onNoAudio;
    }
    router.current.removeListener(_onMicChanged);
    router.current.addListener(_onMicChanged);
    unawaited(_capture.updateText(choice.line));
  }

  /// The router chose again while recording: a new route moves
  /// the running stream, the buffer stays; a new label alone only renames.
  void _onMicChanged() {
    final router = _micRouter;
    if (router == null || !router.acquired) return;
    if (!_running || _stopping) return;
    final choice = router.current.value;
    final held = _micInUse;
    if (held == choice) return;
    _micInUse = choice;
    unawaited(_capture.updateText(choice.line));
    if (held != null && held.sameRouteAs(choice)) return;
    final recorder = _recorder;
    if (recorder is! MicInputSource) return;
    _micSwitch = _micSwitch.then((_) async {
      if (!_running || _stopping) return;
      try {
        await (recorder as MicInputSource).switchInput(choice);
        debugPrint('DetectionEngine: mic switched to ${choice.label}');
      } catch (e, s) {
        // The next cycle's liveness check restarts a stream left dead.
        debugPrint('DetectionEngine: mic switch failed: $e\n$s');
      }
    });
  }

  /// The Bluetooth microphone opened but sends only silence: the router
  /// skips it and [_onMicChanged] moves the stream to the next microphone.
  void _onNoAudio() {
    final router = _micRouter;
    if (router == null || !_running || _stopping) return;
    debugPrint('DetectionEngine: ${_micInUse?.label} sent no audio');
    unawaited(router.reportNoAudio().catchError((Object e) {
      debugPrint('DetectionEngine: no-audio fallback failed: $e');
      return MicChoice.phone;
    }));
  }

  /// Releases the route; part of every teardown.
  Future<void> _releaseMic() async {
    final router = _micRouter;
    if (router == null) return;
    router.current.removeListener(_onMicChanged);
    await router.release();
  }

  /// Stage models, request permission, start the foreground service,
  /// open the mic stream. Order matters:
  ///   1. Clear any stale STT inbox files (defence in depth for crash
  ///      recovery — relax-stt-no-disk-invariant §3.2).
  ///   2. Permission gate. Abort if denied.
  ///   3. Foreground service so the OS can't kill us mid-warmup.
  ///   4. Begin recording — buffer starts filling.
  ///   5. Warm up STT (stages the Whisper GGML) and LLM (stages the
  ///      Gemma .litertlm) in the background: [start] returns without them,
  ///      cycles wait for them, a failure stops the session with
  ///      [EngineStopReason.modelUnavailable].
  ///   6. When [cycleInterval] is set, schedule the periodic timer that
  ///      actually drives auto-detection (see [cycleInterval] doc).
  Future<StartOutcome> start() async {
    if (_running) return const StartedOk();
    try {
      await _sttInbox.clearAll();
      final perm = await _permission.request();
      if (perm != MicPermissionStatus.granted) {
        return StartedPermissionDenied(perm);
      }
      await _capture.init();
      await _capture.start();
      await _acquireMic();
      await _recorder.start();
      _running = true;
      // Defensive: a session can't survive a prior stop (it force-closes),
      // but never start a fresh capture with cycles still gated off.
      _cyclesSuspended = false;
      // Same idea one layer down: a fresh capture must not inherit the
      // previous session's single-flight slot. An inference the last session
      // left detached is irrelevant to this one, and `_safeStop` already
      // released the model out from under it, so the slot it may still hold
      // would only lock the LLM out of the whole new session. Unconditional,
      // unlike `_cycleInFlight` below: the slot matters to every `runOnce`,
      // not only to timer-driven ones.
      _dispatcher.reset();
      // A fresh session judges and accounts from scratch: inheriting the
      // previous session's judged end would make this session's first cycle
      // report a "gap" covering however long the app sat idle.
      _lastJudgedEnd = null;
      _tickMissed = false;
      _coverageGapTotal = Duration.zero;
      _pendingStopReason = EngineStopReason.operator;
      // Fire and forget, like every other recorder call: opening the session
      // directory must not delay capture starting.
      // Always, whatever the test-session setting: every judged cycle is
      // stored for the after-stop pass.
      unawaited(_sessionRecorder?.beginSession(_now().toUtc()) ??
          Future<void>.value());
      _modelError = null;
      _modelsReady = false;
      _sessionStartedAt = _now();
      final session = ++_session;
      final gate = _modelsGate = Completer<void>();
      // A gate nobody awaits (no cycle ran yet) must not report its error as
      // unhandled; the warmup reports it through the stop reason.
      unawaited(gate.future.then((_) {}, onError: (Object _) {}));
      status.value = const EngineStatus(running: true);
      unawaited(_warmUpModels(session, gate));
      final interval = cycleInterval;
      if (interval != null) {
        _cycleInFlight = false;
        _cycleTimer = Timer.periodic(interval, (_) => _onCycleTick());
      }
      return const StartedOk();
    } catch (e, s) {
      await _safeStop();
      return StartedFailed(e, s);
    } finally {
      // A start that ended any way but running leaves no step behind; a
      // running one already published its own status above.
      if (!_running && status.value.startStep != null) {
        status.value = const EngineStatus(running: false);
      }
    }
  }

  /// Publishes the start step. The status equality
  /// drops repeats, so a download reports once per megabyte, not per chunk.
  /// A start step carries no stop reason: the last session's reason is
  /// stale once a new start runs.
  void _publishStartStep(StartStep step, [int? received, int? total]) {
    const mb = 1024 * 1024;
    final now = status.value;
    status.value = EngineStatus(
      running: _running,
      batteryLevel: now.batteryLevel,
      charging: now.charging,
      coverageGapTotal: _coverageGapTotal,
      startStep: step,
      downloadedMb: received == null ? null : received ~/ mb,
      downloadTotalMb: total == null || total <= 0 ? null : (total + mb - 1) ~/ mb,
    );
  }

  /// Stages the speech model, then loads the text model, behind a recording
  /// that is already running.
  /// Publishes the start steps meanwhile, opens [_modelsReady] when both are
  /// in, and ends the session with [EngineStopReason.modelUnavailable] when
  /// one cannot be had. A session that ended meanwhile drops out between the
  /// steps, and a text model that lands after stop is released again.
  Future<void> _warmUpModels(int session, Completer<void> gate) async {
    bool stale() => session != _session || !_running || _stopping;
    final gemma = _gemma;
    try {
      _publishStartStep(StartStep.speechModel);
      await _stt.warmUp(
          onDownload: (received, total) {
            if (!stale()) {
              _publishStartStep(StartStep.speechDownload, received, total);
            }
          });
      if (stale()) throw const _SessionEnded();
      // No-op when SLM classification is flagged off: there is no model to
      // stage or warm, which is the flag's whole point.
      if (gemma != null) {
        _publishStartStep(StartStep.textModel);
        await gemma.warmUp(
            onDownload: (received, total) {
              if (!stale()) {
                _publishStartStep(StartStep.textDownload, received, total);
              }
            });
        if (stale()) {
          // Landed after stop: give the device memory back again.
          await gemma.release();
          throw const _SessionEnded();
        }
      }
      _modelsReady = true;
      final now = status.value;
      status.value = EngineStatus(
        running: true,
        batteryLevel: now.batteryLevel,
        charging: now.charging,
        coverageGapTotal: _coverageGapTotal,
        finishing: now.finishing,
      );
      if (!gate.isCompleted) gate.complete();
    } on _SessionEnded {
      if (!gate.isCompleted) gate.completeError(StateError('session ended'));
    } catch (e, s) {
      debugPrint('DetectionEngine: models unavailable: $e\n$s');
      if (!gate.isCompleted) gate.completeError(e, s);
      if (session != _session) return;
      if (gemma != null && stale()) await gemma.release();
      if (stale()) return;
      _modelError = e;
      _pendingStopReason = EngineStopReason.modelUnavailable;
      await stop();
    }
  }

  /// Waits until the models are ready, for a cycle that needs them. Throws when
  /// they never come or the session ended. When the wait outlasted
  /// [maxJudgedWindow] and nothing was judged yet, the session start becomes
  /// the judged end, so audio that left the ring while the models loaded counts
  /// in [coverageGapTotal] like any other gap.
  Future<void> _awaitModels() async {
    if (_modelsReady) return;
    final gate = _modelsGate;
    if (gate == null) return;
    await gate.future;
    // Within one judged window the first cycle's bound already reaches back
    // to the start; past it, the rest scrolled out of the ring unjudged.
    final started = _sessionStartedAt;
    if (_lastJudgedEnd == null &&
        started != null &&
        _now().difference(started) > maxJudgedWindow) {
      _lastJudgedEnd = started;
    }
  }

  /// [_cycleTimer]'s tick callback — the real driver behind auto-detection
  /// (see [cycleInterval] doc). Guarded against reentrancy: if the
  /// previous tick's [runOnce] is still in flight (a cycle slower than
  /// [cycleInterval], e.g. a cold start or a device having a bad moment),
  /// this tick is skipped rather than piling up an overlapping run. A
  /// failed cycle is caught and logged rather than propagated — same
  /// "never crash the loop" convention as `runOnce`'s own auto-trigger/
  /// retention failures — so one bad snippet doesn't end the session's
  /// auto-detection.
  ///
  /// Skipped entirely while a flag review is open ([_cyclesSuspended]): the
  /// timer keeps firing but no classification cycle runs, so
  /// replayed audio can't auto-trigger an NUI during review.
  Future<void> _onCycleTick() async {
    if (_cyclesSuspended) return;
    if (_cycleInFlight) {
      // Remember one missed tick so the loop runs a catch-up cycle when this
      // one ends, subject to the window and buffer limits.
      _tickMissed = true;
      return;
    }
    _cycleInFlight = true;
    try {
      do {
        _tickMissed = false;
        // The power state the surface warns from. Read BEFORE the
        // cycle, so the number on screen is never a whisper-plus-Gemma run
        // out of date. The null check is here rather than inside, so a build
        // with no reader queues no extra asynchronous step at all ahead of
        // the cycle's chain work.
        if (_battery != null) await _publishBatteryReading();
        // A stop that landed during the reading owns the rest of the session
        // its final phase judges the audio
        // this cycle would have, so starting one here would only fail.
        if (_stopping || !_running) break;
        try {
          await runOnce();
        } catch (e, s) {
          debugPrint('DetectionEngine: periodic cycle failed: $e\n$s');
        }
        // A `while` rather than recursion: catch-up under sustained overload
        // would otherwise grow the stack once per cycle for the length of the
        // session.
      } while (_tickMissed && _running && !_cyclesSuspended);
    } finally {
      _cycleInFlight = false;
    }
  }

  /// Reads the device's power state and publishes it on [status]. Called only when a reader is wired; the null check below is the
  /// one that makes `_battery!` unnecessary.
  ///
  /// Fails open in the only sense left: a reader with no reading publishes
  /// null for both fields, which is what "no warning" looks like on the
  /// surface, and the cycle runs either way. The fields are SET rather than
  /// merged, so a reading that stops arriving clears the last number instead
  /// of leaving a stale percentage on screen for the rest of the session.
  ///
  /// A failure cannot reach the cycle: [BatteryReader.read] is documented
  /// never to throw, and the method-channel implementation turns every
  /// platform failure into null.
  Future<void> _publishBatteryReading() async {
    final reader = _battery;
    if (reader == null) return;
    final reading = await reader.read();
    // A reading that lands after stop began must not overwrite the finishing
    // or the not-running status with a running one.
    if (_stopping || !_running) return;
    status.value = EngineStatus(
      running: true,
      batteryLevel: reading?.levelPercent,
      charging: reading?.isCharging,
      coverageGapTotal: _coverageGapTotal,
      startStep: status.value.startStep,
      downloadedMb: status.value.downloadedMb,
      downloadTotalMb: status.value.downloadTotalMb,
    );
  }

  /// Upper bound on a single cycle's judged window: twice the chunk window, 60
  /// s at defaults.
  ///
  /// 2x allows bounded catch-up while keeping the window inside the
  /// classifier's stated input budget, which is sized for a
  /// speech-dense transcript at the maximum configurable chunk window (60 s),
  /// so a bounded catch-up is a case the prompt builder was already specified
  /// to handle. Unbounded catch-up was rejected: after a five-minute flag
  /// review the next cycle would hand whisper five minutes of audio and put
  /// the engine further behind with every cycle.
  Duration get maxJudgedWindow => _maxJudgedWindowFor(settings);

  static Duration _maxJudgedWindowFor(AppSettings settings) =>
      Duration(seconds: settings.chunkWindowSeconds * 2);

  /// Upper bound on the audio an auto bundle keeps AFTER the judged window.
  ///
  /// 90 s. The post-trigger audio a capture can reach is exactly the capture
  /// lag from transcribing the judged window and classifying it. 90 s
  /// allows post-context while bounding a bundle at
  /// `retrospect + maxJudged + 90`, 210 s at retrospect 60 and chunk 30.
  ///
  /// It exists because the trouble does not stop when the window the
  /// classifier happened to judge stops: the audio after the judged window
  /// is already in the buffer, unread, while the bundle is written.
  static const int maxPostTriggerSeconds = 90;

  /// How much audio this cycle should judge, and the bookkeeping
  /// for whatever it cannot reach.
  ///
  /// The floor is the chunk window because the STT runtime processes fixed 30
  /// s windows: a shorter snippet is zero-padded and costs identical
  /// inference while analysing less audio, so a cycle that finished early
  /// gains nothing from asking for less.
  Duration _requestedWindowLength() {
    final chunk = Duration(seconds: settings.chunkWindowSeconds);
    final bound = maxJudgedWindow;
    final since = _lastJudgedEnd;
    // First cycle of a session: judge the bound, which the ring buffer clamps
    // to whatever has been captured so far. Not counted as a gap: nothing
    // was uncovered before capture started, and counting it would make the
    // number meaningless.
    if (since == null) return bound;
    final elapsed = _now().difference(since);
    if (elapsed > bound) {
      final uncovered = elapsed - bound;
      _coverageGapTotal += uncovered;
      debugPrint('DetectionEngine: ${uncovered.inSeconds} s of audio went '
          'unjudged (${elapsed.inSeconds} s since the last judged window, '
          'bound ${bound.inSeconds} s); session gap total now '
          '${_coverageGapTotal.inSeconds} s');
      return bound;
    }
    return elapsed < chunk ? chunk : elapsed;
  }

  /// Minimum detected speech in a cycle's window for it to be worth
  /// transcribing and classifying. Below this, [runOnce] skips
  /// STT and the classifier and persists a difficulty=false event via
  /// [_runGatedCycle].
  ///
  /// 2 s: an utterance shorter than about 2 s carries no classifiable
  /// trouble phrase, and near-silent windows fall well under this floor.
  /// Documented here rather than exposed as a
  /// setting: the derivation is fixed, not an operator
  /// preference.
  static const Duration minSpeechForClassify = Duration(seconds: 2);

  /// The least new audio at stop a recorded test session still judges.
  static const Duration minTestSessionTail = Duration(seconds: 1);

  /// Run one capture → STT → classify cycle against the latest snippet
  /// in the buffer. Throws if the engine isn't running.
  ///
  /// Speech-gated: the
  /// snippet is first run through [_speechDetector], and when it holds less
  /// than [minSpeechForClassify] of detected speech the cycle skips STT and
  /// the classifier entirely and persists a difficulty=false event via
  /// [_runGatedCycle]. This fixes the quiet-room difficulty over-trigger,
  /// where whisper hallucinated text on silence and it got classified. The
  /// gate is a no-op when no detector is wired.
  ///
  /// Guarded against a dead mic stream:
  /// the recorder is asked whether it is still recording BEFORE its snippet
  /// is read, because a frozen buffer answers `latestSnippet()` perfectly
  /// happily with the same stale bytes forever. See [_requireLiveRecorder].
  ///
  /// When the analysis seam is wired: after classifying, appends this
  /// cycle's transcript and 8-band SNR summary to [_transcriptLog]/
  /// [_snrLog], then — when the cycle classified difficult and
  /// `settings.nuiPersistenceEnabled` — attempts an auto-trigger
  /// NUI bundle via [_captureNui] before persisting the cycle's
  /// analysis event. Exactly one event row is persisted per cycle either
  /// way; it carries an `incident_ref` only when a bundle was actually
  /// written this cycle.
  Future<PipelineResult> runOnce() async {
    if (!_running) {
      throw StateError('DetectionEngine is not running — call start() first');
    }
    // A cycle needs both models; the first start may still be loading them.
    // Ticks that arrive meanwhile mark one catch-up, as for a slow cycle.
    await _awaitModels();
    if (!_running) {
      throw StateError('DetectionEngine is stopping, no new cycle starts');
    }
    await _requireLiveRecorder();
    // A stop that began while the liveness check was pending has already
    // taken its tail and released the mic: a cycle starting now would read an
    // empty buffer or restart the recorder behind the teardown.
    if (_stopping || !_running) {
      throw StateError('DetectionEngine is stopping, no new cycle starts');
    }
    // Tracked from here to its return, synchronously with the check above, so
    // a stop can never miss a cycle that has passed it.
    final cycle = _readAndJudge();
    _activeCycles.add(cycle);
    try {
      return await cycle;
    } finally {
      _activeCycles.remove(cycle);
    }
  }

  /// The body [runOnce] tracks: read the window, then judge it.
  Future<PipelineResult> _readAndJudge() async {
    // Judge the audio since the previous judged window rather than a fixed
    // window ending now, allowing bounded catch-up after a slow cycle.
    final snippet =
        await _recorder.latestSnippet(length: _requestedWindowLength());
    return _judge(snippet);
  }

  /// Everything a cycle does once it holds its snippet: gate, transcribe,
  /// classify, persist, record.
  /// Shared by [runOnce] and by [stop]'s final cycle, so the remainder judged
  /// at stop gets its History event and its session recording exactly like
  /// every other window. Needs no live recorder: the snippet is a copy, and
  /// the final cycle runs after the mic has been released.
  ///
  /// [isFinal] marks the cycle [stop] judges over the remainder; it only
  /// reaches the test-session record.
  Future<PipelineResult> _judge(
    AudioSnippet snippet, {
    bool isFinal = false,
  }) async {
    _lastJudgedEnd = snippet.capturedAt;
    status.value = status.value.copyWith(coverageGapTotal: _coverageGapTotal);
    // Live speech gate: skip transcription + classification of a
    // window that carries too little speech to say anything about, so whisper
    // never hallucinates text on silence and it never reaches the classifier.
    final speech = await _detectedSpeech(snippet);
    final gated = speech != null && speech < minSpeechForClassify;
    cfitLog('cycle gate=${gated ? 'gated' : 'pass'} '
        'speech_ms=${speech?.inMilliseconds ?? -1} '
        'window_ms=${snippet.duration.inMilliseconds}'
        '${isFinal ? ' final=yes' : ''}');
    if (gated) {
      // The last cycle of a recorded test session is still transcribed, so
      // a short spoken test never ends without text; the gate keeps
      // protecting the classifier.
      return _runGatedCycle(snippet,
          detectedSpeech: speech,
          isFinal: isFinal,
          transcribe: isFinal && testSessionRecordingEnabled);
    }

    final transcript = await _stt.transcribe(snippet);
    cfitLog('cycle stt_ms=${transcript.latencyMs}');
    // The same measurement also feeds the reliability gate's
    // implausible-word-rate check: one detection per cycle, one meaning.
    final classifyWatch = Stopwatch()..start();
    final classification =
        await _dispatcher.classify(transcript, detectedSpeech: speech);
    cfitLog('cycle detected=${classification.trouble ? 'yes' : 'no'} '
        'source=${classification.source} '
        'llm=${classification.llmVerdict ?? 'none'} '
        'rule=${classification.ruleVerdict ?? 'none'} '
        'llm_ms=${classifyWatch.elapsedMilliseconds}');

    final analysisService = _analysis;
    AnalysisOutcome? outcome;
    // Declared out here so the test-session record below can tell a cycle
    // that fired from one that was classified difficult and could not be
    // captured.
    String? nuiRef;
    if (analysisService != null) {
      outcome = analysisService.analyze(snippet);
      _lastOutcome = outcome;
      final cycleTime = _now();
      // Stamp the transcript line with the snippet's own audio window:
      // `capturedAt` is the extraction instant (window END,
      // set when `latestSnippet()` returned above), and the window starts
      // one snippet-duration earlier. This is NOT `cycleTime`, the later
      // post-STT instant, which can mis-slice the line out of the bundle.
      _transcriptLog.add(
        snippet.capturedAt.subtract(snippet.duration),
        snippet.capturedAt,
        transcript.transcript,
      );
      // Same stamp for the SNR entry: the bands
      // describe THIS snippet's audio, and `SnrLog`'s own contract is that
      // the series and the transcript cover the identical span. A `cycleTime`
      // stamp would place the triggering cycle's own bands at the post-STT
      // instant, which is somewhere in the bundle's post-trigger audio rather
      // than on the window they measure (see [_captureNui]).
      _snrLog.add(snippet.capturedAt, outcome.analysis.freqSummaryDb);

      // [_autoNuiCapture] (`FeatureFlags.autoNuiCapture`) gates only
      // the AUTO trigger — the event above is persisted either way, and manual
      // flagging runs through [_captureManualFlag] untouched.
      if (_autoNuiCapture &&
          classification.trouble &&
          settings.nuiPersistenceEnabled) {
        nuiRef = await _captureNui(
          outcome: outcome,
          cycleTime: cycleTime,
          // The marker names exactly the audio the classifier judged, the
          // same window stamped onto the transcript line just above, not
          // `cycleTime`. It also anchors the captured span at BOTH edges: the
          // bundle reaches back a retrospect window before `markedStart` and
          // forward past `markedEnd` into the lag (see [_captureNui]), and
          // an auto bundle's `point_of_time` is still `markedEnd`.
          markedStart: snippet.capturedAt.subtract(snippet.duration),
          markedEnd: snippet.capturedAt,
          classification: classification,
          cueHits: _dispatcher.cueHitCount([transcript.transcript]),
        );
      }
      await analysisService.persistEvent(
        snippet,
        outcome,
        difficulty: classification.trouble,
        nuiRef: nuiRef,
        gateReason: _gateReasonOf(classification),
        mic: micLabel,
      );
    }

    _recordCycle(
      snippet: snippet,
      outcome: _sessionOutcomeOf(classification, nuiRef),
      detectedSpeech: speech,
      gateReason: _gateReasonOf(classification)?.label,
      rawTranscript: transcript.transcript,
      decision: <String, Object?>{
        'source': classification.source,
        'latency_ms': classification.latencyMs,
        if (classification.evidence != null)
          'evidence': classification.evidence,
        if (classification.reason != null) 'reason': classification.reason,
      },
      rmsDbfs: outcome?.analysis.rmsDbfs,
      difficulty: classification.trouble,
      isFinal: isFinal,
      sttMs: transcript.latencyMs,
      sttModel: _liveModelName(),
    );

    return PipelineResult(
      transcript: transcript,
      classification: classification,
      analysis: outcome,
    );
  }

  /// Which test-session outcome a classified cycle had. `difficult` and `fired` are
  /// separate because the difference is not the verdict, it is whether the
  /// judged audio survived in the ring buffer long enough to be captured, and
  /// a reviewer chasing a missing bundle needs to see which happened.
  static String _sessionOutcomeOf(
    Classification classification,
    String? nuiRef,
  ) {
    if (classification.source == sourceUnreliableTranscript) {
      return SessionRecorder.outcomeTranscriptUnreliable;
    }
    if (!classification.trouble) return SessionRecorder.outcomeClean;
    return nuiRef == null
        ? SessionRecorder.outcomeDifficult
        : SessionRecorder.outcomeFired;
  }

  /// Hands one judged cycle to the session recorder when one is wired.
  ///
  /// Not awaited, and it cannot throw: [SessionRecorder.recordCycle] queues
  /// the write and returns, and swallows failures into a log line. A mode that made
  /// cycles slower would change the very thing it exists to measure.
  ///
  /// The window bounds come from the snippet itself, so they follow a window
  /// whose length can vary.
  void _recordCycle({
    required AudioSnippet snippet,
    required String outcome,
    Duration? detectedSpeech,
    String? gateReason,
    String rawTranscript = '',
    Map<String, Object?>? decision,
    double? rmsDbfs,
    bool? difficulty,
    bool isFinal = false,
    int? sttMs,
    String? sttModel,
  }) {
    final recorder = _sessionRecorder;
    if (recorder == null) return;
    unawaited(recorder.recordCycle(
      snippet: snippet,
      windowStart: snippet.capturedAt.subtract(snippet.duration),
      windowEnd: snippet.capturedAt,
      outcome: outcome,
      detectedSpeech: detectedSpeech,
      gateReason: gateReason,
      rawTranscript: rawTranscript,
      decision: decision,
      rmsDbfs: rmsDbfs,
      difficulty: difficulty,
      isFinal: isFinal,
      mic: micLabel,
      sttMs: sttMs,
      sttModel: sttModel,
    ));
  }

  /// Name of the live model (`base`, `small`, ...).
  String? _liveModelName() => _stt.spec.model.modelName;

  /// Liveness gate on the mic stream, run at the top of every cycle.
  ///
  /// A dead stream is INVISIBLE from inside a cycle otherwise: the ring
  /// buffer keeps its last window, `latestSnippet()` keeps returning it, and
  /// the speech gate can gate that stale audio, so the pipeline can report
  /// `speech_gated` cycles while receiving no new audio.
  ///
  /// Both failure modes are checked, because the flag alone misses one of
  /// them entirely (see [_micFailure] and [_MicFailureMode]). The log names
  /// which mode fired, since they have different triggers and only one is
  /// visible to the stream's own events.
  ///
  /// Then exactly ONE restart. One, because a mic another app has taken does
  /// not come back by being asked twice in a row, and a retry loop inside a
  /// cycle only delays the honest answer. A restart that works leaves the
  /// buffer nearly empty, so this cycle may well gate on a short window. That
  /// is a correct reading of the audio that exists, and the next cycle runs
  /// on a refilled buffer.
  Future<void> _requireLiveRecorder() async {
    final failure = _micFailure();
    if (failure == null) return;
    debugPrint('DetectionEngine: the mic stream is dead (${failure.label}) '
        'while capture is running. Attempting one restart');
    try {
      await _restartRecorder();
      final after = _micFailure();
      if (after == null) {
        debugPrint('DetectionEngine: mic stream restarted, continuing this '
            'cycle on a refilling buffer');
        return;
      }
      debugPrint('DetectionEngine: the restart returned but the mic stream is '
          'still dead (${after.label})');
    } catch (e, s) {
      debugPrint('DetectionEngine: mic stream restart failed: $e\n$s');
    }
    await _endCaptureAfterMicLoss();
  }

  /// How the mic stream has failed, or null while it is healthy.
  ///
  /// Liveness is judged by DATA, not by stream state flags. The flag check
  /// catches a stream that reported its own death; it is blind to the
  /// second mode, where the source keeps claiming to record and simply
  /// stops delivering. A source that cannot report freshness (a test double
  /// with no clock) contributes no staleness signal, exactly as one that
  /// cannot span-read contributes no span (see [_readSpan]).
  _MicFailureMode? _micFailure() {
    if (!_recorder.isRecording) return _MicFailureMode.flagDead;
    final recorder = _recorder;
    // `FreshnessReportingSource` isn't a subtype of `RecordingSource`, so the
    // `is` check alone doesn't promote `recorder`; the cast is guarded by it.
    if (recorder is! FreshnessReportingSource) return null;
    final stale = (recorder as FreshnessReportingSource)
        .isStale(threshold: maxSilentStreamGap);
    return stale ? _MicFailureMode.dataStale : null;
  }

  /// How long a running recorder may go without delivering a single PCM byte
  /// before its stream counts as dead.
  ///
  /// An open PCM stream delivers continuously even in a silent room, so a gap
  /// this long is unambiguous: silence still produces bytes, and only a dead
  /// stream produces none. 4 s is an order of magnitude above the plugin's
  /// sub-second delivery cadence and well under the 30 s MINIMUM cycle
  /// interval, so a healthy cycle cannot trip it and a frozen one always has
  /// by the time the next cycle looks. A documented constant rather than a
  /// setting, on the same reasoning as [minSpeechForClassify]: the derivation
  /// is fixed, not an operator preference.
  static const Duration maxSilentStreamGap = Duration(seconds: 4);

  /// The single restart attempt: tear the recording source down, then bring
  /// it back up.
  ///
  /// NOT a bare `start()`. In the data-stale mode the source still reports
  /// itself as recording, so `MicRecorder.start()`'s own "already started"
  /// guard would turn the restart into a silent no-op on a stream that is
  /// dead, and the cycle would end capture over a fault it could have
  /// recovered from. Going through `stop()` first also releases the platform
  /// recorder and drops the frozen audio the buffer is still holding, which
  /// must not be mixed into the fresh windows that follow it.
  Future<void> _restartRecorder() async {
    await _recorder.stop();
    await _recorder.start();
  }

  /// The mic is gone and would not come back: end capture VISIBLY rather than
  /// keep a session running that cannot hear anything.
  ///
  /// Teardown goes through the ordinary [stop], so the foreground service,
  /// the LLM's device memory and the STT inbox are released exactly as a
  /// user-initiated stop releases them. Because the Production master
  /// switch renders the engine's own `isRunning` rather than a locally
  /// tracked bool, it flips itself off on the next rebuild instead of
  /// continuing to show "Recording". A teardown failure is logged and
  /// swallowed here: it must not replace the mic-loss message with a
  /// less informative one, and [stop] clears `_running` either way.
  ///
  /// Then throws, which is how this cycle's caller surfaces the reason on
  /// the existing paths: the debug Run-snippet button renders a thrown
  /// error on the Production surface next to the switch it just saw flip,
  /// and [_onCycleTick] catches and logs it, so no exception escapes a tick.
  Future<Never> _endCaptureAfterMicLoss() async {
    // Name the reason before the teardown reads it, so the surface can tell a
    // capture that died from one the operator turned off.
    _pendingStopReason = EngineStopReason.error;
    try {
      await stop();
    } catch (e, s) {
      debugPrint('DetectionEngine: teardown after mic loss failed: $e\n$s');
    }
    throw StateError('the microphone stream died and could not be restarted, '
        'capture stopped');
  }

  /// The live speech gate's measurement: runs [_speechDetector]
  /// over [snippet] and returns the total detected speech across every
  /// region, or null when the gate is disabled or the detector fails.
  /// [runOnce] gates the cycle on `speech != null && speech <
  /// minSpeechForClassify` and, when the cycle proceeds, hands this SAME
  /// duration to [ComprehensionDispatcher.classify]'s `detectedSpeech`: one measurement, one
  /// meaning, rather than a second detection for the reliability gate's
  /// implausible-word-rate check.
  ///
  /// The detector's contract is a WAV *path*, so — exactly as the review path
  /// hands it the WAV STT already staged — this stages the in-RAM snippet as a
  /// WAV in the `stt_inbox/` allowlist ([SttInbox.stageWav], mirroring
  /// [WhisperSttEngine] itself), runs detection, and clears the inbox again.
  ///
  /// That whole stage → detect → clear sequence runs as ONE item on
  /// [_sttChain]. The inbox holds a
  /// single fixed `audio.wav` slot, so a gate staging outside the chain could
  /// overwrite the WAV an in-flight transcription was still reading, reachable
  /// today because `runOnce` carries no tick guard of its own (the debug
  /// run-snippet button, or a manual cycle landing on a timer tick, can overlap
  /// a slower cycle). Queued as one item, the gate's file activity can never
  /// interleave with a transcription's. The inner [SttInbox.clearAll] re-enters
  /// the same chain from inside this work item and runs inline by the chain's
  /// reentrancy rule, exactly as [WhisperSttEngine.transcribe]'s own cleanup
  /// does, which is why [_sttChain] must be the instance the inbox holds.
  ///
  /// Fails OPEN: returns null. [runOnce] then proceeds with the
  /// full STT+classify path, ungated, when the gate is disabled
  /// (`_speechDetector == null`) or the detector throws (logged), so a
  /// detector failure never kills a detection cycle. Same "never crash the
  /// loop" convention as [_onCycleTick].
  Future<Duration?> _detectedSpeech(AudioSnippet snippet) async {
    final detector = _speechDetector;
    if (detector == null) return null;
    try {
      final wavBytes = buildPcm16WavBytes(
        samples: snippet.samples,
        sampleRateHz: snippet.sampleRateHz,
      );
      final regions = await _sttChain.run(() async {
        final wavPath = await _sttInbox.stageWav(wavBytes);
        try {
          return await detector.detect(wavPath);
        } finally {
          // Leave the inbox as we found it: STT re-stages its own WAV when
          // the gate passes; a gated cycle leaves nothing behind either way.
          await _sttInbox.clearAll();
        }
      });
      var speech = Duration.zero;
      for (final region in regions) {
        speech += region.end - region.start;
      }
      return speech;
    } catch (e, s) {
      debugPrint(
          'DetectionEngine: speech gate failed — proceeding ungated: $e\n$s');
      return null;
    }
  }

  /// Which gate stopped this cycle, for the persisted event. The reliability gate lives in the
  /// dispatcher and reports itself on the classification it returns, so the
  /// engine reads it back from there; every classified cycle maps to null.
  ///
  /// [sourceSpeechGated] is not mapped here on purpose: a speech-gated cycle
  /// never reaches this path, because [_runGatedCycle] returns before any
  /// classification is asked for and stamps its own reason.
  static GateReason? _gateReasonOf(Classification classification) =>
      classification.source == sourceUnreliableTranscript
          ? GateReason.transcriptUnreliable
          : null;

  /// Persists a speech-gated cycle: the window held too
  /// little speech to be worth transcribing, so STT and the classifier never
  /// ran. The analysis DSP still runs (it is cheap and the event needs the
  /// window's RMS level + SNR summary) and the event is persisted
  /// difficulty=false (source `detector`, the [persistEvent] default). An
  /// EMPTY transcript-history line plus this cycle's SNR entry keep the
  /// per-cycle logs gapless, so History and the difficulty model still see the
  /// quiet window as a true negative. No NUI bundle is ever written for a
  /// gated cycle (difficulty=false). Returns a [PipelineResult] with an empty
  /// transcript and a [sourceSpeechGated] classification.
  ///
  /// With [transcribe] the window is still transcribed for the record and
  /// the transcript log, never classified; a
  /// failed transcription leaves it empty. So does a transcript the
  /// reliability gate would reject (Whisper on near-silence loops or
  /// overflows the detected speech): it is dropped rather than shown as a
  /// live transcript.
  Future<PipelineResult> _runGatedCycle(
    AudioSnippet snippet, {
    Duration? detectedSpeech,
    bool isFinal = false,
    bool transcribe = false,
  }) async {
    var transcript = const SttResult(transcript: '', latencyMs: 0);
    if (transcribe) {
      try {
        transcript = await _stt.transcribe(snippet);
        cfitLog('cycle stt_ms=${transcript.latencyMs} gated_final=yes');
      } catch (e) {
        debugPrint('DetectionEngine: the gated last cycle could not be '
            'transcribed: $e');
      }
      if (isUnreliableTranscript(transcript.transcript,
          detectedSpeech: detectedSpeech)) {
        transcript = SttResult(transcript: '', latencyMs: transcript.latencyMs);
      }
    }
    const classification = Classification(
      trouble: false,
      source: sourceSpeechGated,
      latencyMs: 0,
    );

    final analysisService = _analysis;
    AnalysisOutcome? outcome;
    if (analysisService != null) {
      outcome = analysisService.analyze(snippet);
      _lastOutcome = outcome;
      _transcriptLog.add(
        snippet.capturedAt.subtract(snippet.duration),
        snippet.capturedAt,
        transcript.transcript,
      );
      // Both logs stamped on the snippet's audio window, exactly as the
      // classified path does: a gated cycle's entries must slice into a
      // later bundle the same way (see [runOnce]).
      _snrLog.add(snippet.capturedAt, outcome.analysis.freqSummaryDb);
      await analysisService.persistEvent(
        snippet,
        outcome,
        difficulty: false,
        // This method IS the speech gate, so it names itself rather than
        // reading the classification back.
        gateReason: GateReason.speechGated,
        mic: micLabel,
      );
    }

    // A gated cycle is still a judged cycle, so a test session keeps it: its
    // transcript is EMPTY, which is the true record of a window that never
    // reached STT, unless the final test-session cycle was transcribed.
    _recordCycle(
      snippet: snippet,
      outcome: SessionRecorder.outcomeSpeechGated,
      detectedSpeech: detectedSpeech,
      gateReason: GateReason.speechGated.label,
      rawTranscript: transcript.transcript,
      rmsDbfs: outcome?.analysis.rmsDbfs,
      difficulty: false,
      isFinal: isFinal,
    );

    return PipelineResult(
      transcript: transcript,
      classification: classification,
      analysis: outcome,
    );
  }

  /// Auto-trigger NUI capture: reads the span
  ///
  ///   `[markedStart − retrospectWindow, markedEnd + post]`
  ///
  /// where `post = min(cycleTime − markedEnd, maxPostTriggerSeconds)`, then
  /// delegates to [_captureBundle]. So the bundle carries, in order: up to a
  /// retrospect window of PRE-context, the WHOLE judged window, and the audio
  /// that ran on AFTER it while STT and the classifier were still working.
  /// Returns null (no bundle recorded) when the recorder can't produce a
  /// span, or when the span holds none of the judged window.
  ///
  /// [markedStart]/[markedEnd] are the classified snippet's own audio window.
  /// [markedEnd] is still the bundle's [pointOfTime], its `point_of_time` and
  /// its directory name; it is no longer where the audio ends, so the covered
  /// window is anchored on the span's own end instead (`spanEndAt`, see
  /// [_captureBundle] and `NuiWriter.capture`).
  ///
  /// Why post-context at all: a bundle ending exactly at the judged window
  /// loses trouble that continues past it, although that audio is sitting in
  /// the ring buffer at capture time.
  /// Why pre-context measured from the judged window's START rather than its
  /// end: a judged window can itself be 60 s long, so a retrospect window
  /// ending at [markedEnd] would lie entirely inside it and the bundle would
  /// hold no context at all.
  ///
  /// This
  /// used to read at `offsetFromNewest: Duration.zero`, i.e. AFTER STT and
  /// classification had already run, so the bundle's audio ended at the
  /// post-STT instant and, once the lag reached the covered length, contained
  /// none of the judged window. The span is anchored on the judged window at
  /// both edges now, so that cannot come back: the post-context is a bounded
  /// extension of a window that starts before the trouble, not a window that
  /// drifts with the lag.
  Future<String?> _captureNui({
    required AnalysisOutcome outcome,
    required DateTime cycleTime,
    required DateTime markedStart,
    required DateTime markedEnd,
    required Classification classification,
    required int cueHits,
  }) async {
    // How far in the past the judged audio already is. Clamped at zero: a
    // negative lag is only reachable from a test wiring a pinned clock against
    // a live-clock snippet, and `readSpan` rejects a negative offset.
    final rawLag = cycleTime.difference(markedEnd);
    final lag = rawLag.isNegative ? Duration.zero : rawLag;
    // Everything after the judged window that this capture can still reach is
    // exactly the lag; keep it up to the cap.
    const cap = Duration(seconds: maxPostTriggerSeconds);
    final post = lag > cap ? cap : lag;
    final judged = markedEnd.difference(markedStart);
    final pre = Duration(seconds: settings.retrospectWindowSeconds);
    // The wall-clock instant the requested span ends at. The read offset is
    // what is left of the lag once the post-context is taken off it.
    final spanEndAt = markedEnd.add(post);
    final span = _readSpan(
      offsetFromNewest: lag - post,
      length: pre + judged + post,
    );
    // Both no-bundle branches are LOGGED, not silent. The NUI-capture
    // spec says a bundle is persisted for every trigger; these are the two
    // documented exceptions to that, and an operator who finds a difficulty
    // event with no NUI attached has to be able to see which one fired
    // instead of suspecting a lost write.
    if (span == null) {
      debugPrint('DetectionEngine: no NUI bundle, the recorder cannot '
          'produce a span read');
      return null;
    }
    final (coveredStart, coveredEnd) = _coveredWindow(span, spanEndAt);
    // The bundle is about the judged window. Holding none of it, however much
    // context is left, would make an unreviewable bundle with no
    // `marked_window`; record no bundle instead.
    final holdsJudgedAudio = span.coveredLength > Duration.zero &&
        coveredStart.isBefore(markedEnd) &&
        coveredEnd.isAfter(markedStart);
    if (!holdsJudgedAudio) {
      debugPrint('DetectionEngine: no NUI bundle, the judged audio is no '
          'longer in the buffer (classified snippet ended ${lag.inSeconds} s '
          'before capture, buffer holds nothing that far back)');
      return null;
    }
    // Partial coverage is captured, not skipped: the part of the judged
    // window that survived is what the operator has to hear. It is logged
    // because a short bundle otherwise looks like a mis-sized window rather
    // than a buffer that ran out.
    if (coveredStart.isAfter(markedStart) || coveredEnd.isBefore(markedEnd)) {
      final held = (coveredEnd.isBefore(markedEnd) ? coveredEnd : markedEnd)
          .difference(
              coveredStart.isAfter(markedStart) ? coveredStart : markedStart);
      debugPrint('DetectionEngine: NUI bundle holds ${held.inSeconds} s of '
          'the ${judged.inSeconds} s judged window; the rest had already '
          'rolled out of the buffer (lag ${lag.inSeconds} s)');
    }
    return _captureBundle(
      trigger: NuiTrigger.autodetected,
      span: span,
      pointOfTime: markedEnd,
      spanEndAt: spanEndAt,
      rmsDbfs: outcome.analysis.rmsDbfs,
      difficulty: true,
      markedStart: markedStart,
      markedEnd: markedEnd,
      // How this bundle came to exist, so review can show it. The evidence here is already
      // verified — the dispatcher downgrades an unsupported TROUBLE to
      // not-trouble, so an unverified claim never reaches a bundle.
      decision: NuiDecision(
        source: classification.source,
        latencyMs: classification.latencyMs,
        evidence: classification.evidence,
        // Null on an LLM verdict; on a fallback it says WHICH fallback, so a
        // bundle written while the LLM was busy with an earlier cycle reads
        // differently from one written because the LLM was too slow.
        reason: classification.reason,
      ),
      cueHits: cueHits,
    );
  }

  /// Begins a replay-based manual flag review: freezes
  /// an immutable RAM-only snapshot of the full available rolling buffer,
  /// plus an anchor timestamp, and suspends automatic detection cycles so
  /// replay through the speaker can't fire a bogus auto-trigger. The mic and
  /// rolling buffer keep running (capture continuity preserved).
  ///
  /// Returns null when capture isn't running or stop is in progress, or the
  /// wired recorder can't span-read (a fake double may not implement
  /// [SpanReadableSource]) — there is nothing to review in either case. Throws [StateError] if a
  /// session is already open: exactly one review runs at a time, and the
  /// caller must close (confirm or cancel) the previous one first.
  ///
  /// The returned [FlagReviewSession] owns all scrubbing/preview/confirm math
  /// against the frozen copy; closing it — its [FlagReviewSession.close], or
  /// [FlagReviewSession.confirmAt] which closes on success — resumes cycles
  /// and releases the snapshot.
  FlagReviewSession? beginFlagReview() {
    if (!_running || _stopping) return null;
    if (_activeSession != null) {
      throw StateError('a flag review session is already open — close it '
          'before beginning another');
    }
    final snapshot = _readSpan(
      offsetFromNewest: Duration.zero,
      length: _historyWindowFor(settings),
    );
    if (snapshot == null) return null;
    final session = FlagReviewSession._(
      engine: this,
      snapshot: snapshot,
      anchor: _now(),
    );
    _activeSession = session;
    _cyclesSuspended = true;
    return session;
  }

  /// Persists a confirmed manual flag for [FlagReviewSession.confirmAt].
  /// Writes a `source: user`, `difficulty: true` event when a store is wired,
  /// analysis event, backfilling the RMS level / SNR series from the most
  /// recent completed cycle ([_lastOutcome]), or no level + all-zero when no
  /// cycle has run, exactly as the superseded
  /// `flagManualNui` did. When `settings.nuiPersistenceEnabled`,
  /// also writes the event's `-manualflag` bundle from [span] — the frozen
  /// snapshot slice, so the persisted audio is exactly what was auditioned —
  /// through the shared [_captureBundle] path (transcript/SNR slicing,
  /// serialized writer capture, retention pass). Returns the bundle name, or
  /// null when persistence is off. [pointOfTime] is the wall-clock instant
  /// the marked position maps to (`anchor − (snapshotLength − position)`).
  Future<String?> _captureManualFlag({
    required SpanRead span,
    required DateTime pointOfTime,
  }) async {
    final outcome = _lastOutcome;
    final rmsDbfs = outcome?.analysis.rmsDbfs;
    final freqSummaryDb =
        outcome?.analysis.freqSummaryDb ?? List<double>.filled(8, 0.0);

    String? nuiRef;
    if (settings.nuiPersistenceEnabled) {
      nuiRef = await _captureBundle(
        trigger: NuiTrigger.manualflag,
        span: span,
        pointOfTime: pointOfTime,
        rmsDbfs: rmsDbfs,
        difficulty: true,
        // A manual flag marks an instant, not a window — the
        // position the operator confirmed, which is the covered END of the
        // sliced audio. Same start and end ⇒ a point mark.
        markedStart: pointOfTime,
        markedEnd: pointOfTime,
      );
    }

    final store = _analysis?.store;
    if (store != null) {
      await store.addEvent(AnalysisEvent(
        tsMillis: pointOfTime.millisecondsSinceEpoch,
        difficulty: true,
        rmsDbfs: rmsDbfs,
        freqSummaryDb: freqSummaryDb,
        source: EventSource.user,
        nuiRef: nuiRef,
        mic: micLabel,
      ));
    }

    return nuiRef;
  }

  /// Clears the active-session slot and resumes automatic cycles. Called from
  /// [FlagReviewSession.close] — the single funnel for both
  /// the confirm and cancel paths. A no-op if [session] isn't the active one
  /// (a stale close after the engine already force-closed on stop/dispose).
  /// Resuming only re-enables [_onCycleTick]: the periodic timer itself is
  /// owned by [start]/[stop], so cycles actually resume only while the engine
  /// is still running with a live [cycleInterval] timer; if this ran from
  /// [stop], the timer is already cancelled and clearing the flag is inert.
  void _endFlagReview(FlagReviewSession session) {
    if (!identical(_activeSession, session)) return;
    _activeSession = null;
    _cyclesSuspended = false;
  }

  /// Shared bundle-capture path for both triggers: slices
  /// [_transcriptLog]/[_snrLog] to the span's covered
  /// wall-clock window, writes the bundle via [_nuiWriter], runs
  /// retention, and returns the bundle name. Returns null — no
  /// bundle recorded — when the writer throws; a capture failure must not
  /// break the pipeline cycle or the
  /// flag action, so it's caught and logged here rather than propagated.
  Future<String?> _captureBundle({
    required NuiTrigger trigger,
    required SpanRead span,
    required DateTime pointOfTime,
    double? rmsDbfs,
    required bool difficulty,
    DateTime? spanEndAt,
    DateTime? markedStart,
    DateTime? markedEnd,
    NuiDecision? decision,
    int? cueHits,
  }) async {
    final (coveredStart, coveredEnd) =
        _coveredWindow(span, spanEndAt ?? pointOfTime);
    final lines = _transcriptLog.linesWithin(coveredStart, coveredEnd);
    // Severity: an auto trigger counts
    // the judged transcript it passes as [cueHits]; a manual flag marks an
    // instant, so the lines its bundle covers are its window.
    final hits =
        cueHits ?? _dispatcher.cueHitCount(lines.map((l) => l.text));
    final NuiBundleResult bundle;
    try {
      bundle = await _nuiWriter.capture(
        trigger: trigger,
        span: span,
        pointOfTime: pointOfTime,
        spanEndAt: spanEndAt,
        transcriptLines: lines,
        rmsDbfs: rmsDbfs,
        difficulty: difficulty,
        snrSeries: _snrLog
            .entriesWithin(coveredStart, coveredEnd)
            .map((e) => e.snrDb)
            .toList(),
        markedStart: markedStart,
        markedEnd: markedEnd,
        decision: decision,
        severity: nuiSeverityOf(hits, rmsDbfs),
        mic: micLabel,
      );
    } catch (e, s) {
      debugPrint('DetectionEngine: NUI capture failed '
          '(${trigger.dirSuffix}), event persisted without a bundle: '
          '$e\n$s');
      return null;
    }
    // Never prune the bundle this very call just wrote (see [_pruneRetention]).
    await _pruneRetention(keepBundle: bundle.bundleName);
    return bundle.bundleName;
  }

  /// Mirrors `NuiWriter.capture`'s own covered-window calc (see its
  /// doc) so the transcript/SNR slices [_captureBundle] hands it are
  /// already trimmed to exactly what the bundle will cover.
  ///
  /// [spanEndAt] is the wall-clock instant [span]'s *requested* end
  /// corresponds to, which is NOT the bundle's point of time for an auto
  /// trigger any more: the span runs on
  /// past the judged window into the post-trigger audio, so it is
  /// `markedEnd + post` there, and `flagTime − offset` for a manual flag,
  /// whose span still ends at the confirmed position.
  (DateTime, DateTime) _coveredWindow(SpanRead span, DateTime spanEndAt) {
    final coveredEnd =
        spanEndAt.add(span.requestedOffset - span.coveredOffset);
    final coveredStart = coveredEnd.subtract(span.coveredLength);
    return (coveredStart, coveredEnd);
  }

  /// Retention sweep: after any successful
  /// bundle capture, prunes bundles beyond the operator-configured
  /// `settings.nuiRetentionMaxBundles` cap and nulls the pruned names'
  /// store references so no row keeps pointing at a bundle that no longer
  /// exists on disk. A failure here must not break the capture that
  /// triggered it — caught and logged, same convention as [_captureBundle]'s
  /// own writer failure.
  ///
  /// [keepBundle] is the bundle whose capture triggered this pass. It is
  /// excluded from the prune because a bundle is named by its point of time,
  /// so a
  /// manual flag confirmed at a position minutes back sorts oldest the instant
  /// it lands and this pass would otherwise delete the very bundle whose name
  /// [_captureBundle] is about to record on the analysis event.
  Future<void> _pruneRetention({String? keepBundle}) async {
    try {
      final pruned = await _nuiWriter.enforceRetention(
        cap: settings.nuiRetentionMaxBundles,
        keepBundle: keepBundle,
      );
      final store = _analysis?.store;
      if (store != null) {
        for (final name in pruned) {
          await store.nullNuiRef(name);
        }
      }
    } catch (e, s) {
      debugPrint(
          'DetectionEngine: NUI retention enforcement failed: $e\n$s');
    }
  }

  /// The retrospect-window PCM span from [_recorder], or null when the
  /// wired [RecordingSource] doesn't support span reads — a
  /// fake test double may not implement [SpanReadableSource].
  SpanRead? _readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  }) {
    final frozen = _frozenSpan;
    final frozenAt = _frozenAt;
    if (frozen != null && frozenAt != null) {
      return _readFrozenSpan(frozen, frozenAt,
          offsetFromNewest: offsetFromNewest, length: length);
    }
    final recorder = _recorder;
    // `SpanReadableSource` isn't a subtype of `RecordingSource` — the two
    // are unrelated capability interfaces a concrete recorder may or may
    // not implement both of — so an `is` check alone doesn't promote
    // `recorder`; the cast is guarded by the check just above it.
    if (recorder is! SpanReadableSource) return null;
    return (recorder as SpanReadableSource)
        .readSpan(offsetFromNewest: offsetFromNewest, length: length);
  }

  /// A span read against [_frozenSpan], with the live ring's semantics:
  /// [offsetFromNewest] counts back from NOW, as every caller
  /// computes it, not from the copy's newest sample, which is [frozenAt].
  /// Whatever of the requested range lies outside the copy (after the stop,
  /// or older than the ring held) is clamped away and reported through the
  /// covered fields exactly as [RingBuffer.readSpan] reports it, so
  /// [_coveredWindow] places the result on the wall clock unchanged. Samples
  /// are sliced in proportion to the copy's covered length.
  SpanRead _readFrozenSpan(
    SpanRead frozen,
    DateTime frozenAt, {
    required Duration offsetFromNewest,
    required Duration length,
  }) {
    final copyEnd = frozenAt.subtract(frozen.coveredOffset);
    final copyStart = copyEnd.subtract(frozen.coveredLength);
    final wantEnd = _now().subtract(offsetFromNewest);
    final wantStart = wantEnd.subtract(length);
    var end = wantEnd.isAfter(copyEnd) ? copyEnd : wantEnd;
    final start = wantStart.isBefore(copyStart) ? copyStart : wantStart;
    if (end.isBefore(start)) end = start;
    final n = frozen.samples.length;
    final totalUs = frozen.coveredLength.inMicroseconds;
    int indexAt(DateTime t) => totalUs <= 0
        ? 0
        : (t.difference(copyStart).inMicroseconds * n / totalUs)
            .round()
            .clamp(0, n);
    final i0 = indexAt(start);
    final i1 = indexAt(end);
    return SpanRead(
      samples: frozen.samples.sublist(i0, i1 < i0 ? i0 : i1),
      sampleRateHz: frozen.sampleRateHz,
      requestedOffset: offsetFromNewest,
      requestedLength: length,
      coveredOffset: offsetFromNewest + wantEnd.difference(end),
      coveredLength: end.difference(start),
      clamped: start != wantStart || end != wantEnd,
    );
  }

  /// Copies the whole ring before the recorder's stop clears it, so the
  /// final phase can still cut bundles. The request is longer
  /// than any ring; the recorder clamps it to what it holds. Null when the
  /// recorder cannot span-read, in which case no bundle was possible anyway.
  void _freezeSpan() {
    final recorder = _recorder;
    if (recorder is! SpanReadableSource) return;
    try {
      _frozenSpan = (recorder as SpanReadableSource).readSpan(
          offsetFromNewest: Duration.zero, length: const Duration(hours: 1));
      _frozenAt = _now();
    } catch (e, s) {
      debugPrint('DetectionEngine: could not copy the ring at stop, the '
          'final phase writes no bundle: $e\n$s');
    }
  }

  /// Stop capture and finish in-flight and available remaining audio. Order:
  ///   1. Cancel the periodic cycle timer and forget a missed tick, so the
  ///      tick loop ends after the cycle it is in; close an open flag review.
  ///   2. Copy the tail, the audio since the last judged window, out of the
  ///      ring buffer, unless the mic is dead or cycles were suspended for a
  ///      flag review, and the whole ring when step 4 has work, so
  ///      a cycle that fires there can still cut its bundle.
  ///      Before step 3, because the recorder's stop clears the buffer.
  ///   3. Recorder stop (releases the mic) and foreground service stop (the
  ///      notification disappears): the device stops listening the moment
  ///      stop is pressed.
  ///   4. The final phase, bounded by [defaultFinalPhaseTimeout]: await the
  ///      cycle in flight, then judge the tail as one last cycle when it is
  ///      at least [minSpeechForClassify] long. [status] reports
  ///      `finishing` meanwhile.
  ///   5. Dispatcher reset, classifier release, inbox sweep to clean up files
  ///      left by a mid-inference crash.
  ///   6. Not running, with the stop reason.
  /// Steps 3 and 5 each wait at most [defaultTeardownStepTimeout] per step.
  ///
  /// With [keepProcessing] the processing lease taken at step 3 stays held
  /// after stop returns, so the caller can start the after-stop pass without
  /// a gap and must then call [releaseProcessingLease]. Without it the lease
  /// is released before stop returns.
  Future<void> stop({bool keepProcessing = false}) async {
    // `!_running` alone is not enough: it is only cleared in the `finally`
    // below, so two overlapping calls both got past it and both ran teardown.
    // Reachable from the mic-loss path and from an operator stop landing on
    // top of it.
    if (!_running || _stopping) return;
    _stopping = true;
    try {
      await _stopLocked();
    } finally {
      _stopping = false;
      if (!keepProcessing) await releaseProcessingLease();
    }
  }

  /// Gives back the processing lease [stop] took. Idempotent; a no-op when no
  /// lease is held.
  Future<void> releaseProcessingLease() async {
    if (!_leaseHeld) return;
    _leaseHeld = false;
    try {
      await _keeper?.release();
    } catch (e) {
      debugPrint('DetectionEngine: processing lease release failed: $e');
    }
  }

  Future<void> _stopLocked() async {
    // Cycles waiting for models that will not come in time give up.
    final gate = _modelsGate;
    if (gate != null && !gate.isCompleted) {
      gate.completeError(StateError('session ended'));
    }
    _cycleTimer?.cancel();
    _cycleTimer = null;
    // Forget a tick missed under load: the tick loop then ends
    // after the cycle it is in, and the final phase below judges whatever
    // that catch-up cycle would have.
    _tickMissed = false;
    // Read BEFORE the flag review is closed: closing it clears the
    // suspension, and a remainder that overlaps a review may hold replayed
    // speech, which is never judged.
    final suspended = _cyclesSuspended || _activeSession != null;
    // Force-close any open flag review so its frozen snapshot is
    // released and the active-session slot cleared. The timer's already
    // cancelled above, so the resume this funnels through [_endFlagReview] is
    // inert on scheduling — it only releases the session.
    await _activeSession?.close();
    // `_running` is cleared even when teardown throws. The steps rethrow the
    // first failure they collected, and leaving `_running` true behind it puts
    // the engine back in the state that change exists to eliminate: `isRunning`
    // true, so the master switch still reads "Capture on", with the recorder
    // already released underneath. The error still propagates, and the
    // fine-tune hook below is still skipped on that path, exactly as before.
    try {
      final teardown = _TeardownSteps(_teardownStepTimeout);
      // The remainder, copied out before the recorder's stop clears the
      // buffer. None from a dead mic, whose buffer is a
      // frozen window rather than the last minute, and none while cycles
      // were suspended.
      final tail = (_running && _modelsReady && !suspended && _micFailure() == null)
          ? await _copyTail()
          : null;
      // The ring itself, for the bundles the final phase may still cut, only
      // when there is a final phase.
      if (tail != null || _activeCycles.isNotEmpty) _freezeSpan();
      await teardown.run('recorder stop', _recorder.stop);
      await teardown.run('mic route release', _releaseMic);
      final keeper = _keeper;
      if (keeper == null) {
        await teardown.run('foreground service stop', _capture.stop);
      } else {
        // Lease first, service never released: the keeper adopts capture's
        // running service (relabelled, same notification) so the final cycle
        // and the pass behind it are never without a foreground service.
        _leaseHeld = true;
        await teardown.run('processing lease',
            () => keeper.acquire('Finishing the recording', adoptRunning: true));
      }
      try {
        await _finishCycles(tail);
      } finally {
        // An abandoned cycle that fires later finds no copy and writes no
        // bundle, logged by [_captureNui] like a ring that ran out.
        _frozenSpan = null;
        _frozenAt = null;
      }
      // The cycle writes are queued behind the cycles, not inside them. Wait
      // for them, so every judged cycle is on disk when stop() returns and
      // the History index and the review pass built right after it see it
      // Bounded like every step.
      final recorder = _sessionRecorder;
      if (recorder != null) {
        await teardown.run('session recording', recorder.drain);
      }
      // The classifier's own in-flight slot, released after the final phase
      // and at the same moment the model is.
      // `GemmaClassifier.release()` below can leave a synchronous
      // `getResponse()` waiting on a platform reply that will never come: the
      // one case where the slot's holder never reports back at all.
      _dispatcher.reset();
      await _releaseModels(teardown);
      teardown.rethrowFirst();
    } finally {
      _running = false;
      _cycleInFlight = false;
    }
    // Say WHY the session ended, before the fine-tune, so a listener sees the
    // switch flip as soon as capture is actually down rather than after a
    // training pass. No battery fields: a session that is over has nothing to
    // warn about.
    // Built fresh, so `finishing` is cleared with it.
    status.value = EngineStatus(
      running: false,
      stopReason: _pendingStopReason,
      coverageGapTotal: _coverageGapTotal,
    );
    _pendingStopReason = EngineStopReason.operator;
    _tickMissed = false;
    // Teardown above is identical in every flag combination; only the
    // train-on-stop hook is gated (`FeatureFlags.difficultyFineTune`).
    if (_difficultyFineTune) await _fineTuneOnStop();
  }

  /// The audio since the last judged window, copied out of the ring buffer,
  /// or null when there is too little of it to judge.
  ///
  /// The length is the one any cycle would ask for now, so the remainder is
  /// extended to the chunk window and held to [maxJudgedWindow] exactly as
  /// every other cycle is. The minimum applies to the NEW audio, not to the
  /// window: the chunk-window floor would otherwise turn a one-second sliver
  /// into a thirty-second window of audio that was already judged. It is
  /// checked on the clock before the copy, so a sliver costs no copy, and
  /// again on the copy itself: on the stretch between the last judged end and
  /// the copy's own end, and on the copy's length, which a buffer holding
  /// less than asked (a stop moments after start) clamps. A read failure is
  /// logged and judges nothing: it must not keep the mic open.
  ///
  /// A recorded test session takes a remainder from [minTestSessionTail] on
  /// so a short spoken test still gets its text.
  Future<AudioSnippet?> _copyTail() async {
    final since = _lastJudgedEnd;
    final minTail = testSessionRecordingEnabled
        ? minTestSessionTail
        : minSpeechForClassify;
    if (since != null && _now().difference(since) < minTail) {
      return null;
    }
    try {
      final tail =
          await _recorder.latestSnippet(length: _requestedWindowLength());
      final fresh =
          since == null ? tail.duration : tail.capturedAt.difference(since);
      if (fresh < minTail || tail.duration < minTail) {
        return null;
      }
      return tail;
    } catch (e, s) {
      debugPrint('DetectionEngine: could not copy the audio left at stop, '
          'judging none of it: $e\n$s');
      return null;
    }
  }

  /// The final phase of [stop]: wait for the cycles in flight, then judge [tail] through the same
  /// body every cycle runs. Both together are bounded by
  /// [_finalPhaseTimeout]; past it the work is abandoned and logged by name,
  /// never surfaced as a stop error. A failed cycle is logged,
  /// never rethrown: a stop does not fail because a cycle did.
  Future<void> _finishCycles(AudioSnippet? tail) async {
    if (_activeCycles.isEmpty && tail == null) return;
    status.value = status.value.copyWith(finishing: true);
    final inFlight = List<Future<PipelineResult>>.of(_activeCycles);
    try {
      await Future<void>(() async {
        for (final cycle in inFlight) {
          // The cycle's own caller reports its failure (the tick loop logs
          // it, the debug button renders it); here it only has to be over.
          await cycle.then((_) {}, onError: (Object _) {});
        }
        if (tail == null) return;
        debugPrint('DetectionEngine: final cycle judges '
            '${tail.duration.inSeconds} s of audio at stop');
        try {
          await _judge(tail, isFinal: true);
        } catch (e, s) {
          debugPrint('DetectionEngine: final cycle failed: $e\n$s');
        }
      }).timeout(_finalPhaseTimeout);
    } on TimeoutException {
      debugPrint('DetectionEngine: final phase "finish cycles" still not '
          'done after ${_finalPhaseTimeout.inMilliseconds} ms; abandoning the '
          'wait and continuing teardown');
    }
  }

  /// Fine-tune the difficulty model from the accumulated real events after
  /// capture teardown — session end is a
  /// natural quiet moment. A no-op when no [AnalysisService]/model store is
  /// wired (the detection-only pipeline) or, inside the trainer, when the store
  /// holds zero events. A training failure must never break [stop] — caught
  /// and logged, the same failure-isolation convention as [_pruneRetention].
  Future<void> _fineTuneOnStop() async {
    final analysis = _analysis;
    final modelStore = analysis?.modelStore;
    if (analysis == null || modelStore == null) return;
    try {
      // Same wait ceiling as the teardown steps:
      // a healthy fine-tune is milliseconds, and a wedged one must not keep
      // stop() from returning. The existing catch logs the TimeoutException.
      await _trainDifficulty(
        store: analysis.store,
        model: analysis.model,
        modelStore: modelStore,
      ).timeout(_teardownStepTimeout);
    } catch (e, s) {
      debugPrint('DetectionEngine: difficulty fine-tune on stop failed: $e\n$s');
    }
  }

  /// Ceiling on how long [stop] WAITS for any single teardown step before
  /// logging the step by name and moving on.
  ///
  /// A step that exceeds it is abandoned, not cancelled: `Future.timeout`
  /// only stops the wait, the underlying work keeps running and may finish
  /// later, harmlessly. Every step is safe to abandon:
  ///
  /// * recorder / foreground-service stop: the platform call either lands
  ///   late or dies with the process; nothing downstream reads its result.
  /// * classifier release: [GemmaClassifier.release] detaches the model
  ///   handle synchronously before its first await, so a late close cannot
  ///   race a new warm-up.
  /// * inbox sweep: the startup sweep and each transcription's own
  ///   `finally` sweep cover anything a skipped stop-time sweep leaves.
  ///
  /// A review transcription can hold the shared [SttSerialChain] and delay
  /// the stop-time inbox sweep. The timeout bounds the wait for each step.
  static const Duration defaultTeardownStepTimeout = Duration(seconds: 5);

  /// Ceiling on how long [stop] WAITS for its final phase, the cycle in
  /// flight plus the final cycle over the unjudged remainder, before logging
  /// the phase by name and moving on to the release steps.
  ///
  /// One budget for the phase as a whole allows time for the cycle in flight
  /// and the final cycle. Abandoned, not cancelled, like every teardown step:
  /// the cycle keeps running, the classifier is released under it, and it dies
  /// with the same log line an interrupted cycle died with before this phase
  /// existed. The mic and the foreground service are released BEFORE this
  /// phase, so the ceiling never delays them.
  static const Duration defaultFinalPhaseTimeout = Duration(seconds: 180);

  /// Teardown on a failed [start]: every step at once, no final phase, since
  /// no cycle can have run.
  Future<void> _safeStop() async {
    final teardown = _TeardownSteps(_teardownStepTimeout);
    await teardown.run('recorder stop', _recorder.stop);
    await teardown.run('mic route release', _releaseMic);
    await teardown.run('foreground service stop', _capture.stop);
    await _releaseModels(teardown);
    teardown.rethrowFirst();
  }

  /// The release half of teardown: classifier release, then the inbox sweep.
  /// After the final phase
  /// on [stop], so a cycle still judging keeps its model and its inbox.
  Future<void> _releaseModels(_TeardownSteps teardown) async {
    // Give the LLM's device memory back (GemmaClassifier.release): `start()`
    // warms the model up, so stopping releases it rather than retaining its
    // allocation while idle. Wrapped like every other teardown step: a release
    // failure must not stop the rest of teardown. Skipped entirely when no
    // classifier is wired (`FeatureFlags.slmClassification` off): nothing
    // was ever warmed up, so there is nothing to give back.
    final gemma = _gemma;
    if (gemma != null) await teardown.run('classifier release', gemma.release);
    await teardown.run('stt inbox sweep', _sttInbox.clearAll);
  }

  /// Release the recorder (closes the underlying `AudioRecorder`).
  /// Call when the app is shutting down.
  Future<void> dispose() async {
    if (_running) await stop();
    // Defensive: begin requires _running and stop() already force-closes, so
    // a session can't normally outlive a running engine — but never leak a
    // frozen snapshot on an unusual teardown path.
    await _activeSession?.close();
    await _recorder.dispose();
    if (_micRouter?.acquired ?? false) {
      try {
        await _releaseMic();
      } catch (e) {
        debugPrint('DetectionEngine: mic route release failed: $e');
      }
    }
    if (_ownsAnalysis) await _analysis?.dispose();
  }
}

/// Thrown inside the background model warmup to leave it when its session
/// ended; never reaches a caller.
class _SessionEnded implements Exception {
  const _SessionEnded();
}

/// Runs [DetectionEngine]'s teardown steps, each behind the per-step wait
/// ceiling, and keeps the first failure. The final phase sits between the
/// microphone and model release steps.
class _TeardownSteps {
  final Duration _timeout;
  Object? _firstError;
  StackTrace? _firstStack;

  _TeardownSteps(this._timeout);

  Future<void> run(String step, Future<void> Function() op) async {
    try {
      await op().timeout(_timeout);
    } on TimeoutException {
      // Deliberately NOT folded into the first error: the step was abandoned,
      // not failed (see [DetectionEngine.defaultTeardownStepTimeout]): it may
      // still complete behind this wait, and surfacing it as a stop error
      // would replace the states stop() DID change with a timeout banner.
      debugPrint('DetectionEngine: teardown step "$step" still not done '
          'after ${_timeout.inMilliseconds} ms; abandoning the wait and '
          'continuing teardown');
    } catch (e, s) {
      _firstError ??= e;
      _firstStack ??= s;
    }
  }

  /// Rethrows the first failure any step reported, if one did.
  void rethrowFirst() {
    final error = _firstError;
    if (error != null) Error.throwWithStackTrace(error, _firstStack!);
  }
}

/// A replay-based manual-flag review over a frozen RAM snapshot of the
/// rolling buffer. Created only by
/// [DetectionEngine.beginFlagReview]; exactly one is open at a time.
///
/// At creation the engine froze [snapshotSamples] (an immutable copy of the
/// full available buffer at that instant) plus an [_anchor] wall-clock time,
/// and suspended automatic detection cycles. All previewing and the final
/// bundle slice operate on the frozen copy, so the live buffer rolling on
/// underneath — or a slow decision — can neither shift the scrubber nor lose
/// the marked audio: what the user auditions is exactly what gets persisted.
/// The copy (≈5.8 MB at the 180 s default, ≤18.75 MB at the 600 s cap) is
/// held only while the session is open and dropped by [close].
class FlagReviewSession {
  final DetectionEngine _engine;

  /// The frozen buffer copy. Nulled by [close] to release the PCM; every
  /// accessor goes through [_requireOpen].
  SpanRead? _snapshot;

  /// Engine-clock instant the snapshot's newest sample corresponds to — a
  /// mark position `p` (from the snapshot start) maps back to
  /// `anchor − (snapshotLength − p)` in wall-clock time.
  final DateTime _anchor;

  /// Kept as scalars (not read back off [_snapshot]) so they stay valid
  /// after [close] drops the PCM.
  final int _sampleRateHz;
  final Duration _snapshotLength;

  bool _closed = false;

  FlagReviewSession._({
    required DetectionEngine engine,
    required SpanRead snapshot,
    required DateTime anchor,
  })  : _engine = engine,
        _snapshot = snapshot,
        _anchor = anchor,
        _sampleRateHz = snapshot.sampleRateHz,
        _snapshotLength = snapshot.coveredLength;

  /// The frozen PCM (oldest first), covering [snapshotLength] back from the
  /// instant the review opened. Immutable for the session's lifetime.
  List<int> get snapshotSamples => _requireOpen().samples;

  int get sampleRateHz => _sampleRateHz;

  /// Covered length of the frozen span — the scrubber's full range.
  Duration get snapshotLength => _snapshotLength;

  bool get isClosed => _closed;

  SpanRead _requireOpen() {
    final snapshot = _snapshot;
    if (_closed || snapshot == null) {
      throw StateError('flag review session is closed');
    }
    return snapshot;
  }

  /// The span a flag at [position] (measured from the snapshot START) would
  /// cover: the retrospect window ending at [position], clamped to the
  /// snapshot start, sliced from the frozen PCM. Pure math — touches no
  /// engine state and writes nothing. The returned [SpanRead] carries the
  /// requested/covered offsets, lengths, and clamp flag exactly like every
  /// other [SpanRead] consumer, so [DetectionEngine] and [NuiWriter]
  /// anchor the covered wall-clock window off it unchanged. Throws
  /// [ArgumentError] unless `0 ≤ position ≤ snapshotLength`, and [StateError]
  /// if the session is closed.
  SpanRead previewAt(Duration position) {
    final snapshot = _requireOpen();
    if (position < Duration.zero || position > _snapshotLength) {
      throw ArgumentError.value(
        position,
        'position',
        'must be between Duration.zero and the snapshot length '
            '($_snapshotLength)',
      );
    }
    final retrospect =
        Duration(seconds: _engine.settings.retrospectWindowSeconds);
    final samples = snapshot.samples;
    final n = samples.length;
    // The mark end, in snapshot sample indices measured from the start
    // (oldest sample). `position` is validated in range, so this lands in
    // [0, n]; clamp defensively against duration↔sample rounding.
    final endIdx = math.min(n, math.max(0, _samplesFor(position)));
    final requestedStart = endIdx - _samplesFor(retrospect);
    final startIdx = math.max(0, requestedStart);
    final slice =
        startIdx < endIdx ? samples.sublist(startIdx, endIdx) : const <int>[];
    // The end edge never clamps here (position ≤ snapshotLength), so the
    // requested end equals the covered end and their offsets-from-newest
    // coincide — which makes the covered-window anchor reduce cleanly to
    // `pointOfTime` at the [confirmAt]/[_captureBundle] call site.
    final offsetFromNewest = _durationFor(n - endIdx);
    return SpanRead(
      samples: slice,
      sampleRateHz: _sampleRateHz,
      requestedOffset: offsetFromNewest,
      requestedLength: retrospect,
      coveredOffset: offsetFromNewest,
      coveredLength: _durationFor(endIdx - startIdx),
      clamped: startIdx != requestedStart,
    );
  }

  /// Confirms the flag at [position] (from the snapshot start): persists the
  /// `source: user` event and, when persistence is enabled, the
  /// `-manualflag` bundle sliced from the frozen snapshot, then
  /// closes the session (confirm implies close). Returns the bundle name, or
  /// null when persistence is off. Throws [StateError] if already closed and
  /// [ArgumentError] on an out-of-range [position] — both surfaced by the
  /// [previewAt] call that builds the slice, before any persistence happens.
  Future<String?> confirmAt(Duration position) async {
    final span = previewAt(position);
    final pointOfTime = _anchor.subtract(_snapshotLength - position);
    final ref = await _engine._captureManualFlag(
      span: span,
      pointOfTime: pointOfTime,
    );
    await close();
    return ref;
  }

  /// Ends the review: idempotent, drops the frozen snapshot, and
  /// resumes automatic cycles via the engine (which only actually resumes
  /// them while the engine is still running with a live cycle timer — see
  /// [DetectionEngine._endFlagReview]). The confirm and cancel paths both
  /// funnel through here, as does the engine's defensive force-close on
  /// stop/dispose.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _snapshot = null;
    _engine._endFlagReview(this);
  }

  int _samplesFor(Duration d) => (d.inMilliseconds * _sampleRateHz) ~/ 1000;

  Duration _durationFor(int samples) =>
      Duration(milliseconds: (samples * 1000) ~/ _sampleRateHz);
}

/// Convenience: clear the STT inbox at app startup. Called from
/// main.dart so a process kill mid-inference doesn't leave stale
/// audio bytes from a previous session. Idempotent.
Future<void> clearStaleSttInbox() async {
  await SttInbox().clearAll();
}
