import 'dart:async';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart'
    show openAppSettings;

import 'detection_engine.dart';
import 'debug/demo_seed.dart';
import 'features/analysis/analysis_service.dart';
import 'features/analysis/noise_level.dart';
import 'features/audio_capture/mic_permission.dart';
import 'features/audio_capture/mic_route.dart';
import 'features/audio_capture/processing_keeper.dart';
import 'features/audio_capture/mic_router.dart';
import 'features/comprehension/comprehension_dispatcher.dart';
import 'features/comprehension/gemma_classifier.dart';
import 'features/comprehension/llm_model_store.dart';
import 'features/nuis/buffer_replay_player.dart';
import 'features/nuis/cycle_flagger.dart';
import 'features/nuis/cycle_redetector.dart';
import 'features/nuis/nui_reader.dart';
import 'features/nuis/nui_transcription_service.dart';
import 'features/nuis/nui_writer.dart';
import 'features/nuis/pending_pass_store.dart';
import 'features/nuis/pending_review_runner.dart';
import 'features/nuis/session_recorder.dart';
import 'features/learning/difficulty_trainer.dart';
import 'features/reminders/reminder_notifier.dart';
import 'features/reminders/reminder_service.dart';
import 'features/settings/app_settings.dart';
import 'features/settings/feature_flags.dart';
import 'features/settings/settings_service.dart';
import 'features/storage/analysis_store.dart';
import 'features/stt/stt_model_store.dart';
import 'pipeline.dart';
import 'ui/facts.dart';
import 'ui/format.dart';
import 'ui/history_screen.dart';
import 'ui/manual_flag_sheet.dart';
import 'ui/nuis_screen.dart';
import 'ui/overview_screen.dart';
import 'ui/settings_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Fail fast: an all-tabs-off build
  // would leave DefaultTabController with nothing to show. Debug-only —
  // release builds trust the reviewed flag file.
  assert(FeatureFlags.enabledTabCount >= 1,
      'At least one main tab must stay enabled, see '
      'lib/features/settings/feature_flags.dart');
  // Pick up any STT inbox files orphaned by a previous mid-inference
  // crash. See relax-stt-no-disk-invariant §3.2 (app-startup wire-in).
  unawaited(clearStaleSttInbox());
  // Debug-only, marker-gated demo data for UI validation / demo videos —
  // awaited so the first frame already reflects the seeded store.
  await maybeSeedDemoData();
  runApp(MainApp(
    reminders: ReminderService(notifier: PluginReminderNotifier()),
  ));
}

class MainApp extends StatelessWidget {
  /// Reminder notifications. Null in
  /// tests that do not exercise them: no plugin call is made.
  final ReminderService? reminders;

  const MainApp({super.key, this.reminders});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ConversationFit',
      theme: appTheme(),
      home: HomeScreen(reminders: reminders),
    );
  }
}

/// The app theme: Material 3 from the indigo seed, with the time picker's
/// AM/PM selection in the primary container instead of the tertiary pink
/// used nowhere else.
ThemeData appTheme() {
  final scheme = ColorScheme.fromSeed(seedColor: Colors.indigo);
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    timePickerTheme: TimePickerThemeData(
      dayPeriodColor: scheme.primaryContainer,
      dayPeriodTextColor: WidgetStateColor.resolveWith((states) =>
          states.contains(WidgetState.selected)
              ? scheme.onPrimaryContainer
              : scheme.onSurfaceVariant),
    ),
  );
}

/// Settings > Data "Delete all data": every store row, the whole
/// bundle tree
/// and the stored test sessions, which hold whole cycles of audio and text
/// then the difficulty model fine-tuned on those events, reset in memory too.
Future<void> deleteAllData(AnalysisService analysis, NuiWriter writer,
    SessionRecorder sessions) async {
  await analysis.store.wipe();
  await writer.wipeAll();
  await sessions.deleteAll();
  await analysis.modelStore?.reset(analysis.model);
}

class HomeScreen extends StatefulWidget {
  /// Main-tab flags: defaulted to
  /// the central consts so production call sites (`MainApp` above) pass
  /// nothing, while a widget test flips one to exercise its OFF state
  /// without touching the const file. `build()` below filters exactly one
  /// list-of-records on these three, so `DefaultTabController.length`,
  /// `TabBar.tabs`, and `TabBarView.children` can never disagree.
  final bool overviewTab;
  final bool historyTab;
  final bool cycleHistoryTab;
  final bool productionTab;

  /// Settings entry-point flag, same defaulted-param seam.
  final bool settingsScreen;

  /// Started with the shell; null makes no notification call.
  final ReminderService? reminders;

  /// Test seam for the shell's settings service; null builds the real one.
  final SettingsService? settingsService;

