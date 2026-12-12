import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:path_provider/path_provider.dart';

import 'app_settings.dart';

/// Outcome of a validated write (app-settings spec: rejections carry a
/// human-readable explanation and never throw). [settings] is the value
/// now in effect: the mutated one on success, the untouched previous one
/// on rejection.
class SettingsUpdateResult {
  final bool ok;
  final String? error;
  final AppSettings settings;

  const SettingsUpdateResult.ok(this.settings)
      : ok = true,
        error = null;

  const SettingsUpdateResult.rejected(this.settings, String message)
      : ok = false,
        error = message;
}

/// Pure-Dart JSON-backed settings persistence: one
/// `settings.json` file in app-private storage, no shared_preferences or
/// other new dependency. The directory resolver is an injectable seam
/// (mirrors `LlmModelStore`/`SttInbox`/`AnalysisService.production`) so
/// tests point at a temp directory instead of a platform channel.
class SettingsService {
  final Future<Directory> Function() _supportDirResolver;

  SettingsService({Future<Directory> Function()? supportDirResolver})
      : _supportDirResolver =
            supportDirResolver ?? getApplicationSupportDirectory;

  Future<File> _settingsFile() async {
    final dir = await _supportDirResolver();
    return File('${dir.path}/settings.json');
  }

  /// A missing file, an unreadable file, or corrupt JSON all yield
  /// defaults — this never throws (app-settings spec scenario "Missing
  /// settings file yields defaults"). A *readable* file with an
  /// individually-corrupt or hand-edited value is sanitized rather than
  /// trusted as-is: the spec only promises defaults for missing/unreadable
  /// files, but callers downstream (e.g. the engine sizing its rolling
  /// buffer at capture start) must never see a value outside its own hard
  /// bounds. `update()` reads through this same method, so both paths get
  /// the same guarantee.
  Future<AppSettings> load() async {
    try {
      final file = await _settingsFile();
      if (!await file.exists()) return const AppSettings();
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return const AppSettings();
      return _sanitize(AppSettings.fromJson(decoded));
    } catch (_) {
      return const AppSettings();
    }
  }

  /// Reverts each numeric/enum field to its own default if it's outside its
  /// own bounds (a partially-corrupt file only loses the bad fields), then
  /// re-applies the retrospect/rolling cross-field rule — the result always
  /// passes [_validate].
  AppSettings _sanitize(AppSettings s) {
    const d = AppSettings();
    final rolling =
        (s.rollingWindowSeconds < 60 || s.rollingWindowSeconds > 600)
            ? d.rollingWindowSeconds
            : s.rollingWindowSeconds;
    final chunk = (s.chunkWindowSeconds < 30 || s.chunkWindowSeconds > 60)
        ? d.chunkWindowSeconds
        : s.chunkWindowSeconds;
    final cycleInterval =
        (s.cycleIntervalSeconds < 30 || s.cycleIntervalSeconds > 600)
            ? d.cycleIntervalSeconds
            : s.cycleIntervalSeconds;
    var retrospect =
        (s.retrospectWindowSeconds < 30 || s.retrospectWindowSeconds > 600)
            ? d.retrospectWindowSeconds
            : s.retrospectWindowSeconds;
    if (retrospect > rolling) {
      retrospect = math.min(d.retrospectWindowSeconds, rolling);
    }
    final maxNuis = (s.nuiRetentionMaxBundles < 5 ||
            s.nuiRetentionMaxBundles > 500)
        ? d.nuiRetentionMaxBundles
        : s.nuiRetentionMaxBundles;
    final maxSessions = (s.testSessionMaxSessions < 1 ||
            s.testSessionMaxSessions > 1000)
        ? d.testSessionMaxSessions
        : s.testSessionMaxSessions;
    final reminderMinutes =
        (s.dailyReminderMinutes < 0 || s.dailyReminderMinutes > 1439)
            ? d.dailyReminderMinutes
            : s.dailyReminderMinutes;
    final slmModel =
        supportedSlmModels.contains(s.slmModel) ? s.slmModel : defaultSlmModel;
    // Unsupported review models, including legacy `medium`, use the review
    // default (`small`).
    final reviewSttModel = supportedReviewSttModels.contains(s.reviewSttModel)
        ? s.reviewSttModel
        : d.reviewSttModel;
    return s.copyWith(
      rollingWindowSeconds: rolling,
      chunkWindowSeconds: chunk,
      retrospectWindowSeconds: retrospect,
      cycleIntervalSeconds: cycleInterval,
      nuiRetentionMaxBundles: maxNuis,
      testSessionMaxSessions: maxSessions,
      slmModel: slmModel,
      reviewSttModel: reviewSttModel,
      dailyReminderMinutes: reminderMinutes,
    );
  }

