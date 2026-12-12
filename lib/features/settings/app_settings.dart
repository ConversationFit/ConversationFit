import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:whisper_ggml/whisper_ggml.dart' show WhisperModel;

import '../stt/stt_config.dart';

/// Default (and, today, only) SLM entry — a config-list seam
/// so a future model just joins [supportedSlmModels].
const defaultSlmModel = 'gemma-4-E2B-it';
const supportedSlmModels = [defaultSlmModel];

/// STT models available for live detection, smallest first. Live defaults to
/// `base`; review defaults to `small` and also offers Turbo.
const supportedSttModels = <WhisperModel>[
  WhisperModel.tiny,
  WhisperModel.base,
  WhisperModel.small,
];

/// Models offered for the live per-cycle path.
const supportedLiveSttModels = supportedSttModels;

/// Models offered for the review path, including Turbo. Review transcription
/// is cached and progress-reported.
///
/// `medium` is not offered because of its memory and latency costs.
///
/// A persisted `medium` loads as the review default (`SettingsService`'s
/// unknown-model fallback), so a phone carrying the old value recovers on
/// its next read rather than hanging again.
///
/// `turbo` (multilingual large-v3-turbo, q5_0 only) has greater resource and
/// latency costs than smaller models.
const supportedReviewSttModels = <WhisperModel>[
  WhisperModel.tiny,
  WhisperModel.base,
  WhisperModel.small,
  WhisperModel.turbo,
];

/// STT quantization variants the operator may pick (settings_screen.dart
/// `_sttVariantOrder`). `q5_0` is deliberately absent: it exists only as
/// `SttModelSpec.effectiveQuantization`'s internal substitution for
/// `medium`, since upstream publishes no `ggml-medium-q5_1.bin`. It must never be a persisted or
/// user-selectable value in its own right; a non-medium model given raw
/// `q5_0` would build a download URL that doesn't exist.
const supportedSttVariants = <SttQuantization>[
  SttQuantization.fp16,
  SttQuantization.q5_1,
  SttQuantization.q8_0,
];

/// Current live-model migration version, see [AppSettings.liveModelVersion].
const currentLiveModelVersion = 2;

/// Immutable, JSON-round-trippable user settings. Bounds are enforced by
/// `SettingsService`, not here — this class
/// only carries values and defaults; an out-of-bounds instance can exist
/// transiently while a mutation is being validated.
class AppSettings {
  /// Rolling audio-buffer window, seconds. Bounds: 60–600.
  final int rollingWindowSeconds;

  /// SLM/STT processing chunk window, seconds. Bounds: 30–60 — the floor is
  /// the on-device STT runtime's fixed 30 s processing window
  /// (`WHISPER_CHUNK_SIZE 30`,
  /// third_party/whisper_ggml/android/src/whisper/whisper.cpp/whisper.h:26):
  /// shorter input is zero-padded to 30 s, so a sub-30 s chunk costs
  /// identical inference while analyzing less audio (default matches
  /// `defaultSnippetWindow` in snippet_extractor.dart).
  final int chunkWindowSeconds;

  /// NUI retrospect window, seconds. Bounds: 30–[rollingWindowSeconds]
  /// (cross-field: enforced against whichever rolling value is current).
  final int retrospectWindowSeconds;

  /// Automatic detection cycle interval, seconds. Bounds: 30–600. Default
  /// 30 = the default chunk window. Delays can create a coverage gap when
  /// audio exceeds the catch-up window or leaves the buffer.
  final int cycleIntervalSeconds;

  /// STT model variant (fp16 | q5_1 | q8_0).
  final SttQuantization sttVariant;

  /// LIVE-path STT model (per-cycle detection transcription), one of
  /// [supportedSttModels]. Default `base`; `small` and `tiny` remain selectable.
  /// The review path reads [reviewSttModel], not this.
  final WhisperModel sttModel;