  const HomeScreen({
    super.key,
    this.reminders,
    this.settingsService,
    this.overviewTab = FeatureFlags.overviewTab,
    this.historyTab = FeatureFlags.historyTab,
    this.cycleHistoryTab = FeatureFlags.cycleHistoryTab,
    this.productionTab = FeatureFlags.productionTab,
    this.settingsScreen = FeatureFlags.settingsScreen,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  /// Product surfaces read the analysis store/model; loaded once per shell.
  late final Future<AnalysisService> _analysis = AnalysisService.production();

  /// Whether the Record tab records or is starting or stopping; Settings
  /// keeps "Delete all data" off meanwhile.
  final ValueNotifier<bool> _recording = ValueNotifier(false);

  /// The recording that ended last in this app run, shown on Record and
  /// Insights.
  final ValueNotifier<LastRecording?> _lastRecording = ValueNotifier(null);

  /// Settings foundation: one service instance for the shell,
  /// same lifetime as `_analysis`.
  late final SettingsService _settings =
      widget.settingsService ?? SettingsService();

  /// One shared review-transcription service instance: owned by the
  /// shell and passed to both the History/Nuis screens and
  /// [_reviewRunner] below, so the operator opening a bundle and the
  /// post-session pass can never independently decode the same bundle
  /// (the service's own in-flight de-duplication only helps
  /// when both paths share one instance).
  final ProcessingKeeper _keeper = ProcessingKeeper.shared;

  late final NuiTranscriptionService _transcriptionService =
      NuiTranscriptionService(keeper: _keeper);

  /// Runs the post-session review-transcription pass: reads
  /// bundles the same way the History/Nuis screens do and shares
  /// [_transcriptionService], so a bundle it is transcribing is never
  /// re-decoded by an operator opening it mid-pass, or vice versa.
  ///
  /// No `canRun` gate: the pass is triggered after every session.
  late final PendingReviewRunner _reviewRunner = PendingReviewRunner(
    reader: NuiReader(),
    service: _transcriptionService,
    cycleLister: () async {
      final index = await SessionRecorder().indexCycles();
      return [for (final cycles in index.bySession.values) ...cycles];
    },
    // Re-detection after stop: the same dispatcher the live path uses, without the
    // LLM (it is released at stop), so the reliability gate and the rule
    // classifier judge the review transcript.
    cycleCleanup: _cleanCycleAudio,
    keeper: _keeper,
    pendingStore: PendingPassStore(),
    redetector: CycleRedetector(
      classify: ComprehensionDispatcher(llmClassify: null).classify,
      flagger: CycleFlagger(),
      linker: CycleNuiLinker(),
      store: () async => (await _analysis).store,
    ),
  );

  /// Deletes the audio of cycles that are final, and of any cycle older than
  /// [SessionRecorder.cycleAudioMaxAge]. Keeps everything while
  /// test-session recording is on, and does nothing while capture runs, so a
  /// session being captured is never touched. Runs at the end of each pass
  /// and at app start.
  Future<void> _cleanCycleAudio(List<RecordedCycleRef> finished) async {
    if (_reviewRunner.captureActive()) return;
    try {
      if ((await _settings.load()).testSessionRecordingEnabled) return;
      final recorder = SessionRecorder();
      await recorder.deleteCycles(finished);
      await recorder.deleteCyclesOlderThan();
    } catch (e) {
      debugPrint('HomeScreen: cycle audio cleanup failed: $e');
    }
  }

  /// A context below the shell's DefaultTabController, for [_openOverview].
  BuildContext? _tabContext;

  /// Bumped each time Settings closes, which may have deleted all data, and
  /// after each stop: it keys the NUIs, History and Insights tabs so they
  /// reload. Record is never keyed, so its engine survives.
  int _dataEpoch = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_startReminders());
    unawaited(_cleanCycleAudio(const []));
    // A pass the OS killed with the process resumes; with none pending, a
    // service left behind is stopped.
    unawaited(_reviewRunner.resumePending());
    _recording.addListener(_onRecordingChanged);
  }

  @override
  void dispose() {
    _reviewRunner.dispose();
    _recording.dispose();
    _lastRecording.dispose();
    super.dispose();
  }

  /// Applies the reminder schedule and runs the hints check.
  Future<void> _startReminders() async {
    final reminders = widget.reminders;
    if (reminders == null) return;
    try {
      await reminders.start(
        settings: await _settings.load(),
        onOpenOverview: _openOverview,
      );
      await _turnOnAwaitingReminder(reminders);
    } catch (_) {}
    await _checkHintsReady();
  }

