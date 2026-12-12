import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart'
    show openAppSettings;
import 'package:whisper_ggml/whisper_ggml.dart' show WhisperModel;

import '../features/nuis/nui_reader.dart';
import '../features/nuis/session_recorder.dart';
import '../features/reminders/reminder_service.dart';
import '../features/settings/app_settings.dart';
import '../features/settings/app_version.dart';
import '../features/settings/feature_flags.dart';
import '../features/settings/settings_service.dart';
import '../features/stt/stt_config.dart';
import 'format.dart';
import 'nuis_screen.dart' show showStudyTeamCopy;

/// STT variants largest first.
const _sttVariantOrder = [
  SttQuantization.fp16,
  SttQuantization.q8_0,
  SttQuantization.q5_1,
];

/// Settings surface reachable from the shell: every
/// setting with its bounds and current value, an editable control, and
/// the NUI-persistence privacy copy. Service is injected — production
/// wiring constructs one `SettingsService` in the shell state, same place
/// `_analysis` is held (see main.dart).
class SettingsScreen extends StatefulWidget {
  final SettingsService service;

  /// Test-session store this screen reports on and can delete. Injected so a widget test points at a
  /// temp directory; production wiring passes nothing and gets the real one.
  /// The screen never records, it only reads the summary and deletes.
  final SessionRecorder sessionRecorder;

  /// Field-group flags. Defaulted
  /// to the central consts so production wiring passes nothing, while a
  /// widget test flips one at a time; each removes its fields from the tree,
  /// wherever they sit, not merely hides them. The
  /// persisted values keep applying regardless.
  final bool settingsCaptureSection;
  final bool settingsModelsSection;
  final bool settingsPrivacySection;

  /// The About section, same defaulted-flag seam.
  final bool settingsAboutSection;

  /// Reads saved NUIs for "Copy for the study team" in Data; null, or
  /// [historyExport] off, removes it.
  final NuiReader? nuiReader;
  final bool historyExport;

  /// Wipes every store row and the whole bundle tree; the shell passes it.
  /// Null, or [dataDeletion] off, removes "Delete all data".
  final Future<void> Function()? onDeleteAllData;

  /// Whether recording runs or is starting or stopping: "Delete all data"
  /// waits for it to be off. Null
  /// reads as off.
  final ValueListenable<bool>? recording;
  final bool dataDeletion;

  /// The Testing rows in Advanced,
  /// same defaulted-flag seam as the sections above.
  final bool testSessionRecording;

  /// Reminder logic behind the "Reminders" section; its flags decide which
  /// rows show. Null
  /// removes the section.
  final ReminderService? reminders;

  /// Opens the app's system settings, where notifications can be allowed
  /// after Android stops asking.
  final Future<void> Function() onOpenPhoneSettings;

  /// Reads the installed version for About;
  /// null leaves the line out.
  final Future<String?> Function() appVersion;

