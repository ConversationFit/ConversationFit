import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../features/analysis/band_snr.dart';
import '../features/analysis/noise_level.dart';
import '../features/audio_capture/mic_route.dart';
import '../features/nuis/cycle_flagger.dart';
import '../features/nuis/transcript_format.dart'
    show
        isTurboTranscriptModel,
        transcriptHeading,
        transcriptModelName,
        turboTranscriptHeading;
import '../features/nuis/nui_reader.dart';
import '../features/nuis/nui_severity.dart';
import '../features/nuis/nui_transcription_service.dart';
import '../features/nuis/nui_writer.dart';
import '../features/nuis/pending_review_runner.dart';
import '../features/nuis/session_recorder.dart';
import '../features/nuis/snippet_encoder.dart';
import '../features/nuis/snippet_player.dart';
import '../features/settings/app_settings.dart';
import '../features/settings/feature_flags.dart';
import '../features/settings/settings_service.dart';
import '../features/storage/analysis_store.dart';
import 'format.dart';
import 'recorded_cycle_screen.dart';
import 'turbo_transcribe.dart';

/// Model named on the transcribing progress line before (or instead of) a
/// successful settings read: the review default, which is also what
/// `SettingsService` falls back to for an unknown persisted value.
final String _defaultReviewModelName =
    NuiTranscriptionService.reviewSttSpec(const AppSettings()).model.modelName;

/// Leading `[m:ss–m:ss]` stamp of a full (transcribed-from-audio) transcript
/// line, the format `NuiTranscriptionService._formatTranscript` emits. Both
/// the en dash it actually writes and a plain hyphen are accepted, so a
/// hand-edited or re-encoded transcript still reads correctly.
final RegExp _segmentStampPattern =
    RegExp(r'^\[(\d+):([0-5]\d)\s*[–-]\s*(\d+):([0-5]\d)\] ?');

/// The UTC stamp a provisional transcript line starts with.
final RegExp _utcStampPattern = RegExp(r'^(\d{4}-\d\d-\d\dT[\d:.]+Z) ?');

/// `m:ss` formatting shared by the transport row's time labels, the caption
/// and the transcript: minutes unpadded, seconds zero-padded (same
/// convention as [NuiTranscriptionService]'s segment offsets and
/// `manual_flag_sheet.dart`'s `_mmss`).
String _mmss(Duration d) {
  final minutes = d.inMinutes;
  final seconds = d.inSeconds.remainder(60).abs().toString().padLeft(2, '0');
  return '$minutes:$seconds';
}

/// A blank as wide as [stamp]: figure spaces for the
/// digits and a punctuation space for the colon, so the text after it
/// stays roughly in column.
String blankStamp(String stamp) =>
    stamp.replaceAll(RegExp(r'\d'), '\u2007').replaceAll(':', '\u2008');

/// One transcript line as the review shows it: its text, the offset it
/// starts at from the beginning of the bundle audio (null when it cannot be
/// computed), and the stored audio span used for marking (review lines
/// only).
typedef TranscriptDisplayLine = ({
  String text,
  Duration? offset,
  (Duration, Duration)? span,
});

/// Both transcripts in one format: `m:ss`
/// from the start of the bundle audio, two spaces, the text. A review line
/// keeps its stored start; a quick line's UTC stamp is converted against
/// [audioStart]. A line whose offset cannot be computed keeps only its
/// text; a line starting before the audio reads 0:00.
List<TranscriptDisplayLine> transcriptDisplayLines(String text,
    {required bool provisional, DateTime? audioStart}) {
  final out = <TranscriptDisplayLine>[];
  // A file ends with a newline; that is no line of its own.
  for (final line in text.trimRight().split('\n')) {
    if (!provisional) {
      final match = _segmentStampPattern.firstMatch(line);
      if (match != null) {
        Duration at(int m, int s) => Duration(
              minutes: int.parse(match.group(m)!),
              seconds: int.parse(match.group(s)!),
            );
        out.add((
          text: line.substring(match.end),
          offset: at(1, 2),
          span: (at(1, 2), at(3, 4)),
        ));
        continue;
      }
      out.add((text: line, offset: null, span: null));
      continue;
    }
    final match = _utcStampPattern.firstMatch(line);
    final stamp = match == null ? null : DateTime.tryParse(match.group(1)!);
    if (stamp == null) {
      out.add((text: line, offset: null, span: null));
      continue;
    }
    final body = line.substring(match!.end);
    final offset = audioStart == null ? null : stamp.difference(audioStart);
    out.add((
      text: body,
      offset: offset == null || offset >= Duration.zero ? offset : Duration.zero,
      span: null,
    ));
  }
  return out;
}

/// Where the bundle audio starts in wall-clock time: the point
/// of time minus the marked window's end, exact for both triggers because
/// the marked window ends at the point of time. Null without either.
DateTime? bundleAudioStart(
    Map<String, Object?> snapshot, MarkedWindow? window) {
  final raw = snapshot['point_of_time'];
  final point = raw is String ? DateTime.tryParse(raw) : null;
  if (point == null || window == null) return null;
  return point.subtract(window.end);
}

/// The source words every NUI surface uses.
String nuiTriggerLabel(NuiTrigger trigger) => switch (trigger) {
      NuiTrigger.autodetected => 'Found by the app',
      NuiTrigger.manualflag => 'Flagged by you',
    };

/// The parts after an NUI's time, the way the list's subtitle and the
/// copied lines join them: the source, the difficulty
/// of an auto-detection and the noise level, each only when present. A
/// manual flag shows no difficulty: the user judged it.
List<String> nuiSummaryParts(NuiSummary inc, {bool short = false}) {
  final level = noiseLevelOf(inc.rmsDbfs);
  final severity = inc.severity;
  return [
    nuiTriggerLabel(inc.trigger),
    if (FeatureFlags.nuiSeverityTag &&
        inc.trigger != NuiTrigger.manualflag &&
        severity != null)
      short ? severityShortLabel(severity) : severityLabel(severity),
    if (level != null) noiseLevelLabel(level),
  ];
}

/// What "Copy" puts on the clipboard: one
/// readable line per saved NUI with an absolute day, then the complete
/// export [json] under its own line.
String snapshotExportText(List<NuiSummary> nuis, String json) {
  final lines = [
    for (final inc in nuis)
      joinParts([
        formatDayStamp(inc.timestamp),
        ...nuiSummaryParts(inc),
      ]),
  ];
  return '${lines.join('\n')}\n\nMeasurements (JSON):\n$json';
}

/// The NUIs tab: the persisted NUIs, newest first,
/// with the "Copy measurements" export. [store] is the shared analysis
/// store so the on-load reconciliation sweep can run against
/// it; [reader]/[writer] default to the production bundle tree and are
/// injected in tests to point at a fixture tree instead.
class NuisScreen extends StatefulWidget {
  final AnalysisStore store;
  final NuiReader reader;
  final NuiWriter writer;
  final SnippetPlayer Function() playerFactory;
  final NuiTranscriptionService transcriptionService;

  /// Threaded through to [NuiDetailScreen] for its "Recordings around this
  /// NUI" section; injected in
  /// tests so the whole path reads one fixture tree.
  final SessionRecorder sessionRecorder;
  final CycleFlagger cycleFlagger;

  /// Selects the Record tab from the empty state;
  /// null removes the button.
  final VoidCallback? onOpenRecord;

  /// Post-session review-transcription progress. When non-null,
  /// one status line shows while a pass runs, and the list reloads the
  /// moment the pass flips back to idle.
  final ValueListenable<ReviewProgress>? reviewProgress;