  /// Applies [mutate] to the currently stored settings and persists the
  /// result only if it passes bounds validation. A rejection retains the
  /// previously stored value and explains why; callers never see an
  /// exception for a validation failure.
  ///
  /// Updates run one at a time: two in flight would race on the one temp
  /// file, e.g. a field committing on focus loss while a dropdown saves.
  Future<SettingsUpdateResult> update(
    AppSettings Function(AppSettings current) mutate,
  ) {
    final result = _writes.then((_) => _update(mutate));
    _writes = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _writes = Future<void>.value();

  Future<SettingsUpdateResult> _update(
    AppSettings Function(AppSettings current) mutate,
  ) async {
    final current = await load();
    final next = mutate(current);
    final error = _validate(next);
    if (error != null) {
      return SettingsUpdateResult.rejected(current, error);
    }
    await _write(next);
    return SettingsUpdateResult.ok(next);
  }

  /// Bounds per the app-settings spec, checked against the *mutated*
  /// object as a whole — this is what makes the retrospect/rolling
  /// cross-field rule symmetric: lowering rolling below the current
  /// retrospect fails the same check as raising retrospect above rolling.
  String? _validate(AppSettings s) {
    if (s.rollingWindowSeconds < 60 || s.rollingWindowSeconds > 600) {
      return 'Rolling window must be between 60 and 600 seconds '
          '(got ${s.rollingWindowSeconds}).';
    }
    if (s.chunkWindowSeconds < 30 || s.chunkWindowSeconds > 60) {
      return 'Chunk window must be between 30 and 60 seconds '
          '(got ${s.chunkWindowSeconds}).';
    }
    if (s.cycleIntervalSeconds < 30 || s.cycleIntervalSeconds > 600) {
      return 'Cycle interval must be between 30 and 600 seconds '
          '(got ${s.cycleIntervalSeconds}).';
    }
    if (s.retrospectWindowSeconds < 30 ||
        s.retrospectWindowSeconds > s.rollingWindowSeconds) {
      return 'Retrospect window must be between 30 and the rolling '
          'window (${s.rollingWindowSeconds}s), got '
          '${s.retrospectWindowSeconds}s.';
    }
    if (s.nuiRetentionMaxBundles < 5 ||
        s.nuiRetentionMaxBundles > 500) {
      return 'Max stored NUIs must be between 5 and 500 '
          '(got ${s.nuiRetentionMaxBundles}).';
    }
    if (s.testSessionMaxSessions < 1 || s.testSessionMaxSessions > 1000) {
      return 'Test sessions kept must be between 1 and 1000 '
          '(got ${s.testSessionMaxSessions}).';
    }
    if (s.dailyReminderMinutes < 0 || s.dailyReminderMinutes > 1439) {
      return 'Reminder time must be between 00:00 and 23:59.';
    }
    if (!supportedSlmModels.contains(s.slmModel)) {
      return 'Unknown SLM model "${s.slmModel}".';
    }
    return null;
  }

  /// Temp-file + rename so the settings file is never observed
  /// half-written (same convention as the NUIs writer).
  Future<void> _write(AppSettings settings) async {
    final file = await _settingsFile();
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(settings.toJson()),
      flush: true,
    );
    await tmp.rename(file.path);
  }
}
