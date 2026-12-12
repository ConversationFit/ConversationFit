import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../features/analysis/noise_level.dart';
import '../features/audio_capture/mic_route.dart';
import '../features/learning/difficulty_model.dart';
import '../features/learning/difficulty_trainer.dart';
import '../features/learning/model_store.dart';
import '../features/nuis/nui_reader.dart';
import '../features/nuis/nui_severity.dart';
import '../features/settings/app_settings.dart';
import '../features/settings/feature_flags.dart';
import '../features/settings/settings_service.dart';
import '../features/storage/analysis_store.dart';
import 'eq_curve.dart';
import 'facts.dart';
import 'format.dart';
import 'ha_simulation.dart';
import 'recommendation.dart';
import 'settings_screen.dart' show slmDisplayName;

/// Nominal acoustic context for a noise level with no observed events yet:
/// the midpoint of [SyntheticPriors]' 5–50 dB SNR sampling
/// range. Lets the learning rows still show "what the model believes about
/// loud surroundings" before any real event has landed at that level,
/// rather than a hole in the per-level list.
const double _syntheticNominalSnrDb = 27.5;

/// Insights: the app's state and data at a
/// glance as label: value rows, then the frequency profile. Store + model
/// are injected; the fine-tune callable + model store are
/// injected from the shell so "Train now" reaches the same
/// checkpoint capture stop does; both are nullable for the test
/// constructions that only read state and never train.
class OverviewScreen extends StatefulWidget {
  final AnalysisStore store;
  final DifficultyModel model;

  /// The fine-tune callable "Train now" invokes. Null in the
  /// state-only test constructions; `main.dart` passes [DifficultyTrainer.train].
  final DifficultyTrainerHook? trainer;

  /// The checkpoint store [trainer] persists through. Null when
  /// no fine-tuning is wired; the Train-now action appears only when both
  /// [trainer] and this are present.
  final DifficultyModelStore? modelStore;

  /// Card-level flags. Defaulted
  /// to the central consts so production call sites pass nothing, while a
  /// widget test flips one at a time; each gates its whole block absent
  /// from the tree, not merely hidden, when off.
  final bool overviewRecommendations;
  final bool overviewFrequencyProfile;
  final bool overviewLearningCard;

  /// Source of the kept-recording count and the severities, the same
  /// listing the NUIs tab shows. Defaults to the production tree.
  final NuiReader? reader;

  /// Whether recording runs and the recording that ended last, shell-owned;
  /// null reads as off and none.
  final ValueListenable<bool>? recording;
  final ValueListenable<LastRecording?>? lastRecording;

  /// The settings the setup rows show; null leaves them at "-".
  final SettingsService? settings;

  /// Selects the NUIs tab, for "Show saved NUIs"; null
  /// removes the button.
  final VoidCallback? onOpenNuis;

  /// Kept for the shell's call; the facts need no way to Record.
  final VoidCallback? onOpenRecord;

  const OverviewScreen({
    super.key,
    required this.store,
    required this.model,
    this.trainer,
    this.modelStore,
    this.overviewRecommendations = FeatureFlags.overviewRecommendations,
    this.overviewFrequencyProfile = FeatureFlags.overviewFrequencyProfile,
    this.overviewLearningCard = FeatureFlags.overviewLearningCard,
    this.reader,
    this.recording,
    this.lastRecording,
    this.settings,
    this.onOpenNuis,
    this.onOpenRecord,
  });

  @override
  State<OverviewScreen> createState() => _OverviewScreenState();
}

/// Counts per noise level plus the unmeasured ones, as one row value:
/// "2 quiet · 1 some noise · 0 loud · 0 not measured".
String levelCounts(Iterable<double?> rmsValues) {
  final counts = {for (final l in NoiseLevel.values) l: 0};
  var unmeasured = 0;
  for (final rms in rmsValues) {
    final level = noiseLevelOf(rms);
    if (level == null) {
      unmeasured++;
    } else {
      counts[level] = counts[level]! + 1;
    }
  }
  return joinParts([
    '${counts[NoiseLevel.quiet]} quiet',
    '${counts[NoiseLevel.moderate]} some noise',
    '${counts[NoiseLevel.loud]} loud',
    '$unmeasured not measured',
  ]);
}