  NuisScreen({
    super.key,
    required this.store,
    NuiReader? reader,
    NuiWriter? writer,
    SnippetPlayer Function()? playerFactory,
    NuiTranscriptionService? transcriptionService,
    SessionRecorder? sessionRecorder,
    CycleFlagger? cycleFlagger,
    this.onOpenRecord,
    this.reviewProgress,
  })  : reader = reader ?? NuiReader(),
        writer = writer ?? NuiWriter(),
        playerFactory = playerFactory ?? JustAudioSnippetPlayer.new,
        transcriptionService =
            transcriptionService ?? NuiTranscriptionService(),
        sessionRecorder = sessionRecorder ?? SessionRecorder(),
        cycleFlagger = cycleFlagger ?? CycleFlagger();

  @override
  State<NuisScreen> createState() => _NuisScreenState();
}

class _NuisScreenState extends State<NuisScreen> {
  List<NuiSummary>? _nuis;
  bool _loadFailed = false;

  /// Last-seen `running` of [NuisScreen.reviewProgress], so a flip to idle
  /// (reload) is told apart from any other update (redraw the line).
  bool _wasReviewRunning = false;

  @override
  void initState() {
    super.initState();
    _wasReviewRunning = widget.reviewProgress?.value.running ?? false;
    widget.reviewProgress?.addListener(_onReviewProgress);
    _reload();
  }

  @override
  void dispose() {
    widget.reviewProgress?.removeListener(_onReviewProgress);
    super.dispose();
  }

  void _onReviewProgress() {
    final running = widget.reviewProgress!.value.running;
    final justFinished = _wasReviewRunning && !running;
    _wasReviewRunning = running;
    if (!mounted) return;
    if (justFinished) {
      unawaited(_reload());
    } else {
      setState(() {});
    }
  }

  Future<void> _reload() async {
    try {
      final nuis = await widget.reader.listNuis();
      // Null store references whose bundles no longer exist.
      await widget.store.reconcileNuiRefs(
          {for (final i in nuis) i.bundleName});
      if (!mounted) return;
      setState(() {
        _nuis = nuis;
        _loadFailed = false;
      });
    } catch (e) {
      debugPrint('NuisScreen: load failed: $e');
      if (!mounted) return;
      setState(() => _loadFailed = true);
    }
  }

  Future<void> _openDetail(String bundleName) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => NuiDetailScreen(
        bundleName: bundleName,
        store: widget.store,
        reader: widget.reader,
        writer: widget.writer,
        playerFactory: widget.playerFactory,
        transcriptionService: widget.transcriptionService,
        sessionRecorder: widget.sessionRecorder,
        cycleFlagger: widget.cycleFlagger,
      ),
    ));
    await _reload();
  }

  /// One two-line row: the time, then
  /// [nuiSummaryParts].
  Widget _row(NuiSummary inc) {
    final manual = inc.trigger == NuiTrigger.manualflag;
    return ListTile(
      key: Key('NUI-${inc.bundleName}'),
      leading: Icon(manual ? Icons.flag_outlined : Icons.hearing),
      title: Text(formatRelativeStamp(inc.timestamp)),
      // The short difficulty words keep it on one line.
      subtitle: Text(
        joinParts(nuiSummaryParts(inc, short: true)),
        key: Key('nui-subtitle-${inc.bundleName}'),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _openDetail(inc.bundleName),
    );
  }

  @override
  Widget build(BuildContext context) {
    final nuis = _nuis;
    final progress = widget.reviewProgress?.value;
    final Widget list = _loadFailed
        ? LoadErrorView(onRetry: _reload)
        : nuis == null
            ? const LoadingView()
            : RefreshIndicator(
                onRefresh: _reload,
                child: nuis.isEmpty
                    ? ListView(children: [
                        // On the page margin; true
                        // whether recording is on or off, the term is
                        // explained on Record, with a
                        // way there.
                        const Padding(
                          padding: EdgeInsets.fromLTRB(16, 16, 16, 0),
                          child: Text(
                            'No saved NUIs yet.',
                            key: Key('nuis-empty'),
                          ),
                        ),
                        if (widget.onOpenRecord case final open?)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: TextButton(
                                key: const Key('nuis-go-to-record'),
                                style: TextButton.styleFrom(
                                    padding: EdgeInsets.zero),
                                onPressed: open,
                                child: const Text('Go to Record'),
                              ),
                            ),
                          ),
                      ])
                    : ListView.builder(
                        itemCount: nuis.length,
                        itemBuilder: (ctx, i) => _row(nuis[i]),
                      ),
              );
    return Scaffold(
      body: Column(
        children: [
          // The count only, no action: the study-team copy lives in
          // Settings > Data, and an empty list says so itself.
          if (nuis == null || nuis.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SizedBox(
                height: 48,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    nuis == null
                        ? 'Saved NUIs'
                        : 'Saved NUIs (${nuis.length})',
                    key: const Key('nuis-header'),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ),
            ),
          // Post-session review-transcription status.
          if (progress != null && progress.running)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text(
                'Transcribing stored recordings: '
                '${progress.done + 1} of ${progress.total}',
                key: const Key('review-progress-line'),
              ),
            ),
          Expanded(child: list),
        ],
      ),
    );
  }
}

/// The `snapshot.json` keys the export copies:
/// measurements and code labels only. Anything else, such as a key a later
/// schema adds, stays on the phone until it is named here.
const _exportedSnapshotKeys = {
  'schema_version',
  'trigger',
  'point_of_time',
  'rms_dbfs',
  'difficulty',
  'audio_format',
  'span',
  'marked_window',
  'severity',
  'freq_summary_series_db',
};

/// The `decision` keys the export copies: `evidence` is left out, since it
/// quotes the transcript or the matched cue.
const _exportedDecisionKeys = {'source', 'latency_ms', 'reason'};

/// [snapshot] reduced to [_exportedSnapshotKeys], its decision to
/// [_exportedDecisionKeys].
Map<String, Object?> exportedSnapshot(Map<String, Object?> snapshot) {
  final decision = snapshot['decision'];
  return {
    for (final e in snapshot.entries)
      if (_exportedSnapshotKeys.contains(e.key)) e.key: e.value,
    if (decision is Map)
      'decision': {
        for (final e in decision.entries)
          if (_exportedDecisionKeys.contains(e.key)) e.key as String: e.value,
      },
  };
}

/// Snapshot-collection export (NUI-capture spec "Snapshot collection
/// export"): a JSON array, each element carrying a bundle name and its
/// decoded `snapshot.json` reduced by [exportedSnapshot], never audio or
/// transcript content, plus the NUIs it holds. A bundle whose snapshot
/// fails to parse is skipped rather than failing the whole export. Empty
/// tree gives `[]`.
Future<(String, List<NuiSummary>)> exportSnapshotsJson(NuiReader reader) async {
  final nuis = await reader.listNuis();
  final collected = <Map<String, Object?>>[];
  final included = <NuiSummary>[];
  for (final inc in nuis) {
    try {
      final detail = await reader.readNui(inc.bundleName);
      collected.add({
        'bundle_name': detail.bundleName,
        'snapshot': exportedSnapshot(detail.snapshot),
      });
      included.add(inc);
    } catch (_) {
      continue;
    }
  }
  return (const JsonEncoder.withIndent('  ').convert(collected), included);
}

