/// Central feature-flag control file.
///
/// THE RULE: every app feature and UI view part gets exactly one
/// compile-time `const bool` HERE, nowhere else, so each can be enabled
/// or disabled one by one from this single file. A new feature lands with
/// its flag; a surface is switched off by flipping its flag, not by
/// deleting code.
///
/// These are developer build-time switches, NOT user settings:
/// they never enter [AppSettings], the settings JSON, or any persisted
/// format. Defaults are `true` unless a flag's doc states why
/// it ships off. Turning a flag off removes a surface or skips a stage; it
/// never deletes or exports persisted data.
///
/// `const` is deliberate: disabled widget subtrees tree-shake out of the
/// release APK, and any combination of values must compile.
abstract final class FeatureFlags {
  // ── UI: main tabs. Tabs and views are built from one
  //    flag-filtered list, so TabBar/TabBarView/controller length can
  //    never disagree. At least one tab MUST stay enabled — main()
  //    asserts [enabledTabCount] >= 1 in debug builds.

  /// Insights tab (was Overview): NUI count, recommendation card,
  /// frequency profile, learning card. OFF removes the whole tab.
  static const bool overviewTab = true;

  /// NUIs tab: the NUI list and the NUI review. OFF removes the tab and
  /// every route into those surfaces; bundles on disk are untouched.
  static const bool historyTab = true;

  /// History tab: every stored cycle, with or
  /// without an NUI, and the cycle log copy. OFF removes the tab; the
  /// store is untouched.
  static const bool cycleHistoryTab = true;

  /// Record tab (was Production): capture master switch, recording
  /// indicator, manual flag. OFF removes live capture entirely;
  /// [manualFlagging] and [debugRunSnippet] are moot while this is off.
  static const bool productionTab = true;

  // ── UI: view parts within screens.

  /// Recommendation card on Overview. OFF removes the card; the
  /// underlying store data stays intact and readable.
  ///
  /// The tips come from the rule table in `recommendationsFor`
  /// (lib/ui/recommendation.dart).
  static const bool overviewRecommendations = true;

  /// Frequency-profile block on Overview: the EQ-curve mockup plus the
  /// hearing-aid simulation. OFF removes both together (one block, one
  /// flag).
  static const bool overviewFrequencyProfile = true;

  /// Learning card on Overview (model state, difficulty-by-noise-level
  /// rows, "Train now"). OFF removes it; capture-stop
  /// fine-tuning is governed separately by [difficultyFineTune].
  static const bool overviewLearningCard = true;

  /// Severity tag (low / medium / high) in the NUI list rows and the NUI
  /// detail. OFF hides the tag; bundles still record their severity. Moot
  /// while [historyTab] is off.
  static const bool nuiSeverityTag = true;

  /// Manual NUI flagging: the flag button on Production, the
  /// flag-review sheet, and the engine's flag-review session. OFF removes
  /// the whole manual path; automatic capture is governed separately by
  /// [autoNuiCapture].
  static const bool manualFlagging = true;

  /// Debug "Run snippet" button and its result rows on Record. OFF removes
  /// both; the automatic
  /// cycle timer is unaffected.
  static const bool debugRunSnippet = true;

  /// Test-session settings and recorded-cycle playback surfaces. Disabling
  /// them does not change recording; the persisted setting controls retention.
  static const bool testSessionRecording = true;

  /// Settings entry point (app-bar gear) and the Settings screen. OFF
  /// removes the surface; persisted settings still load and apply — they
  /// just can't be edited in-app.
  static const bool settingsScreen = true;

  /// Capture fields of the Settings screen (buffer/window/cadence int
  /// fields, in Advanced). OFF removes them; the persisted
  /// values keep applying.
  /// Moot while [settingsScreen] is off.
  static const bool settingsCaptureSection = true;

  /// Model fields of the Settings screen (review STT model in NUIs; live
  /// STT model, STT variant and SLM line in Advanced). OFF
  /// removes them; the persisted choices keep applying. Moot while [settingsScreen] is off.
  static const bool settingsModelsSection = true;

