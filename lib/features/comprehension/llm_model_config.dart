import 'package:flutter_gemma/core/model.dart';

/// Where the LLM model store should fetch the on-device LLM file.
/// Same shape as `SttModelSource`; same sourcing rule (public+
/// verified files download, custom assets bundle).
enum LlmModelSource {
  publicDownload,
  bundledOnly,
}

/// Fully describes which on-device LLM model variant to load.
class LlmModelSpec {
  /// flutter_gemma [ModelType] driving runtime routing.
  /// Production uses [ModelType.gemma4] for the
  /// `.litertlm` Gemma 4 E2B model.
  final ModelType modelType;

  /// flutter_gemma [ModelFileType] — picks `.litertlm` vs `.task`/.bin
  /// routing inside the wrapper. Production pick: [ModelFileType.litertlm].
  final ModelFileType fileType;

  /// File name as staged on disk and as referenced in an asset bundle.
  /// Production: `gemma-4-E2B-it.litertlm`.
  final String fileName;

  /// Where the store may fetch the file from.
  final LlmModelSource source;

  /// Direct URL when [source] is [LlmModelSource.publicDownload]. The
  /// store does not compose URLs from model names; the spec owner picks
  /// the exact source.
  final Uri? downloadUri;

  /// Total token budget for a Gemma session — passed to
  /// `createModel(maxTokens:)` as the input-prompt + generated-reply
  /// ceiling, not a generation-only cap. Default 1024: the classifier
  /// prompt at the 60 s chunk bound is ≈570 tokens (~110 boilerplate +
  /// ~460 transcript) plus the strict verdict reply, so 1024 clears the
  /// worst case with ~1.7× margin. A smaller budget can overflow when the
  /// chunk window grows. `prompts.dart`'s `maxTranscriptChars`
  /// is derived from this value — keep them in sync.
  final int maxTokens;

  const LlmModelSpec({
    required this.modelType,
    required this.fileType,
    required this.fileName,
    this.source = LlmModelSource.publicDownload,
    this.downloadUri,
    this.maxTokens = 1024,
  });
}

/// Production model: Gemma 4 E2B in `.litertlm`,
/// downloadable from the LiteRT community HF repo.
final LlmModelSpec defaultLlmModel = LlmModelSpec(
  modelType: ModelType.gemma4,
  fileType: ModelFileType.litertlm,
  fileName: 'gemma-4-E2B-it.litertlm',
  source: LlmModelSource.publicDownload,
  // The repo was renamed upstream; the old litert-community/Gemma-4-E2B-IT
  // path now answers 401 to unauthenticated GETs,
  // while this canonical repo is public (gated: false).
  downloadUri: Uri.parse(
    'https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/'
    'resolve/main/gemma-4-E2B-it.litertlm',
  ),
);
