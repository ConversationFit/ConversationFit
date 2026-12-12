import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart'
    show tryParseTrouble;
import 'package:conversationfit/features/comprehension/gemma_classifier.dart';
import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_model_store.dart';
import 'package:conversationfit/features/comprehension/rule_classifier.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';

/// On-device benchmark runner (STT quantization sweep + LLM trouble-
/// classification accuracy/latency): exercises the *production* staging
/// and inference code paths (`SttModelStore`/`WhisperSttEngine`,
/// `LlmModelStore`/`GemmaClassifier` + `tryParseTrouble`) against a host
/// HTTP stage server, so the results reflect the shipped app rather than a
/// reimplementation. `flutter test integration_test` uninstalls the app
/// afterwards, so anything written to on-device storage would be lost —
/// results go out over stdout instead, chunked behind `AP1CHUNK|...`
/// marker lines for the orchestrator to reassemble into
/// `--input` JSON for `tools/run_benchmarks.dart --stt` / `--llm`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final device = {
    'model': const String.fromEnvironment('DEVICE_MODEL',
        defaultValue: 'unknown-device'),
    'os': 'android',
    'os_version': Platform.operatingSystemVersion,
    'app_version':
        const String.fromEnvironment('APP_VERSION', defaultValue: 'unknown'),
  };

  const stageUrl = String.fromEnvironment('STAGE_URL');

  testWidgets(
    'STT device benchmark (whisper-tiny quantization sweep)',
    (tester) async {
      await tester.runAsync(() async {
        // 1. Manifest + clip WAVs, fetched into a temp dir (the device gets
        // uninstalled after the run, so nothing on disk here needs to
        // survive past this test — only the stdout chunks do).
        final tmpDir =
            Directory.systemTemp.createTempSync('ap1_stt_clips_');
        addTearDown(() => tmpDir.deleteSync(recursive: true));

        final manifestBytes =
            await _fetchBytes(Uri.parse('$stageUrl/clips/manifest.json'));
        final manifest =
            jsonDecode(utf8.decode(manifestBytes)) as Map<String, dynamic>;
        final manifestClips =
            (manifest['clips'] as List).cast<Map<String, dynamic>>();

        final clipAudio = <String, _ClipAudio>{};
        for (final c in manifestClips) {
          final id = c['id'] as String;
          final path = c['path'] as String;
          final bytes =
              await _fetchBytes(Uri.parse('$stageUrl/clips/$path'));
          final localFile = File('${tmpDir.path}/$path');
          await localFile.create(recursive: true);
          await localFile.writeAsBytes(bytes, flush: true);
          final wav = _parseWav(await localFile.readAsBytes());
          clipAudio[id] = _ClipAudio(
            id: id,
            samples: wav.samples,
            sampleRateHz: wav.sampleRateHz,
            // Duration formula per spec: data bytes / 2 / sample_rate.
            // phone_01.wav is 8 kHz — the formula is sample-rate aware so
            // that clip's RTF is still computed correctly.
            durationMs: wav.dataBytes / 2 / wav.sampleRateHz * 1000,
          );
        }

        // 2. Quantization sweep. `whisper_ggml` only ever reads
        // `ggml-<model>.bin` from its model dir (no quantization axis in
        // its own API), so each
        // variant overwrites the same runtime path; that's also why
        // `SttModelSpec.whisperGgmlFileName` is constant across
        // quantizations while `stagedFileName`/the server file differs.
        const variants = [
          (label: 'fp16', file: 'ggml-tiny.bin'),
          (label: 'q5_1', file: 'ggml-tiny-q5_1.bin'),
          (label: 'q8_0', file: 'ggml-tiny-q8_0.bin'),
        ];

        final resultsOut = <Map<String, dynamic>>[];

        for (final variant in variants) {
          final spec = SttModelSpec(
            model: WhisperModel.tiny,
            quantization: SttQuantization.values
                .firstWhere((q) => q.fileSuffix == variant.label),
            source: SttModelSource.publicDownload,
          );

          // Download straight to the production runtime path (via the
          // production path helpers, not a hardcoded string) so
          // `SttModelStore.ensureStaged` below finds the file already
          // present and short-circuits — this exercises the real staging
          // check without hitting HuggingFace (we're fetching the
          // variant from our own stage server instead).
          final modelDir = await WhisperController.getModelDir();
          final runtimePath = '$modelDir/${spec.whisperGgmlFileName}';
          final modelBytes =
              await _fetchBytes(Uri.parse('$stageUrl/${variant.file}'));
          await File(runtimePath).parent.create(recursive: true);
          await File(runtimePath).writeAsBytes(modelBytes, flush: true);

          final store = SttModelStore();
          final stagedPath = await store.ensureStaged(spec);
          expect(stagedPath, runtimePath,
              reason: 'staged path should be the whisper_ggml runtime path');

          final engine = WhisperSttEngine(
            spec: spec,
            store: store,
            inbox: SttInbox(),
            language: 'de',
          );

          // Warmup: first clip, unmeasured — absorbs first-call model
          // load cost. whisper_ggml's API (WhisperController.transcribe)
          // doesn't expose a load-only hook separate from transcribe(),
          // so this warmup latency is the closest available proxy for
          // "model load/init cost"; reported per-variant, excluded from
          // the measured transcripts/RTF stats below.
          final firstClipId = manifestClips.first['id'] as String;
          final warmupSw = Stopwatch()..start();
          await engine.transcribe(_snippetFor(clipAudio[firstClipId]!));
          warmupSw.stop();

          final transcripts = <Map<String, dynamic>>[];
          for (final c in manifestClips) {
            final clip = clipAudio[c['id'] as String]!;
            final sw = Stopwatch()..start();
            final sttResult =
                await engine.transcribe(_snippetFor(clip));
            sw.stop();
            final transcribeMs = sw.elapsedMilliseconds;
            transcripts.add({
              'clip_id': clip.id,
              'hypothesis': sttResult.transcript,
              'rtf': transcribeMs / clip.durationMs,
              'transcribe_ms': transcribeMs,
            });
          }

          resultsOut.add({
            'model': 'whisper-tiny',
            'quantization': variant.label,
            'warmup_ms': warmupSw.elapsedMilliseconds,
            'transcripts': transcripts,
          });
        }

        emitJson('STT', {
          'schema_version': '1',
          'device': device,
          'clips': manifestClips
              .map((c) => {
                    'id': c['id'],
                    'path': c['path'],
                    'reference': c['reference'],
                  })
              .toList(),
          'results': resultsOut,
        });
      });
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  testWidgets(
    'LLM device benchmark (Gemma trouble classification)',
    (tester) async {
      await tester.runAsync(() async {
        final modelUri = Uri.parse('$stageUrl/gemma-4-E2B-it.litertlm');

        // Cheap HEAD probe first — a GET-and-drain would pull the full
        // (up to 2.6 GB) body over the wire just to discard it.
        final probeClient = HttpClient();
        int probeStatus;
        try {
          final probeRequest = await probeClient.headUrl(modelUri);
          final probeResponse = await probeRequest.close();
          probeStatus = probeResponse.statusCode;
          await probeResponse.drain<void>();
        } finally {
          probeClient.close(force: true);
        }

        if (probeStatus == 404) {
          emitJson('LLMBLOCKED', {'reason': 'model file not staged'});
          return;
        }

        // Stream the (multi-GB) model file straight to disk — never
        // buffer it in memory.
        final supportDir = await getApplicationSupportDirectory();
        final spec = defaultLlmModel;
        final runtimePath = '${supportDir.path}/${spec.fileName}';
        await File(runtimePath).parent.create(recursive: true);
        await _streamDownloadToFile(modelUri, runtimePath);

        // `LlmModelStore.ensureStaged` finds the pre-populated file and
        // short-circuits (no re-download); `GemmaClassifier` then installs
        // it via flutter_gemma's fromFile route exactly as production
        // does (see GemmaClassifier._bootRealModel).
        final store = LlmModelStore();
        final gemma = GemmaClassifier(spec: spec, store: store);

        final loadSw = Stopwatch()..start();
        await gemma.warmUp();
        loadSw.stop();

        // Unmeasured warmup prompt.
        await gemma.classifyRaw('Hallo, wie geht es dir?');

        final datasetBytes =
            await _fetchBytes(Uri.parse('$stageUrl/ap1_llm_dataset.json'));
        final dataset =
            jsonDecode(utf8.decode(datasetBytes)) as Map<String, dynamic>;
        final snippetsIn =
            (dataset['snippets'] as List).cast<Map<String, dynamic>>();

        // Deterministic fallback classifier — mirrors
        // ComprehensionDispatcher's behaviour when the LLM output can't be
        // parsed as a verdict token (see comprehension_dispatcher.dart). The 5 s
        // dispatcher timeout itself is intentionally NOT reproduced here:
        // on Snapdragon 845 CPU inference routinely exceeds 5 s, so
        // wrapping classifyRaw in that timeout would make every result a
        // rule-fallback and defeat the point of an LLM latency benchmark.
        final rule = RuleClassifier();

        final snippetsOut = <Map<String, dynamic>>[];
        for (final s in snippetsIn) {
          final id = s['id'] as String;
          final transcript = s['transcript'] as String;
          final actual = (s['label'] as String) == 'trouble';

          final sw = Stopwatch()..start();
          final raw = await gemma.classifyRaw(transcript);
          sw.stop();

          final parsed = tryParseTrouble(raw);
          final predicted = parsed.ok ? parsed.trouble : rule.classify(transcript);

          snippetsOut.add({
            'id': id,
            'actual': actual,
            'predicted': predicted,
            'latency_ms': sw.elapsedMilliseconds,
          });
        }

        emitJson('LLM', {
          'schema_version': '1',
          'device': device,
          'model_load_ms': loadSw.elapsedMilliseconds,
          'snippets': snippetsOut,
        });
      });
    },
    timeout: const Timeout(Duration(minutes: 90)),
  );
}

/// Bridges a parsed WAV clip into the [AudioSnippet] shape
/// [WhisperSttEngine.transcribe] expects (production re-encodes from PCM
/// samples via `buildPcm16WavBytes`, so feeding it samples rather than the
/// original file bytes still exercises the real re-encode + stage +
/// transcribe path).
AudioSnippet _snippetFor(_ClipAudio clip) => AudioSnippet(
      samples: clip.samples,
      sampleRateHz: clip.sampleRateHz,
      capturedAt: DateTime.now(),
    );

class _ClipAudio {
  final String id;
  final List<int> samples;
  final int sampleRateHz;
  final double durationMs;

  const _ClipAudio({
    required this.id,
    required this.samples,
    required this.sampleRateHz,
    required this.durationMs,
  });
}

class _WavPcm {
  final List<int> samples;
  final int sampleRateHz;
  final int dataBytes;

  const _WavPcm(this.samples, this.sampleRateHz, this.dataBytes);
}

/// Minimal canonical-PCM-WAV reader (mirrors the header layout
/// `wav_writer.dart`'s `buildPcm16WavBytes` produces): walks RIFF chunks
/// for `fmt ` (sample rate) and `data` (raw little-endian int16 payload).
/// Sufficient for the benchmark clip set; not a general WAV parser.
_WavPcm _parseWav(Uint8List bytes) {
  if (bytes.length < 12 ||
      String.fromCharCodes(bytes.sublist(0, 4)) != 'RIFF' ||
      String.fromCharCodes(bytes.sublist(8, 12)) != 'WAVE') {
    throw StateError('not a RIFF/WAVE file');
  }
  final bd = ByteData.sublistView(bytes);
  var offset = 12;
  int sampleRateHz = 16000;
  Uint8List? data;

  while (offset + 8 <= bytes.length) {
    final chunkId = String.fromCharCodes(bytes.sublist(offset, offset + 4));
    final chunkSize = bd.getUint32(offset + 4, Endian.little);
    final bodyStart = offset + 8;
    if (chunkId == 'fmt ') {
      sampleRateHz = bd.getUint32(bodyStart + 4, Endian.little);
    } else if (chunkId == 'data') {
      data = bytes.sublist(bodyStart, bodyStart + chunkSize);
    }
    offset = bodyStart + chunkSize + (chunkSize.isOdd ? 1 : 0);
  }
  if (data == null) {
    throw StateError('WAV file missing data chunk');
  }

  final samples = <int>[];
  final dataBd = ByteData.sublistView(data);
  for (var i = 0; i + 1 < data.length; i += 2) {
    samples.add(dataBd.getInt16(i, Endian.little));
  }
  return _WavPcm(samples, sampleRateHz, data.length);
}

Future<List<int>> _fetchBytes(Uri uri) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(uri);
    final response = await request.close();
    if (response.statusCode != 200) {
      throw HttpException('HTTP ${response.statusCode} for $uri', uri: uri);
    }
    final chunks = <List<int>>[];
    await for (final chunk in response) {
      chunks.add(chunk);
    }
    return chunks.expand((c) => c).toList();
  } finally {
    client.close(force: true);
  }
}