  SettingsScreen({
    super.key,
    required this.service,
    SessionRecorder? sessionRecorder,
    this.reminders,
    this.onOpenPhoneSettings = _openPhoneSettings,
    this.appVersion = readAppVersion,
    this.onDeleteAllData,
    this.recording,
    this.nuiReader,
    this.historyExport = FeatureFlags.historyExport,
    this.dataDeletion = FeatureFlags.dataDeletion,
    this.settingsCaptureSection = FeatureFlags.settingsCaptureSection,
    this.settingsModelsSection = FeatureFlags.settingsModelsSection,
    this.settingsPrivacySection = FeatureFlags.settingsPrivacySection,
    this.settingsAboutSection = FeatureFlags.settingsAboutSection,
    this.testSessionRecording = FeatureFlags.testSessionRecording,
  }) : sessionRecorder = sessionRecorder ?? SessionRecorder();

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with WidgetsBindingObserver {
  AppSettings? _settings;
  String? _loadError;

  final _rollingCtrl = TextEditingController();
  final _chunkCtrl = TextEditingController();
  final _retrospectCtrl = TextEditingController();
  final _cycleCtrl = TextEditingController();
  final _maxSessionsCtrl = TextEditingController();

  String? _rollingError;
  String? _chunkError;
  String? _retrospectError;
  String? _cycleError;
  String? _maxSessionsError;

  /// One line on why the last reminder change did not apply; cleared by
  /// the next successful change. [_reminderBlocked] when the reason is a
  /// denied permission, which the phone settings can fix.
  String? _reminderNote;
  bool _reminderBlocked = false;

  /// A permission request or schedule change is running; the switch is
  /// disabled and further taps are ignored.
  bool _reminderBusy = false;

  /// "Delete all data" is running.
  bool _deleting = false;

  bool get _recordingNow => widget.recording?.value ?? false;

  void _onRecordingChanged() {
    if (mounted) setState(() {});
  }

  /// The installed version for About, once read.
  String? _version;

  /// What the test-session tree holds, refreshed on load and after a delete.
  SessionsSummary _sessions = const SessionsSummary(sessionCount: 0, bytes: 0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.recording?.addListener(_onRecordingChanged);
    _load();
    unawaited(_loadVersion());
  }

  Future<void> _loadVersion() async {
    final v = await widget.appVersion();
    if (mounted && v != null) setState(() => _version = v);
  }

  /// Back from the phone settings with notifications now allowed: the
  /// reminder the user asked for turns on without another tap.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_retryBlockedReminder());
  }

