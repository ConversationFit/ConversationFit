import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../detection_engine.dart' show DetectionEngine;
import '../features/analysis/noise_level.dart';
import '../features/audio_capture/mic_route.dart';
import '../features/nuis/cycle_flagger.dart';
import '../features/nuis/nui_reader.dart';
import '../features/nuis/nui_transcription_service.dart';
import '../features/nuis/nui_writer.dart';
import '../features/nuis/pending_review_runner.dart';
import '../features/nuis/session_recorder.dart';
import '../features/nuis/snippet_player.dart';
import '../features/settings/feature_flags.dart';
import '../features/storage/analysis_store.dart';
import 'format.dart';
import 'nuis_screen.dart' show NuiDetailScreen, nuiSummaryParts;
import 'recorded_cycle_screen.dart';

/// The History tab: every persisted analysis
/// event, a cycle with or without an NUI, newest first, with its count and
/// "Copy cycle log" for the events JSON. Store is injected;
/// [writer]/[reader] default to the production [NuiWriter]/[NuiReader] and
/// are injected in tests so review can be verified against a temp NUIs
/// tree; [playerFactory]/[transcriptionService] thread through to the
/// review affordance's [NuiDetailScreen] for the same reason.
class HistoryScreen extends StatefulWidget {
  final AnalysisStore store;
  final NuiWriter writer;
  final NuiReader reader;
  final SnippetPlayer Function() playerFactory;
  final NuiTranscriptionService transcriptionService;

  /// Stored test-session cycles, read only: this screen never records.
  /// Used once per load to index
  /// the tree by window-end stamp, which is what gives a row its play
  /// button; injected in tests to point at a fixture tree.
  final SessionRecorder sessionRecorder;

  /// Writes the `-manualflag` bundle when the operator flags a cycle from
  /// its recording. Threaded through to [RecordedCycleScreen] for the same
  /// reason [writer]/[reader] are: so a test can point the whole path at a
  /// temp tree.
  final CycleFlagger cycleFlagger;

  /// Export flag. OFF removes the
  /// "Copy log" button from the tree.
  final bool historyExport;

  /// Test-session surfaces. OFF removes the
  /// recorded-cycle play buttons.
  final bool testSessionRecording;

  /// Post-session review-transcription progress: one line while a
  /// pass runs, and a reload when it ends. Null shows no line.
  final ValueListenable<ReviewProgress>? reviewProgress;

  HistoryScreen({
    super.key,
    required this.store,
    NuiWriter? writer,
    NuiReader? reader,
    SnippetPlayer Function()? playerFactory,
    NuiTranscriptionService? transcriptionService,
    SessionRecorder? sessionRecorder,
    CycleFlagger? cycleFlagger,
    this.historyExport = FeatureFlags.historyExport,
    this.testSessionRecording = FeatureFlags.testSessionRecording,
    this.reviewProgress,
  })  : writer = writer ?? NuiWriter(),
        reader = reader ?? NuiReader(),
        playerFactory = playerFactory ?? JustAudioSnippetPlayer.new,
        transcriptionService =
            transcriptionService ?? NuiTranscriptionService(),
        sessionRecorder = sessionRecorder ?? SessionRecorder(),
        cycleFlagger = cycleFlagger ?? CycleFlagger();

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  List<AnalysisEvent>? _events;

  /// The saved NUIs by bundle name, listed once per load, so a row with a
  /// saved NUI reads like the NUIs list, difficulty included. Empty when the
  /// listing cannot be read.
  Map<String, NuiSummary> _saved = const {};

  /// Stored cycles by window-end stamp. Built ONCE per screen, not
  /// per reload and never per row: the store holds thousands of events and
  /// the tree only changes while capture runs, which is not while this
  /// screen is up. Empty until the walk lands, and empty means "no row gets
  /// a play button", which is exactly how this screen looked before.
  SessionCycleIndex _cycleIndex = SessionCycleIndex.empty;