/// The line in the export dialog: what the copy holds.
String snapshotExportNote(int count) =>
    '${count == 1 ? '1 saved NUI' : '$count saved NUIs'}: date, time, '
    'noise, difficulty, measurements. No audio, no words.';

/// What the dialog says once copied, in its own body: the system clipboard
/// preview can cover a SnackBar.
const String snapshotCopiedNote =
    'Copied. Paste it into a message to the study team.';

/// "Copy for the study team" from Settings > Data:
/// reads the saved NUIs from [reader], then opens the dialog with the JSON;
/// Copy copies readable lines before the
/// complete JSON.
Future<void> showStudyTeamCopy(BuildContext context, NuiReader reader) async {
  final (json, included) = await exportSnapshotsJson(reader);
  if (!context.mounted) return;
  final text = snapshotExportText(included, json);
  await showDialog<void>(
    context: context,
    builder: (ctx) => _StudyTeamCopyDialog(
      count: included.length,
      json: json,
      copyText: text,
      showJson: true,
    ),
  );
}

/// The "Copy for the study team?" dialog: the note
/// saying what it holds, then, with [showJson], the JSON, selectable, with
/// Cancel and a filled Copy. After Copy it says what
/// to do next with Done; with nothing saved it says so with Close.
class _StudyTeamCopyDialog extends StatefulWidget {
  final int count;
  final String json;
  final String copyText;
  final bool showJson;

  const _StudyTeamCopyDialog({
    required this.count,
    required this.json,
    required this.copyText,
    required this.showJson,
  });

  @override
  State<_StudyTeamCopyDialog> createState() => _StudyTeamCopyDialogState();
}

class _StudyTeamCopyDialogState extends State<_StudyTeamCopyDialog> {
  bool _copied = false;

  @override
  Widget build(BuildContext context) {
    final close = Navigator.of(context).pop;
    if (widget.count == 0) {
      return AlertDialog(
        title: const Text('Copy for the study team'),
        content: const Text('No saved NUIs yet.',
            key: Key('export-note')),
        actions: [
          TextButton(onPressed: close, child: const Text('Close')),
        ],
      );
    }
    if (_copied) {
      // No title: the note starts with "Copied." itself.
      return AlertDialog(
        content: const Text(snapshotCopiedNote, key: Key('export-copied')),
        actions: [
          FilledButton(
            key: const Key('snapshot-export-done'),
            onPressed: close,
            child: const Text('Done'),
          ),
        ],
      );
    }
    return AlertDialog(
      title: const Text('Copy for the study team?'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(snapshotExportNote(widget.count),
                key: const Key('export-note')),
            if (widget.showJson) const SizedBox(height: 8),
            // A monospace block in the small body size;
            // the dialog content scrolls.
            if (widget.showJson)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: SelectableText(widget.json,
                    key: const Key('export-json'),
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(fontFamily: 'monospace')),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: close, child: const Text('Cancel')),
        FilledButton(
          key: const Key('snapshot-export-copy'),
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: widget.copyText));
            if (mounted) setState(() => _copied = true);
          },
          child: const Text('Copy'),
        ),
      ],
    );
  }
}

/// One NUI's detail: playback, transcript, snapshot, delete
/// (NUI-capture spec). Reachable either through [NuisScreen]'s
/// list or pushed directly from a history row's review affordance —
/// [reader]/[writer]/[playerFactory] all default to production so either
/// caller can omit them, but a caller pointed at a fixture tree (tests,
/// or [NuisScreen] threading its own injected instances) must pass
/// the same ones through so this reads the same bundle tree.
class NuiDetailScreen extends StatefulWidget {
  final String bundleName;
  final AnalysisStore store;
  final NuiReader reader;
  final NuiWriter writer;
  final SnippetPlayer Function() playerFactory;
  final NuiTranscriptionService transcriptionService;

  /// Stored test-session cycles, for the "Recordings around this NUI"
  /// section. The point: the
  /// audio that explains an NUI is often in the cycle before or after
  /// the one that fired, and only the app knows that order.
  final SessionRecorder sessionRecorder;

  /// Handed to the recorded-cycle surface this screen opens, so a neighbour
  /// can be flagged from there.
  final CycleFlagger cycleFlagger;

  /// Review-path transcription flag. OFF skips the transcribe-on-open auto-run and removes the
  /// Retry button — only the provisional per-cycle transcript already in
  /// the bundle renders; no small-model pass is ever started. Defaulted to
  /// the central const so production call sites pass nothing.
  final bool nuiReviewTranscription;

  /// Destructive-control flag. OFF
  /// removes the "Delete NUI" button from the tree; the bundle on
  /// disk is untouched and the control reappears when re-enabled.
  final bool dataDeletion;

  NuiDetailScreen({
    super.key,
    required this.bundleName,
    required this.store,
    NuiReader? reader,
    NuiWriter? writer,
    SnippetPlayer Function()? playerFactory,
    NuiTranscriptionService? transcriptionService,
    SessionRecorder? sessionRecorder,
    CycleFlagger? cycleFlagger,
    this.nuiReviewTranscription = FeatureFlags.nuiReviewTranscription,
    this.dataDeletion = FeatureFlags.dataDeletion,
  })  : reader = reader ?? NuiReader(),
        writer = writer ?? NuiWriter(),
        playerFactory = playerFactory ?? JustAudioSnippetPlayer.new,
        transcriptionService =
            transcriptionService ?? NuiTranscriptionService(),
        sessionRecorder = sessionRecorder ?? SessionRecorder(),
        cycleFlagger = cycleFlagger ?? CycleFlagger();

  @override
  State<NuiDetailScreen> createState() => _NuiDetailScreenState();
}

class _NuiDetailScreenState extends State<NuiDetailScreen> {
  NuiDetail? _detail;
  String? _loadError;
  late final SnippetPlayer _player = widget.playerFactory();
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration?>? _durationSub;
  StreamSubscription<void>? _completedSub;

  bool _playing = false;

  /// Ticks while playing; also doubles as the "paused mid-track" marker —
  /// `position > 0 && !playing && !completed` reads as paused,
  /// so the play button's `onPressed` derives its action from this plus
  /// [_playing]/[_completed] rather than tracking a separate paused flag.
  /// Reset to zero on [SnippetPlayer.completedEvents].
  Duration _position = Duration.zero;
  Duration? _duration;

  /// True once playback has reached its natural end and until the user
  /// starts it again. just_audio keeps `playing == true` and its raw
  /// `positionStream` ticking at ~duration in the `completed` state (see
  /// [JustAudioSnippetPlayer]'s doc), so a stray position tick would
  /// otherwise resurrect [_position] after [completedEvents] reset it to
  /// zero — routing the next Play tap to [SnippetPlayer.resume] (a no-op in
  /// `completed`) instead of a restart. This flag gates both the position
  /// listener (ticks are ignored while completed) and [_onPlayPressed]
  /// (completed always restarts), so "tap play again restarts from the
  /// beginning" holds regardless of just_audio's post-end stream timing.
  bool _completed = false;

  /// The player has been handed the file by a play; until then there is
  /// nothing to resume.
  bool _loaded = false;

  /// While the user is dragging the seek slider, this — not [_position] —
  /// drives the slider's displayed value (mirrors
  /// `manual_flag_sheet.dart`'s drag handling): a `positionStream` tick
  /// arriving mid-drag must not fight the user's thumb.
  bool _dragging = false;
  double _dragPositionMs = 0;