  /// A reminder that waited for the notification permission turns on once
  /// notifications are allowed, also after the app was closed from the
  /// phone settings.
  Future<void> _turnOnAwaitingReminder(ReminderService reminders) async {
    final s = await _settings.load();
    if (!reminders.turnOn || !s.reminderAwaitingPermission) return;
    if (!await reminders.notificationsEnabled()) return;
    final next = s.copyWith(
        dailyReminderEnabled: true, reminderAwaitingPermission: false);
    await reminders.applySchedule(next);
    final result = await _settings.update((c) => c.copyWith(
        dailyReminderEnabled: true, reminderAwaitingPermission: false));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(reminderOnText(context, result.settings))));
  }

  /// On app start and after capture stops: the moments a user label can
  /// have been added.
  Future<void> _checkHintsReady() async {
    final reminders = widget.reminders;
    if (reminders == null) return;
    try {
      final store = (await _analysis).store;
      await reminders.checkHintsReady(
        userLabelled: await store.countBySource(EventSource.user),
        settings: await _settings.load(),
      );
    } catch (_) {}
  }

  /// A hints-ready tap selects Insights, the last tab when enabled.
  void _openOverview() {
    final ctx = _tabContext;
    if (!widget.overviewTab || ctx == null || !ctx.mounted) return;
    DefaultTabController.of(ctx).animateTo((widget.productionTab ? 1 : 0) +
        (widget.historyTab ? 1 : 0) +
        (widget.cycleHistoryTab ? 1 : 0));
  }

  /// Whenever recording ends, also when the engine stops itself, the
  /// NUIs, History and Insights tabs reload, so the recording's cycles show
  /// at once.
  bool _wasRecording = false;

  void _onRecordingChanged() {
    final now = _recording.value;
    if (_wasRecording && !now && mounted) setState(() => _dataEpoch++);
    _wasRecording = now;
  }

  /// "Go to Record" on an empty NUIs or Insights tab selects Record, the
  /// first tab.
  void _openRecord() {
    final ctx = _tabContext;
    if (ctx == null || !ctx.mounted) return;
    DefaultTabController.of(ctx).animateTo(0);
  }

  /// "Show saved NUIs" on Insights selects the NUIs tab.
  void _openNuis() {
    final ctx = _tabContext;
    if (ctx == null || !ctx.mounted) return;
    DefaultTabController.of(ctx).animateTo(widget.productionTab ? 1 : 0);
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SettingsScreen(
        service: _settings,
        reminders: widget.reminders,
        onDeleteAllData: _deleteAllData,
        recording: _recording,
        nuiReader: NuiReader(),
      ),
    ));
    if (mounted) setState(() => _dataEpoch++);
  }

  Future<void> _deleteAllData() async =>
      deleteAllData(await _analysis, NuiWriter(), SessionRecorder());

  Widget _withAnalysis(
      Widget Function(AnalysisService service) builder) {
    return FutureBuilder<AnalysisService>(
      future: _analysis,
      builder: (ctx, snap) {
        if (snap.hasError) {
          debugPrint('HomeScreen: analysis store unavailable: ${snap.error}');
          return const LoadErrorView();
        }
        if (!snap.hasData) return const LoadingView();
        return builder(snap.data!);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    // One flag-filtered list of records — `DefaultTabController
    // .length`, `TabBar.tabs`, and `TabBarView.children` are all derived
    // from this single list below, so they can never disagree for any
    // combination of the three tab flags.
    final tabs = <({Tab tab, Widget body})>[
      if (widget.productionTab)
        (
          tab: const Tab(text: 'Record'),
          body: _withAnalysis((s) => ProductionScreen(
                analysis: s,
                settings: _settings,
                reviewRunner: _reviewRunner,
                recording: _recording,
                onCaptureStopped: _checkHintsReady,
                lastRecording: _lastRecording,
              )),
        ),
      if (widget.historyTab)
        (
          tab: const Tab(text: 'NUIs'),
          body: _withAnalysis((s) => NuisScreen(
                key: ValueKey('nuis-$_dataEpoch'),
                store: s.store,
                transcriptionService: _transcriptionService,
                reviewProgress: _reviewRunner.progress,
                onOpenRecord: widget.productionTab ? _openRecord : null,
              )),
        ),
      if (widget.cycleHistoryTab)
        (
          tab: const Tab(text: 'History'),
          body: _withAnalysis((s) => HistoryScreen(
                key: ValueKey('history-$_dataEpoch'),
                store: s.store,
                transcriptionService: _transcriptionService,
                reviewProgress: _reviewRunner.progress,
              )),
        ),
      if (widget.overviewTab)
        (
          tab: const Tab(text: 'Insights'),
          body: _withAnalysis((s) => OverviewScreen(
                key: ValueKey('insights-$_dataEpoch'),
                store: s.store,
                model: s.model,
                // Same checkpoint capture-stop fine-tunes through:
                // "Train now" reaches it via the shell-owned
                // AnalysisService's model store, no second path-derivation.
                trainer: DifficultyTrainer.train,
                modelStore: s.modelStore,
                lastRecording: _lastRecording,
                recording: _recording,
                settings: _settings,
                onOpenNuis: widget.historyTab ? _openNuis : null,
                onOpenRecord: widget.productionTab ? _openRecord : null,
              )),
        ),
    ];

    return DefaultTabController(
      length: tabs.length,
      child: Builder(builder: (tabContext) {
        _tabContext = tabContext;
        final controller = DefaultTabController.of(tabContext);
        // System Back leaves the app only from the first tab; from any
        // other tab it selects the first.
        return ListenableBuilder(
          listenable: controller,
          builder: (context, child) => PopScope(
            canPop: controller.index == 0,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) controller.animateTo(0);
            },
            child: child!,
          ),
          child: _shellScaffold(tabs),
        );
      }),
    );
  }

  Widget _shellScaffold(List<({Tab tab, Widget body})> tabs) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('ConversationFit'),
        actions: [
          if (widget.settingsScreen)
            IconButton(
              key: const Key('open-settings'),
              icon: const Icon(Icons.settings_outlined),
              tooltip: 'Settings',
              onPressed: _openSettings,
            ),
        ],
        // Full width, text only.
        bottom: TabBar(
          tabs: [for (final t in tabs) t.tab],
        ),
      ),
      body: TabBarView(
        children: [for (final t in tabs) t.body],
      ),
    );
  }
}

/// Production screen — wires [DetectionEngine] with the real Whisper +
/// Gemma + record + foreground service stack. Requires:
///   - Android device (arm64; Gemma .litertlm is arm64-only),
///   - mic permission grant,
///   - Whisper GGML + Gemma .litertlm pre-staged on device (the
///     stores download on first use over a network the user must
///     allow once at install time).
class ProductionScreen extends StatefulWidget {
  /// Shared shell-owned analysis service: the engine writes
  /// through the same store instance Overview/History read from.
  final AnalysisService analysis;

  /// Shared shell-owned settings service: reloaded fresh on
  /// every capture start so a change made while capture was stopped is
  /// picked up.
  final SettingsService settings;

  /// Builds the [DetectionEngine] used by `_start()`.
  /// Defaults to the real production wiring below; a widget test that
  /// wants a running-state screen without spinning up whisper_ggml/Gemma/
  /// record injects a fake here instead. Only the engine construction is
  /// swapped — settings are still reloaded fresh from [settings] on every
  /// start, unaffected by this seam.
  final DetectionEngine Function({
    required AnalysisService analysis,
    required AppSettings settings,
  }) engineFactory;

  /// Builds the [BufferReplayPlayer] the flag-review surface plays the
  /// frozen snapshot through (a test seam like [engineFactory]).
  /// Defaults to the real just_audio-backed player; a widget test that
  /// wants to open the sheet without a platform audio session injects
  /// [StubBufferReplayPlayer.new] here instead.
  final BufferReplayPlayer Function() flagReviewPlayerFactory;

  /// Manual NUI flagging. This UI-only gate removes the
  /// "Flag NUI" button from the tree entirely, so the flag-review
  /// sheet/session below is simply never reachable; automatic capture is
  /// governed separately by `FeatureFlags.autoNuiCapture` (engine-side).
  final bool manualFlagging;

  /// Debug "Run snippet" affordance. OFF removes the debug
  /// button and its result rows; the automatic cycle timer is unaffected.
  final bool debugRunSnippet;

  /// Post-session review-transcription runner, triggered from
  /// [_ProductionScreenState._stop] once the engine has stopped. Null in a
  /// widget test that doesn't exercise the pass; the production shell
  /// (`HomeScreen`) always passes the one it shares with `HistoryScreen`.
  final PendingReviewRunner? reviewRunner;

  /// Gates the post-session review-transcription trigger.
  /// Defaulted to the central flag so a widget test can flip it without
  /// touching the flag file; OFF means stopping capture never starts a
  /// pass, regardless of [reviewRunner].
  final bool nuiReviewTranscription;

