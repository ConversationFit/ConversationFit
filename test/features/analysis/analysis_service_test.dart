import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/analysis/analysis_service.dart';
import 'package:conversationfit/features/analysis/spectrum.dart';
import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/learning/synthetic_priors.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';

import 'test_signals.dart';

class _FfiBackend implements StoreBackend {
  @override
  Future<Database> open(
    String path, {
    required String password,
    required int version,
    required FutureOr<void> Function(Database, int) onCreate,
    required FutureOr<void> Function(Database, int, int) onUpgrade,
  }) {
    sqfliteFfiInit();
    return databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: version,
        onCreate: onCreate,
        onUpgrade: onUpgrade,
      ),
    );
  }
}

AudioSnippet _snippetFrom(List<double> pcm, int tsMillis) => AudioSnippet(
      samples: [for (final v in pcm) (v * 32767).round().clamp(-32768, 32767)],
      sampleRateHz: 16000,
      capturedAt: DateTime.fromMillisecondsSinceEpoch(tsMillis),
    );

void main() {
  late Directory tmp;
  late AnalysisService service;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('analysis_service');
    final store = AnalysisStore(
      backend: _FfiBackend(),
      keyProvider: () async => 'e2e-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
    final model = DifficultyModel.seeded(7);
    for (var e = 0; e < 10; e++) {
      model.trainEpoch(SyntheticPriors(7).batch(500));
    }
    service = AnalysisService(store: store, model: model);
  });

  tearDown(() async {
    await service.dispose();
    tmp.deleteSync(recursive: true);
  });

  test('end-to-end: N snippets in → N complete events, wipe empties', () async {
    final clips = <(List<double>, bool)>[
      (quietClip(), true),
      (broadbandClip(seed: 5), false),
      (broadbandClip(), false),
      (broadbandClip(seed: 7), false),
      (quietClip(), false),
    ];
    var ts = 1000;
    for (final (pcm, difficulty) in clips) {
      final outcome = await service.process(
        _snippetFrom(pcm, ts),
        difficulty: difficulty,
      );
      expect(outcome.difficultyPropensity, inInclusiveRange(0.0, 1.0));
      ts += 1000;
    }

    final events = await service.store.events();
    expect(events, hasLength(clips.length));
    for (var i = 0; i < events.length; i++) {
      final e = events[i];
      expect(e.tsMillis, 1000 + i * 1000);
      expect(e.rmsDbfs, isNotNull);
      expect(e.freqSummaryDb, hasLength(8));
      expect(e.difficulty, clips[i].$2);
    }

    await service.store.wipe();
    expect(await service.store.count(), 0);
  });

  test('propensity is higher for a loud broadband clip than a quiet one',
      () async {
    final hard = await service.process(
      _snippetFrom(broadbandClip(), 1),
      difficulty: true,
    );
    final easy = await service.process(
      _snippetFrom(quietClip(), 2),
      difficulty: false,
    );
    expect(hard.difficultyPropensity, greaterThan(easy.difficultyPropensity));
  });

  test('rms level is measured per snippet and finite on silence', () {
    final quiet = service.analyze(_snippetFrom(quietClip(), 1));
    final loud = service.analyze(_snippetFrom(broadbandClip(), 2));
    final silent = service.analyze(_snippetFrom(List.filled(16000, 0.0), 3));
    expect(loud.analysis.rmsDbfs, greaterThan(quiet.analysis.rmsDbfs));
    expect(silent.analysis.rmsDbfs, minRmsDbfs);
    // One decimal at the source, so store and snapshot.json agree.
    for (final o in [quiet, loud]) {
      final v = o.analysis.rmsDbfs;
      expect(v, (v * 10).roundToDouble() / 10);
    }
  });

  // analyze() is pure compute (no store write); the engine's
  // auto-trigger hook needs the outcome before it decides whether to write
  // an NUI bundle and what incident_ref (if any) persistEvent should
  // carry.
  test('analyze does not write to the store', () async {
    final snippet = _snippetFrom(broadbandClip(), 1);
    service.analyze(snippet);

    expect(await service.store.count(), 0);
  });

  test('persistEvent(source: user) writes a user-sourced row carrying the '
      'given NUIRef', () async {
    final snippet = _snippetFrom(broadbandClip(), 5);
    final outcome = service.analyze(snippet);

    await service.persistEvent(
      snippet,
      outcome,
      difficulty: true,
      source: EventSource.user,
      nuiRef: '21000102T030000Z-manualflag',
    );

    final events = await service.store.events();
    expect(events, hasLength(1));
    expect(events.single.source, EventSource.user);
    expect(events.single.nuiRef, '21000102T030000Z-manualflag');
    expect(events.single.difficulty, true);
    expect(events.single.rmsDbfs, outcome.analysis.rmsDbfs);
  });

  test('process (analyze + persistEvent) still writes exactly one detector '
      'row without a ref, unchanged', () async {
    final snippet = _snippetFrom(quietClip(), 9);
    await service.process(snippet, difficulty: false);

    final events = await service.store.events();
    expect(events, hasLength(1));
    expect(events.single.source, EventSource.detector);
    expect(events.single.nuiRef, isNull);
  });

  test('a window of digital silence is still a storable cycle', () {
    final analysis = analyzeSnippet(Float32List(16000 * 30));
    expect(analysis.freqSummaryDb, hasLength(8));
    expect(analysis.freqSummaryDb.every((v) => v.isFinite), isTrue);
    expect(
        () => AnalysisEvent(
              tsMillis: 0,
              difficulty: false,
              freqSummaryDb: analysis.freqSummaryDb,
              rmsDbfs: analysis.rmsDbfs,
            ),
        returnsNormally);
  });
}