  /// The cycle this NUI belongs to with its two neighbours, in window order.
  /// Empty when nothing links this
  /// bundle to a stored cycle, which is the normal state for a bundle from
  /// before test-session recording existed or from a session that was never
  /// recorded: the section is then absent, not an empty placeholder.
  List<_ContextCycle> _contextCycles = const [];

  // --- Transcript section state ---------------------
  String _transcriptText = '';

  /// Model label of the shown transcript's header; null when provisional.
  String? _transcriptModel;
  int? _transcriptDecodeMs;

  /// The Turbo transcript, kept apart from the one above (null: none yet).
  String? _turboText;
  String? _turboModel;
  int? _turboDecodeMs;

  // On-demand Turbo run.
  bool _turboBusy = false;
  String? _turboProgress;
  String? _turboError;
  bool _transcriptProvisional = false;
  bool _transcribing = false;
  String? _transcribeError;

  /// The failure came from a run started by "Try again", so the row says
  /// the retry failed too.
  bool _retryFailed = false;

  // Transcribing progress line. An indeterminate bar over a decode that can run for hours gives no
  // way to tell a slow decode from a hung one, so the line names the model
  // and counts the seconds.
  //
  // [_transcribeElapsed] counts TICKS rather than reading a clock: the
  // one-second timer is the only source, so the line advances exactly once
  // per second and stops dead when the run does.
  Timer? _transcribeTicker;
  Duration _transcribeElapsed = Duration.zero;

  /// Stops the wait for a run, and the
  /// number of the latest run, so an older run never ends a newer one.
  Timer? _transcribeTimeout;
  int _transcribeRun = 0;
  String _transcribeModelName = '';

  @override
  void initState() {
    super.initState();
    _playingSub = _player.playingStates.listen((playing) {
      if (!mounted) return;
      // Audio advancing again clears the completed latch (this fires on
      // play/resume), re-admitting position ticks below.
      setState(() {
        _playing = playing;
        if (playing) _completed = false;
      });
    });
    _positionSub = _player.positionStream.listen((pos) {
      // Ignore ticks once completed (see [_completed]): just_audio keeps
      // emitting ~duration after natural end, which must not overwrite the
      // completedEvents reset to zero.
      if (mounted && !_completed) setState(() => _position = pos);
    });
    _durationSub = _player.durationStream.listen((d) {
      if (mounted) setState(() => _duration = d);
    });
    _completedSub = _player.completedEvents.listen((_) {
      // Natural end (NUI-capture spec "Natural completion resets the
      // transport"): latch completed, reset to the play icon and slider
      // start. The [_completed] latch makes the reset stick against
      // just_audio's post-end position ticks.
      if (!mounted) return;
      setState(() {
        _completed = true;
        _playing = false;
        _position = Duration.zero;
        _dragging = false;
      });
    });
    _load();
  }

  void _applyTurbo(NuiDetail detail) {
    _turboText = detail.turboTranscriptText;
    _turboModel = detail.turboTranscriptText == null
        ? null
        : (isTurboTranscriptModel(detail.transcriptModel)
            ? detail.transcriptModel
            : NuiTranscriptionService.turboLabel);
    _turboDecodeMs = detail.turboDecodeMs;
  }

  /// Re-reads the transcript files after a run so the headings carry the
  /// model and time the run wrote. Best effort: a failed read leaves what the
  /// run's own result already set.
  Future<void> _refreshTranscripts() async {
    try {
      final detail = await widget.reader.readNui(widget.bundleName);
      if (!mounted) return;
      setState(() {
        _transcriptDecodeMs = detail.transcriptDecodeMs;
        if (!detail.transcriptIsProvisional) {
          _transcriptModel = detail.transcriptModel;
        }
        if (detail.turboTranscriptText != null) _applyTurbo(detail);
      });
    } catch (_) {}
  }