  /// Version of the live-model migration this settings file has been through.
  /// A file without it
  /// reads as 0. Version 1 moved `base` installs to `small`; small live
  /// decoding does not keep up on the target device with the screen off, so
  /// version 2 moves a stored live `small` of version 0 or 1 back to
  /// [WhisperModel.base] once. A small picked by hand after version 1 cannot
  /// be told from the version 1 move and is reset too. The file is written
  /// back as [currentLiveModelVersion], so a later manual choice of `small`
  /// sticks.
  final int liveModelVersion;

  /// REVIEW-path STT model (NUI review/persisted transcription), one of
  /// [supportedReviewSttModels]. Default `small`: review transcription is
  /// one-time per NUI, cached, and progress-reported, so it takes the most
  /// accurate model that finishes on device, unbound by the live cycle
  /// budget.
  /// Split from [sttModel] so review quality is not capped by the live latency
  /// budget.
  /// `medium` is not selectable: see [supportedReviewSttModels].
  final WhisperModel reviewSttModel;

  /// SLM model, must be one of [supportedSlmModels].
  final String slmModel;

  /// Whether auto/manual NUIs persist a bundle to disk. Off until the
  /// user turns it on in Settings.
  final bool nuiPersistenceEnabled;

  /// Maximum stored NUI bundles; retention prunes oldest-first on new writes
  /// once this cap is exceeded. Bounds: 5–500; default: 50.
  final int nuiRetentionMaxBundles;

  /// Whether cycle recordings are retained for later review. When disabled,
  /// finalized recordings are cleaned up after the review pass. Defaults to
  /// on in debug builds and off in release; a missing stored key uses that
  /// build's default. Retained sessions are capped by [testSessionMaxSessions].
  final bool testSessionRecordingEnabled;

  /// Test-session directories retained, oldest pruned first when a new
  /// session begins. Bounds: 1 to 1000, default 1000 (no practical cap by
  /// design).
  ///
  /// Sessions rather than bytes or cycles: a session is the unit the operator
  /// thinks in, the unit a host review pulls, and the unit that stays coherent
  /// when deleted. A byte cap would delete the first half of a session and
  /// keep the second, which is the worst thing to hand a reviewer.
  final int testSessionMaxSessions;

  /// Daily reminder to start capture.
  /// Off by default; applies when changed, not at the next start.
  final bool dailyReminderEnabled;

  /// Local time of the daily reminder, minutes after midnight. Bounds:
  /// 0 to 1439. Default 540 = 09:00.
  final int dailyReminderMinutes;

  /// One notification when enough user labels are stored for the Overview
  /// profile. On by default.
  final bool hintsReadyNotificationEnabled;

  /// The daily reminder was asked for and the notification permission was
  /// denied: when notifications read as
  /// allowed at the next app start or Settings resume, the reminder turns
  /// on. Cleared by any change of the reminder switch. Off by default.
  final bool reminderAwaitingPermission;

  const AppSettings({
    this.rollingWindowSeconds = 180,
    this.chunkWindowSeconds = 30,
    this.retrospectWindowSeconds = 120,
    this.cycleIntervalSeconds = 30,
    this.sttVariant = SttQuantization.q5_1,
    this.sttModel = WhisperModel.base,
    this.liveModelVersion = currentLiveModelVersion,
    this.reviewSttModel = WhisperModel.small,
    this.slmModel = defaultSlmModel,
    this.nuiPersistenceEnabled = false,
    this.nuiRetentionMaxBundles = 50,
    this.testSessionRecordingEnabled = kDebugMode,
    this.testSessionMaxSessions = 1000,
    this.dailyReminderEnabled = false,
    this.dailyReminderMinutes = 540,
    this.hintsReadyNotificationEnabled = true,
    this.reminderAwaitingPermission = false,
  });

