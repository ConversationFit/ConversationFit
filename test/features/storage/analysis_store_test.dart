import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/analysis/noise_level.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';

/// Host-VM backend: plain sqlite3 via FFI. Logic-equivalent to the
/// SQLCipher backend; the encryption assertion itself runs as an emulator
/// integration test (integration_test/analysis_store_cipher_test.dart).
class FfiBackend implements StoreBackend {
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

  AnalysisEvent event({
    int ts = 1000,
    bool difficulty = true,
    String? nuiRef,
    GateReason? gateReason,
  }) =>
      AnalysisEvent(
        tsMillis: ts,
        difficulty: difficulty,
        freqSummaryDb: [12.34, 8.0, 5.55, 3.2, 9.9, 11.1, 4.4, 2.2],
        nuiRef: nuiRef,
        gateReason: gateReason,
      );

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('analysis_store_test');
    store = AnalysisStore(
      backend: FfiBackend(),
      keyProvider: () async => 'test-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
  });

  tearDown(() async {
    await store.close();
    tmp.deleteSync(recursive: true);
  });

  test('event write/read round-trip preserves all fields', () async {
    await store.addEvent(event());
    final events = await store.events();
    expect(events, hasLength(1));
    final e = events.single;
    expect(e.tsMillis, 1000);
    expect(e.difficulty, isTrue);
    expect(e.freqSummaryDb, [12.3, 8.0, 5.6, 3.2, 9.9, 11.1, 4.4, 2.2]);
  });

  test('count and wipe', () async {
    for (var i = 0; i < 5; i++) {
      await store.addEvent(event(ts: 1000 + i));
    }
    expect(await store.count(), 5);
    await store.wipe();
    expect(await store.count(), 0);
    // Store stays usable after wipe.
    await store.addEvent(event());
    expect(await store.count(), 1);
  });

  test('schema v5: exactly the documented metadata columns', () async {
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
    ]);
    // No BLOB columns — nothing in the schema can carry PCM.
    expect(cols.map((c) => c['type']).where((t) => t == 'BLOB'), isEmpty);
  });

  // The gate that stopped
  // a cycle is its own column, orthogonal to the writer-attribution `source`.
  test('gate_reason round-trips both values and null', () async {
    await store.addEvent(event(ts: 1000, gateReason: GateReason.speechGated));
    await store.addEvent(
        event(ts: 2000, gateReason: GateReason.transcriptUnreliable));
    await store.addEvent(event(ts: 3000));

    final events = await store.events();
    expect(events.map((e) => e.gateReason).toList(), [
      GateReason.speechGated,
      GateReason.transcriptUnreliable,
      null,
    ]);
    // Writer attribution is untouched by a gate reason.
    expect(events.map((e) => e.source),
        everyElement(EventSource.detector));
  });

  test('gate_reason labels match the classification source strings', () {
    expect(GateReason.speechGated.label, 'speech_gated');
    expect(GateReason.transcriptUnreliable.label, 'transcript_unreliable');
    expect(GateReasonLabel.fromLabel('speech_gated'), GateReason.speechGated);
    expect(GateReasonLabel.fromLabel('transcript_unreliable'),
        GateReason.transcriptUnreliable);
    expect(GateReasonLabel.fromLabel(null), isNull);
  });

  test('an unknown gate_reason label fails loud, never coerced', () {
    expect(() => GateReasonLabel.fromLabel('das hat er gesagt'),
        throwsStateError);
    expect(
        () => AnalysisEvent.fromRow({
              'ts': 1,
              'difficulty_flag': 0,
              'env_label': 'sonstige',
              'freq_summary': '[1,2,3,4,5,6,7,8]',
              'source': 'detector',
              'gate_reason': 'freetext',
            }),
        throwsStateError);
  });

  test('countByGateReason counts each suppression path separately', () async {
    await store.addEvent(event(ts: 1000, gateReason: GateReason.speechGated));
    await store.addEvent(event(ts: 1001, gateReason: GateReason.speechGated));
    await store.addEvent(
        event(ts: 2000, gateReason: GateReason.transcriptUnreliable));
    await store.addEvent(event(ts: 3000));

    expect(await store.countByGateReason(GateReason.speechGated), 2);
    expect(await store.countByGateReason(GateReason.transcriptUnreliable), 1);
    expect(await store.count(), 4);
  });

  test('freq_summary shape is validated at the model boundary', () {
    expect(
        () => AnalysisEvent(
              tsMillis: 1,
              difficulty: false,
              freqSummaryDb: [1.0, 2.0],
            ),
        throwsArgumentError);
    expect(
        () => AnalysisEvent(
              tsMillis: 1,
              difficulty: false,
              freqSummaryDb: List.filled(8, double.nan),
            ),
        throwsArgumentError);
  });

  test('reopening at the same schema version keeps data', () async {
    await store.addEvent(event());
    await store.close();
    store = AnalysisStore(
      backend: FfiBackend(),
      keyProvider: () async => 'test-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
    expect(await store.count(), 1);
  });

  test('unknown forward migration fails loud, never drops data', () async {
    await store.addEvent(event());
    await store.close();
    // Reopen the same file at a future schema version: onUpgrade has no
    // path yet and must throw rather than silently drop data.
    final future = AnalysisStore(
      backend: FfiBackend(),
      keyProvider: () async => 'test-key',
      path: '${tmp.path}/analysis.db',
      schemaVersion: analysisStoreSchemaVersion + 1,
    );
    await expectLater(future.open(), throwsStateError);
    // Data survives the refused migration.
    store = AnalysisStore(
      backend: FfiBackend(),
      keyProvider: () async => 'test-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
    expect(await store.count(), 1);
  });

  // Installed devices can
  // hold months of history at v2, so this is the migration that matters:
  // the fixture is seeded WITH rows carrying non-default source and
  // incident_ref values, and every one of them has to come out the other
  // side unchanged.
  test('migration v2 -> v3: every existing row survives, gate_reason is NULL',
      () async {
    final migrationPath = '${tmp.path}/migration_v2.db';

    // Fixture: the exact v2 shape, bypassing AnalysisStore's onCreate.
    sqfliteFfiInit();
    final legacy = await databaseFactoryFfi.openDatabase(
      migrationPath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE events(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              ts INTEGER NOT NULL,
              difficulty_flag INTEGER NOT NULL,
              env_label TEXT NOT NULL,
              freq_summary TEXT NOT NULL,
              source TEXT NOT NULL DEFAULT 'detector',
              incident_ref TEXT NULL
            )
          ''');
        },
      ),
    );
    await legacy.insert('events', {
      'ts': 1000,
      'difficulty_flag': 1,
      'env_label': 'Restaurant',
      'freq_summary': jsonEncode([1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0]),
      'source': 'user',
      'incident_ref': '21000102T030000-manual',
    });
    await legacy.insert('events', {
      'ts': 2000,
      'difficulty_flag': 0,
      'env_label': 'Telefon',
      'freq_summary': jsonEncode([8.0, 7.0, 6.0, 5.0, 4.0, 3.0, 2.0, 1.0]),
      'source': 'detector',
      'incident_ref': null,
    });
    await legacy.close();

    final migrated = AnalysisStore(
      backend: FfiBackend(),
      keyProvider: () async => 'test-key',
      path: migrationPath,
    );
    await migrated.open();

    // Row count survives.
    expect(await migrated.count(), 2);

    final events = await migrated.events();
    // Every column value survives, field for field.
    expect(events[0].tsMillis, 1000);
    expect(events[0].difficulty, isTrue);
    expect(events[0].freqSummaryDb, [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0]);
    expect(events[0].source, EventSource.user);
    expect(events[0].nuiRef, '21000102T030000-manual');
    expect(events[1].tsMillis, 2000);
    expect(events[1].difficulty, isFalse);
    expect(events[1].freqSummaryDb, [8.0, 7.0, 6.0, 5.0, 4.0, 3.0, 2.0, 1.0]);
    expect(events[1].source, EventSource.detector);
    expect(events[1].nuiRef, isNull);
    // A pre-v3 row does not know which path its cycle took, and says so.
    expect(events.map((e) => e.gateReason), everyElement(isNull));

    // The migrated schema carries the new column and accepts new writes.
    expect(
      (await migrated.schemaColumns()).map((c) => c['name']),
      contains('gate_reason'),
    );
    await migrated.addEvent(event(ts: 3000, gateReason: GateReason.speechGated));
    expect(await migrated.count(), 3);
    expect(await migrated.countByGateReason(GateReason.speechGated), 1);
    await migrated.close();
  });

  test('migration v1 -> v4: existing rows read detector/NULL, new writes work',
      () async {
    final migrationPath = '${tmp.path}/migration.db';

    // Fixture: build the v1 shape directly (the app no longer creates this
    // shape post-bump), bypassing AnalysisStore's onCreate entirely.
    sqfliteFfiInit();
    final legacy = await databaseFactoryFfi.openDatabase(
      migrationPath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE events(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              ts INTEGER NOT NULL,
              difficulty_flag INTEGER NOT NULL,
              env_label TEXT NOT NULL,
              freq_summary TEXT NOT NULL
            )
          ''');
        },
      ),
    );
    await legacy.insert('events', {
      'ts': 1000,
      'difficulty_flag': 1,
      'env_label': 'Restaurant',
      'freq_summary': jsonEncode([1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0]),
    });
    await legacy.close();

    // Reopen through the real store at the current schema version. sqflite
    // invokes the real onUpgrade against the file's stored user_version, and
    // the stepwise loop runs v1 to v2 to v3 to v4 in order.
    final migrated = AnalysisStore(
      backend: FfiBackend(),
      keyProvider: () async => 'test-key',
      path: migrationPath,
    );
    await migrated.open();
    final events = await migrated.events();
    expect(events, hasLength(1));
    expect(events.single.source, EventSource.detector);
    expect(events.single.nuiRef, isNull);
    expect(events.single.gateReason, isNull);
    expect(events.single.rmsDbfs, isNull);

    // The migrated schema accepts new writes.
    await migrated.addEvent(event(ts: 2000));
    expect(await migrated.count(), 2);
    await migrated.close();
  });

  // Classifier labels are kept as stored and marked `auto`. Readers no longer
  // return them; they stay on disk.
  test('migration v3 -> v4: rows survive unchanged, marked auto, no level',
      () async {
    final migrationPath = '${tmp.path}/migration_v3.db';
    sqfliteFfiInit();
    final legacy = await databaseFactoryFfi.openDatabase(
      migrationPath,
      options: OpenDatabaseOptions(
        version: 3,
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE events(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              ts INTEGER NOT NULL,
              difficulty_flag INTEGER NOT NULL,
              env_label TEXT NOT NULL,
              freq_summary TEXT NOT NULL,
              source TEXT NOT NULL DEFAULT 'detector',
              incident_ref TEXT NULL,
              gate_reason TEXT NULL
            )
          ''');
        },
      ),
    );
    await legacy.insert('events', {
      'ts': 1000,
      'difficulty_flag': 1,
      'env_label': 'Restaurant',
      'freq_summary': jsonEncode([1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0]),
      'source': 'user',
      'incident_ref': '21000102T030000-manual',
      'gate_reason': 'speech_gated',
    });
    await legacy.close();

    final migrated = AnalysisStore(
      backend: FfiBackend(),
      keyProvider: () async => 'test-key',
      path: migrationPath,
    );
    await migrated.open();
    final old = (await migrated.events()).single;
    expect(old.tsMillis, 1000);
    expect(old.difficulty, isTrue);
    expect(old.freqSummaryDb, [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0]);
    expect(old.source, EventSource.user);
    expect(old.nuiRef, '21000102T030000-manual');
    expect(old.gateReason, GateReason.speechGated);
    expect(old.rmsDbfs, isNull);
    expect(old.noiseLevel, NoiseLevel.moderate);

    await migrated.addEvent(event(ts: 2000));
    await migrated.close();

    // The legacy columns: the old row keeps its values, a new row writes
    // the constant label and the column default.
    final raw = await databaseFactoryFfi.openDatabase(migrationPath);
    final rows = await raw.query('events',
        columns: ['env_label', 'env_source'], orderBy: 'ts ASC');
    expect(rows, [
      {'env_label': 'Restaurant', 'env_source': 'auto'},
      {'env_label': 'sonstige', 'env_source': 'auto'},
    ]);
    await raw.close();
  });

  // The microphone label per cycle.
  test('migration v4 -> v5: rows survive unchanged with no mic, mic writes',
      () async {
    final migrationPath = '${tmp.path}/migration_v4.db';
    sqfliteFfiInit();
    final legacy = await databaseFactoryFfi.openDatabase(
      migrationPath,
      options: OpenDatabaseOptions(
        version: 4,
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE events(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              ts INTEGER NOT NULL,
              difficulty_flag INTEGER NOT NULL,
              env_label TEXT NOT NULL,
              freq_summary TEXT NOT NULL,
              source TEXT NOT NULL DEFAULT 'detector',
              incident_ref TEXT NULL,
              gate_reason TEXT NULL,
              env_source TEXT NOT NULL DEFAULT 'auto',
              rms_dbfs REAL NULL
            )
          ''');
        },
      ),
    );
    await legacy.insert('events', {
      'ts': 1000,
      'difficulty_flag': 0,
      'env_label': 'sonstige',
      'freq_summary': jsonEncode([1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0]),
      'gate_reason': 'speech_gated',
      'rms_dbfs': -42.5,
    });
    await legacy.close();

    final migrated = AnalysisStore(
      backend: FfiBackend(),
      keyProvider: () async => 'test-key',
      path: migrationPath,
    );
    await migrated.open();
    final old = (await migrated.events()).single;
    expect(old.tsMillis, 1000);
    expect(old.gateReason, GateReason.speechGated);
    expect(old.rmsDbfs, -42.5);
    expect(old.mic, isNull);

    await migrated.addEvent(AnalysisEvent(
      tsMillis: 2000,
      difficulty: false,
      freqSummaryDb: List<double>.filled(8, 1),
      mic: 'Bluetooth headset (Jabra)',
    ));
    final all = await migrated.events();
    expect(all.last.mic, 'Bluetooth headset (Jabra)');
    await migrated.close();
  });

  test('rms_dbfs round-trips, rounds to one decimal, and sets the level',
      () async {
    await store.addEvent(AnalysisEvent(
      tsMillis: 1,
      difficulty: false,
      freqSummaryDb: List.filled(8, 0.0),
      rmsDbfs: -31.26,
    ));
    await store.addEvent(AnalysisEvent(
      tsMillis: 2,
      difficulty: false,
      freqSummaryDb: List.filled(8, 0.0),
    ));
    final events = await store.events();
    expect(events[0].rmsDbfs, -31.3);
    expect(events[0].noiseLevel, NoiseLevel.moderate);
    expect(events[1].rmsDbfs, isNull);
    expect(events[1].noiseLevel, NoiseLevel.moderate);
    expect(events.map((e) => e.toRow().keys),
        everyElement(isNot(anyOf(contains('env_label'),
            contains('env_source')))));
  });

  test('incident_ref must be a bare directory name', () {
    for (final bad in ['../escape', '/abs/path', 'a/b', r'a\b', '']) {
      expect(
        () => AnalysisEvent(
          tsMillis: 1,
          difficulty: false,
          freqSummaryDb: List.filled(8, 0.0),
          nuiRef: bad,
        ),
        throwsArgumentError,
        reason: 'NUIRef=$bad should be rejected',
      );
    }
    // A well-formed bare name is accepted.
    expect(
        () => AnalysisEvent(
              tsMillis: 1,
              difficulty: false,
              freqSummaryDb: List.filled(8, 0.0),
              nuiRef: '21000102T030000-autodetected',
            ),
        returnsNormally);
  });

  test('updateDifficulty refuses to overwrite a user label with a detector write',
      () async {
    await store.addEvent(event(difficulty: true));
    final id = (await store.events()).single.id!;
    await store.updateDifficulty(id, false, writerSource: EventSource.user);

    final changed =
        await store.updateDifficulty(id, true, writerSource: EventSource.detector);
    expect(changed, isFalse);
    final e = (await store.events()).single;
    expect(e.difficulty, isFalse);
    expect(e.source, EventSource.user);
  });

  test('updateDifficulty applies detector-on-detector and user-on-detector writes',
      () async {
    await store.addEvent(event(difficulty: true));
    final id = (await store.events()).single.id!;

    var changed =
        await store.updateDifficulty(id, false, writerSource: EventSource.detector);
    expect(changed, isTrue);
    expect((await store.events()).single.difficulty, isFalse);

    changed =
        await store.updateDifficulty(id, true, writerSource: EventSource.user);
    expect(changed, isTrue);
    final e = (await store.events()).single;
    expect(e.difficulty, isTrue);
    expect(e.source, EventSource.user);
  });

  test('nullNUIRef nulls only rows matching the given bundle name',
      () async {
    await store.addEvent(event(ts: 1000, nuiRef: 'bundle-a'));
    await store.addEvent(event(ts: 2000, nuiRef: 'bundle-b'));

    final affected = await store.nullNuiRef('bundle-a');
    expect(affected, 1);

    final refs = (await store.events()).map((e) => e.nuiRef).toList();
    expect(refs, containsAll(['bundle-b']));
    expect(refs, isNot(contains('bundle-a')));
  });

  test('nullNUIRef validates the bundle name', () async {
    await expectLater(
        store.nullNuiRef('../escape'), throwsArgumentError);
  });

  test('reconcileNUIRefs nulls refs to vanished bundles, keeps live ones',
      () async {
    await store.addEvent(event(ts: 1000, nuiRef: 'gone'));
    await store.addEvent(event(ts: 2000, nuiRef: 'stays'));

    final nulled = await store.reconcileNuiRefs({'stays'});
    expect(nulled, 1);

    final refs = (await store.events()).map((e) => e.nuiRef).toList();
    expect(refs, containsAll(['stays']));
    expect(refs, isNot(contains('gone')));

    // Idempotent: nothing left to reconcile.
    expect(await store.reconcileNuiRefs({'stays'}), 0);
  });

  test('reconcileNUIRefs with an empty live set nulls every ref',
      () async {
    await store.addEvent(event(ts: 1000, nuiRef: 'bundle-x'));
    final nulled = await store.reconcileNuiRefs({});
    expect(nulled, 1);
    expect((await store.events()).single.nuiRef, isNull);
  });
}