  Future<void> _load() async {
    try {
      final detail = await widget.reader.readNui(widget.bundleName);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loadError = null;
        _transcriptText = detail.transcriptText;
        _transcriptProvisional = detail.transcriptIsProvisional;
        _transcriptModel = detail.transcriptModel;
        _transcriptDecodeMs = detail.transcriptDecodeMs;
        _applyTurbo(detail);
      });
      // Auto-run (NUI-capture spec "Opening an NUI transcribes
      // its audio"): only when the cached transcript is still provisional;
      // a full cached transcript renders immediately with no run. Gated by
      // nuiReviewTranscription: OFF never starts the small-model pass; the
      // provisional lines already loaded above stay as-is.
      if (widget.nuiReviewTranscription && detail.transcriptIsProvisional) {
        unawaited(_runTranscription());
      }
      // Separate from the bundle read: a directory walk plus three small
      // reads must never delay the audio and the transcript.
      if (FeatureFlags.testSessionRecording) {
        unawaited(_loadContextCycles(detail));
      }
    } catch (e) {
      debugPrint('NuiDetailScreen: load failed: $e');
      if (!mounted) return;
      setState(() => _loadError = e.toString());
    }
  }

  /// Resolves the recordings around this NUI: the cycle it was recorded on,
  /// plus the cycles immediately before and after it in the same session.
  ///
  /// Best-effort throughout. Anything unreadable leaves the section absent
  /// rather than failing a review the operator opened for the audio.
  Future<void> _loadContextCycles(NuiDetail detail) async {
    try {
      final index = await widget.sessionRecorder.indexCycles();
      final fired = _cycleOf(detail, index);
      if (fired == null) return;
      final refs = <RecordedCycleRef>[
        ?index.previousOf(fired),
        fired,
        ?index.nextOf(fired),
      ];
      final loaded = <_ContextCycle>[];
      for (final ref in refs) {
        loaded.add(_ContextCycle(
          cycle: await RecordedCycle.read(ref),
          isNuiCycle: ref.cycleName == fired.cycleName,
        ));
      }
      if (!mounted) return;
      setState(() => _contextCycles = loaded);
    } catch (e) {
      debugPrint('NuiDetailScreen: context cycles unavailable: $e');
    }
  }

  /// The stored cycle [detail] was recorded on.
  ///
  /// A bundle flagged from a recording names its cycle exactly
  /// (`source_cycle`), which is the only way to resolve one flagged at a
  /// position inside the window rather than at its end. Every other bundle
  /// is named by its point of time, and an auto-detection's point of time IS
  /// the judged window's end, so its leading stamp is the cycle's key.
  static RecordedCycleRef? _cycleOf(NuiDetail detail, SessionCycleIndex index) {
    final source = CycleFlagger.sourceCycleOf(detail.snapshot);
    if (source != null) {
      final exact = index.bySessionAndCycle(source.session, source.cycle);
      if (exact != null) return exact;
    }
    final name = detail.bundleName;
    if (name.length < SessionRecorder.stampLength) return null;
    return index[name.substring(0, SessionRecorder.stampLength)];
  }

  /// Opens one of those recordings. The linker and the flagger are built on
  /// THIS screen's reader and writer, so a test pointed at a fixture tree
  /// stays inside it.
  Future<void> _openContextCycle(RecordedCycle cycle) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => RecordedCycleScreen(
        cycleRef: cycle.ref,
        store: widget.store,
        flagger: widget.cycleFlagger,
        playerFactory: widget.playerFactory,
        sessionRecorder: widget.sessionRecorder,
        transcriptionService: widget.transcriptionService,
        linker: CycleNuiLinker(reader: widget.reader),
        onOpenNui: _openOtherNui,
      ),
    ));
  }

  /// Opens another bundle's detail, from the recorded-cycle surface's NUI
  /// line. Pushed rather than replaced: the operator came from this bundle
  /// and back is where they expect to land.
  void _openOtherNui(String bundleName) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => NuiDetailScreen(
        bundleName: bundleName,
        store: widget.store,
        reader: widget.reader,
        writer: widget.writer,
        playerFactory: widget.playerFactory,
        transcriptionService: widget.transcriptionService,
        sessionRecorder: widget.sessionRecorder,
        cycleFlagger: widget.cycleFlagger,
      ),
    ));
  }

  /// Runs (or retries) review-time transcription. Never cancelled by
  /// dispose: the underlying job keeps running so the bundle's
  /// `transcript.txt` cache write still lands even if the user backs out
  /// mid-run; only the `setState` calls are guarded by [mounted].
  ///
  /// The screen stops waiting after [reviewWaitBound] and shows the failure
  /// line with Retry; a result arriving after that still replaces the text.
  /// Only the latest run may report a failure or end the progress row.
  ///
  /// A [retry] keeps the progress row for at least [minRetryShown], so a
  /// fast failure still shows that the tap ran.
  Future<void> _runTranscription({bool retry = false}) async {
    final run = ++_transcribeRun;
    final shown =
        retry ? Future<void>.delayed(minRetryShown) : Future<void>.value();
    _transcribeTicker?.cancel();
    _transcribeTimeout?.cancel();
    setState(() {
      _transcribing = true;
      _transcribeError = null;
      _transcribeElapsed = Duration.zero;
      _transcribeModelName = _defaultReviewModelName;
    });
    _transcribeTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _transcribeElapsed += const Duration(seconds: 1));
    });
    _transcribeTimeout =
        Timer(reviewWaitBound(_detail?.audioLength), () {
      if (!mounted || run != _transcribeRun || !_transcribing) return;
      debugPrint('NuiDetailScreen: transcription still running, not waiting');
      _transcribeTicker?.cancel();
      setState(() {
        _transcribing = false;
        _transcribeError = 'timeout';
      });
    });
    // Named, not awaited: the decode must start on the same turn it always
    // did, and the line already reads the review default until this lands.
    unawaited(_loadReviewModelName());
    try {
      final text =
          await widget.transcriptionService.transcribeBundle(widget.bundleName);
      await shown;
      if (!mounted) return;
      // No words never replace a quick transcript that holds some: the latest
      // run reports it as a failure instead.
      if (text.trim().isEmpty && _transcriptText.trim().isNotEmpty) {
        debugPrint('NuiDetailScreen: review recognized no words');
        if (run == _transcribeRun) {
          setState(() {
            _transcribing = false;
            _transcribeError = 'empty';
            _retryFailed = retry;
          });
        }
        return;
      }
      // Any run's result replaces the text, also one that came late.
      setState(() {
        _transcriptText = text;
        _transcriptProvisional = false;
        _transcriptModel = null;
        if (run == _transcribeRun) {
          _transcribing = false;
          _transcribeError = null;
        }
      });
      unawaited(_refreshTranscripts());
    } on NuiTranscriptionException catch (e) {
      debugPrint('NuiDetailScreen: transcription failed: ${e.reason}');
      await shown;
      if (!mounted || run != _transcribeRun) return;
      setState(() {
        _transcribing = false;
        _transcribeError = e.reason;
        _retryFailed = retry;
      });
    } catch (e) {
      debugPrint('NuiDetailScreen: transcription failed: $e');
      await shown;
      if (!mounted || run != _transcribeRun) return;
      setState(() {
        _transcribing = false;
        _transcribeError = e.toString();
        _retryFailed = retry;
      });
    } finally {
      // Runs on every exit, including the unmounted early returns above, so
      // no timer outlives the run that started it.
      if (run == _transcribeRun) {
        _transcribeTicker?.cancel();
        _transcribeTicker = null;
        _transcribeTimeout?.cancel();
        _transcribeTimeout = null;
      }
    }
  }

  /// Transcribes this bundle with the Turbo model on demand. Asks before the
  /// first download; the run queues on the serial chain like the review pass.
  Future<void> _runTurbo() async {
    if (_turboBusy) return;
    final service = widget.transcriptionService;
    if (!await confirmTurboRun(context, service) || !mounted) return;
    setState(() {
      _turboBusy = true;
      _turboError = null;
      _turboProgress = null;
    });
    try {
      final text = await service.transcribeBundleWithTurbo(
        widget.bundleName,
        onDownload: (received, total) {
          if (!mounted) return;
          setState(() => _turboProgress = turboDownloadLine(received, total));
        },
      );
      if (!mounted) return;
      setState(() {
        _turboText = text;
        _turboModel = NuiTranscriptionService.turboLabel;
        _turboDecodeMs = null;
      });
      await _refreshTranscripts();
    } catch (e) {
      debugPrint('NuiDetailScreen: turbo transcription failed: $e');
      if (mounted) setState(() => _turboError = turboFailedLine);
    } finally {
      if (mounted) setState(() => _turboBusy = false);
    }
  }

  /// Names the model the review path will actually decode with, read once
  /// per run. Best-effort: `SettingsService.load` already
  /// answers defaults for a missing or unreadable file, and the catch covers
  /// the platform-channel case, so the line falls back to the review default
  /// rather than going blank or blocking the decode.
  Future<void> _loadReviewModelName() async {
    String name;
    try {
      final settings = await SettingsService().load();
      name = NuiTranscriptionService.reviewSttSpec(settings).model.modelName;
    } catch (_) {
      name = _defaultReviewModelName;
    }
    if (!mounted || !_transcribing) return;
    setState(() => _transcribeModelName = name);
  }

  /// Play-button action: playing -> pause; paused mid-track
  /// (not completed, position > 0) -> resume; otherwise (completed, stopped,
  /// or never-started) -> play from the start. The [_completed] check comes
  /// before the position check so a natural end always restarts via [play]
  /// (which reloads) rather than [resume] (a no-op in the completed state),
  /// even if a late position tick slipped through — NUI-capture spec
  /// "tapping play again restarts from the beginning".
  ///
  /// A drag before the first play moves [_position] with nothing loaded to
  /// resume, so that first play loads the file at the position instead.
  ///
  /// Completed but dragged since: play from the dragged point.
  void _onPlayPressed(String audioPath) {
    if (_playing) {
      unawaited(_player.pause());
    } else if (_completed && _position > Duration.zero) {
      _playFrom(_position, audioPath);
      return;
    } else if (!_completed && _position > Duration.zero) {
      unawaited(_loaded
          ? _player.resume()
          : _player.playFrom(audioPath, _position));
    } else {
      unawaited(_player.play(audioPath));
    }
    _loaded = true;
  }

  void _onSeekChangeEnd(double valueMs) {
    final target = Duration(milliseconds: valueMs.round());
    setState(() {
      _dragging = false;
      _position = target;
    });
    unawaited(_player.seek(target));
  }

  /// "Play this moment" and "Play the last 10 seconds": plays the page's
  /// player from [start], so its slider and pause follow. Clears the [_completed] latch along
  /// with it: without that, the position the player reports after a natural
  /// end would be ignored by the position listener.
  void _playFrom(Duration start, String audioPath) {
    _loaded = true;
    setState(() {
      _completed = false;
      _dragging = false;
      _position = start;
    });
    unawaited(_player.playFrom(audioPath, start));
  }

  @override
  void dispose() {
    _playingSub?.cancel();
    _positionSub?.cancel();
    _durationSub?.cancel();
    _completedSub?.cancel();
    // The decode itself is deliberately NOT cancelled (see
    // [_runTranscription]); only the line that reports on it goes away.
    _transcribeTicker?.cancel();
    _transcribeTimeout?.cancel();
    unawaited(_player.dispose());
    super.dispose();
  }

  Future<void> _confirmDelete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: const Text('Delete this NUI?'),
          // The event row stays for Insights, so no word on measurements.
          content: const Text('Its recording and transcript are deleted '
              'from this phone. This cannot be undone. Insights still counts '
              'it.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const Key('nui-delete-confirm'),
              style: FilledButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );
    if (confirmed != true) return;
    await widget.writer.deleteBundle(widget.bundleName);
    await widget.store.nullNuiRef(widget.bundleName);
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  /// Transport row: one play/pause [IconButton], a seek [Slider] driven by
  /// [_position]/[_duration] (drag value wins while dragging — mirrors
  /// `manual_flag_sheet.dart`), and `m:ss / m:ss` elapsed/total labels.
  /// Replaces the old play + stop icon-button pair and the "Playing…/
  /// Stopped" text — pause + seek subsume stop.
  Widget _buildTransportRow(NuiDetail detail) {
    // The player knows the length only once it has loaded the file, on the
    // first play; until then the bundle's own length is the total.
    final total = _totalLength(detail);
    final durationMs = total?.inMilliseconds.toDouble() ?? 1.0;
    final rawPositionMs =
        _dragging ? _dragPositionMs : _position.inMilliseconds.toDouble();
    final positionMs = rawPositionMs.clamp(0.0, durationMs);
    final elapsed = _dragging
        ? Duration(milliseconds: _dragPositionMs.round())
        : _position;

    // The slider takes a drag as soon as a length is known, from the
    // player or the bundle.
    final seekable = total != null;
    return Row(
      children: [
        // The icon sits on the page's content margin;
        // the tap target keeps its size.
        IconButton(
          key: const Key('nui-play'),
          padding: EdgeInsets.zero,
          alignment: Alignment.centerLeft,
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
          tooltip: _playing ? 'Pause' : 'Play the whole recording',
          onPressed: () => _onPlayPressed(detail.audioPath),
        ),
        Text(_mmss(elapsed), style: _tabular),
        Expanded(
          // Named and read in m:ss, not as a percentage.
          child: MergeSemantics(
            child: Semantics(
              label: 'Playback position',
              child: Slider(
                key: const Key('nui-seek'),
                value: positionMs,
                min: 0,
                max: durationMs,
                semanticFormatterCallback: (v) =>
                    '${_mmss(Duration(milliseconds: v.round()))}'
                    '${total == null ? '' : ' of ${_mmss(total)}'}',
                onChangeStart: seekable
                    ? (v) => setState(() {
                          // Seed the drag value from the thumb's current
                          // position so the first rebuilt frame doesn't jump to
                          // a stale _dragPositionMs (0, or the prior drag's end).
                          _dragging = true;
                          _dragPositionMs = v;
                        })
                    : null,
                onChanged: seekable
                    ? (v) => setState(() => _dragPositionMs = v)
                    : null,
                onChangeEnd: seekable ? _onSeekChangeEnd : null,
              ),
            ),
          ),
        ),
        if (total != null)
          Text(_mmss(total),
              key: const Key('nui-total-time'), style: _tabular),
      ],
    );
  }

  /// Time labels that keep their width while they count.
  static const TextStyle _tabular =
      TextStyle(fontFeatures: [FontFeature.tabularFigures()]);

  /// Caption naming the marked window, worded for the trigger, with the
  /// control that plays it on its own row at the page margin.
  ///
  /// A bundle with no recorded window says so explicitly: silence would read
  /// as "nothing was detected here", which is a different and false claim.
  Widget _buildMarkerCaption(NuiDetail detail) {
    final window = detail.markedWindow;
    final theme = Theme.of(context);
    final isManual =
        detail.snapshot['trigger'] == NuiTrigger.manualflag.dirSuffix;

    if (window == null) {
      return Text(
        'The exact moment was not saved for this NUI.',
        key: const Key('nui-marker-caption'),
        style: theme.textTheme.bodySmall
            ?.copyWith(color: theme.colorScheme.outline),
      );
    }

    // A live flag is a point at the end of its audio, where a seek plays
    // nothing, so it offers the seconds before it; a flag made from a
    // recorded cycle can sit inside the audio.
    final length = detail.audioLength;
    final atEnd = isManual &&
        window.isPoint &&
        (length == null || window.start >= length - const Duration(seconds: 1));
    // An auto-detection's window starts at the user's reaction, so the
    // moment plays from a lead-in before it; a flag keeps the chosen point.
    final momentStart = isManual
        ? window.start
        : window.start > momentLeadIn
            ? window.start - momentLeadIn
            : Duration.zero;
    final label = atEnd
        ? 'You flagged this moment. The recording ends where you tapped '
            'Flag NUI.'
        : isManual
            ? 'You flagged this recording at ${_mmss(window.start)}.'
            : momentCaption(
                playable: momentStart > Duration.zero,
                // Only a marked line is a highlight; else the caption names
                // the time.
                unmarkedAt:
                    _anyLineMarked(detail) ? null : _mmss(window.start));

    // The last 10 seconds only of a recording longer than that: a shorter
    // one is the whole recording, which Play plays. A moment from 0:00 is
    // what Play plays too, so it has no control.
    final total = _totalLength(detail);
    final showButton = atEnd
        ? total != null && total > const Duration(seconds: 10)
        : momentStart > Duration.zero;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          key: const Key('nui-marker-caption'),
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
        // One label and icon in every state: it seeks the player above,
        // whose pause stops it.
        if (showButton)
          TextButton.icon(
            key: Key(atEnd ? 'nui-play-last' : 'nui-marker-seek'),
            // Text aligned to the page margin, not inset by the button.
            style: TextButton.styleFrom(padding: EdgeInsets.zero),
            onPressed: () => _playFrom(
                atEnd ? total! - const Duration(seconds: 10) : momentStart,
                detail.audioPath),
            icon: const Icon(Icons.play_circle_outline),
            label: Text(
                atEnd ? 'Play the last 10 seconds' : 'Play this moment'),
          ),
      ],
    );
  }

  /// Whether the transcript shown marks any line, by the test
  /// [_buildTranscriptBody] uses.
  bool _anyLineMarked(NuiDetail detail) {
    final window = detail.markedWindow;
    if (window == null || _transcriptText.trim().isEmpty) return false;
    return transcriptDisplayLines(_transcriptText,
            provisional: _transcriptProvisional,
            audioStart: bundleAudioStart(detail.snapshot, window))
        .any((line) {
      final span = line.span;
      return span != null && window.overlaps(span.$1, span.$2);
    });
  }

  /// The recording's length: the player's once loaded, else the bundle's.
  Duration? _totalLength(NuiDetail detail) {
    final d = _duration;
    return d != null && d > Duration.zero ? d : detail.audioLength;
  }

  /// Difficulty and measured noise level in one plain line, each only when
  /// present, in the list's words with no label, since the noise word says
  /// what it is; directly under the player for every trigger. A manual flag
  /// shows no difficulty: the user judged it. The trigger is in the caption.
  Widget _buildTags(Map<String, Object?> snapshot) {
    final manual = snapshot['trigger'] == NuiTrigger.manualflag.dirSuffix;
    final severity = FeatureFlags.nuiSeverityTag && !manual
        ? snapshotSeverity(snapshot)
        : null;
    final level = noiseLevelOf(snapshotRmsDbfs(snapshot));
    // The microphone is always on the line.
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        joinParts([
          if (severity != null) severityLabel(severity),
          if (level != null) noiseLevelLabel(level),
          micLine(snapshotMic(snapshot)),
        ]),
        key: const Key('nui-detail-tags'),
      ),
    );
  }

  /// "Recordings around this NUI": the cycle that produced this bundle with
  /// its immediate neighbours, each playable.
  ///
  /// The reason for it: an NUI is a 30 to 60 second window cut
  /// out of a continuous session, and the sentence that explains it is often
  /// on the other side of a window boundary. The app holds those recordings
  /// and, until now, showed no way to reach them.
  List<Widget> _buildContextSection() {
    if (_contextCycles.isEmpty) return const [];
    final theme = Theme.of(context);
    return [
      const SizedBox(height: 16),
      Text('Recordings around this NUI', style: theme.textTheme.titleMedium),
      const SizedBox(height: 4),
      for (final entry in _contextCycles)
        ListTile(
          key: Key('nui-context-row-${entry.cycle.ref.stamp}'),
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text('${localCycleStamp(entry.cycle.windowStart)} to '
              '${localCycleStamp(entry.cycle.windowEnd)}'),
          subtitle: Text(entry.isNuiCycle
              ? '${cycleOutcomeLabel(entry.cycle.outcome)} (this NUI)'
              : cycleOutcomeLabel(entry.cycle.outcome)),
          trailing: IconButton(
            key: Key('nui-context-${entry.cycle.ref.stamp}'),
            icon: const Icon(Icons.graphic_eq),
            tooltip: 'Play this recording',
            onPressed: () => _openContextCycle(entry.cycle),
          ),
        ),
    ];
  }

  /// Transcript section states: one progress row while [_transcribing],
  /// error + retry on failure;
  /// the quick transcript stays visible under both.
  List<Widget> _buildTranscriptSection(NuiDetail detail) {
    final window = detail.markedWindow;
    final theme = Theme.of(context);
    final timedOut = _transcribeError == 'timeout';
    return [
      if (_transcribing)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          // Spinner centred on the text, also when it wraps.
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const SizedBox(
                key: Key('transcript-progress-spinner'),
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Expanded(
                // The model and the elapsed time, always.
                child: Text(
                  'Making a more accurate transcript '
                  '($_transcribeModelName, ${_mmss(_transcribeElapsed)})',
                  key: const Key('transcript-progress-line'),
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            ],
          ),
        ),
      // The reason goes to the log. It says what the text is,
      // or that a retry failed too, in the normal text colour with the
      // button under the line at the page margin; a failed retry offers no
      // further one on this visit.
      if (_transcribeError != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                // A timeout is waiting, not failure: the run goes on and
                // its result still lands.
                timedOut
                    ? 'The more accurate transcript is still being made. It '
                        'replaces the text below when it is ready. You can '
                        'leave this page.'
                    : _retryFailed
                        ? 'The more accurate transcript still could not be '
                            'made. The quick one below is kept. Open this NUI '
                            'again later to try again.'
                        : 'This is the quick transcript made while '
                            'recording. It may contain mistakes. A more '
                            'accurate one could not be made right now.',
                key: const Key('transcript-error'),
                style: theme.textTheme.bodyMedium,
              ),
              // Try again (FeatureFlags.nuiReviewTranscription): OFF removes
              // the button; with the auto-run also gated off above, this row is
              // unreachable in practice, but the button stays absent even if a
              // caller sets _transcribeError some other way.
              if (widget.nuiReviewTranscription &&
                  !_retryFailed &&
                  !timedOut)
                TextButton(
                  key: const Key('transcript-retry'),
                  style: TextButton.styleFrom(padding: EdgeInsets.zero),
                  onPressed: () => unawaited(_runTranscription(retry: true)),
                  child: const Text('Try again'),
                ),
            ],
          ),
        ),
      // The review or quick transcript; a bundle whose only transcript is a
      // legacy Turbo run shows it in the Turbo section instead.
      if (!isTurboTranscriptModel(_transcriptModel)) ...[
        Text(
            _transcriptProvisional || _transcriptModel == null
                ? (_transcriptProvisional
                    ? 'Live transcript'
                    : 'Transcript made after the fact')
                : transcriptHeading(transcriptModelName(_transcriptModel!),
                    _transcriptDecodeMs),
            key: const Key('nui-transcript-heading'),
            style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        _transcriptText.trim().isEmpty
            ? const Text('No words were recognized.',
                key: Key('nui-transcript-empty'))
            : _buildTranscriptBody(
                transcriptDisplayLines(_transcriptText,
                    provisional: _transcriptProvisional,
                    audioStart: bundleAudioStart(detail.snapshot, window)),
                window),
      ],
      if (_turboText case final turbo?) ...[
        const SizedBox(height: 12),
        Text(turboTranscriptHeading(_turboModel, _turboDecodeMs),
            key: const Key('nui-turbo-heading'),
            style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        turbo.trim().isEmpty
            ? const Text('No words were recognized.',
                key: Key('nui-turbo-empty'))
            : _buildTranscriptBody(
                transcriptDisplayLines(turbo,
                    provisional: false,
                    audioStart: bundleAudioStart(detail.snapshot, window)),
                window,
                key: const Key('nui-turbo-transcript')),
      ],
      if (_turboText == null)
        TurboTranscribeRow(
          busy: _turboBusy,
          progress: _turboProgress,
          error: _turboError,
          onPressed: () => unawaited(_runTurbo()),
        ),
    ];
  }

  /// Renders the transcript body, marking the lines that overlap [window].
  ///
  /// Built as ONE `SelectableText.rich` rather than a widget per line so
  /// selection still spans the whole transcript (the operator copies it out);
  /// marking is a background colour + weight on the relevant spans.
  ///
  /// Only review lines carry a stored audio span, so a quick transcript is
  /// never marked.
  Widget _buildTranscriptBody(
      List<TranscriptDisplayLine> lines, MarkedWindow? window,
      {Key key = const Key('nui-transcript')}) {
    final scheme = Theme.of(context).colorScheme;
    final spans = <TextSpan>[];

    String? previousStamp;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final suffix = i == lines.length - 1 ? '' : '\n';
      final span = line.span;
      final marked = span != null &&
          window != null &&
          window.overlaps(span.$1, span.$2);
      final offset = line.offset;
      final stamp = offset == null ? null : _mmss(offset);
      // A stamp equal to the line before is left blank.
      final shown = stamp == null
          ? line.text
          : '${stamp == previousStamp ? blankStamp(stamp) : stamp}  '
              '${line.text}';
      previousStamp = stamp;
      // A marked span carries ONLY its overrides and inherits the rest from
      // [SelectableText]'s own effective style; an unmarked one carries no
      // style at all. Deriving a base from `DefaultTextStyle.of(context)`
      // here instead renders the whole transcript in Flutter's red-on-yellow
      // fallback: this subtree has no DefaultTextStyle ancestor, so `of`
      // returns `DefaultTextStyle.fallback()` (48 px, red, double underline)
      // rather than the body style. Caught on device, not by a finder.
      spans.add(TextSpan(
        text: '$shown$suffix',
        style: marked
            ? TextStyle(
                backgroundColor: scheme.primaryContainer,
                color: scheme.onPrimaryContainer,
                fontWeight: FontWeight.w600,
              )
            : null,
      ));
    }

    return SelectableText.rich(
      TextSpan(children: spans),
      key: key,
    );
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    final error = _loadError;
    return Scaffold(
      appBar: AppBar(
        title: Text(_title(widget.bundleName)),
        // Delete (FeatureFlags.dataDeletion) as an app-bar
        // action; the bundle stays on disk when off.
        actions: [
          if (widget.dataDeletion && detail != null)
            IconButton(
              key: const Key('nui-delete'),
              icon: const Icon(Icons.delete_outline),
              tooltip: 'Delete this NUI',
              onPressed: _confirmDelete,
            ),
        ],
      ),
      body: error != null
          ? const LoadErrorView()
          : detail == null
              ? const LoadingView()
              : SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildTransportRow(detail),
                      const SizedBox(height: 4),
                      // The facts belong to the recording, so they sit
                      // under its player, the same for every trigger.
                      _buildTags(detail.snapshot),
                      _buildMarkerCaption(detail),
                      const SizedBox(height: 12),
                      Text('Transcript',
                          style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 8),
                      ..._buildTranscriptSection(detail),
                      // Raw snapshot values under a plain heading, open.
                      const SizedBox(height: 16),
                      Text('Snapshot',
                          key: const Key('nui-technical-details'),
                          style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 8),
                      _SnapshotView(snapshot: detail.snapshot),
                      ..._buildContextSection(),
                    ],
                  ),
                ),
    );
  }
}