/// Streams [uri]'s response body directly to [destPath] without ever
/// materialising the full payload in memory — required for the ~2.6 GB
/// Gemma model file.
Future<void> _streamDownloadToFile(Uri uri, String destPath) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(uri);
    final response = await request.close();
    if (response.statusCode != 200) {
      throw HttpException('HTTP ${response.statusCode} for $uri', uri: uri);
    }
    final sink = File(destPath).openWrite();
    try {
      await sink.addStream(response);
    } finally {
      await sink.close();
    }
  } finally {
    client.close(force: true);
  }
}

/// Chunked stdout transport: the device gets uninstalled after `flutter
/// test integration_test`, so files written on-device would be lost —
/// these `AP1CHUNK|<tag>|<i>|<n>|<piece>` lines (plain `print`, not
/// `debugPrint`, which batches/truncates) are the only channel back to the
/// host. `i` is 0-based; `n` is the total chunk count for `tag`.
void emitJson(String tag, Map<String, dynamic> data) {
  final encoded = jsonEncode(data);
  const chunkSize = 700;
  final n = (encoded.length / chunkSize).ceil();
  for (var i = 0; i < n; i++) {
    final start = i * chunkSize;
    final end = (start + chunkSize < encoded.length)
        ? start + chunkSize
        : encoded.length;
    // ignore: avoid_print
    print('AP1CHUNK|$tag|$i|$n|${encoded.substring(start, end)}');
  }
}
