import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_sqlcipher/sqflite.dart' as sqlcipher;
import 'package:sqflite_common/sqlite_api.dart';

import '../analysis/noise_level.dart';

/// Who produced an event's difficulty label. A detector write
/// must never overwrite a `user` label — see [AnalysisStore.updateDifficulty].
enum EventSource { detector, user }

extension EventSourceLabel on EventSource {
  /// Persistence label — matches the `source` column's TEXT values exactly.
  String get label => switch (this) {
        EventSource.detector => 'detector',
        EventSource.user => 'user',
      };

  static EventSource fromLabel(String label) => switch (label) {
        'detector' => EventSource.detector,
        'user' => EventSource.user,
        _ => throw StateError('unknown event source: $label'),
      };
}

/// Which gate stopped a cycle before any classifier ran. Orthogonal to
/// [EventSource], which
/// answers who WROTE the difficulty label: a gated cycle is still a `detector`
/// write. Absent (null on the event, NULL in the column) means a classifier
/// judged the cycle.
enum GateReason { transcriptUnreliable, speechGated }

extension GateReasonLabel on GateReason {
  /// Persistence label, matching the `gate_reason` column's TEXT values, and
  /// deliberately the same strings the dispatcher puts on a `Classification`
  /// (`sourceUnreliableTranscript` / `sourceSpeechGated`). One
  /// vocabulary for the same fact in the live path and the stored path.
  String get label => switch (this) {
        GateReason.transcriptUnreliable => 'transcript_unreliable',
        GateReason.speechGated => 'speech_gated',
      };

  /// Null in, null out (an ungated, classified cycle). Any other unknown
  /// value throws rather than being coerced: the column is a closed enum, and
  /// a stray string in it is a privacy question, not a rounding error.
  static GateReason? fromLabel(String? label) => switch (label) {
        null => null,
        'transcript_unreliable' => GateReason.transcriptUnreliable,
        'speech_gated' => GateReason.speechGated,
        _ => throw StateError('unknown gate reason: $label'),
      };
}

/// Validates a bare directory name for use as an `incident_ref`/bundle name
/// (privacy-invariants spec: "NUI references resolve only inside the
/// NUI tree"): non-empty, no path separators, no `..` segment, not
/// absolute. Shared by [AnalysisEvent]'s constructor and
/// [AnalysisStore.nullNuiRef].
void _requireBareName(String name, String field) {
  final looksAbsolute = name.startsWith('/') || name.startsWith('\\');
  if (name.isEmpty ||
      name.contains('/') ||
      name.contains('\\') ||
      name.contains('..') ||
      looksAbsolute) {
    throw ArgumentError('$field must be a bare directory name (non-empty, '
        'no path separators, no "..", not absolute) — got: $name');
  }
}

/// One persisted analysis event — derived metadata ONLY (privacy delta of
/// add-analysis-and-learning): no PCM, no audio paths, no transcript text.
class AnalysisEvent {
  /// Row primary key. Null for events not yet persisted (the [addEvent]
  /// path); populated by [fromRow] so callers can target
  /// [AnalysisStore.updateDifficulty] for a specific row.
  final int? id;
  final int tsMillis;
  final bool difficulty;
  final List<double> freqSummaryDb;
  final EventSource source;

  /// Bare bundle-directory name this event's NUI bundle is stored
  /// under, or null when no bundle was persisted. Validated as
  /// a bare name — never an arbitrary filesystem path.
  final String? nuiRef;

  /// Which gate stopped this cycle before any classifier ran, or null when a
  /// classifier judged it.
  /// A closed enum, so no free text can reach the column.
  final GateReason? gateReason;

  /// RMS level of the analysed window in dBFS, one decimal, or null when
  /// none was measured (rows that predate v4, flags with no cycle yet).
  final double? rmsDbfs;

  /// Label of the microphone the cycle was recorded with, for example
  /// "Bluetooth headset (Name)"; null for rows that predate v5.
  final String? mic;

