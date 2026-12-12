import 'package:whisper_ggml/whisper_ggml.dart';

/// Quantization labels recognised by the project. Names match the GGML
/// file-name suffix convention (`ggml-<size>-<quant>.bin`) so a config
/// value can resolve to a file name without an extra lookup table.
enum SttQuantization {
  q5_1('q5_1'),
  q5_0('q5_0'),
  q8_0('q8_0'),
  fp16('fp16');

  const SttQuantization(this.fileSuffix);
  final String fileSuffix;
}

/// Where the model store should look for the model file.
///
/// Sourcing rule: public + verified files (Whisper GGML
/// from HuggingFace) may be downloaded; non-public / custom assets are
/// bundled in the APK.
enum SttModelSource {
  /// Try HuggingFace download first, fall back to bundled asset on failure.
  /// Use for any model in the upstream `ggerganov/whisper.cpp` repo.
  publicDownload,

  /// Only stage from a bundled `assets/models/<file>` asset. Use for
  /// custom or non-public model variants.
  bundledOnly,
}

/// Code-level Whisper + Q5_1 fallback. The model here is
/// the code-level fallback used when no setting overrides it; the live path
/// reads `settings.sttModel` (default `base`) and the review path
/// `settings.reviewSttModel` (default `small`), so the runtime model normally
/// comes from settings, not here.
const SttModelSpec defaultSttModel = SttModelSpec(
  model: WhisperModel.base,
  quantization: SttQuantization.q5_1,
  source: SttModelSource.publicDownload,
);

/// Fully describes which on-device STT model+quantization to load and
/// where the model store should fetch it from.
class SttModelSpec {
  final WhisperModel model;
  final SttQuantization quantization;
  final SttModelSource source;

  const SttModelSpec({
    required this.model,
    required this.quantization,
    this.source = SttModelSource.publicDownload,
  });

  /// File name `whisper_ggml` expects in its model directory: the wrapper
  /// hardcodes the `ggml-<modelName>.bin` layout, so the spike-graduated
  /// pattern is to write the chosen quantization's GGML to that path
  /// before calling `transcribe()` (S2 NOTES).
  String get whisperGgmlFileName => 'ggml-${model.modelName}.bin';

  /// The quantization actually fetched for [model].
  ///
  /// Upstream `ggerganov/whisper.cpp` does not publish every quantization for
  /// every size. `medium` ships as **q5_0**, not q5_1 (verified upstream:
  /// `ggml-medium-q5_1.bin` returns HTTP 404, `ggml-medium-q5_0.bin` is
  /// 514 MB). The quantization is a single global setting, so without this
  /// resolution selecting `medium` would build a URL that does not exist and
  /// fail at staging time with a download error rather than a readable one.
  ///
  /// Kept as a narrow, documented substitution rather than a per-model
  /// quantization setting: q5_0 and q5_1 differ in file size and quality by
  /// little compared to the size step this exists to enable.
  ///
  /// `turbo` is published as q5_0 only, whatever the quantization setting
  /// says (the setting does not apply to it).
  SttQuantization get effectiveQuantization {
    if (model == WhisperModel.turbo) return SttQuantization.q5_0;
    return model == WhisperModel.medium && quantization == SttQuantization.q5_1
        ? SttQuantization.q5_0
        : quantization;
  }

  /// Logical file name used when staging the asset on disk or naming the
  /// bundled-asset entry. Includes the quantization so a swap doesn't
  /// overwrite the previous variant. The model store renames/copies this
  /// to [whisperGgmlFileName] when the spec is activated.
  String get stagedFileName =>
      'ggml-${model.modelName}-${effectiveQuantization.fileSuffix}.bin';

  /// HuggingFace URL for the GGML file (only used when
  /// `source == publicDownload`).
  Uri get huggingFaceUri => Uri.parse(
        'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$stagedFileName',
      );

  /// Exact size of the file behind [huggingFaceUri] when it is known (a
  /// finished download of another size is rejected), else null.
  int? get expectedBytes => model == WhisperModel.turbo ? turboBytes : null;
}

/// Size of `ggml-large-v3-turbo-q5_0.bin` in bytes (ggerganov/whisper.cpp).
const int turboBytes = 574041195;