/// How far before an auto-detection's window "Play this moment" starts:
/// the window starts at the user's
/// reaction, the missed speech comes before it.
const Duration momentLeadIn = Duration(seconds: 5);

/// The detected moment's caption: the
/// sentence about "Play this moment" only when it is [playable], that is
/// when its start lies after 0:00, so the full [momentLeadIn] is true.
///
/// With [unmarkedAt], the window's start in m:ss, no line is highlighted,
/// so the caption names the time instead.
String momentCaption({required bool playable, String? unmarkedAt}) {
  final head = unmarkedAt == null
      ? 'You had trouble following here (highlighted below).'
      : 'You had trouble following at $unmarkedAt.';
  if (!playable) return head;
  return '$head Play this moment starts ${momentLeadIn.inSeconds} seconds '
      'earlier, so you hear what was said just before.';
}

/// The least time the progress row shows after "Try again".
const Duration minRetryShown = Duration(seconds: 1);

/// A stored audio format in plain words; another
/// value as stored, "-" when absent.
String audioFormatLabel(Object? format) => switch (format) {
      EncodeResult.formatAac => 'AAC 64 kbit/s mono',
      EncodeResult.formatWav => 'WAV 16-bit',
      null => '-',
      _ => '$format',
    };

/// How long the review screen waits for a transcription run before it
/// shows the failure line: four times the
/// audio length, at least 60 s. The run itself goes on.
Duration reviewWaitBound(Duration? audioLength) {
  const floor = Duration(seconds: 60);
  final scaled = (audioLength ?? Duration.zero) * 4;
  return scaled > floor ? scaled : floor;
}