  AnalysisEvent({
    this.id,
    required this.tsMillis,
    required this.difficulty,
    required List<double> freqSummaryDb,
    this.source = EventSource.detector,
    this.nuiRef,
    this.gateReason,
    double? rmsDbfs,
    this.mic,
  })  : rmsDbfs = rmsDbfs == null || !rmsDbfs.isFinite
            ? null
            : (rmsDbfs * 10).roundToDouble() / 10,
        freqSummaryDb = List.unmodifiable(
            freqSummaryDb.map((v) => (v * 10).roundToDouble() / 10)) {
    if (this.freqSummaryDb.length != 8 ||
        this.freqSummaryDb.any((v) => !v.isFinite)) {
      throw ArgumentError(
          'freq_summary must be 8 finite dB values, got $freqSummaryDb');
    }
    final ref = nuiRef;
    if (ref != null) _requireBareName(ref, 'NUIRef');
  }

  /// The level every grouping uses (Overview, recommendations, the
  /// difficulty model); an event without [rmsDbfs] counts as moderate.
  NoiseLevel get noiseLevel => noiseLevelOf(rmsDbfs) ?? NoiseLevel.moderate;

  /// Every column a reader uses; also the History export. The legacy
  /// `env_label` / `env_source` columns are never read, see
  /// [AnalysisStore.addEvent].
  Map<String, Object?> toRow() => {
        'ts': tsMillis,
        'difficulty_flag': difficulty ? 1 : 0,
        'freq_summary': jsonEncode(freqSummaryDb),
        'source': source.label,
        'incident_ref': nuiRef,
        'gate_reason': gateReason?.label,
        'rms_dbfs': rmsDbfs,
        'mic': mic,
      };

  static AnalysisEvent fromRow(Map<String, Object?> row) => AnalysisEvent(
        id: row['id'] as int?,
        tsMillis: row['ts'] as int,
        difficulty: (row['difficulty_flag'] as int) != 0,
        freqSummaryDb: (jsonDecode(row['freq_summary'] as String) as List)
            .map((v) => (v as num).toDouble())
            .toList(),
        source: EventSourceLabel.fromLabel(row['source'] as String),
        nuiRef: row['incident_ref'] as String?,
        gateReason: GateReasonLabel.fromLabel(row['gate_reason'] as String?),
        rmsDbfs: (row['rms_dbfs'] as num?)?.toDouble(),
        mic: row['mic'] as String?,
      );
}

/// Opens the store's database. Production uses [SqlCipherBackend]; host-VM
/// tests inject an FFI backend (plain sqlite3 — the encryption assertion is
/// an emulator integration test).
abstract class StoreBackend {
  Future<Database> open(
    String path, {
    required String password,
    required int version,
    required FutureOr<void> Function(Database, int) onCreate,
    required FutureOr<void> Function(Database, int, int) onUpgrade,
  });
}

class SqlCipherBackend implements StoreBackend {
  @override
  Future<Database> open(
    String path, {
    required String password,
    required int version,
    required FutureOr<void> Function(Database, int) onCreate,
    required FutureOr<void> Function(Database, int, int) onUpgrade,
  }) =>
      sqlcipher.openDatabase(
        path,
        password: password,
        version: version,
        onCreate: onCreate,
        onUpgrade: onUpgrade,
      );
}

/// Provides the store's encryption key: generated once from the platform
/// CSPRNG, then held in platform secure storage (Android Keystore-backed) —
/// never in the DB file, never in code, never off-device.
class SecureKeyProvider {
  static const _keyName = 'analysis_store_key_v1';
  final FlutterSecureStorage _storage;
  const SecureKeyProvider([this._storage = const FlutterSecureStorage()]);

  Future<String> obtain() async {
    final existing = await _storage.read(key: _keyName);
    if (existing != null && existing.isNotEmpty) return existing;
    final rng = math.Random.secure();
    final key =
        base64UrlEncode(List<int>.generate(32, (_) => rng.nextInt(256)));
    await _storage.write(key: _keyName, value: key);
    return key;
  }
}