class _OverviewScreenState extends State<OverviewScreen> {
  AnalysisSummary? _summary;
  List<AnalysisEvent> _events = const [];
  int _userLabelled = 0;

  /// How many stored cycles each gate stopped before any classifier ran.
  int _speechGated = 0;
  int _unreliableGated = 0;

  Map<NoiseLevel, double> _levelPropensity = const {};

  /// The saved NUIs; null when the listing cannot be read.
  List<NuiSummary>? _saved;

  AppSettings? _appSettings;

  bool _training = false;
  String? _trainError;

  @override
  void initState() {
    super.initState();
    widget.recording?.addListener(_onShellChange);
    widget.lastRecording?.addListener(_onShellChange);
    _reload();
  }

  @override
  void dispose() {
    widget.recording?.removeListener(_onShellChange);
    widget.lastRecording?.removeListener(_onShellChange);
    super.dispose();
  }

  void _onShellChange() {
    if (mounted) setState(() {});
  }

  String? _loadError;

  Future<void> _reload() async {
    try {
      final events = await widget.store.events();
      final userLabelled = await widget.store.countBySource(EventSource.user);
      // COUNT queries, never a second full-table load.
      final speechGated =
          await widget.store.countByGateReason(GateReason.speechGated);
      final unreliableGated = await widget.store
          .countByGateReason(GateReason.transcriptUnreliable);
      final propensity = _propensityByLevel(events);
      List<NuiSummary>? saved;
      try {
        saved = await (widget.reader ?? NuiReader()).listNuis();
      } catch (e) {
        debugPrint('OverviewScreen: saved NUIs unavailable: $e');
      }
      AppSettings? settings;
      try {
        settings = await widget.settings?.load();
      } catch (e) {
        debugPrint('OverviewScreen: settings unavailable: $e');
      }
      if (!mounted) return;
      setState(() {
        _summary = AnalysisSummary.fromEvents(events, widget.model);
        _events = events;
        _userLabelled = userLabelled;
        _speechGated = speechGated;
        _unreliableGated = unreliableGated;
        _levelPropensity = propensity;
        _saved = saved;
        _appSettings = settings;
        _loadError = null;
      });
    } catch (e) {
      debugPrint('OverviewScreen: load failed: $e');
      if (!mounted) return;
      setState(() => _loadError = e.toString());
    }
  }

  /// The model's current difficulty propensity for each noise level:
  /// predicted once at that level's one-hot with the mean
  /// `freq_summary` of ITS OWN events, falling back to the synthetic
  /// nominal SNR for levels with no events yet.
  Map<NoiseLevel, double> _propensityByLevel(List<AnalysisEvent> events) {
    final sums = <NoiseLevel, List<double>>{};
    final counts = <NoiseLevel, int>{};
    for (final e in events) {
      final level = e.noiseLevel;
      final acc = sums.putIfAbsent(level, () => List<double>.filled(8, 0));
      for (var b = 0; b < 8; b++) {
        acc[b] += e.freqSummaryDb[b];
      }
      counts[level] = (counts[level] ?? 0) + 1;
    }
    return {
      for (final level in NoiseLevel.values)
        level: widget.model.predict(difficultyFeatures(
          level,
          counts.containsKey(level)
              ? [for (final s in sums[level]!) s / counts[level]!]
              : List<double>.filled(8, _syntheticNominalSnrDb),
        )),
    };
  }