  /// Runs the shell's hints-ready check once capture has stopped.
  /// Fire-and-forget; null in most tests.
  final Future<void> Function()? onCaptureStopped;

  /// Set to whether the engine runs or a start, stop or run is in progress;
  /// null in most tests.
  final ValueNotifier<bool>? recording;

  /// The recording that ended last, shell-owned so Insights shows it too;
  /// null keeps it on this tab only.
  final ValueNotifier<LastRecording?>? lastRecording;

  /// How often the status counts are read from the store while recording;
  /// short in tests.
  final Duration statusRefresh;

  /// How long a download may show no new megabyte before the step line
  /// waits for the connection; short in tests.
  final Duration stallAfter;

  /// Opens the app's page in the phone settings after a permanent
  /// microphone refusal; a test seam like
  /// Settings' own.
  final Future<void> Function() onOpenPhoneSettings;

  /// The microphone line's source; null uses
  /// [MicRouter.shared], the router the production engine routes with.
  final MicRouter? micRouter;

  const ProductionScreen({
    super.key,
    required this.analysis,
    required this.settings,
    this.engineFactory = _defaultEngineFactory,
    this.flagReviewPlayerFactory = JustAudioBufferReplayPlayer.new,
    this.manualFlagging = FeatureFlags.manualFlagging,
    this.debugRunSnippet = FeatureFlags.debugRunSnippet,
    this.reviewRunner,
    this.nuiReviewTranscription = FeatureFlags.nuiReviewTranscription,
    this.onCaptureStopped,
    this.recording,
    this.lastRecording,
    this.statusRefresh = const Duration(seconds: 5),
    this.stallAfter = downloadStallAfter,
    this.onOpenPhoneSettings = _openPhoneSettings,
    this.micRouter,
  });

  static Future<void> _openPhoneSettings() async {
    await openAppSettings();
  }

  /// Not the plain `DetectionEngine.production()` call: omitting `analysis`
  /// would skip the analysis stage entirely, leaving History empty. The
  /// shell's service is injected (not owned), so engine dispose cannot close
  /// the store under Overview/History. `FeatureFlags.analysisStage` OFF
  /// passes
  /// `analysis: null` instead — the engine's existing null-analysis seam is
  /// the OFF behavior, so no cycles persist to the store while classify
  /// still runs; `ownsAnalysis` stays false either way, since the shell
  /// still owns whatever instance it holds.
  static DetectionEngine _defaultEngineFactory({
    required AnalysisService analysis,
    required AppSettings settings,
  }) =>
      DetectionEngine.production(
        analysis: FeatureFlags.analysisStage ? analysis : null,
        settings: settings,
      );

  @override
  State<ProductionScreen> createState() => _ProductionScreenState();
}

/// Which model a start failure is about, and whether it is missing after
/// its download; null for any other failure.
(String, bool)? _startFailureCause(Object error) => switch (error) {
      MissingLlmModelException() => ('text model', true),
      LlmModelLoadException() => ('text model', false),
      MissingSttModelException() => ('speech model', true),
      _ => null,
    };

/// The one plain line a failed start shows: a model
/// still missing after its download names the download and Wi-Fi, a model
/// that is there but does not load says so; the switch is the retry. Anything
/// else reads as a plain failure.
/// The error itself goes to the log.
String startFailureLine(Object error) {
  final cause = _startFailureCause(error);
  if (cause == null) return 'Recording could not start.';
  // Both name the switch and a step the user can take.
  return cause.$2
      ? "Recording could not start: the app's one-time download did not "
          'finish. Check your Wi-Fi, then turn on Record conversations again.'
      : 'Recording could not start: the app could not load what it needs. '
          'Turn on Record conversations again.';
}

/// The line a refused microphone permission shows, one per status: the switch stays the retry, and a
/// permanent refusal is fixed only in the phone settings.
String micPermissionLine(MicPermissionStatus status) => switch (status) {
      MicPermissionStatus.permanentlyDenied => micPermanentlyDeniedLine,
      MicPermissionStatus.restricted =>
        'Microphone access is blocked on this phone, so recording cannot '
            'start.',
      _ => 'Recording needs the microphone. Turn on Record conversations '
          'again and tap Allow.',
    };

/// The line of a permanent microphone refusal, under which the tab offers
/// "Open phone settings".
const String micPermanentlyDeniedLine = 'Microphone access is off for '
    'ConversationFit. Tap Open phone settings, allow Microphone, then turn '
    'on Record conversations again.';

/// The developer line under a failed start naming the model, kept apart
/// from the user sentence; null when no model is to
/// blame.
String? startFailureDetail(Object error) {
  final cause = _startFailureCause(error);
  return cause == null ? null : 'Details: ${cause.$1}';
}

/// Whether [step] downloads a model, the steps that can take long.
bool startStepIsDownload(StartStep? step) =>
    step == StartStep.speechDownload || step == StartStep.textDownload;

/// How long a download may show no new megabyte before the step line says
/// it waits for the connection.
const Duration downloadStallAfter = Duration(seconds: 30);

/// The plain line naming what start is doing and the model it is on. A null [step] is
/// the moment before the first step. A
/// download reads "Waiting for the connection…" while [stalled]; its sizes are
/// on [startStepSizeLine].
String startStepLine(StartStep? step,
    {int? receivedMb, int? totalMb, bool stalled = false}) {
  final line = switch (step) {
    StartStep.speechDownload || StartStep.textDownload => stalled
        ? 'Waiting for the connection…'
        : 'Downloading what the app needs…',
    StartStep.speechModel || StartStep.textModel || null =>
      'Getting ready to record…',
  };
  final model = switch (step) {
    StartStep.speechModel || StartStep.speechDownload => ' (speech model)',
    StartStep.textModel || StartStep.textDownload => ' (text model)',
    null => '',
  };
  final tail = model;
  if (!startStepIsDownload(step) || receivedMb == null) return '$line$tail';
  if (totalMb == null) return '$line $receivedMb MB$tail';
  final percent = (receivedMb * 100 ~/ totalMb).clamp(0, 100);
  return '$line $percent% ($receivedMb of $totalMb MB)$tail';
}