/// Schema version 5: events + SQLite user_version (via the sqflite
/// version/onCreate/onUpgrade mechanism). v2 added `source` (writer
/// attribution: `detector`/`user`) and `incident_ref` (bare bundle-directory
/// name) to the v1 shape; v3 adds `gate_reason`, the closed enum naming which gate
/// stopped a cycle before any classifier ran; v4 adds `env_source` and
/// `rms_dbfs`. `env_label` and `env_source` are legacy: kept for old rows,
/// never read. v5 adds `mic`.
const int analysisStoreSchemaVersion = 5;

/// One forward migration step, keyed by the version it upgrades FROM.
/// Every step is `ALTER TABLE ADD COLUMN` only: SQLite adds the
/// column in place, existing rows read the column default, and no row is
/// dropped, copied or rewritten. That property is what makes an upgrade safe
/// against a device holding months of operator history.
const Map<int, List<String>> _migrationSteps = {
  1: [
    "ALTER TABLE events ADD COLUMN source TEXT NOT NULL DEFAULT 'detector'",
    'ALTER TABLE events ADD COLUMN incident_ref TEXT NULL',
  ],
  2: [
    'ALTER TABLE events ADD COLUMN gate_reason TEXT NULL',
  ],
  3: [
    "ALTER TABLE events ADD COLUMN env_source TEXT NOT NULL DEFAULT 'auto'",
    'ALTER TABLE events ADD COLUMN rms_dbfs REAL NULL',
  ],
  4: [
    'ALTER TABLE events ADD COLUMN mic TEXT NULL',
  ],
};

class AnalysisStore {
  final StoreBackend _backend;
  final Future<String> Function() _keyProvider;
  final String _path;
  Database? _db;

  /// [schemaVersion] is overridable for migration tests only.
  AnalysisStore({
    required StoreBackend backend,
    required Future<String> Function() keyProvider,
    required String path,
    int schemaVersion = analysisStoreSchemaVersion,
  })  : _backend = backend,
        _keyProvider = keyProvider,
        _path = path,
        _schemaVersion = schemaVersion;

  final int _schemaVersion;