  AppSettings copyWith({
    int? rollingWindowSeconds,
    int? chunkWindowSeconds,
    int? retrospectWindowSeconds,
    int? cycleIntervalSeconds,
    SttQuantization? sttVariant,
    WhisperModel? sttModel,
    int? liveModelVersion,
    WhisperModel? reviewSttModel,
    String? slmModel,
    bool? nuiPersistenceEnabled,
    int? nuiRetentionMaxBundles,
    bool? testSessionRecordingEnabled,
    int? testSessionMaxSessions,
    bool? dailyReminderEnabled,
    int? dailyReminderMinutes,
    bool? hintsReadyNotificationEnabled,
    bool? reminderAwaitingPermission,
  }) =>
      AppSettings(
        rollingWindowSeconds:
            rollingWindowSeconds ?? this.rollingWindowSeconds,
        chunkWindowSeconds: chunkWindowSeconds ?? this.chunkWindowSeconds,
        retrospectWindowSeconds:
            retrospectWindowSeconds ?? this.retrospectWindowSeconds,
        cycleIntervalSeconds:
            cycleIntervalSeconds ?? this.cycleIntervalSeconds,
        sttVariant: sttVariant ?? this.sttVariant,
        sttModel: sttModel ?? this.sttModel,
        liveModelVersion: liveModelVersion ?? this.liveModelVersion,
        reviewSttModel: reviewSttModel ?? this.reviewSttModel,
        slmModel: slmModel ?? this.slmModel,
        nuiPersistenceEnabled:
            nuiPersistenceEnabled ?? this.nuiPersistenceEnabled,
        nuiRetentionMaxBundles:
            nuiRetentionMaxBundles ?? this.nuiRetentionMaxBundles,
        testSessionRecordingEnabled:
            testSessionRecordingEnabled ?? this.testSessionRecordingEnabled,
        testSessionMaxSessions:
            testSessionMaxSessions ?? this.testSessionMaxSessions,
        dailyReminderEnabled:
            dailyReminderEnabled ?? this.dailyReminderEnabled,
        dailyReminderMinutes:
            dailyReminderMinutes ?? this.dailyReminderMinutes,
        hintsReadyNotificationEnabled: hintsReadyNotificationEnabled ??
            this.hintsReadyNotificationEnabled,
        reminderAwaitingPermission:
            reminderAwaitingPermission ?? this.reminderAwaitingPermission,
      );

  Map<String, dynamic> toJson() => {
        'rollingWindowSeconds': rollingWindowSeconds,
        'chunkWindowSeconds': chunkWindowSeconds,
        'retrospectWindowSeconds': retrospectWindowSeconds,
        'cycleIntervalSeconds': cycleIntervalSeconds,
        'sttVariant': sttVariant.name,
        'sttModel': sttModel.name,
        'liveModelVersion': liveModelVersion,
        'reviewSttModel': reviewSttModel.name,
        'slmModel': slmModel,
        'incidentPersistenceEnabled': nuiPersistenceEnabled,
        'incidentRetentionMaxBundles': nuiRetentionMaxBundles,
        'testSessionRecordingEnabled': testSessionRecordingEnabled,
        'testSessionMaxSessions': testSessionMaxSessions,
        'dailyReminderEnabled': dailyReminderEnabled,
        'dailyReminderMinutes': dailyReminderMinutes,
        'hintsReadyNotificationEnabled': hintsReadyNotificationEnabled,
        'reminderAwaitingPermission': reminderAwaitingPermission,
      };

