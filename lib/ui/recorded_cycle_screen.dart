import 'dart:async';

import 'package:flutter/material.dart';

import '../features/analysis/noise_level.dart';
import '../features/audio_capture/mic_route.dart';
import '../detection_engine.dart' show DetectionEngine;
import '../features/nuis/cycle_flagger.dart';
import '../features/nuis/nui_transcription_service.dart';
import '../features/nuis/session_recorder.dart';
import '../features/nuis/snippet_player.dart';
import '../features/nuis/transcript_format.dart'
    show
        liveTranscriptHeading,
        transcriptHeading,
        transcriptModelName,
        turboTranscriptHeading;
import '../features/storage/analysis_store.dart';
import 'format.dart';
import 'turbo_transcribe.dart';

/// `m:ss`, the same convention the NUI review transport and the flag sheet
/// use: minutes unpadded, seconds zero-padded.
String _mmss(Duration d) {
  final minutes = d.inMinutes;
  final seconds = d.inSeconds.remainder(60).abs().toString().padLeft(2, '0');
  return '$minutes:$seconds';
}

/// Local wall-clock `yyyy-MM-dd HH:mm:ss`. The stored cycle names itself in
/// UTC; an operator reviewing a session thinks in local time, and the
/// History row beside it already reads local. Shared with the NUI detail's
/// context rows, so one cycle reads the same on both surfaces.
String localCycleStamp(DateTime instant) {
  final local = instant.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

/// What a cycle without a live transcript says instead: the measured speech
/// against the gate's minimum, or the reliability gate.
String noLiveTranscriptLine(RecordedCycle cycle) {
  String secs(Duration d) => (d.inMilliseconds / 1000).toStringAsFixed(1);
  final speech = cycle.detectedSpeech;
  return switch (cycle.outcome) {
    SessionRecorder.outcomeSpeechGated => 'No live transcript: '
        '${speech == null ? 'speech not measured' : '${secs(speech)} s speech detected'}'
        ', minimum ${secs(DetectionEngine.minSpeechForClassify)} s.',
    SessionRecorder.outcomeTranscriptUnreliable =>
      'No live transcript: judged unreliable.',
    _ => 'No live transcript.',
  };
}

/// Outcome names as the operator reads them. The wire values stay exactly
/// what the directory holds (they are what a host replay sorts on); only the
/// spelling changes here. Shared with the NUI detail's context rows.
String cycleOutcomeLabel(String outcome) => switch (outcome) {
      SessionRecorder.outcomeSpeechGated => 'no transcript: under '
          '${DetectionEngine.minSpeechForClassify.inSeconds} s speech',
      SessionRecorder.outcomeTranscriptUnreliable =>
        'no transcript: unreliable',
      SessionRecorder.outcomeClean => 'clean',
      SessionRecorder.outcomeDifficult => 'difficult, no bundle',
      SessionRecorder.outcomeFired => 'difficult, bundle written',
      _ => outcome,
    };

/// One stored test-session cycle: play it, read what the pipeline decided,
/// and flag it as an NUI after the fact.
///
/// Reached from a History row whose event time matches a stored cycle. This
/// runs with capture off and no engine: the audio comes off disk and the
/// flag goes through [CycleFlagger], not through the engine's live
/// manual-flag path.
///
/// A cycle that already has an NUI stays flaggable; the linker
/// line names that NUI.
class RecordedCycleScreen extends StatefulWidget {
  /// The cycle to open. The screen steps away from it through
  /// [SessionRecorder.indexCycles]'s per-session order, so this is a
  /// starting point, not the screen's whole subject.
  final RecordedCycleRef cycleRef;
  final AnalysisStore store;
  final CycleFlagger flagger;
  final SnippetPlayer Function() playerFactory;

  /// Reads the session index that gives this screen its previous/next steps.
  /// Read only; the screen never
  /// records.
  final SessionRecorder sessionRecorder;

  /// Resolves the NUI bundle this cycle belongs to, for the one line under
  /// the header.
  final CycleNuiLinker linker;

  /// Opens the NUI named by that line. A callback rather than a direct push
  /// of the detail screen, so this file does not import the NUI screens that
  /// already import it; both call sites supply one. Null renders the line as
  /// plain text.
  final void Function(String bundleName)? onOpenNui;

  /// Makes the after-the-fact transcript of a cycle without a live one;
  /// the shell shares its one instance.
  final NuiTranscriptionService transcriptionService;

  RecordedCycleScreen({
    super.key,
    required this.cycleRef,
    required this.store,
    CycleFlagger? flagger,
    SnippetPlayer Function()? playerFactory,
    SessionRecorder? sessionRecorder,
    CycleNuiLinker? linker,
    NuiTranscriptionService? transcriptionService,
    this.onOpenNui,
  })  : transcriptionService =
            transcriptionService ?? NuiTranscriptionService(),
        flagger = flagger ?? CycleFlagger(),
        playerFactory = playerFactory ?? JustAudioSnippetPlayer.new,
        sessionRecorder = sessionRecorder ?? SessionRecorder(),
        linker = linker ?? CycleNuiLinker();

  @override
  State<RecordedCycleScreen> createState() => _RecordedCycleScreenState();
}

class _RecordedCycleScreenState extends State<RecordedCycleScreen> {
  /// The cycle currently open, which the previous/next controls move. Starts at
  /// [RecordedCycleScreen.cycleRef].
  late RecordedCycleRef _ref = widget.cycleRef;

  RecordedCycle? _cycle;
  String? _loadError;

  /// The session index, for the steps. Loaded once: the tree cannot change
  /// while this screen is up, because recording only happens during capture.
  SessionCycleIndex _index = SessionCycleIndex.empty;

  /// The bundle this cycle belongs to, or null when none does or the lookup
  /// has not landed yet.
  CycleNuiLink? _link;

  late final SnippetPlayer _player = widget.playerFactory();
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration?>? _durationSub;
  StreamSubscription<void>? _completedSub;

  bool _playing = false;
  Duration _position = Duration.zero;
  Duration? _duration;
  bool _completed = false;
  bool _dragging = false;
  double _dragPositionMs = 0;

  /// Whether the operator has played or scrubbed at all. False means the
  /// flag refers to the cycle as a whole, whose instant is its window end,
  /// not to position zero, which would mark the very start of
  /// audio nobody listened to.
  bool _touched = false;

  /// The bundle a flag from this screen produced, or null before one.
  /// Non-null disables the button: one open, one flag.
  String? _flaggedBundle;
  bool _flagging = false;
  String? _flagError;

  /// The after-the-fact transcription.
  bool _transcribing = false;
  String? _transcribeError;

  // On-demand Turbo run.
  bool _turboBusy = false;
  String? _turboProgress;
  String? _turboError;

  Future<void> _transcribeTurbo(RecordedCycle cycle) async {
    if (_turboBusy) return;
    final service = widget.transcriptionService;
    if (!await confirmTurboRun(context, service) || !mounted) return;
    setState(() {
      _turboBusy = true;
      _turboError = null;
      _turboProgress = null;
    });
    try {
      await service.transcribeCycleWithTurbo(
        cycleDirPath: cycle.ref.dirPath,
        audioPath: cycle.audioPath,
        audioFormat: cycle.audioFormat,
        onDownload: (received, total) {
          if (!mounted) return;
          setState(() => _turboProgress = turboDownloadLine(received, total));
        },
      );
      final reread = await RecordedCycle.read(cycle.ref);
      if (!mounted || cycle.ref.cycleName != _ref.cycleName) return;
      setState(() => _cycle = reread);
    } catch (e) {
      debugPrint('RecordedCycleScreen: turbo transcription failed: $e');
      if (mounted) setState(() => _turboError = turboFailedLine);
    } finally {
      if (mounted) setState(() => _turboBusy = false);
    }
  }

  Future<void> _transcribe(RecordedCycle cycle) async {
    setState(() {
      _transcribing = true;
      _transcribeError = null;
    });
    try {
      await widget.transcriptionService.transcribeCycle(
        cycleDirPath: cycle.ref.dirPath,
        audioPath: cycle.audioPath,
        audioFormat: cycle.audioFormat,
      );
      final reread = await RecordedCycle.read(cycle.ref);
      if (!mounted || cycle.ref.cycleName != _ref.cycleName) return;
      setState(() => _cycle = reread);
    } catch (e) {
      debugPrint('RecordedCycleScreen: transcription failed: $e');
      if (!mounted || cycle.ref.cycleName != _ref.cycleName) return;
      setState(() => _transcribeError = 'Transcription failed. Try again.');
    } finally {
      if (mounted) setState(() => _transcribing = false);
    }
  }

  @override
  void initState() {
    super.initState();
    // Transport state machine, identical in shape to the NUI review's: the
    // completed latch exists because just_audio keeps ticking position after
    // natural end (see JustAudioSnippetPlayer's doc comment).
    _playingSub = _player.playingStates.listen((playing) {
      if (!mounted) return;
      setState(() {
        _playing = playing;
        if (playing) _completed = false;
      });
    });
    _positionSub = _player.positionStream.listen((pos) {
      if (mounted && !_completed) setState(() => _position = pos);
    });
    _durationSub = _player.durationStream.listen((d) {
      if (mounted) setState(() => _duration = d);
    });
    _completedSub = _player.completedEvents.listen((_) {
      if (!mounted) return;
      setState(() {
        _completed = true;
        _playing = false;
        _position = Duration.zero;
        _dragging = false;
      });
    });
    _load();
    unawaited(_loadIndex());
  }

  Future<void> _load() async {
    try {
      final cycle = await RecordedCycle.read(_ref);
      if (!mounted) return;
      setState(() {
        _cycle = cycle;
        _loadError = null;
      });
      // Separate from the cycle read on purpose: the audio and the transcript
      // render as soon as they are known, and the bundle lookup (which lists
      // and may open bundles) never delays them.
      unawaited(_loadLink(cycle));
    } catch (e) {
      debugPrint('RecordedCycleScreen: load failed: $e');
      if (!mounted) return;
      setState(() => _loadError = e.toString());
    }
  }

  Future<void> _loadIndex() async {
    final index = await widget.sessionRecorder.indexCycles();
    if (!mounted) return;
    setState(() => _index = index);
  }

  Future<void> _loadLink(RecordedCycle cycle) async {
    final link = await widget.linker.findFor(cycle);
    // Guard against a step that landed while this was in flight: the answer
    // belongs to the cycle that asked for it.
    if (!mounted || cycle.ref.cycleName != _ref.cycleName) return;
    setState(() => _link = link);
  }

  /// Moves to [target], which is always a neighbour in the same session.
  ///
  /// Everything about the previous cycle goes: playback stops, the transport
  /// resets, and the flag button becomes available again, because it is a
  /// different recording now. The flag ALREADY made on the previous cycle is
  /// on disk and reappears as this screen's NUI line when it is reopened.
  void _goTo(RecordedCycleRef target) {
    unawaited(_player.stop());
    setState(() {
      _ref = target;
      _cycle = null;
      _loadError = null;
      _link = null;
      _playing = false;
      _position = Duration.zero;
      _duration = null;
      _completed = false;
      _dragging = false;
      _dragPositionMs = 0;
      _touched = false;
      _flaggedBundle = null;
      _flagging = false;
      _flagError = null;
      _transcribing = false;
      _transcribeError = null;
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _playingSub?.cancel();
    _positionSub?.cancel();
    _durationSub?.cancel();
    _completedSub?.cancel();
    unawaited(_player.dispose());
    super.dispose();
  }

  /// Playing -> pause; paused mid-track -> resume; otherwise play from the
  /// start. Same derivation as the NUI review: the
  /// completed check comes first so a natural end restarts through [play],
  /// which reloads, rather than through [resume], which is a no-op there.
  void _onPlayPressed(String audioPath) {
    setState(() => _touched = true);
    if (_playing) {
      unawaited(_player.pause());
    } else if (!_completed && _position > Duration.zero) {
      unawaited(_player.resume());
    } else {
      unawaited(_player.play(audioPath));
    }
  }

  void _onSeekChangeEnd(double valueMs) {
    final target = Duration(milliseconds: valueMs.round());
    setState(() {
      _dragging = false;
      _completed = false;
      _position = target;
      _touched = true;
    });
    unawaited(_player.seek(target));
  }

  Future<void> _onFlagPressed(RecordedCycle cycle) async {
    setState(() {
      _flagging = true;
      _flagError = null;
    });
    try {
      final result = await widget.flagger.flag(
        cycle: cycle,
        store: widget.store,
        position: _touched ? _position : null,
      );
      if (!mounted) return;
      setState(() {
        _flagging = false;
        _flaggedBundle = result.bundleName;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Flagged as NUI')));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _flagging = false;
        _flagError = e.toString();
      });
    }
  }

  Widget _buildTransportRow(RecordedCycle cycle) {
    final duration = _duration;
    final durationMs = (duration != null && duration > Duration.zero)
        ? duration.inMilliseconds.toDouble()
        : 1.0;
    final rawPositionMs =
        _dragging ? _dragPositionMs : _position.inMilliseconds.toDouble();
    final positionMs = rawPositionMs.clamp(0.0, durationMs);
    final elapsed = _dragging
        ? Duration(milliseconds: _dragPositionMs.round())
        : _position;

    return Row(
      children: [
        IconButton(
          key: const Key('cycle-play'),
          icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
          tooltip: _playing ? 'Pause' : 'Play',
          onPressed: () => _onPlayPressed(cycle.audioPath),
        ),
        Text(_mmss(elapsed)),
        Expanded(
          child: Slider(
            key: const Key('cycle-seek'),
            value: positionMs,
            min: 0,
            max: durationMs,
            onChangeStart: duration != null
                ? (v) => setState(() {
                      _dragging = true;
                      _dragPositionMs = v;
                    })
                : null,
            onChanged: duration != null
                ? (v) => setState(() => _dragPositionMs = v)
                : null,
            onChangeEnd: duration != null ? _onSeekChangeEnd : null,
          ),
        ),
        Text(_mmss(duration ?? Duration.zero)),
      ],
    );
  }

  Widget _buildBody(RecordedCycle cycle) {
    final theme = Theme.of(context);
    final speech = cycle.detectedSpeech;
    final unreliable =
        cycle.outcome == SessionRecorder.outcomeTranscriptUnreliable;
    final needsAfterTheFact = cycle.transcript.trim().isEmpty || unreliable;
    final flagged = _flaggedBundle;
    final previous = _index.previousOf(cycle.ref);
    final next = _index.nextOf(cycle.ref);
    final link = _link;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '${localCycleStamp(cycle.windowStart)} to '
                '${localCycleStamp(cycle.windowEnd)}',
                key: const Key('cycle-window'),
                style: theme.textTheme.titleMedium,
              ),
            ),
            // Stepping through the session in window order: the audio that
            // explains an NUI is often in the cycle before or after it, and
            // the app is the only thing that knows the order.
            IconButton(
              key: const Key('cycle-prev'),
              icon: const Icon(Icons.chevron_left),
              tooltip: 'Previous cycle',
              onPressed: previous == null ? null : () => _goTo(previous),
            ),
            IconButton(
              key: const Key('cycle-next'),
              icon: const Icon(Icons.chevron_right),
              tooltip: 'Next cycle',
              onPressed: next == null ? null : () => _goTo(next),
            ),
          ],
        ),
        if (link != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: InkWell(
              key: const Key('cycle-nui-link-tap'),
              onTap: widget.onOpenNui == null
                  ? null
                  : () => widget.onOpenNui!(link.bundleName),
              child: Text(
                link.fromRecording
                    ? 'Flagged as NUI: ${link.bundleName}'
                    : 'This cycle fired an NUI: ${link.bundleName}',
                key: const Key('cycle-nui-link'),
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.primary),
              ),
            ),
          ),
        const SizedBox(height: 8),
        Text('Outcome: ${cycleOutcomeLabel(cycle.outcome)}',
            key: const Key('cycle-outcome')),
        Text(
          'Speech detected: '
          '${speech == null ? 'not recorded' : '${(speech.inMilliseconds / 1000).toStringAsFixed(1)} s'}',
          key: const Key('cycle-speech'),
        ),
        Text('Noise: ${noiseLevelText(cycle.rmsDbfs)}',
            key: const Key('cycle-noise')),
        Text(micLine(cycle.mic), key: const Key('cycle-mic')),
        // Only a gated cycle has one, and for those it is the whole reason
        // nothing was transcribed.
        if (cycle.gateReason != null)
          Text('Gate: ${cycle.gateReason}',
              key: const Key('cycle-gate-reason')),
        const SizedBox(height: 8),
        _buildTransportRow(cycle),
        const Divider(),
        Text(
            liveTranscriptHeading(cycle.liveModel, cycle.liveSttMs,
                rejected: unreliable),
            key: const Key('cycle-live-heading'),
            style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        SelectableText(
          cycle.transcript.trim().isEmpty
              ? noLiveTranscriptLine(cycle)
              : cycle.transcript.trim(),
          key: const Key('cycle-transcript'),
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
        ),
        // Without a live transcript the saved audio can still be
        // transcribed, labelled as made after the fact. A transcript the
        // reliability gate rejected is no readable text either, so it gets the
        // same section. The review section only when it holds text or offers
        // Transcribe, so a cycle with only a Turbo transcript shows no empty
        // heading.
        if (cycle.reviewTranscript != null || needsAfterTheFact) ...[
          const SizedBox(height: 12),
          Text(
              cycle.reviewModel == null
                  ? 'Transcript made after the fact'
                  : transcriptHeading(transcriptModelName(cycle.reviewModel!),
                      cycle.reviewDecodeMs),
              key: const Key('cycle-review-heading'),
              style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          if (cycle.reviewTranscript case final review?)
            SelectableText(
              review.isEmpty ? '(no words recognized)' : review,
              key: const Key('cycle-review-transcript'),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            )
          else if (!_transcribing &&
              needsAfterTheFact &&
              cycle.turboTranscript == null)
            Text('none yet', key: const Key('cycle-review-transcript')),
          if (!needsAfterTheFact)
            const SizedBox.shrink()
          else if (_transcribing)
            const Row(
              key: Key('cycle-transcribing'),
              children: [
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 8),
                Text('Transcribing…'),
              ],
            )
          else
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const Key('cycle-transcribe'),
                style: TextButton.styleFrom(padding: EdgeInsets.zero),
                icon: const Icon(Icons.subtitles_outlined, size: 18),
                label: Text(cycle.reviewTranscript == null
                    ? 'Transcribe'
                    : 'Transcribe again'),
                onPressed: () => unawaited(_transcribe(cycle)),
              ),
            ),
          if (_transcribeError case final error?)
            Text(error,
                key: const Key('cycle-transcribe-error'),
                style: TextStyle(color: theme.colorScheme.error)),
        ],
        ...[
          if (cycle.turboTranscript case final turbo?) ...[
            const SizedBox(height: 12),
            Text(turboTranscriptHeading(cycle.turboModel, cycle.turboDecodeMs),
                key: const Key('cycle-turbo-heading'),
                style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            SelectableText(
              turbo.isEmpty ? '(no words recognized)' : turbo,
              key: const Key('cycle-turbo-transcript'),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ],
          // On demand, for every cycle, until a Turbo transcript exists.
          if (cycle.turboTranscript == null)
            TurboTranscribeRow(
              busy: _turboBusy,
              progress: _turboProgress,
              error: _turboError,
              onPressed: () => unawaited(_transcribeTurbo(cycle)),
            ),
        ],
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const Key('cycle-flag-nui'),
          icon: const Icon(Icons.flag_outlined),
          label: const Text('Flag NUI'),
          onPressed: (_flagging || flagged != null)
              ? null
              : () => _onFlagPressed(cycle),
        ),
        if (flagged != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text('Flagged as $flagged',
                key: const Key('cycle-flag-result'),
                style: theme.textTheme.bodySmall),
          ),
        if (_flagError != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text('Flagging failed: $_flagError',
                key: const Key('cycle-flag-error'),
                style: TextStyle(color: theme.colorScheme.error)),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cycle = _cycle;
    final error = _loadError;
    return Scaffold(
      appBar: AppBar(title: const Text('Recorded cycle')),
      body: error != null
          ? const LoadErrorView()
          : cycle == null
              ? const Center(child: CircularProgressIndicator())
              : _buildBody(cycle),
    );
  }
}