  Future<void> _trainNow() async {
    final trainer = widget.trainer;
    final modelStore = widget.modelStore;
    if (trainer == null || modelStore == null) return;
    setState(() {
      _training = true;
      _trainError = null;
    });
    try {
      await trainer(
        store: widget.store,
        model: widget.model,
        modelStore: modelStore,
      );
      // Refresh counts, propensities, and the model-state row from the
      // now-updated checkpoint, without leaving the surface.
      await _reload();
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(content: Text('Training finished.')));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _trainError = e.toString());
    } finally {
      if (mounted) setState(() => _training = false);
    }
  }

  List<Fact> _nowFacts() {
    final last = widget.lastRecording?.value;
    return [
      fact('Recording', (widget.recording?.value ?? false) ? 'On' : 'Off',
          key: const Key('insights-recording')),
      fact('Last recording', last == null ? noneYet : lastRecordingText(last),
          key: const Key('insights-last-recording')),
    ];
  }

  List<Fact> _nuiFacts() {
    final nuis = [for (final e in _events) if (e.difficulty) e];
    final first = _events.isEmpty
        ? null
        : DateTime.fromMillisecondsSinceEpoch(_events
            .map((e) => e.tsMillis)
            .reduce((a, b) => a < b ? a : b));
    final today = nuis
        .where((e) => isToday(DateTime.fromMillisecondsSinceEpoch(e.tsMillis)))
        .length;
    final flagged = nuis.where((e) => e.source == EventSource.user).length;
    final saved = _saved;
    final severities = {for (final s in NuiSeverity.values) s: 0};
    var unrated = 0;
    for (final n in saved ?? const <NuiSummary>[]) {
      final s = n.severity;
      if (s != null) {
        severities[s] = severities[s]! + 1;
      } else {
        unrated++;
      }
    }
    return [
      fact('Counting since', first == null ? noneYet : _since(first),
          key: const Key('insights-since')),
      fact('NUIs', '${nuis.length} total · $today today',
          key: const Key('insights-nui-count')),
      fact('By source',
          '${nuis.length - flagged} found by the app · $flagged flagged by you',
          key: const Key('insights-by-source')),
      fact('Saved recordings', saved == null ? 'unknown' : '${saved.length}',
          key: const Key('insights-saved')),
      fact(
          'Severity (saved)',
          joinParts([
            '${severities[NuiSeverity.low]} low',
            '${severities[NuiSeverity.medium]} medium',
            '${severities[NuiSeverity.high]} high',
            '$unrated not rated',
          ]),
          key: const Key('insights-severity')),
      fact('Noise at NUIs', levelCounts(nuis.map((e) => e.rmsDbfs)),
          key: const Key('insights-nui-noise')),
    ];
  }

  List<Fact> _cycleFacts() {
    final judged = _events.length - _userLabelled;
    return [
      fact('Cycles judged', '$judged', key: const Key('learning-events-count')),
      fact('Skipped', '$_speechGated no speech · $_unreliableGated unclear',
          key: const Key('learning-gated-count')),
      fact('Flagged by you', '$_userLabelled',
          key: const Key('insights-flagged')),
      fact(
          'Noise of cycles',
          levelCounts([
            for (final e in _events)
              if (e.source != EventSource.user) e.rmsDbfs
          ]),
          key: const Key('insights-cycle-noise')),
      fact('Mics', micCounts(_events), key: const Key('insights-mics')),
    ];
  }

  List<Fact> _learningFacts(BuildContext context) {
    final stats = widget.model.stats;
    return [
      fact(
          'Model',
          _modelStateText(stats),
          key: const Key('learning-model-state')),
      fact('Loss', _lossText(stats) ?? '-',
          key: const Key('learning-model-loss')),
      fact(
          'Chance hard to follow',
          joinParts([
            for (final level in NoiseLevel.values)
              '${noiseLevelLabel(level)} '
                  '${((_levelPropensity[level] ?? 0) * 100).round()}%',
          ]),
          key: const Key('learning-level-propensity')),
      fact('Where', 'on this phone only', key: const Key('learning-privacy')),
    ];
  }

  List<Fact> _setupFacts() {
    final s = _appSettings;
    if (s == null) {
      return [fact('Settings', '-', key: const Key('insights-setup'))];
    }
    return [
      fact('Live speech model', '${s.sttModel.modelName} ${s.sttVariant.name}',
          key: const Key('insights-live-model')),
      fact('Review speech model',
          '${s.reviewSttModel.modelName} ${s.sttVariant.name}',
          key: const Key('insights-review-model')),
      fact(
          'Text model',
          FeatureFlags.slmClassification
              ? slmDisplayName(s.slmModel)
              : 'off',
          key: const Key('insights-text-model')),
      fact('Cycle',
          '${s.chunkWindowSeconds} s every ${s.cycleIntervalSeconds} s',
          key: const Key('insights-cycle')),
      fact(
          'Saving',
          s.nuiPersistenceEnabled
              ? 'recordings on, keep ${s.nuiRetentionMaxBundles}'
              : 'recordings off',
          key: const Key('insights-saving')),
      fact('Test sessions', s.testSessionRecordingEnabled ? 'on' : 'off',
          key: const Key('insights-test-sessions')),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final error = _loadError;
    if (error != null) return LoadErrorView(onRetry: _reload);
    final s = _summary;
    if (s == null) return const LoadingView();
    final recs = recommendationsFor(s);
    final canTrain = widget.trainer != null && widget.modelStore != null;
    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView(
        key: const Key('insights-list'),
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
        children: [
          const FactHeading('Now'),
          FactTable(_nowFacts()),
          const FactHeading('NUIs'),
          FactTable(_nuiFacts()),
          if (widget.onOpenNuis case final open?
              when (_saved?.length ?? 0) > 0)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const Key('insights-open-nuis'),
                style: TextButton.styleFrom(padding: EdgeInsets.zero),
                onPressed: open,
                child: const Text('Show saved NUIs'),
              ),
            ),
          const FactHeading('Cycles'),
          FactTable(_cycleFacts()),
          // Learning rows (FeatureFlags.overviewLearningCard),
          // always shown.
          if (widget.overviewLearningCard) ...[
            const FactHeading('Learning'),
            FactTable(_learningFacts(context)),
            if (canTrain)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('learning-train-now'),
                  style: TextButton.styleFrom(padding: EdgeInsets.zero),
                  onPressed: _training ? null : _trainNow,
                  icon: _training
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.model_training, size: 18),
                  label: Text(_training ? 'Training…' : 'Train now'),
                ),
              ),
            if (_trainError != null)
              Text(
                'Training failed: $_trainError',
                key: const Key('learning-train-error'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
          const FactHeading('Setup'),
          FactTable(_setupFacts()),
          // Recommendation card (FeatureFlags.overviewRecommendations).
          if (widget.overviewRecommendations)
            for (final r in recs)
              Card(
                child: ListTile(
                  key: Key('rec-${r.title}'),
                  leading: const Icon(Icons.tips_and_updates_outlined),
                  title: Text(r.title),
                  subtitle: Text(r.body),
                ),
              ),
          // Frequency-profile block: EQ mockup + HA simulation, one flag for
          // both (FeatureFlags.overviewFrequencyProfile).
          if (widget.overviewFrequencyProfile) ...[
            const FactHeading('Frequency profile'),
            if (s.eventCount == 0)
              FactTable([fact('Profile', noneYet)])
            else ...[
              EqCurveMockup(avgFreqSummaryDb: s.avgFreqSummaryDb),
              const Divider(height: 32),
              HaSimulation(avgFreqSummaryDb: s.avgFreqSummaryDb),
            ],
          ],
        ],
      ),
    );
  }
}

