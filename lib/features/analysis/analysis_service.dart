import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../audio_capture/audio_buffer.dart';
import '../learning/difficulty_model.dart';
import '../learning/model_store.dart';
import '../storage/analysis_store.dart';
import 'band_snr.dart';
import 'noise_level.dart';
import 'spectrum.dart';

/// Per-snippet analysis result: the window's RMS level and the 8-band
/// deficit SNR vector (`freq_summary`).
class SnippetAnalysis {
  /// RMS level of the analysed window in dBFS, floored at [minRmsDbfs] and
  /// rounded to one decimal here, so the store and every snapshot.json
  /// carry the same value and map to the same noise level.
  final double rmsDbfs;
  final List<double> freqSummaryDb;
  const SnippetAnalysis({
    required this.rmsDbfs,
    required this.freqSummaryDb,
  });
}

/// Analyse one snippet: RMS level plus one Hann 2048-sample deficit pass.
/// A band with no measurable contrast (digital silence, a band the window
/// never reached) reads 0 dB, so a silent window is still a storable cycle.
SnippetAnalysis analyzeSnippet(Float32List pcm) => SnippetAnalysis(
      rmsDbfs: (rmsDbfs(pcm) * 10).roundToDouble() / 10,
      freqSummaryDb: [
        for (final v in bandSnrDb(
            perFrameMagnitudes(pcm, window: deficitWindowSize, hann: true)))
          v.isFinite ? v : 0.0,
      ],
    );

/// Outcome of the analysis stage for one snippet.
class AnalysisOutcome {
  final SnippetAnalysis analysis;
  final double difficultyPropensity;
  const AnalysisOutcome({
    required this.analysis,
    required this.difficultyPropensity,
  });
}

/// Analysis stage: RMS level + 8-band deficit SNR from the
/// snippet, difficulty propensity from the persisted model, one
/// metadata-only event into the encrypted store.
class AnalysisService {
  final AnalysisStore store;
  final DifficultyModel model;

  /// The model's checkpoint store. Nullable for the existing
  /// test constructions that don't exercise fine-tuning; `production()`
  /// passes the real one so the engine's stop-hook and the Learning card
  /// persist a fine-tune through the same path bootstrap used — no second
  /// path-derivation logic anywhere.
  final DifficultyModelStore? modelStore;

  const AnalysisService({
    required this.store,
    required this.model,
    this.modelStore,
  });

  /// Production wiring: SQLCipher store + bootstrap-or-load model, both in
  /// the app-private support directory.
  static Future<AnalysisService> production() async {
    final dir = await getApplicationSupportDirectory();
    final store = AnalysisStore(
      backend: SqlCipherBackend(),
      keyProvider: const SecureKeyProvider().obtain,
      path: '${dir.path}/analysis.db',
    );
    await store.open();
    final modelStore = DifficultyModelStore('${dir.path}/difficulty_model.json');
    final (model, _) = await modelStore.loadOrBootstrap();
    return AnalysisService(store: store, model: model, modelStore: modelStore);
  }

  /// Pure-compute analysis: RMS level + 8-band
  /// deficit SNR + difficulty propensity from the persisted model. Never
  /// touches the store: the engine's auto-trigger NUI hook needs the outcome
  /// (RMS level, SNR series) before it can decide whether a bundle gets
  /// written and what `incident_ref` (if any) [persistEvent] should carry.
  AnalysisOutcome analyze(AudioSnippet snippet) {
    final pcm = Float32List(snippet.samples.length);
    for (var i = 0; i < pcm.length; i++) {
      pcm[i] = snippet.samples[i] / 32768.0;
    }
    final analysis = analyzeSnippet(pcm);
    final propensity = model.predict(difficultyFeatures(
      noiseLevelOf(analysis.rmsDbfs)!,
      analysis.freqSummaryDb,
    ));
    return AnalysisOutcome(
      analysis: analysis,
      difficultyPropensity: propensity,
    );
  }

  /// Persists one metadata-only event derived from [snippet]/[outcome].
  /// [source] attributes the write (a `detector` write must never overwrite a
  /// `user` label — enforced by
  /// `AnalysisStore.updateDifficulty`, not here); [nuiRef] names the
  /// bundle this cycle wrote, or is null when none was (persistence off,
  /// no trigger, or a capture failure).
  ///
  /// [gateReason] names the gate that stopped the cycle before any classifier
  /// ran, or is null for a classified cycle and for every non-cycle write.
  /// The caller decides it:
  /// this service also persists the manual-flag path, where no cycle and no
  /// gate exist.
  Future<void> persistEvent(
    AudioSnippet snippet,
    AnalysisOutcome outcome, {
    required bool difficulty,
    EventSource source = EventSource.detector,
    String? nuiRef,
    GateReason? gateReason,
    String? mic,
  }) async {
    await store.addEvent(AnalysisEvent(
      tsMillis: snippet.capturedAt.millisecondsSinceEpoch,
      difficulty: difficulty,
      rmsDbfs: outcome.analysis.rmsDbfs,
      freqSummaryDb: outcome.analysis.freqSummaryDb,
      source: source,
      nuiRef: nuiRef,
      gateReason: gateReason,
      mic: mic,
    ));
  }

  /// Analyse [snippet] and persist its event in one call — the composing
  /// convenience existing callers use. Equivalent to
  /// `analyze(snippet)` followed by
  /// `persistEvent(snippet, outcome, difficulty: difficulty)`.
  /// [difficulty] is the detection's comprehension-trouble flag for this snippet.
  Future<AnalysisOutcome> process(
    AudioSnippet snippet, {
    required bool difficulty,
  }) async {
    final outcome = analyze(snippet);
    await persistEvent(snippet, outcome, difficulty: difficulty);
    return outcome;
  }

  Future<void> dispose() => store.close();
}