  /// Last-seen `running` of [HistoryScreen.reviewProgress], so a flip to
  /// idle (reload) is told apart from any other update (redraw the line).
  bool _wasReviewRunning = false;

  @override
  void initState() {
    super.initState();
    _wasReviewRunning = widget.reviewProgress?.value.running ?? false;
    widget.reviewProgress?.addListener(_onReviewProgress);
    unawaited(_loadCycleIndex());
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

  /// Indexes the session tree. Deliberately separate from [_reload]: it is
  /// a filesystem walk, the event list must not wait on it, and a reload
  /// triggered by the review pass has no reason to repeat it.
  /// `indexCycles` swallows its own errors and answers an empty map, so
  /// there is nothing to report here.
  Future<void> _loadCycleIndex() async {
    final index = await widget.sessionRecorder.indexCycles();
    if (!mounted) return;
    setState(() => _cycleIndex = index);
  }

  /// The stored cycle an event belongs to, or null. The event's timestamp is
  /// its cycle's judged window END, and a cycle directory is named by that
  /// instant at second resolution, so this is a map lookup on a
  /// derived key, never a filesystem probe.
  RecordedCycleRef? _cycleFor(AnalysisEvent event) => _cycleIndex[
      SessionRecorder.stamp(
          DateTime.fromMillisecondsSinceEpoch(event.tsMillis, isUtc: true))];

  bool _loadFailed = false;

  Future<void> _reload() async {
    try {
      final events = await widget.store.events();
      if (!mounted) return;
      setState(() {
        _events = events.reversed.toList();
        _loadFailed = false;
      });
      // A directory walk the event list must not wait on.
      unawaited(_loadSaved());
    } catch (e) {
      debugPrint('HistoryScreen: load failed: $e');
      if (!mounted) return;
      setState(() => _loadFailed = true);
    }
  }

  /// Lists the saved NUIs for the rows' subtitles; best-effort, rows keep
  /// their outcome words without it.
  Future<void> _loadSaved() async {
    try {
      final saved = {
        for (final n in await widget.reader.listNuis()) n.bundleName: n,
      };
      if (mounted) setState(() => _saved = saved);
    } catch (e) {
      debugPrint('HistoryScreen: saved NUIs unavailable: $e');
    }
  }

  String _exportJson() => const JsonEncoder.withIndent('  ').convert({
        'exported_at': DateTime.now().toUtc().toIso8601String(),
        'events': [for (final e in _events ?? <AnalysisEvent>[]) e.toRow()],
      });

  /// Copies the events JSON with no dialog.
  Future<void> _copyLog() async {
    await Clipboard.setData(ClipboardData(text: _exportJson()));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Cycle log copied.')));
  }

  Future<void> _openNui(String bundleName) async {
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

  /// Opens one stored cycle, for a row without a live NUI. Reloads on
  /// return so a flag made there shows up as its own row.
  Future<void> _openCycle(RecordedCycleRef ref) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => RecordedCycleScreen(
        cycleRef: ref,
        store: widget.store,
        flagger: widget.cycleFlagger,
        playerFactory: widget.playerFactory,
        sessionRecorder: widget.sessionRecorder,
        transcriptionService: widget.transcriptionService,
        // Built on THIS screen's reader, so a test pointed at a fixture tree
        // stays inside it.
        linker: CycleNuiLinker(reader: widget.reader),
        onOpenNui: _openNui,
      ),
    ));
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final events = _events;
    final Widget listBody = _loadFailed
        ? LoadErrorView(onRetry: _reload)
        : events == null
            ? const LoadingView()
            : events.isEmpty
                ? const Center(child: Text('No cycles yet.'))
                : RefreshIndicator(
                    onRefresh: _reload,
                    child: ListView.builder(
                  itemCount: events.length,
                  itemBuilder: (ctx, i) {
                    final e = events[i];
                    final ts =
                        DateTime.fromMillisecondsSinceEpoch(e.tsMillis);
                    final ref = e.nuiRef;
                    final cycle =
                        widget.testSessionRecording ? _cycleFor(e) : null;
                    // The row opens the NUI first, else the recorded cycle;
                    // a row with neither has no tap and
                    // no ink.
                    final VoidCallback? open = ref != null
                        ? () => _openNui(ref)
                        : cycle != null
                            ? () => _openCycle(cycle)
                            : null;
                    final level = noiseLevelOf(e.rmsDbfs);
                    final flagged = e.source == EventSource.user;
                    final saved = ref == null ? null : _saved[ref];
                    return ListTile(
                      key: Key('history-row-${e.id}'),
                      onTap: open,
                      // A row that opens nothing is a disabled row: the
                      // disabled colour and no ink.
                      enabled: open != null,
                      // The NUIs list's icons for an NUI, an empty slot
                      // otherwise; an NUI is no error. Greyed with its row
                      // when it opens nothing.
                      leading: !e.difficulty
                          ? const SizedBox(width: 24)
                          : Icon(
                              flagged ? Icons.flag_outlined : Icons.hearing,
                              color: open == null
                                  ? theme.disabledColor
                                  : null),
                      title: Text(formatRelativeStamp(ts,
                          seconds: true)),
                      // A saved NUI reads as on the NUIs list, difficulty
                      // included; otherwise
                      // "{outcome} · {noise}" in its source words.
                      // Every row ends with its microphone.
                      subtitle: Text(
                        saved != null
                            ? joinParts([
                                ...nuiSummaryParts(saved, short: true),
                                micLine(e.mic),
                              ])
                            : joinParts([
                                !e.difficulty
                                    ? _noNuiWords(e.gateReason)
                                    : _outcome(flagged, kept: ref != null),
                                level == null
                                    ? 'Noise not measured'
                                    : noiseLevelLabel(level),
                                micLine(e.mic),
                              ]),
                        key: Key('history-subtitle-${e.id}'),
                      ),
                      // Only on rows that open something; the whole row
                      // opens it.
                      trailing: open == null
                          ? null
                          : const Icon(Icons.chevron_right),
                    );
                  },
                  ),
                );