  /// Privacy fields of the Settings screen (nui-persistence switch, and the
  /// retention cap in NUIs). OFF removes them; the persisted values keep
  /// applying. Moot while [settingsScreen] is off.
  static const bool settingsPrivacySection = true;

  /// About section of the Settings screen: the installed version (change
  /// restore-full-app). OFF removes it. Moot while [settingsScreen] is off.
  static const bool settingsAboutSection = true;

  /// Review-path transcription in NUI review: the transcribe-on-open
  /// run and its Retry button. OFF shows only the provisional per-cycle
  /// transcript lines already in the bundle; no small-model pass (~4 min
  /// of compute per bundle) is ever started. Moot while [historyTab]
  /// is off.
  static const bool nuiReviewTranscription = true;

  /// Exports: the NUIs tab's Export (snapshot collection) and the cycle
  /// log's events export. OFF removes both; nothing else copies data out of
  /// the app-private store. Moot while [historyTab] is off.
  static const bool historyExport = true;

  /// Destructive controls: "Delete all data" in Settings > Privacy and NUI
  /// review's per-bundle "Delete NUI" button. OFF removes both; data can
  /// then only shrink via the retention cap, never by an in-app tap.
  /// Retention pruning is a cap, not a feature, and stays ungated.
  static const bool dataDeletion = true;

  /// Daily turn-on reminder: its
  /// switch and time in Settings, and its scheduling. OFF removes both and
  /// cancels a reminder scheduled earlier, so none fires that the app
  /// cannot turn off. The persisted setting is kept.
  static const bool reminderTurnOn = true;

  /// Hints-ready notification: its switch in Settings and the check on app
  /// start and capture stop. OFF removes both; the once-only marker is kept.
  ///
  /// OFF by default.
  static const bool reminderHintsReady = false;

  // ── Engine: pipeline stages, gated at the production-factory wiring
  //    seams only — stage-internal code never reads flags.

  /// Live speech gate (Silero VAD) ahead of STT. OFF wires no detector
  /// (the raw constructor's null = gate disabled), so every cycle
  /// proceeds ungated straight to transcription.
  static const bool speechGate = true;

  /// SLM comprehension classification (Gemma). OFF wires the dispatcher
  /// with no LLM call, so its existing rule-based fallback classifies
  /// every cycle and the Gemma model is never staged or warmed — no
  /// download, no GPU/RAM footprint.
  static const bool slmClassification = true;

  /// Analysis stage (RMS level + 8-band SNR into the
  /// encrypted store). OFF passes `analysis: null` at the wiring seams:
  /// cycles classify but persist no analysis events. Existing store data
  /// is untouched.
  static const bool analysisStage = true;

  /// Difficulty-model fine-tune on capture stop. OFF skips the
  /// train-on-stop hook; the persisted checkpoint is untouched and the
  /// Overview learning card (if enabled) can still train manually.
  static const bool difficultyFineTune = true;

  /// Automatic NUI capture when a cycle classifies difficult. OFF
  /// writes no auto bundles; [manualFlagging] still works and the
  /// `nuiPersistenceEnabled` user setting still governs whichever
  /// paths are enabled.
  static const bool autoNuiCapture = true;

  /// Automatic detection cycling: the periodic timer that drives a
  /// STT+classify cycle every `cycleIntervalSeconds` while capture runs.
  /// OFF schedules no timer (the raw constructor's `cycleInterval: null`
  /// state) — capture still fills the rolling buffer, manual flagging and
  /// the debug run-snippet button still work; nothing runs on its own.
  static const bool autoDetectionCycles = true;

  /// Headset microphone preference: hearing
  /// aid, Bluetooth and wired headset microphones before the phone's. OFF
  /// records from the phone microphone on the platform default route, asks
  /// for no Bluetooth permission and still shows "Mic: phone".
  static const bool preferHeadsetMic = true;

  /// How many main tabs are enabled. Compile-time usable;
  /// `main()` asserts this is >= 1 in debug builds so an all-tabs-off
  /// build fails fast, naming this file.
  static const int enabledTabCount =
      (overviewTab ? 1 : 0) +
      (historyTab ? 1 : 0) +
      (cycleHistoryTab ? 1 : 0) +
      (productionTab ? 1 : 0);
}
