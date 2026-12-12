import 'features/analysis/analysis_service.dart';
import 'features/comprehension/comprehension_classifier.dart';
import 'features/stt/stt_engine.dart';

/// One detection cycle's outcome: what was heard, what it was classified
/// as, and the acoustic analysis of the same window.
///
/// Returned by [DetectionEngine.runOnce] — the production capture →
/// STT → classify path. (The earlier `DetectionPipeline` orchestrator that
/// once also produced this type was scaffolding for the stub-pipeline
/// debug screen; both were removed once the real engine shipped and the
/// host suite covered the composition.)
class PipelineResult {
  final SttResult transcript;
  final Classification classification;

  /// Analysis stage outcome — null when the engine runs without the
  /// analysis seam (detection behaviour unchanged).
  final AnalysisOutcome? analysis;

  const PipelineResult({
    required this.transcript,
    required this.classification,
    this.analysis,
  });
}