/// The review title: the NUI's local time, or the bundle name when it
/// carries none.
String _title(String bundleName) {
  try {
    return formatRelativeStamp(NuiReader.timestampOf(bundleName));
  } catch (_) {
    return bundleName;
  }
}

/// One row of "Recordings around this NUI": a stored cycle plus whether it
/// is the one this NUI was recorded on (the other two are its neighbours).
class _ContextCycle {
  final RecordedCycle cycle;
  final bool isNuiCycle;

  const _ContextCycle({required this.cycle, required this.isNuiCycle});
}

/// The `decision` block of a snapshot, or null when the bundle predates it
/// (schema < 3) or was a manual flag. Tolerates a malformed value the same
/// way the rest of this screen tolerates a bad `rms_dbfs`: treat it as
/// absent rather than failing the whole review.
Map<String, Object?>? _decisionOf(Map<String, Object?> snapshot) {
  final raw = snapshot['decision'];
  return raw is Map<String, Object?> ? raw : null;
}

/// An LLM verdict's verified quote, or a rule verdict's matched cue. Null
/// evidence is possible on a not-trouble decision, and reads as a dash.
String _evidenceText(Object? evidence) {
  if (evidence == null) return '-';
  final text = evidence.toString().trim();
  return text.isEmpty ? '-' : '"$text"';
}