  /// Also on load: a reminder still waiting for the permission, stored
  /// when it was denied, turns on here too, or shows its note again.
  Future<void> _retryBlockedReminder() async {
    final reminders = widget.reminders;
    final current = _settings;
    if (reminders == null || !reminders.turnOn || current == null) return;
    if (!_reminderBlocked && !current.reminderAwaitingPermission) return;
    if (!await reminders.notificationsEnabled()) {
      if (mounted && !_reminderBlocked) {
        setState(() {
          _reminderNote = reminderBlockedNote;
          _reminderBlocked = true;
        });
      }
      return;
    }
    if (!mounted) return;
    final on =
        await _applyReminder(current.copyWith(dailyReminderEnabled: true));
    // Said, since the switch turns on by itself.
    if (!on || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(reminderOnText(context, _settings!))));
  }

  Future<void> _load() async {
    try {
      final s = await widget.service.load();
      if (!mounted) return;
      setState(() {
        _settings = s;
        _loadError = null;
        _rollingCtrl.text = '${s.rollingWindowSeconds}';
        _chunkCtrl.text = '${s.chunkWindowSeconds}';
        _retrospectCtrl.text = '${s.retrospectWindowSeconds}';
        _cycleCtrl.text = '${s.cycleIntervalSeconds}';
        _maxSessionsCtrl.text = '${s.testSessionMaxSessions}';
      });
      unawaited(_retryBlockedReminder());
      await _refreshSessions();
    } catch (e) {
      debugPrint('SettingsScreen: load failed: $e');
      if (!mounted) return;
      setState(() => _loadError = e.toString());
    }
  }

  /// "Delete all data" (results-ui spec): asks first, then wipes.
  Future<void> _confirmDeleteAll() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete all data?'),
        content: const Text(
            'Every NUI, recording and measurement on this phone is deleted. '
            'Your settings are kept. This cannot be undone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('wipe-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _recordingNow) return;
    // Busy while it runs, then a SnackBar either way;
    // the row keeps saying what it does.
    setState(() => _deleting = true);
    var failed = false;
    try {
      await widget.onDeleteAllData!();
    } catch (e) {
      debugPrint('SettingsScreen: delete all failed: $e');
      failed = true;
    }
    if (!mounted) return;
    setState(() => _deleting = false);
    // Names what the confirmation named.
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(failed
            ? 'All data could not be deleted. Try again.'
            : 'All NUIs, recordings and measurements were deleted. Your '
                'settings are kept.')));
  }

  /// Parses [controller]'s text as an int and applies [mutate] through the
  /// service. On rejection, the field reverts to the stored value and
  /// shows the service's explanation (app-settings spec: "the value is
  /// rejected with an explanatory message and the stored value is
  /// unchanged").
  Future<void> _commitInt({
    required TextEditingController controller,
    required int Function(AppSettings) currentValue,
    required AppSettings Function(AppSettings current, int value) mutate,
    required void Function(String?) setError,
  }) async {
    final current = _settings;
    // Focus loss also fires while the screen is torn down.
    if (!mounted || current == null) return;
    final parsed = int.tryParse(controller.text.trim());
    if (parsed == currentValue(current)) {
      setState(() => setError(null));
      return;
    }
    if (parsed == null) {
      setState(() {
        setError('Enter a whole number.');
        controller.text = '${currentValue(_settings!)}';
      });
      return;
    }
    final SettingsUpdateResult result;
    try {
      result =
          await widget.service.update((current) => mutate(current, parsed));
    } catch (e) {
      // A failed write keeps the stored value.
      debugPrint('SettingsScreen: save failed: $e');
      if (!mounted) return;
      setState(() {
        setError(null);
        controller.text = '${currentValue(_settings!)}';
      });
      _saveFailed();
      return;
    }
    if (!mounted) return;
    setState(() {
      _settings = result.settings;
      controller.text = '${currentValue(result.settings)}';
      setError(result.ok ? null : result.error);
    });
  }

  /// Said when a setting could not be written, after the shown value went
  /// back to the stored one.
  void _saveFailed() {
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save the setting.')));
  }

  Future<void> _commitRolling() => _commitInt(
        controller: _rollingCtrl,
        currentValue: (s) => s.rollingWindowSeconds,
        mutate: (c, v) => c.copyWith(rollingWindowSeconds: v),
        setError: (e) => _rollingError = e,
      );

  Future<void> _commitChunk() => _commitInt(
        controller: _chunkCtrl,
        currentValue: (s) => s.chunkWindowSeconds,
        mutate: (c, v) => c.copyWith(chunkWindowSeconds: v),
        setError: (e) => _chunkError = e,
      );

  Future<void> _commitRetrospect() => _commitInt(
        controller: _retrospectCtrl,
        currentValue: (s) => s.retrospectWindowSeconds,
        mutate: (c, v) => c.copyWith(retrospectWindowSeconds: v),
        setError: (e) => _retrospectError = e,
      );

  Future<void> _commitCycle() => _commitInt(
        controller: _cycleCtrl,
        currentValue: (s) => s.cycleIntervalSeconds,
        mutate: (c, v) => c.copyWith(cycleIntervalSeconds: v),
        setError: (e) => _cycleError = e,
      );

  Future<void> _commitMaxSessions() => _commitInt(
        controller: _maxSessionsCtrl,
        currentValue: (s) => s.testSessionMaxSessions,
        mutate: (c, v) => c.copyWith(testSessionMaxSessions: v),
        setError: (e) => _maxSessionsError = e,
      );

  Future<void> _refreshSessions() async {
    final summary = await widget.sessionRecorder.summary();
    if (!mounted) return;
    setState(() => _sessions = summary);
  }

  /// A switch or dropdown change: shown at
  /// once, saved in the background, and replaced by what the service stored,
  /// so the page never drops back to its loading state.
  Future<void> _apply(AppSettings Function(AppSettings) mutate) async {
    final before = _settings;
    if (before == null) return;
    setState(() => _settings = mutate(before));
    final SettingsUpdateResult result;
    try {
      result = await widget.service.update(mutate);
    } catch (e) {
      // The switch or dropdown goes back to what is stored.
      debugPrint('SettingsScreen: save failed: $e');
      if (!mounted) return;
      setState(() => _settings = before);
      _saveFailed();
      return;
    }
    if (!mounted) return;
    setState(() => _settings = result.settings);
  }

  /// Confirms before deleting, because this removes every recorded session at
  /// once and there is no per-session delete to fall back to.
  Future<void> _deleteSessions() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        key: const Key('delete-sessions-dialog'),
        title: const Text('Delete recorded test sessions?'),
        content: Text(
          'This removes all ${_sessions.sessionCount} stored sessions and '
          'their audio from this device. It cannot be undone.',
        ),
        actions: [
          TextButton(
            key: const Key('delete-sessions-cancel'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          // Red like every other delete confirmation.
          FilledButton(
            key: const Key('delete-sessions-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await widget.sessionRecorder.deleteAll();
    } catch (e) {
      // The re-read summary below shows what is left.
      debugPrint('SettingsScreen: delete sessions failed: $e');
    }
    await _refreshSessions();
  }

  /// Requests the permission before turning the reminder on; a denial
  /// leaves it off and says so.
  Future<void> _setDailyReminder(bool on) => _applyReminder(
      _settings!.copyWith(dailyReminderEnabled: on),
      requestPermission: on);

  Future<void> _pickReminderTime() async {
    final m = _settings!.dailyReminderMinutes;
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: m ~/ 60, minute: m % 60),
      helpText: 'Reminder time',
      builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
          child: child!),
    );
    if (picked == null || !mounted) return;
    await _applyReminder(_settings!
        .copyWith(dailyReminderMinutes: picked.hour * 60 + picked.minute));
  }

  /// Schedules [next] first and persists it only on success, so a plugin
  /// error (failed init) leaves the stored setting and the switch as they
  /// were and shows one line instead. One at a time: a call while one runs
  /// is ignored. Answers whether [next]
  /// was applied.
  Future<bool> _applyReminder(AppSettings next,
      {bool requestPermission = false}) async {
    if (_reminderBusy) return false;
    final reminders = widget.reminders!;
    setState(() => _reminderBusy = true);
    String note;
    var blocked = false;
    try {
      if (requestPermission && !await reminders.requestPermission()) {
        note = reminderBlockedNote;
        blocked = true;
        // Kept, so the request survives the app closing while the user is
        // in the phone settings.
        final result = await widget.service
            .update((c) => c.copyWith(reminderAwaitingPermission: true));
        _settings = result.settings;
      } else {
        await reminders.applySchedule(next);
        final result = await widget.service.update((c) => c.copyWith(
            dailyReminderEnabled: next.dailyReminderEnabled,
            dailyReminderMinutes: next.dailyReminderMinutes,
            reminderAwaitingPermission: false));
        if (!mounted) return false;
        setState(() {
          _settings = result.settings;
          _reminderNote = null;
          _reminderBlocked = false;
          _reminderBusy = false;
        });
        return true;
      }
    } catch (_) {
      note = 'The reminder could not be set.';
    }
    if (mounted) {
      setState(() {
        _reminderNote = note;
        _reminderBlocked = blocked;
        _reminderBusy = false;
      });
    }
    return false;
  }

  String _reminderTime(AppSettings s) => reminderTimeText(context, s);

  /// The Reminders section, title through its trailing divider; each row
  /// behind its own flag, absent when both are off.
  List<Widget> _remindersSection(AppSettings s) {
    final reminders = widget.reminders;
    if (reminders == null || !(reminders.turnOn || reminders.hintsReady)) {
      return const [];
    }
    final time = _reminderTime(s);
    return [
      Text('Reminders', style: Theme.of(context).textTheme.titleSmall),
      if (reminders.turnOn) ...[
        // While a request or schedule runs a spinner takes the switch's
        // place and taps are ignored; the text does not move.
        if (_reminderBusy)
          const ListTile(
            key: Key('reminder-daily-switch'),
            contentPadding: EdgeInsets.zero,
            title: Text('Daily reminder to start recording'),
            subtitle: Text('Notification only.'),
            trailing: SizedBox(
              width: 52,
              child: Center(
                child: SizedBox(
                  key: Key('reminder-busy'),
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          )
        else
          SwitchListTile(
            key: const Key('reminder-daily-switch'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Daily reminder to start recording'),
            subtitle: const Text('Notification only.'),
            value: s.dailyReminderEnabled,
            onChanged: (v) => unawaited(_setDailyReminder(v)),
          ),
        // A denial is the user's choice, not an error: muted; a scheduling
        // failure stays red.
        if (_reminderNote case final note?)
          Text(
            note,
            key: const Key('reminder-note'),
            style: TextStyle(
                color: _reminderBlocked
                    ? Theme.of(context).colorScheme.onSurfaceVariant
                    : Theme.of(context).colorScheme.error),
          ),
        // The way out once Android stops asking.
        if (_reminderNote != null && _reminderBlocked)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('reminder-open-settings'),
              style: TextButton.styleFrom(padding: EdgeInsets.zero),
              onPressed: () => unawaited(widget.onOpenPhoneSettings()),
              child: const Text('Open phone settings'),
            ),
          ),
        // Only while the reminder is on.
        if (s.dailyReminderEnabled)
          ListTile(
            key: const Key('reminder-time'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Reminder time'),
            // When it rings and that the row changes it.
            subtitle: Text('Every day at $time',
                key: const Key('reminder-time-value'),
                style: Theme.of(context).textTheme.bodyMedium),
            trailing: const Icon(Icons.schedule),
            onTap: () => unawaited(_pickReminderTime()),
          ),
      ],
      if (reminders.hintsReady)
        SwitchListTile(
          key: const Key('reminder-hints-switch'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Notify when hints are ready'),
          subtitle: const Text(
              'Once, when $hintsReadyMinUserLabels NUIs you flagged are '
              'stored'),
          value: s.hintsReadyNotificationEnabled,
          onChanged: (v) => unawaited(
              _apply((c) => c.copyWith(hintsReadyNotificationEnabled: v))),
        ),
      const Divider(height: 32),
    ];
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.recording?.removeListener(_onRecordingChanged);
    _rollingCtrl.dispose();
    _chunkCtrl.dispose();
    _retrospectCtrl.dispose();
    _cycleCtrl.dispose();
    _maxSessionsCtrl.dispose();
    super.dispose();
  }

  /// A numeric field: commits on keyboard submit and
  /// when it loses focus, no save control; a rejection shows at the field.
  /// The label carries the unit and the bounds.
  Widget _intField({
    required String keyBase,
    required String label,
    required TextEditingController controller,
    required String? error,
    required Future<void> Function() onSave,
    String? help,
    bool enabled = true,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Focus(
        onFocusChange: (focused) {
          if (!focused) unawaited(onSave());
        },
        child: TextField(
          key: Key(keyBase),
          controller: controller,
          enabled: enabled,
          keyboardType: TextInputType.number,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => unawaited(onSave()),
          decoration: InputDecoration(
            labelText: label,
            errorText: error,
            // A long range goes under the field, where it wraps.
            helperText: help,
            helperMaxLines: 3,
          ),
        ),
      ),
    );
  }

  /// One dropdown row with its label, then a one-line help text if given.
  List<Widget> _dropdownRow<T>({
    required String keyName,
    required String label,
    required T value,
    required List<T> options,
    required String Function(T) name,
    required void Function(T) onChanged,
    String? help,
    bool enabled = true,
  }) {
    return [
      // Label and dropdown read as one node.
      MergeSemantics(
        child: Row(
          children: [
            Expanded(
                child: Text(label,
                    style: enabled
                        ? null
                        : TextStyle(color: Theme.of(context).disabledColor))),
            DropdownButton<T>(
              key: Key(keyName),
              value: value,
              items: [
                for (final o in options)
                  DropdownMenuItem(value: o, child: Text(name(o))),
              ],
              onChanged: enabled
                  ? (v) {
                      if (v != null) onChanged(v);
                    }
                  : null,
            ),
          ],
        ),
      ),
      if (help != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Text(help, style: _helpStyle(context)),
        ),
    ];
  }

  /// Help lines in the body size, muted.
  static TextStyle? _helpStyle(BuildContext context) {
    final theme = Theme.of(context);
    return theme.textTheme.bodyMedium
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
  }

  /// A subheader inside Advanced.
  Widget _subheader(String text) => Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 8),
        child: Text(text, style: Theme.of(context).textTheme.titleSmall),
      );

  /// The NUI cap's choices: a stored value outside them
  /// is offered too, so nothing stored changes.
  static List<int> _maxNuisOptions(int current) =>
      ({25, 50, 100, 200, 500, current}.toList()..sort());

  /// The live model's choices: tiny, base and small, plus a stored other one,
  /// so nothing stored changes.
  static List<WhisperModel> _liveModelOptions(WhisperModel current) => [
        for (final m in supportedLiveSttModels)
          if (m == WhisperModel.tiny ||
              m == WhisperModel.base ||
              m == WhisperModel.small ||
              m == current)
            m,
      ];

  /// The Saved NUIs section: the save switch, then
  /// the cap, which waits for saving, then the transcript quality, each
  /// behind its section flag.
  ///
  /// The running session keeps the save switch and the cap it read at
  /// start, so both wait for the stop.
  List<Widget> _nuisFields(AppSettings s) => [
        if (widget.settingsPrivacySection) ...[
          SwitchListTile(
            key: const Key('settings-persistence-toggle'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Save NUI recordings'),
            subtitle: Text(
              'Audio and transcript of each NUI, on this phone.'
              '${_recordingNow ? _stopFirst : ''}',
              key: const Key('settings-persistence-copy'),
            ),
            value: s.nuiPersistenceEnabled,
            onChanged: _recordingNow
                ? null
                : (v) => unawaited(_apply(
                    (c) => c.copyWith(nuiPersistenceEnabled: v))),
          ),
          ..._dropdownRow<int>(
            keyName: 'settings-max-nuis',
            label: 'Keep at most this many NUI recordings',
            value: s.nuiRetentionMaxBundles,
            options: _maxNuisOptions(s.nuiRetentionMaxBundles),
            name: (v) => '$v',
            enabled: s.nuiPersistenceEnabled && !_recordingNow,
            onChanged: (v) => unawaited(
                _apply((c) => c.copyWith(nuiRetentionMaxBundles: v))),
            // Pruning runs after a bundle is saved, not at start.
            help: 'Oldest removed first.'
                '${_recordingNow && s.nuiPersistenceEnabled ? _stopFirst : ''}',
          ),
        ],
        // Only applies to saved NUIs, so it waits for saving; the help
        // says the time in minutes and that detection is not affected.
        if (widget.settingsModelsSection)
          ..._dropdownRow<WhisperModel>(
            keyName: 'settings-review-stt-model',
            label: 'Transcript quality',
            value: s.reviewSttModel,
            options: supportedReviewSttModels,
            name: _sttModelLabel,
            enabled: s.nuiPersistenceEnabled,
            onChanged: (v) =>
                unawaited(_apply((c) => c.copyWith(reviewSttModel: v))),
            help: 'Text of saved NUIs.',
          ),
      ];

  /// The Advanced section: every engineering
  /// parameter with a plain label, then Testing, always shown. Each group
  /// keeps its own flag.
  List<Widget> _advancedFields(AppSettings s) => [
        if (widget.settingsCaptureSection) ...[
          _subheader('Cycle timing'),
          _intField(
            keyBase: 'settings-rolling-window',
            label: 'Audio kept in memory (60–600 s)',
            controller: _rollingCtrl,
            error: _rollingError,
            onSave: _commitRolling,
          ),
          _intField(
            keyBase: 'settings-chunk-window',
            label: 'Cycle length (30–60 s)',
            controller: _chunkCtrl,
            error: _chunkError,
            onSave: _commitChunk,
          ),
          _intField(
            keyBase: 'settings-cycle-interval',
            label: 'Time between cycles (30–600 s)',
            controller: _cycleCtrl,
            error: _cycleError,
            onSave: _commitCycle,
          ),
          _intField(
            keyBase: 'settings-retrospect-window',
            label: 'Audio saved before an NUI',
            help: '30 s up to audio kept in memory',
            controller: _retrospectCtrl,
            error: _retrospectError,
            onSave: _commitRetrospect,
          ),
        ],
        if (widget.settingsModelsSection) ...[
          _subheader('Models'),
          // By model name: the quality words belong to the user's
          // "Transcript quality".
          ..._dropdownRow<WhisperModel>(
            keyName: 'settings-stt-model',
            label: 'Live speech model',
            value: s.sttModel,
            options: _liveModelOptions(s.sttModel),
            name: (m) => m.modelName,
            onChanged: (v) =>
                unawaited(_apply((c) => c.copyWith(sttModel: v))),
          ),
          // Each variant says its size in the menu, no help line.
          ..._dropdownRow<SttQuantization>(
            keyName: 'settings-stt-variant',
            // It applies to both models, except Turbo, which only
            // exists as q5_0.
            label: 'Model compression (live and review; not Turbo)',
            value: s.sttVariant,
            options: _sttVariantOrder,
            name: _sttVariantLabel,
            onChanged: (v) =>
                unawaited(_apply((c) => c.copyWith(sttVariant: v))),
          ),
          // Plain muted text, not a row that invites a tap.
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
                'Text model: ${slmDisplayName(s.slmModel)} (on this phone)',
                key: const Key('settings-slm-model'),
                style: _helpStyle(context)),
          ),
        ],
        // Testing section: this mode
        // INVERTS the privacy posture the Privacy section describes.
        if (widget.testSessionRecording) ...[
          _subheader('Testing'),
          _testSessionTile(s),
          const SizedBox(height: 8),
          _intField(
            keyBase: 'settings-test-session-max',
            label: 'Test sessions kept (1–1000)',
            controller: _maxSessionsCtrl,
            error: _maxSessionsError,
            onSave: _commitMaxSessions,
            // Only applies while every cycle is recorded.
            enabled: s.testSessionRecordingEnabled,
          ),
          // Always a row; Delete only while sessions are stored.
          ListTile(
            key: const Key('test-sessions-stored'),
            contentPadding: EdgeInsets.zero,
            title: Text(sessionsLine(_sessions)),
            trailing: _sessions.sessionCount > 0
                ? TextButton(
                    key: const Key('delete-sessions'),
                    onPressed: () => unawaited(_deleteSessions()),
                    child: const Text('Delete'),
                  )
                : null,
          ),
        ],
      ];

  /// The test-session switch in Testing.
  Widget _testSessionTile(AppSettings s) => SwitchListTile(
        key: const Key('test-session-recording-switch'),
        contentPadding: EdgeInsets.zero,
        title: const Text('Record test sessions'),
        subtitle: Text(
          'Audio and transcript of every cycle. Uses a lot of storage.'
          '${_recordingNow ? _stopFirst : ''}',
          key: const Key('test-session-recording-copy'),
        ),
        value: s.testSessionRecordingEnabled,
        // The running session keeps what it read at start.
        onChanged: _recordingNow
            ? null
            : (v) => unawaited(
                _apply((c) => c.copyWith(testSessionRecordingEnabled: v))),
      );

  @override
  Widget build(BuildContext context) {
    final s = _settings;
    final error = _loadError;
    final canDeleteAll =
        widget.dataDeletion && widget.onDeleteAllData != null;
    final copyReader = widget.historyExport ? widget.nuiReader : null;
    final hasNuis =
        widget.settingsPrivacySection || widget.settingsModelsSection;
    final scheme = Theme.of(context).colorScheme;
    final titleSmall = Theme.of(context).textTheme.titleSmall;
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      // The loading state shows only before the first load.
      body: error != null
          ? const LoadErrorView()
          : s == null
              ? const LoadingView()
              : ListView(
                  key: const Key('settings-list'),
                  padding: EdgeInsets.fromLTRB(16, 16, 16,
                      24 + MediaQuery.viewPaddingOf(context).bottom),
                  children: [
                    ..._remindersSection(s),
                    if (hasNuis) ...[
                      Text('Saved NUIs', style: titleSmall),
                      const SizedBox(height: 8),
                      ..._nuisFields(s),
                      const Divider(height: 32),
                    ],
                    // The irreversible action in its own section; "Deleting…"
                    // while it runs, then the result stays on the row.
                    if (canDeleteAll || copyReader != null)
                      Text('Data', style: titleSmall),
                    // The study-team copy, out of the everyday NUIs list.
                    if (copyReader != null)
                      ListTile(
                        key: const Key('snapshot-export-button'),
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Copy for the study team'),
                        subtitle: const Text('Measurements only, no audio, '
                            'no words.'),
                        onTap: () => unawaited(
                            showStudyTeamCopy(context, copyReader)),
                      ),
                    if (canDeleteAll)
                      ListTile(
                        key: const Key('delete-all-data'),
                        contentPadding: EdgeInsets.zero,
                        title: Text('Delete all data',
                            style: TextStyle(
                                color: _deleting || _recordingNow
                                    ? scheme.onSurfaceVariant
                                    : scheme.error)),
                        // A running recording would write pre-wipe audio
                        // after the wipe.
                        subtitle: Text(
                            _recordingNow
                                ? 'Stop recording first.'
                                : 'NUIs, recordings and measurements.',
                            key: const Key('delete-all-subtitle')),
                        enabled: !_deleting && !_recordingNow,
                        trailing: _deleting
                            ? const SizedBox(
                                key: Key('delete-all-progress'),
                                width: 16,
                                height: 16,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : null,
                        onTap: _deleting || _recordingNow
                            ? null
                            : () => unawaited(_confirmDeleteAll()),
                      ),
                    if (canDeleteAll || copyReader != null)
                      const Divider(height: 32),
                    // Advanced: no switch in
                    // front of it, before About so About stays last.
                    Text('Advanced', style: titleSmall),
                    ..._advancedFields(s),
                    // The installed version only.
                    if (widget.settingsAboutSection) ...[
                      const Divider(height: 32),
                      Text('About', style: titleSmall),
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text('Version ${_version ?? '-'}',
                            key: const Key('settings-version'),
                            style: _helpStyle(context)),
                      ),
                    ],
                  ],
                ),
    );
  }
}

