import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/storage/analysis_store.dart';

/// Privacy delta of add-analysis-and-learning: the analysis metadata store
/// is metadata-only. This audit walks the schema and probes the write
/// paths — any column or payload able to carry audio or transcript text is
/// a loud failure.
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

void main() {
  late Directory tmp;
  late AnalysisStore store;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('metadata_store_audit');
    store = AnalysisStore(
      backend: _FfiBackend(),
      keyProvider: () async => 'audit-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
  });

  tearDown(() async {
    await store.close();
    tmp.deleteSync(recursive: true);
  });

  // Schema v2 column walk and production write-path enumeration.
  // Every write API that reaches the store is probed here so no column or
  // payload can carry audio samples, transcript text, or an NUI
  // reference that resolves outside `<app-private>/incidents/`.
  test('schema contains exactly the documented metadata columns', () async {
    final cols = await store.schemaColumns();
    expect(cols.map((c) => c['name']).toList(), [
      'id',
      'ts',
      'difficulty_flag',
      'env_label',
      'freq_summary',
      'source',
      'incident_ref',
      'gate_reason',
      'env_source',
      'rms_dbfs',
      'mic',
    ], reason: 'schema drift — update the privacy delta spec first');
    for (final col in cols) {
      expect(col['type'], isNot('BLOB'),
          reason: 'no schema column may be able to carry PCM bytes');
    }
  });

  // `gate_reason` records WHICH gate
  // stopped a cycle, never any part of what was said or decoded. The typed
  // API takes an enum, so free text has no way in, and a hostile row read
  // back fails loud rather than surfacing whatever the column holds.
  test('gate_reason is a closed enum, never a transcript channel', () async {
    // Write path: only the two enum values can be expressed, and each lands
    // as its documented label.
    for (final reason in GateReason.values) {
      expect(
        AnalysisEvent(
          tsMillis: 1,
          difficulty: false,
          freqSummaryDb: List<double>.filled(8, 0.0),
          gateReason: reason,
        ).toRow()['gate_reason'],
        anyOf('transcript_unreliable', 'speech_gated'),
      );
    }

    // Read path: a row whose gate_reason holds free text (a transcript
    // probe) must throw, not be coerced or passed through.
    expect(
        () => AnalysisEvent.fromRow({
              'ts': 1,
              'difficulty_flag': 0,
              'env_label': 'sonstige',
              'freq_summary': '[1,2,3,4,5,6,7,8]',
              'source': 'detector',
              'gate_reason': 'das hat er wörtlich gesagt', // transcript probe
            }),
        throwsStateError);

    // And through the real store: an enum-written row reads back as the enum.
    await store.addEvent(AnalysisEvent(
      tsMillis: 42,
      difficulty: false,
      freqSummaryDb: List<double>.filled(8, 0.0),
      gateReason: GateReason.transcriptUnreliable,
    ));
    expect((await store.events()).single.gateReason,
        GateReason.transcriptUnreliable);
  });

  test('incident_ref rejects a path escape, absolute path, or nested segment',
      () {
    for (final bad in ['../escape', '/abs/path', 'a/b']) {
      expect(
          () => AnalysisEvent(
                tsMillis: 1,
                difficulty: false,
                freqSummaryDb: List<double>.filled(8, 0.0),
                nuiRef: bad,
              ),
          throwsArgumentError,
          reason: 'NUIRef=$bad must resolve only inside incidents/');
    }
  });

  test('env_label is legacy: no write API carries it, a read drops it', () {
    // The store writes the constant
    // `sonstige` into the NOT NULL column, so no caller can put text there,
    // and a hostile stored value never reaches a reader.
    final row = AnalysisEvent(
      tsMillis: 1,
      difficulty: false,
      freqSummaryDb: List<double>.filled(8, 0),
    ).toRow();
    expect(row.keys, isNot(contains('env_label')));
    expect(row.keys, isNot(contains('env_source')));
    final read = AnalysisEvent.fromRow({
      'ts': 1,
      'difficulty_flag': 0,
      'env_label': 'das hat er wörtlich gesagt', // transcript probe
      'freq_summary': '[1,2,3,4,5,6,7,8]',
      'source': 'detector',
    });
    expect(read.toRow().values,
        isNot(contains('das hat er wörtlich gesagt')));
  });

  test('write path rejects non-8-vector freq_summary (PCM probe)', () {
    // A PCM buffer smuggled as a huge numeric array must not pass the
    // model-boundary validation.
    expect(
        () => AnalysisEvent(
              tsMillis: 1,
              difficulty: false,
              freqSummaryDb: List<double>.filled(16000, 0.1),
            ),
        throwsArgumentError);
  });

  test(
      'addEvent rejects an out-of-tree incident_ref through the production '
      'write path', () async {
    for (final bad in ['../escape', '/abs/path', 'a/b', 'a\\b', '..']) {
      // AnalysisEvent's constructor is the write-path boundary the store's
      // addEvent flows through; a hostile ref never reaches an INSERT.
      expect(
          () => store.addEvent(AnalysisEvent(
                tsMillis: 1,
                difficulty: true,
                freqSummaryDb: List<double>.filled(8, 0.0),
                nuiRef: bad,
              )),
          throwsArgumentError,
          reason: 'NUIRef=$bad must never reach a stored row');
    }
    expect(await store.count(), 0, reason: 'no hostile ref was persisted');
  });

  test('a valid bare incident_ref round-trips as a bare directory name',
      () async {
    await store.addEvent(AnalysisEvent(
      tsMillis: 1,
      difficulty: true,
      freqSummaryDb: List<double>.filled(8, 0.0),
      nuiRef: '21000102T030000Z-autodetected',
    ));
    final events = await store.events();
    expect(events.single.nuiRef, '21000102T030000Z-autodetected');
  });

  test('nullNUIRef rejects a hostile bundle name', () async {
    for (final bad in ['../escape', '/abs/path', 'a/b']) {
      await expectLater(store.nullNuiRef(bad), throwsArgumentError,
          reason: 'nullNUIRef($bad) must reject a non-bare name');
    }
  });

  test(
      'reconcileNUIRefs treats hostile names as opaque, non-matching '
      'values — never as paths', () async {
    await store.addEvent(AnalysisEvent(
      tsMillis: 1,
      difficulty: true,
      freqSummaryDb: List<double>.filled(8, 0.0),
      nuiRef: '21000102T030000Z-autodetected',
    ));
    // The live-set entries are bound as SQL parameters, never joined into a
    // path. Since the real ref isn't among these hostile strings, the row is
    // reconciled to null — no throw, no path resolution.
    final nulled =
        await store.reconcileNuiRefs({'../escape', '/abs/path', 'a/b'});
    expect(nulled, 1);
    final events = await store.events();
    expect(events.single.nuiRef, isNull);
  });

  test('source column accepts only the two documented labels (transcript '
      'probe)', () {
    // A transcript smuggled as a source label is rejected at the model
    // boundary — the column can carry only `detector`/`user`.
    expect(() => EventSourceLabel.fromLabel('das hat er wörtlich gesagt'),
        throwsStateError);
    expect(
        () => AnalysisEvent.fromRow({
              'ts': 1,
              'difficulty_flag': 0,
              'env_label': 'sonstige',
              'freq_summary': '[0,0,0,0,0,0,0,0]',
              'source': 'a transcript, not a source', // hostile
            }),
        throwsStateError);
  });

  test(
      'incident_ref cannot be a PCM-sized data channel — a value that large '
      'must still be a bare name or it is rejected', () {
    // A value the size of a PCM snippet, shaped like a path (a single
    // separator is all it takes), is rejected: incident_ref is a bare
    // directory name, never a payload.
    final pcmSizedPath = '${'x' * 16000}/audio.pcm';
    expect(
        () => AnalysisEvent(
              tsMillis: 1,
              difficulty: false,
              freqSummaryDb: List<double>.filled(8, 0.0),
              nuiRef: pcmSizedPath,
            ),
        throwsArgumentError);
  });

  test('store file lives under the app-provided path only', () async {
    // The store never chooses its own location; the path is injected by the
    // caller (production wiring passes an app-private directory). Assert the
    // DB file exists exactly at the injected path and nowhere else in tmp.
    await store.addEvent(AnalysisEvent(
      tsMillis: 1,
      difficulty: false,
      freqSummaryDb: List<double>.filled(8, 0.0),
    ));
    final files = tmp
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.path)
        .where((p) => !p.contains('-journal') && !p.contains('-wal'))
        .toList();
    expect(files, ['${tmp.path}/analysis.db']);
  });
}