/// The line under a download: first start only, Wi-Fi,
/// and that recording continues. No size or time estimate.
String startStepSizeLine(StartStep step) =>
    'First start only. Keep Wi-Fi on. Recording continues; cycles are '
    'judged when this finishes.';

/// The line shown when a running recording stopped because a model could
/// not be had.
String modelUnavailableLine(Object? error) {
  final cause = error == null ? null : _startFailureCause(error);
  return cause != null && cause.$2
      ? "Recording stopped: the app's one-time download did not finish. "
          'Check your Wi-Fi, then turn on Record conversations again.'
      : 'Recording stopped: the app could not load what it needs. Turn on '
          'Record conversations again.';
}

class _ProductionScreenState extends State<ProductionScreen>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  /// Every state change of this tab goes through here, so
  /// [ProductionScreen.recording] follows the engine, start and stop
  /// without a call at each site.
  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    widget.recording?.value = _busy || (_engine?.isRunning ?? false);
  }

  DetectionEngine? _engine;

  MicRouter get _micRouter => widget.micRouter ?? MicRouter.shared;

  /// The one plain line a failure shows; the
  /// exception itself goes to the log, except for the developer-only
  /// run-snippet path.
  String? _lastError;

  /// The developer detail of a start failure and the line it belongs to:
  /// shown only while that very line is [_lastError].
  String? _errorDetail;
  String? _errorDetailFor;

  /// Sets a start failure's line and its developer detail.
  void _setStartFailure(Object error) {
    final line = startFailureLine(error);
    _lastError = line;
    _errorDetail = startFailureDetail(error);
    _errorDetailFor = line;
  }

  PipelineResult? _lastResult;
  bool _busy = false;

  /// Status facts: when the running recording
  /// began, its cycles so far, the settings it read, and the one that
  /// ended last. A one-second ticker drives the elapsed time and reads the
  /// counts every [ProductionScreen.statusRefresh].
  DateTime? _recordingSince;
  CycleTally _tally = CycleTally.empty;

  /// A recording ran in this app run, so the counts are its, also after
  /// stop.
  bool _counted = false;
  AppSettings? _shownSettings;
  LastRecording? _lastRecording;
  Timer? _statusTimer;
  DateTime _lastTallyRead = DateTime.fromMillisecondsSinceEpoch(0);

  /// Stop is running: the mic is already released, so "Flag NUI" is
  /// absent until stop returns.
  bool _stopping = false;

  /// Start is running: the switch reads on and is disabled meanwhile.
  bool _starting = false;

  /// The shell's tab controller, watched so the failure line clears when
  /// the Record tab is shown again after another tab.
  /// Record is the first tab whenever it is present.
  TabController? _tabs;
  bool _leftTab = false;

  /// The failure line shown when the user left the tab. Only that one
  /// clears on return: a line set while away has not been seen yet.
  String? _errorAtLeave;

  /// A download whose megabytes have not moved for [downloadStallAfter]
  /// makes the step line say it waits for
  /// the connection. The timer restarts with every new megabyte.
  Timer? _stallTimer;
  bool _stalled = false;
  (StartStep?, int?)? _lastProgress;

  void _watchStall(EngineStatus status) {
    final progress = (status.startStep, status.downloadedMb);
    if (progress == _lastProgress) return;
    _lastProgress = progress;
    _stalled = false;
    _stallTimer?.cancel();
    _stallTimer = null;
    if (!startStepIsDownload(status.startStep)) return;
    _stallTimer = Timer(widget.stallAfter, () {
      if (mounted) setState(() => _stalled = true);
    });
  }

  void _endStallWatch() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _stalled = false;
    _lastProgress = null;
  }

  @override
  void initState() {
    super.initState();
    _lastRecording = widget.lastRecording?.value;
    // Live capture has priority over the post-session pass: it yields while
    // a start is under way or the engine runs.
    widget.reviewRunner?.captureActive =
        () => _starting || (_engine?.isRunning ?? false);
    unawaited(_loadShownSettings());
    // The idle line names the microphone a start would use.
    unawaited(_micRouter.refresh());
  }

  Future<void> _loadShownSettings() async {
    try {
      final s = await widget.settings.load();
      if (mounted && _shownSettings == null) {
        setState(() => _shownSettings = s);
      }
    } catch (e) {
      debugPrint('ProductionScreen: settings unavailable: $e');
    }
  }

  void _startStatus(DateTime since) {
    _recordingSince = since;
    _tally = CycleTally.empty;
    _counted = true;
    _statusTimer?.cancel();
    _statusTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final now = DateTime.now();
      if (now.difference(_lastTallyRead) >= widget.statusRefresh) {
        _lastTallyRead = now;
        unawaited(_readTally());
      }
      setState(() {});
    });
  }

  Future<void> _readTally() async {
    final since = _recordingSince;
    if (since == null) return;
    try {
      final events = await widget.analysis.store
          .eventsSince(since.millisecondsSinceEpoch);
      if (mounted && identical(since, _recordingSince)) {
        setState(() => _tally = CycleTally.of(events));
      }
    } catch (e) {
      debugPrint('ProductionScreen: status counts unavailable: $e');
    }
  }

  /// Ends the status of a recording, read once more after the last cycle
  /// was judged, and keeps it as the last recording. Once per recording.
  Future<void> _finishStatus() async {
    final since = _recordingSince;
    if (since == null) return;
    _statusTimer?.cancel();
    _statusTimer = null;
    await _readTally();
    if (!mounted || !identical(since, _recordingSince)) return;
    final last = (length: DateTime.now().difference(since), nuis: _tally.nuis);
    setState(() {
      _recordingSince = null;
      _lastRecording = last;
    });
    widget.lastRecording?.value = last;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tabs = DefaultTabController.maybeOf(context);
    if (identical(tabs, _tabs)) return;
    _tabs?.removeListener(_onTabChanged);
    _tabs = tabs?..addListener(_onTabChanged);
  }

  void _onTabChanged() {
    final index = _tabs?.index;
    if (index == null || !mounted) return;
    if (index != 0) {
      if (!_leftTab) _errorAtLeave = _lastError;
      _leftTab = true;
    } else if (_leftTab) {
      _leftTab = false;
      final seen = _errorAtLeave;
      _errorAtLeave = null;
      if (seen != null && identical(seen, _lastError)) {
        setState(() => _lastError = null);
      }
    }
  }

  /// Whether the running session stores every cycle (test-session
  /// recording), read at start like every other setting. Shown on the tab
  /// regardless of developer options.
  bool _testMode = false;

  /// The engine's own account of what it is doing, why it stopped, and what
  /// the battery last read. Mirrored into state through [_onEngineStatus] so
  /// the master switch and the warning below rebuild when the ENGINE changes
  /// it, not only when the operator does.
  EngineStatus _engineStatus = EngineStatus.idle;

  /// UTC instant the current (or most recent) capture session started, the
  /// bound [_stop] hands to the post-session review pass. Recorded once `start()` has
  /// returned, so it can only be earlier than any bundle the session goes on
  /// to write. Null before the first start of this app run; the switch below
  /// only offers stop while the engine is running, so [_stop] never reads it
  /// null in practice.
  DateTime? _sessionStartedAt;

  void _onEngineStatus() {
    final status = _engine?.status.value;
    if (status == null || !mounted) return;
    setState(() {
      _engineStatus = status;
      _watchStall(status);
      // The engine stopped itself: say
      // so, or the switch just flips off; the next start clears it.
      if (!status.running && status.stopReason == EngineStopReason.error) {
        _lastError = 'Recording stopped: the microphone stopped working. '
            'Turn recording on again.';
      }
      if (!status.running &&
          status.stopReason == EngineStopReason.modelUnavailable) {
        final error = _engine?.modelError;
        final line = modelUnavailableLine(error);
        _lastError = line;
        _errorDetail = error == null ? null : startFailureDetail(error);
        _errorDetailFor = line;
      }
    });
    if (!status.running && !_busy) unawaited(_finishStatus());
  }

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _starting = true;
      _lastError = null;
    });
    try {
      // Settings take effect at next engine start (app-settings spec):
      // reload fresh here rather than reuse whatever the previous engine
      // saw, so a change made while capture was stopped is picked up.
      // The master switch is disabled while `_busy` (see build() below),
      // so any previous engine is guaranteed stopped — safe to dispose
      // before replacing it.
      final settings = await widget.settings.load();
      _testMode = settings.testSessionRecordingEnabled;
      _shownSettings = settings;
      final tappedAt = DateTime.now();
      final old = _engine;
      if (old != null) {
        old.status.removeListener(_onEngineStatus);
        await old.dispose();
      }
      _engine = widget.engineFactory(
        analysis: widget.analysis,
        settings: settings,
      );
      _engine!.status.addListener(_onEngineStatus);
      final outcome = await _engine!.start();
      // Recorded whatever the outcome: a start that failed or was denied
      // writes no bundles, so an unused bound costs nothing, while a null
      // one would send the pass over the whole store again.
      _sessionStartedAt = DateTime.now().toUtc();
      if (!mounted) return;
      if (outcome case StartedFailed(:final error)) {
        debugPrint('ProductionScreen: start failed: $error');
      }
      setState(() {
        _engineStatus = _engine?.status.value ?? EngineStatus.idle;
        switch (outcome) {
          case StartedOk():
            _lastError = null;
            _startStatus(tappedAt);
          case StartedPermissionDenied(:final status):
            _lastError = micPermissionLine(status);
          case StartedFailed(:final error):
            _setStartFailure(error);
        }
      });
    } catch (e) {
      // A start whose own teardown failed throws instead of answering an
      // outcome; the switch stays off and says so rather than going quiet.
      debugPrint('ProductionScreen: start threw: $e');
      if (!mounted) return;
      setState(() {
        _engineStatus = _engine?.status.value ?? EngineStatus.idle;
        _setStartFailure(e);
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _starting = false;
          // The model steps run on in the background of a running
          // recording; their stall watch ends with them.
          if (_engineStatus.startStep == null) _endStallWatch();
        });
      }
    }
  }

  Future<void> _stop() async {
    setState(() {
      _busy = true;
      _stopping = true;
      _lastError = null;
    });
    // The lease [DetectionEngine.stop] keeps for the pass; always given back,
    // when the pass is done or was never started.
    final stoppedEngine = _engine;
    var leaseWithPass = false;
    try {
      await stoppedEngine?.stop(keepProcessing: true);
      if (!mounted) return;
      await _finishStatus();
      if (!mounted) return;
      // Post-session review-transcription pass: triggered
      // here, once capture has actually stopped, not at app start and not
      // during capture, so it never competes with a live cycle's own
      // decode on the shared STT serial chain. Fire-and-forget: the runner
      // itself never throws to the UI, and its progress is observed via
      // `widget.reviewRunner.progress`, not this future.
      //
      // Bounded to the session that just ended: an unbounded pass can put
      // every older provisional bundle on the one serial STT chain ahead of
      // the bundle the operator just opened, delaying its transcript by
      // hours. Older bundles are transcribed when opened by hand.
      final runner = widget.reviewRunner;
      if (widget.nuiReviewTranscription && runner != null) {
        leaseWithPass = true;
        unawaited(runner
            .runPending(since: _sessionStartedAt)
            .whenComplete(() => stoppedEngine?.releaseProcessingLease()));
      }
      final stopped = widget.onCaptureStopped;
      if (stopped != null) unawaited(stopped());
    } catch (e) {
      debugPrint('ProductionScreen: stop failed: $e');
      if (!mounted) return;
      setState(() => _lastError = 'Recording could not stop cleanly.');
    } finally {
      if (!leaseWithPass) unawaited(stoppedEngine?.releaseProcessingLease());
      if (mounted && !(_engine?.isRunning ?? false)) {
        unawaited(_finishStatus());
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _stopping = false;
        });
      }
    }
  }

  Future<void> _runOnce() async {
    setState(() {
      _busy = true;
      _lastError = null;
    });
    try {
      final r = await _engine!.runOnce();
      if (!mounted) return;
      setState(() => _lastResult = r);
    } catch (e) {
      if (!mounted) return;
      setState(() => _lastError = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _statusTimer?.cancel();
    _stallTimer?.cancel();
    _tabs?.removeListener(_onTabChanged);
    _engine?.status.removeListener(_onEngineStatus);
    unawaited(_engine?.dispose());
    super.dispose();
  }

  /// The low-battery sentence to show, or null when there is nothing to say.
  ///
  /// Shown only while capture runs, only under
  /// [DetectionEngine.lowBatteryWarningPercent], and only when the device is
  /// known NOT to be charging: `charging` is null when there is no reading at
  /// all, and a phone whose battery cannot be read is not a phone to warn
  /// about. The sentence says the capture keeps going, because it does.
  String? _lowBatteryWarning() {
    final status = _engineStatus;
    final level = status.batteryLevel;
    if (level == null || status.charging != false) return null;
    if (level >= DetectionEngine.lowBatteryWarningPercent) return null;
    return 'Battery at $level%, not charging. Recording keeps running; '
        'the phone may shut down.';
  }

  /// The received share of a download whose size is known, else null.
  static double? _downloadFraction(EngineStatus status) {
    final received = status.downloadedMb;
    final total = status.downloadTotalMb;
    if (received == null || total == null || total <= 0) return null;
    return (received / total).clamp(0.0, 1.0);
  }

  /// The status facts: what recording is doing,
  /// this recording's counts, the settings it runs with and the last one.
  List<Fact> _statusFacts(bool running) {
    final status = _engineStatus;
    final since = _recordingSince;
    final t = _tally;
    final last = t.last;
    final s = _shownSettings;
    final stopping = _busy && !_starting && running;
    return [
      fact(
          'State',
          _starting
              ? 'Starting'
              : stopping
                  ? 'Stopping'
                  : running
                      ? 'Recording'
                      : 'Off',
          key: const Key('status-state')),
      fact(
          'Step',
          _starting || status.startStep != null
              ? switch (status.startStep) {
                  StartStep.speechDownload => 'Downloading speech model',
                  StartStep.textDownload => 'Downloading text model',
                  StartStep.speechModel => 'Loading speech model',
                  StartStep.textModel => 'Loading text model',
                  null => 'Preparing',
                }
              : stopping
                  ? (status.finishing ? 'Judging the last audio' : 'Stopping')
                  : running
                      ? 'Listening, one cycle every '
                          '${s?.cycleIntervalSeconds ?? '-'} s'
                      : '-',
          key: const Key('status-step')),
      fact('Elapsed',
          since == null ? '-' : mmss(DateTime.now().difference(since)),
          key: const Key('status-elapsed')),
      fact('Cycles judged', !_counted ? '-' : '${t.cycles}',
          key: const Key('status-cycles')),
      fact(
          'NUIs',
          !_counted
              ? '-'
              : '${t.found} found by the app · ${t.flagged} flagged by you',
          key: const Key('status-nuis')),
      fact(
          'Skipped',
          !_counted
              ? '-'
              : '${t.noSpeech} no speech · ${t.unclear} unclear',
          key: const Key('status-skipped')),
      fact(
          'Last cycle',
          last == null
              ? (!_counted ? '-' : noneYet)
              : joinParts([
                  formatRelativeStamp(
                      DateTime.fromMillisecondsSinceEpoch(last.tsMillis),
                      seconds: true),
                  last.source == EventSource.user
                      ? 'Flagged by you'
                      : last.difficulty
                          ? 'NUI'
                          : 'No NUI',
                  switch (noiseLevelOf(last.rmsDbfs)) {
                    final level? => noiseLevelLabel(level),
                    null => 'Noise not measured',
                  },
                ]),
          key: const Key('status-last-cycle')),
      fact(
          'Battery',
          status.batteryLevel == null
              ? '-'
              : '${status.batteryLevel}%'
                  '${status.charging == true ? ', charging' : ''}',
          key: const Key('status-battery')),
      fact(
          'Settings',
          s == null
              ? '-'
              : joinParts([
                  'cycle ${s.chunkWindowSeconds} s every '
                      '${s.cycleIntervalSeconds} s',
                  'live ${s.sttModel.modelName} ${s.sttVariant.name}',
                  'saving ${s.nuiPersistenceEnabled ? 'on' : 'off'}',
                  'test mode ${s.testSessionRecordingEnabled ? 'on' : 'off'}',
                ]),
          key: const Key('status-settings')),
      fact('Last recording',
          _lastRecording == null ? noneYet : lastRecordingText(_lastRecording!),
          key: const Key('last-recording')),
    ];
  }

  void _onFlagPressed() {
    unawaited(showManualFlagSheet(context, _engine!,
        playerFactory: widget.flagReviewPlayerFactory));
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAliveClientMixin contract.
    final running = _engine?.isRunning ?? false;
    final r = _lastResult;
    final lowBatteryWarning = running ? _lowBatteryWarning() : null;
    // Always shown; the button needs a running
    // engine.
    final debugTools = widget.debugRunSnippet;
    // Scrolls, so large text and a short screen never overflow.
    return SingleChildScrollView(
      key: const Key('record-scroll'),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Single master switch replaces the old Start/Stop
          // button pair. Its value is the engine's own `isRunning` — never
          // a locally-tracked bool — so a permission-denied or failed start
          // (which leaves the engine not running) flips it back off for
          // free, with no extra state to keep in sync.
          // The switch and its label read as one node, and the label wraps.
          MergeSemantics(
            child: Row(
              children: [
                Switch(
                  key: const Key('capture-master-switch'),
                  value: running || _starting,
                  onChanged:
                      _busy ? null : (value) => value ? _start() : _stop(),
                ),
                const SizedBox(width: 8),
                const Flexible(child: Text('Record conversations')),
                // Next to the switch only while stop runs; start leads its
                // step line with its own.
                if (_busy && !_starting) ...[
                  const SizedBox(width: 16),
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ],
              ],
            ),
          ),
          // The microphone, always shown: idle the one a start would use,
          // recording the one in use.
          const SizedBox(height: 4),
          ValueListenableBuilder<MicChoice>(
            valueListenable: _micRouter.current,
            builder: (_, mic, _) =>
                Text(mic.line, key: const Key('record-mic-line')),
          ),
          // A stop now finishes the cycle in flight and judges the audio
          // since the last one, which can take a minute: say so, so the
          // spinner reads as work rather than a hang.
          if (_busy && !_starting && _engineStatus.finishing) ...[
            const SizedBox(height: 8),
            const Text(
              'Saving the last moments…',
              key: Key('capture-finishing-line'),
            ),
          ],
          // From the tap on, also before the engine names its first step.
          // A spinner leads the line, where it reads as work.
          if (_starting || _engineStatus.startStep != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                const SizedBox(
                  key: Key('capture-start-spinner'),
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    startStepLine(_engineStatus.startStep,
                        receivedMb: _engineStatus.downloadedMb,
                        totalMb: _engineStatus.downloadTotalMb,
                        stalled: _stalled),
                    key: const Key('capture-start-step-line'),
                  ),
                ),
              ],
            ),
            // A download can take long: a bar when its size is known, then
            // the sizes, Wi-Fi and that start goes on without the user.
            if (_engineStatus.startStep case final step?
                when startStepIsDownload(step)) ...[
              if (_downloadFraction(_engineStatus) case final fraction?) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(
                    key: const Key('capture-download-progress'),
                    value: fraction),
              ],
              const SizedBox(height: 8),
              Text(startStepSizeLine(step),
                  key: const Key('capture-start-auto-line')),
            ],
          ],
          // Not while stop is finishing the last cycle: the mic is already
          // released by then, so a
          // "Recording" dot would say the opposite of what the phone does.
          if (running && !_engineStatus.finishing) ...[
            const SizedBox(height: 12),
            const _RecordingIndicator(),
            if (_testMode) ...[
              const SizedBox(height: 8),
              const Text(
                'Test mode: all audio and text are saved on this device.',
                key: Key('test-mode-line'),
              ),
            ],
          ],
          // A warning and nothing else: the switch
          // above stays on, the cycle keeps running, and the level in the
          // sentence is the real reading, which is what makes it believable.
          if (lowBatteryWarning != null) ...[
            const SizedBox(height: 12),
            Card(
              key: const Key('low-battery-banner'),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.battery_alert_outlined),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        lowBatteryWarning,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (_lastError != null) ...[
            const SizedBox(height: 16),
            Text(
              _lastError!,
              key: const Key('capture-error-line'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            // Only the phone settings can undo a permanent refusal; the
            // switch stays the retry.
            if (_lastError == micPermanentlyDeniedLine)
              TextButton(
                key: const Key('capture-open-settings'),
                style: TextButton.styleFrom(padding: EdgeInsets.zero),
                onPressed: () => unawaited(widget.onOpenPhoneSettings()),
                child: const Text('Open phone settings'),
              ),
            // On its own muted line.
            if (_errorDetail != null &&
                identical(_errorDetailFor, _lastError)) ...[
              const SizedBox(height: 4),
              Text(
                _errorDetail!,
                key: const Key('capture-error-detail'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ],
          ],
          // Absent from the tree when its flag is off, while recording is
          // off or starting, and while recording stops and the mic is released.
          if (widget.manualFlagging && running && !_stopping) ...[
            const SizedBox(height: 16),
            OutlinedButton.icon(
              key: const Key('manual-flag-button'),
              onPressed: _onFlagPressed,
              icon: const Icon(Icons.flag_outlined),
              label: const Text('Flag NUI'),
            ),
          ],
          const FactHeading('Status'),
          FactTable(key: const Key('record-status'), _statusFacts(running)),
          // Debug affordance, always shown, enabled while
          // recording; the rows hold the last
          // manual run only, never an automatic cycle.
          if (debugTools) ...[
            const Divider(height: 32),
            TextButton.icon(
              key: const Key('run-snippet-button'),
              style: TextButton.styleFrom(padding: EdgeInsets.zero),
              onPressed: _busy || !running ? null : _runOnce,
              icon: const Icon(Icons.fast_forward, size: 18),
              label: const Text('Run snippet (debug)'),
            ),
            const FactHeading('Last snippet'),
            FactTable(
              key: const Key('snippet-result'),
              r == null
                  ? [fact('Result', noneYet)]
                  : [
                      fact('Transcript', r.transcript.transcript),
                      fact('STT latency', '${r.transcript.latencyMs} ms'),
                      fact('Trouble', '${r.classification.trouble}'),
                      fact('Source', r.classification.source),
                      // Only a fallback carries one: it tells "the LLM was
                      // busy" from "the LLM was too slow".
                      if (r.classification.reason != null)
                        fact('Fallback reason',
                            '${r.classification.reason}'),
                      fact('Classify latency',
                          '${r.classification.latencyMs} ms'),
                    ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Pulsing recording chip — shown on the production surface
/// only while capture is running, alongside (not instead of) the Android
/// foreground-service notification, which stays the OS-level indicator.
class _RecordingIndicator extends StatefulWidget {
  const _RecordingIndicator();

  @override
  State<_RecordingIndicator> createState() => _RecordingIndicatorState();
}

class _RecordingIndicatorState extends State<_RecordingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      key: const Key('recording-indicator'),
      mainAxisSize: MainAxisSize.min,
      children: [
        FadeTransition(
          opacity: _controller.drive(CurveTween(curve: Curves.easeInOut)),
          child: Container(
            width: 10,
            height: 10,
            decoration: const BoxDecoration(
              color: Colors.red,
              shape: BoxShape.circle,
            ),
          ),
        ),
        const SizedBox(width: 8),
        const Text('Recording'),
      ],
    );
  }
}