  /// Tolerant of a missing/unreadable file (caller passes `{}`), missing
  /// keys, and unknown keys — every field falls back to its default
  /// independently, so a partially-corrupt file loses only the bad fields.
  factory AppSettings.fromJson(Map<String, dynamic> json) {
    const d = AppSettings();
    // One-time live-model migration (version 2): a stored live `small` from
    // before this version goes back to `base`.
    final storedVersion = _int(json['liveModelVersion'], 0);
    final migratedLive = storedVersion < currentLiveModelVersion &&
        json['sttModel'] == WhisperModel.small.name;
    return AppSettings(
      rollingWindowSeconds: _int(
          json['rollingWindowSeconds'], d.rollingWindowSeconds),
      chunkWindowSeconds:
          _int(json['chunkWindowSeconds'], d.chunkWindowSeconds),
      retrospectWindowSeconds: _int(
          json['retrospectWindowSeconds'], d.retrospectWindowSeconds),
      cycleIntervalSeconds:
          _int(json['cycleIntervalSeconds'], d.cycleIntervalSeconds),
      sttVariant: _sttVariant(json['sttVariant'], d.sttVariant),
      sttModel: migratedLive
          ? WhisperModel.base
          : _sttModel(json['sttModel'], d.sttModel,
              allowed: supportedLiveSttModels),
      liveModelVersion: currentLiveModelVersion,
      reviewSttModel: _sttModel(json['reviewSttModel'], d.reviewSttModel,
          allowed: supportedReviewSttModels),
      slmModel:
          json['slmModel'] is String ? json['slmModel'] as String : d.slmModel,
      nuiPersistenceEnabled: json['incidentPersistenceEnabled'] is bool
          ? json['incidentPersistenceEnabled'] as bool
          : d.nuiPersistenceEnabled,
      nuiRetentionMaxBundles: _int(
          json['incidentRetentionMaxBundles'], d.nuiRetentionMaxBundles),
      testSessionRecordingEnabled:
          json['testSessionRecordingEnabled'] is bool
              ? json['testSessionRecordingEnabled'] as bool
              : d.testSessionRecordingEnabled,
      testSessionMaxSessions: _int(
          json['testSessionMaxSessions'], d.testSessionMaxSessions),
      dailyReminderEnabled: json['dailyReminderEnabled'] is bool
          ? json['dailyReminderEnabled'] as bool
          : d.dailyReminderEnabled,
      dailyReminderMinutes:
          _int(json['dailyReminderMinutes'], d.dailyReminderMinutes),
      hintsReadyNotificationEnabled:
          json['hintsReadyNotificationEnabled'] is bool
              ? json['hintsReadyNotificationEnabled'] as bool
              : d.hintsReadyNotificationEnabled,
      reminderAwaitingPermission: json['reminderAwaitingPermission'] is bool
          ? json['reminderAwaitingPermission'] as bool
          : d.reminderAwaitingPermission,
    );
  }

  static int _int(dynamic value, int fallback) =>
      value is int ? value : fallback;

  /// Restricted to [supportedSttVariants], not the full
  /// [SttQuantization.values]: `q5_0` is a real enum member but exists only
  /// for `SttModelSpec.effectiveQuantization`'s internal medium
  /// substitution, never as a user-selectable/persisted variant. Without
  /// this restriction a persisted `"sttVariant": "q5_0"` would survive
  /// parsing for EVERY model and could build a download URL that doesn't
  /// exist for anything other than `medium`.
  static SttQuantization _sttVariant(dynamic value, SttQuantization fallback) {
    if (value is! String) return fallback;
    for (final q in supportedSttVariants) {
      if (q.name == value) return q;
    }
    return fallback;
  }

  /// Parses the persisted STT model name, accepting only the models in
  /// [allowed] (an unknown/dropped value falls back to the default, same
  /// posture as [_sttVariant]).
  ///
  /// The allowed set is passed per key ([supportedLiveSttModels] for the
  /// live path, [supportedReviewSttModels] for the review one) rather than
  /// assumed shared: the two lists are independent by design, and a value
  /// this parser rejected would be gone before the settings service ever
  /// got to validate it.
  static WhisperModel _sttModel(
    dynamic value,
    WhisperModel fallback, {
    required List<WhisperModel> allowed,
  }) {
    if (value is! String) return fallback;
    for (final m in allowed) {
      if (m.name == value) return m;
    }
    return fallback;
  }
}
