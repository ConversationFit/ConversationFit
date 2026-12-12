// Pure Dart benchmark scorer. Reads per-clip or per-snippet results as JSON
// and writes `benchmarks/ap1_stt.json` or `benchmarks/ap1_llm.json`.
//
// Usage from repo root:
//   dart run tools/run_benchmarks.dart --stt  --input runs/stt-OP5.json
//   dart run tools/run_benchmarks.dart --llm  --input runs/llm-OP5.json
//
// `--input` shape for --stt:
//   {
//     "device":  { "model": "...", "os": "...", "app_version": "..." },
//     "clips":   [ { "id": "c1", "path": "...", "reference": "..." } ],
//     "results": [
//       { "model": "tiny", "quantization": "q5_1", "transcripts": [
//           { "clip_id": "c1", "hypothesis": "...", "rtf": 0.23 } ] }
//     ]
//   }
//
// `--input` shape for --llm:
//   {
//     "device":   { "model": "...", "os": "...", "app_version": "..." },
//     "snippets": [ { "id": "s1-1", "actual": true, "predicted": true,
//                     "latency_ms": 712 } ]
//   }

import 'dart:convert';
import 'dart:io';

import 'benchmarks_lib.dart';

Future<void> main(List<String> argv) async {
  if (argv.isEmpty) {
    _printUsageAndExit(2);
  }
  final mode = argv.first;
  final inputPath = _flag(argv, '--input');
  final outDir = _flag(argv, '--out') ?? 'benchmarks';

  switch (mode) {
    case '--stt':
      await _runStt(inputPath: inputPath!, outDir: outDir);
      break;
    case '--llm':
      await _runLlm(inputPath: inputPath!, outDir: outDir);
      break;
    case '--help':
    case '-h':
      _printUsageAndExit(0);
    default:
      stderr.writeln('unknown mode: $mode');
      _printUsageAndExit(2);
  }
}

String? _flag(List<String> argv, String name) {
  for (var i = 0; i < argv.length - 1; i++) {
    if (argv[i] == name) return argv[i + 1];
  }
  return null;
}

void _printUsageAndExit(int code) {
  stderr.writeln(
      'usage: dart run tools/run_benchmarks.dart <--stt|--llm> '
      '--input <path> [--out <dir=benchmarks>]');
  exit(code);
}

Future<void> _runStt({
  required String inputPath,
  required String outDir,
}) async {
  final input =
      jsonDecode(await File(inputPath).readAsString()) as Map<String, dynamic>;

  final device = input['device'] as Map<String, dynamic>;
  final clips = (input['clips'] as List).cast<Map<String, dynamic>>();
  final results = (input['results'] as List).cast<Map<String, dynamic>>();

  final clipById = {for (final c in clips) c['id'] as String: c};

  final scoredResults = <Map<String, dynamic>>[];
  for (final r in results) {
    final transcripts =
        (r['transcripts'] as List).cast<Map<String, dynamic>>();
    final werPerClip = <Map<String, dynamic>>[];
    final werValues = <double>[];
    for (final t in transcripts) {
      final clip = clipById[t['clip_id']];
      if (clip == null) {
        stderr.writeln(
            "stt: result references unknown clip '${t['clip_id']}'");
        exit(3);
      }
      final wer = wordErrorRate(
        reference: clip['reference'] as String,
        hypothesis: t['hypothesis'] as String,
      );
      if (wer != null) werValues.add(wer);
      werPerClip.add({
        'clip_id': t['clip_id'],
        'wer': wer,
        'rtf': t['rtf'],
      });
    }
    final macroWer = werValues.isEmpty
        ? null
        : werValues.reduce((a, b) => a + b) / werValues.length;
    scoredResults.add({
      'model': r['model'],
      'quantization': r['quantization'],
      'wer': macroWer,
      'rtf': _meanOf(transcripts, 'rtf'),
      'per_clip': werPerClip,
    });
  }

  final out = {
    'schema_version': benchmarksSchemaVersion,
    'device': device,
    'app_version': device['app_version'],
    'clips': clips
        .map((c) => {
              'id': c['id'],
              'path': c['path'],
              'reference': c['reference'],
            })
        .toList(),
    'results': scoredResults,
  };

  _requireFields(out, ['schema_version', 'device', 'clips', 'results']);
  _requireDeviceFields(out['device'] as Map<String, dynamic>);
  await _writeJson('$outDir/ap1_stt.json', out);
  stdout.writeln('wrote $outDir/ap1_stt.json (${scoredResults.length} quantizations × ${clips.length} clips)');
}

Future<void> _runLlm({
  required String inputPath,
  required String outDir,
}) async {
  final input =
      jsonDecode(await File(inputPath).readAsString()) as Map<String, dynamic>;

  final device = input['device'] as Map<String, dynamic>;
  final snippets =
      (input['snippets'] as List).cast<Map<String, dynamic>>();

  final pairs = <({bool actual, bool predicted})>[];
  final latencies = <int>[];
  for (final s in snippets) {
    pairs.add((
      actual: s['actual'] as bool,
      predicted: s['predicted'] as bool,
    ));
    final l = s['latency_ms'];
    if (l is int) latencies.add(l);
  }
  final metrics = ClassificationMetrics.fromPairs(pairs);
  final inverted = metrics.inverted;
  final latP = latencyPercentiles(latencies);

  final out = {
    'schema_version': benchmarksSchemaVersion,
    'device': device,
    'app_version': device['app_version'],
    'snippets_count': snippets.length,
    'accuracy': metrics.accuracy,
    'per_class': {
      'trouble': {
        'precision': metrics.precisionTrouble,
        'recall': metrics.recallTrouble,
        'f1': metrics.f1Trouble,
      },
      'ok': {
        'precision': inverted.precisionTrouble,
        'recall': inverted.recallTrouble,
        'f1': inverted.f1Trouble,
      },
    },
    'latency_ms_p50': latP.p50,
    'latency_ms_p95': latP.p95,
  };

  _requireFields(out, [
    'schema_version',
    'device',
    'accuracy',
    'per_class',
    'latency_ms_p50',
    'latency_ms_p95',
  ]);
  _requireDeviceFields(out['device'] as Map<String, dynamic>);
  await _writeJson('$outDir/ap1_llm.json', out);
  stdout.writeln('wrote $outDir/ap1_llm.json (${snippets.length} snippets, accuracy=${metrics.accuracy})');
}

double? _meanOf(List<Map<String, dynamic>> rows, String key) {
  final vals = rows
      .map((r) => r[key])
      .whereType<num>()
      .map((n) => n.toDouble())
      .toList();
  if (vals.isEmpty) return null;
  return vals.reduce((a, b) => a + b) / vals.length;
}

void _requireFields(Map<String, dynamic> m, List<String> fields) {
  for (final f in fields) {
    if (!m.containsKey(f) || m[f] == null) {
      stderr.writeln('missing required field: $f');
      exit(4);
    }
  }
}

void _requireDeviceFields(Map<String, dynamic> device) {
  for (final f in ['model', 'os', 'app_version']) {
    if (!device.containsKey(f) || device[f] == null) {
      stderr.writeln('device.$f is required');
      exit(4);
    }
  }
}

Future<void> _writeJson(String path, Map<String, dynamic> data) async {
  final file = File(path);
  await file.parent.create(recursive: true);
  final encoder = const JsonEncoder.withIndent('  ');
  await file.writeAsString('${encoder.convert(data)}\n');
}