/// Under a row the running session keeps as it read it at start.
const String _stopFirst = '\nStop recording to change this.';

/// The note under a reminder whose notifications are blocked.
const String reminderBlockedNote = 'Notifications are off for '
    'ConversationFit. To get the reminder, tap Open phone settings and turn '
    'on Notifications.';

/// The reminder time in the picker's own format, with the device 24-hour
/// setting.
String reminderTimeText(BuildContext context, AppSettings s) {
  final m = s.dailyReminderMinutes;
  return MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay(hour: m ~/ 60, minute: m % 60),
      alwaysUse24HourFormat: true);
}

/// What says the reminder turned on by itself, from
/// Settings and from the app start.
String reminderOnText(BuildContext context, AppSettings s) =>
    'Reminder on: every day at ${reminderTimeText(context, s)}.';

/// The production way to the app's system settings.
Future<void> _openPhoneSettings() async {
  await openAppSettings();
}

/// The Testing row naming the stored sessions:
/// "3 test sessions, 12 MB", "1 test session" for one.
String sessionsLine(SessionsSummary sessions) {
  final n = sessions.sessionCount;
  return '${n == 1 ? '1 test session' : '$n test sessions'}, '
      '${sessions.megabytes} MB';
}

/// Speech-to-text models by name, no speed or time claim; the
/// stored value stays the model name.
String _sttModelLabel(WhisperModel m) => switch (m) {
      WhisperModel.tiny => 'Tiny',
      WhisperModel.base => 'Base',
      WhisperModel.small => 'Small',
      WhisperModel.turbo => 'Turbo',
      _ => m.modelName,
    };

/// An STT variant with its size, as the menu lists it; the stored value stays
/// the variant name.
String _sttVariantLabel(SttQuantization q) => switch (q) {
      SttQuantization.fp16 => 'fp16 (largest)',
      SttQuantization.q8_0 => 'q8_0 (medium)',
      SttQuantization.q5_1 => 'q5_1 (smallest)',
      _ => q.name,
    };

/// The text model as people know it; an unknown id shows as stored.
String slmDisplayName(String id) =>
    id == defaultSlmModel ? 'Gemma 4 E2B' : id;