    final progress = widget.reviewProgress?.value;
    return Scaffold(
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The count and the copy action on one row, no sentence.
          Padding(
            padding: const EdgeInsets.only(left: 16, right: 4),
            child: SizedBox(
              height: 48,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      events == null
                          ? 'Cycles'
                          : 'Cycles (${events.length})',
                      key: const Key('cycle-log-header'),
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                  if (widget.historyExport)
                    IconButton(
                      key: const Key('export-button'),
                      icon: const Icon(Icons.content_copy),
                      tooltip: 'Copy cycle log',
                      onPressed: _copyLog,
                    ),
                ],
              ),
            ),
          ),
          if (progress != null && progress.running)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'Transcribing stored recordings: '
                '${progress.done + 1} of ${progress.total}',
                key: const Key('review-progress-line'),
              ),
            ),
          Expanded(child: listBody),
        ],
      ),
    );
  }
}

/// The outcome words of a cycle-log row with an NUI that is not listed
/// among the saved ones, in the NUIs list's source words.
String _outcome(bool flagged, {required bool kept}) => joinParts([
      flagged ? 'Flagged by you' : 'Found by the app',
      // In the Insights words.
      if (!kept) 'Not saved',
    ]);

/// A row without an NUI: why a cycle has no
/// transcript, else "No NUI".
String _noNuiWords(GateReason? gate) => switch (gate) {
      GateReason.speechGated => 'No transcript: under '
          '${DetectionEngine.minSpeechForClassify.inSeconds} s speech',
      GateReason.transcriptUnreliable => 'No transcript: unreliable',
      null => 'No NUI',
    };