String _since(DateTime first) => formatDay(first);

/// The model-state line: bootstrap-only until the first
/// fine-tune, then the most recent run in words: runs, when in the app's
/// relative format, cycles.
String _modelStateText(TrainingStats stats) {
  if (!stats.hasTrained) {
    return 'Starter, not trained yet';
  }
  final at = stats.lastTrainedAtMillis;
  final when = at != null
      ? formatRelativeStamp(DateTime.fromMillisecondsSinceEpoch(at))
      : 'unknown';
  return 'Trained ${stats.trainRuns}× · last $when · on '
      '${stats.trainedOnEvents} cycles';
}

/// The loss before and after the last run, its own line; null before the first
/// fine-tune.
String? _lossText(TrainingStats stats) {
  if (!stats.hasTrained) return null;
  final before = stats.lossBefore?.toStringAsFixed(3) ?? '-';
  final after = stats.lossAfter?.toStringAsFixed(3) ?? '-';
  return '$before → $after';
}

/// Cycles per microphone, most used first, the
/// phone's fallback reasons counted as one "phone"; "not recorded" for rows
/// stored before the microphone was. Manual flags are not cycles.
String micCounts(Iterable<AnalysisEvent> events) {
  final counts = <String, int>{};
  for (final e in events) {
    if (e.source == EventSource.user) continue;
    final mic = e.mic;
    final key = mic == null || mic.isEmpty
        ? 'not recorded'
        : micDeviceOfLabel(mic);
    counts[key] = (counts[key] ?? 0) + 1;
  }
  if (counts.isEmpty) return noneYet;
  final entries = counts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return entries.map((e) => '${e.key} ${e.value}').join(' · ');
}