  Future<void> open() async {
    if (_db != null) return;
    _db = await _backend.open(
      _path,
      password: await _keyProvider(),
      version: _schemaVersion,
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
            rms_dbfs REAL NULL,
            mic TEXT NULL
          )
        ''');
      },
      onUpgrade: (db, from, to) async {
        // Stepwise forward migration: one step per version, run
        // in order, so a device at any supported earlier version reaches the
        // current one without a version-pair branch of its own. Existing rows
        // read the new columns' defaults; nothing is dropped or rewritten.
        for (var v = from; v < to; v++) {
          final step = _migrationSteps[v];
          // A jump with no defined step fails loud rather than opening a
          // store whose contents cannot be trusted.
          if (step == null) {
            throw StateError('no migration path from schema $v to ${v + 1} '
                '(upgrading $from to $to)');
          }
          for (final statement in step) {
            await db.execute(statement);
          }
        }
      },
    );
  }

  Database get _open_ {
    final db = _db;
    if (db == null) throw StateError('AnalysisStore not open');
    return db;
  }

  Future<void> addEvent(AnalysisEvent event) async {
    // `env_label` is NOT NULL without a default: new rows carry the constant
    // legacy value, `env_source` its column default.
    await _open_.insert('events', {...event.toRow(), 'env_label': 'sonstige'});
  }

  Future<List<AnalysisEvent>> events({int? limit}) async {
    final rows = await _open_.query('events', orderBy: 'ts ASC', limit: limit);
    return rows.map(AnalysisEvent.fromRow).toList();
  }

  /// Events at or after [tsMillis], oldest first: one recording's cycles
  /// for the Record tab's status, without a
  /// full-table load.
  Future<List<AnalysisEvent>> eventsSince(int tsMillis) async {
    final rows = await _open_.query('events',
        where: 'ts >= ?', whereArgs: [tsMillis], orderBy: 'ts ASC');
    return rows.map(AnalysisEvent.fromRow).toList();
  }

  Future<int> count() async {
    final rows = await _open_.rawQuery('SELECT COUNT(*) AS n FROM events');
    return (rows.single['n'] as int?) ?? 0;
  }

  /// Count of events attributed to [source] — a COUNT query, never a
  /// full-table load (the Learning card's user-labelled tally).
  Future<int> countBySource(EventSource source) async {
    final rows = await _open_.rawQuery(
        'SELECT COUNT(*) AS n FROM events WHERE source = ?', [source.label]);
    return (rows.single['n'] as int?) ?? 0;
  }

  /// Count of events the given gate stopped before any classifier ran. A
  /// COUNT query, never a full-table load (the Learning card's gated tally).
  Future<int> countByGateReason(GateReason reason) async {
    final rows = await _open_.rawQuery(
        'SELECT COUNT(*) AS n FROM events WHERE gate_reason = ?',
        [reason.label]);
    return (rows.single['n'] as int?) ?? 0;
  }

  /// Updates event [id]'s difficulty label, attributing the write to
  /// [writerSource]. Refuses (returns `false`, no-op) when the stored row's
  /// source is already `user` and [writerSource] is `detector` — a
  /// `user`-sourced label SHALL never be overwritten by a detector write.
  /// Returns `true` iff the row was updated.
  Future<bool> updateDifficulty(
    int id,
    bool difficulty, {
    required EventSource writerSource,
  }) async {
    final rows = await _open_
        .query('events', columns: ['source'], where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return false;
    final storedSource =
        EventSourceLabel.fromLabel(rows.single['source'] as String);
    if (storedSource == EventSource.user &&
        writerSource == EventSource.detector) {
      return false;
    }
    final n = await _open_.update(
      'events',
      {'difficulty_flag': difficulty ? 1 : 0, 'source': writerSource.label},
      where: 'id = ?',
      whereArgs: [id],
    );
    return n > 0;
  }

  /// Marks the detector event of a cycle as an NUI found after the session:
  /// every `detector` row
  /// with no bundle whose timestamp lies in [fromMillis]..[toMillis] gets
  /// `difficulty_flag` 1 and `incident_ref` [bundleName]. Returns the rows
  /// changed; zero means the cycle has no event row and the caller adds one.
  /// A `user` row is never touched.
  Future<int> attachNuiToCycle(
      int fromMillis, int toMillis, String bundleName) async {
    _requireBareName(bundleName, 'bundleName');
    return _open_.update(
      'events',
      {'difficulty_flag': 1, 'incident_ref': bundleName},
      where: "ts >= ? AND ts <= ? AND incident_ref IS NULL AND "
          "source = 'detector'",
      whereArgs: [fromMillis, toMillis],
    );
  }

  /// Nulls every event's `incident_ref` equal to [bundleName] — called when
  /// a bundle is deleted or pruned so no row keeps pointing at a
  /// bundle that no longer exists on disk. Returns the number of rows
  /// affected.
  Future<int> nullNuiRef(String bundleName) async {
    _requireBareName(bundleName, 'bundleName');
    return _open_.update(
      'events',
      {'incident_ref': null},
      where: 'incident_ref = ?',
      whereArgs: [bundleName],
    );
  }

  /// Reconciliation sweep: nulls every non-null
  /// `incident_ref` not present in [liveBundleNames] — covers crash-order
  /// safety where a bundle was deleted from disk but its ref survived the
  /// crash in the store. An empty [liveBundleNames] nulls every ref.
  /// Returns the count nulled; idempotent (a second run returns 0).
  Future<int> reconcileNuiRefs(Set<String> liveBundleNames) async {
    if (liveBundleNames.isEmpty) {
      return _open_.update('events', {'incident_ref': null},
          where: 'incident_ref IS NOT NULL');
    }
    final placeholders = List.filled(liveBundleNames.length, '?').join(',');
    return _open_.update(
      'events',
      {'incident_ref': null},
      where: 'incident_ref IS NOT NULL AND incident_ref NOT IN ($placeholders)',
      whereArgs: liveBundleNames.toList(),
    );
  }

  Future<void> wipe() async {
    await _open_.delete('events');
  }

  Future<List<Map<String, Object?>>> schemaColumns() =>
      _open_.rawQuery('PRAGMA table_info(events)');

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }
}