/// Compact snapshot render (spec: "a simple table/text of values is fine,
/// no charting"): decision metadata plus the per-chunk per-band SNR series.
class _SnapshotView extends StatelessWidget {
  final Map<String, Object?> snapshot;
  const _SnapshotView({required this.snapshot});

  @override
  Widget build(BuildContext context) {
    final series = snapshot['freq_summary_series_db'];
    final lines = <String>[];
    // Columns right-aligned under a row of band lower edges, from the band plan
    // the series was measured with.
    String cell(String s) => s.padLeft(6);
    if (series is List) {
      for (var i = 0; i < series.length; i++) {
        final row = series[i];
        if (row is List) {
          final values =
              row.map((v) => cell((v as num).toStringAsFixed(1))).join();
          // Chunks counted from 1.
          lines.add('${'#${i + 1}'.padRight(4)}$values');
        }
      }
    }
    if (lines.isNotEmpty) {
      final edges = deficitBandEdgesHz
          .take(deficitBandEdgesHz.length - 1)
          .map((e) => cell('${e.round()}'))
          .join();
      lines.insert(0, '${'Hz'.padRight(4)}$edges');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // No trigger row, the caption names it; the difficulty flag only
        // when it is not the usual yes.
        if (snapshot['difficulty'] != true)
          Text('Counted as NUI: ${snapshot['difficulty'] == false ? 'no' : '-'}',
              key: const Key('nui-snapshot-counted')),
        // How the verdict was reached. Before this, a bundle showed
        // a verdict with no reasoning — the operator could see THAT something
        // was detected but never WHY, which is what made a run of false
        // positives impossible to review. A manual flag has no classifier
        // decision and shows nothing here; a pre-v3 bundle says so plainly
        // rather than inventing an answer.
        if (_decisionOf(snapshot) case final decision?) ...[
          // The `reason` suffix is what
          // makes a run of fallback bundles diagnosable: `llm_busy` means the
          // LLM was never asked for this cycle, `llm_timeout` means it was
          // asked and was too slow. Absent on an LLM verdict and on bundles
          // written before the key existed, and shown only when present.
          // Only when there is a value.
          if (decision['source'] != null)
            Text('Decided by: ${decision['source']}'
                '${decision['latency_ms'] != null ? ' (${decision['latency_ms']} ms)' : ''}'
                '${decision['reason'] != null ? ', reason: ${decision['reason']}' : ''}',
                key: const Key('nui-decision-source')),
          Text('Evidence: ${_evidenceText(decision['evidence'])}',
              key: const Key('nui-decision-evidence')),
        ],
        Text('Audio: ${audioFormatLabel(snapshot['audio_format'])}'),
        const SizedBox(height: 8),
        const Text('Signal-to-noise per band and chunk (dB)'),
        const SizedBox(height: 4),
        // Never wrapped: a table wider than the screen scrolls sideways,
        // and no letter spacing widens the cells.
        lines.isEmpty
            ? const Text('(no SNR data)')
            : SingleChildScrollView(
                key: const Key('nui-snapshot-snr-scroll'),
                scrollDirection: Axis.horizontal,
                child: SelectableText(lines.join('\n'),
                    key: const Key('nui-snapshot-snr'),
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(fontFamily: 'monospace', letterSpacing: 0)),
              ),
      ],
    );
  }
}
