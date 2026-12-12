/// Pins persisted spellings that retain the legacy "incident" name.
///
/// The rename moved identifiers and prose only. Every token below reaches
/// disk on a user's device: the bundle tree holding stored recordings,
/// the analysis-store column those bundles are referenced by, and the
/// settings keys carrying the persistence flag and the retention cap.
/// Renaming any of them would not fail a compile or another test - it would
/// silently orphan stored bundles or reset stored settings to defaults on the
/// next load. This test is the tripwire, so a later well-meaning cleanup has
/// to make that a deliberate, migrated decision.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Host-VM sqlite backend, same pattern as analysis_store_test.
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

class _StubEncoder implements SnippetEncoder {
  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final path = '$outPathWithoutExtension.m4a';
    await File(path).writeAsString('marker');
    return EncodeResult(path: path, format: EncodeResult.formatAac);
  }
}

SpanRead _span() => SpanRead(
      samples: List<int>.generate(10, (i) => i),
      sampleRateHz: 16000,
      requestedOffset: Duration.zero,
      requestedLength: const Duration(seconds: 120),
      coveredOffset: Duration.zero,
      coveredLength: const Duration(seconds: 40),
      clamped: true,
    );

void main() {
  late Directory tmp;

  setUp(() => tmp = Directory.systemTemp.createTempSync('frozen_tokens_test'));
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  group('frozen on-disk tokens', () {
    test('bundle tree is still incidents/<stamp>-<trigger>', () async {
      final writer = NuiWriter(
        supportDirResolver: () async => tmp,
        encoder: _StubEncoder(),
      );

      final auto = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      final manual = await writer.capture(
        trigger: NuiTrigger.manualflag,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 31, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      expect(NuiWriter.nuisDirName, 'incidents',
          reason: 'stored bundles live under this exact name');
      expect(Directory('${tmp.path}/incidents').existsSync(), isTrue);
      expect(auto.bundleName, endsWith('-autodetected'));
      expect(manual.bundleName, endsWith('-manualflag'));
      expect(auto.bundleDirPath, startsWith('${tmp.path}/incidents/'));
    });

    test('snapshot.json keys keep their spelling', () async {
      final writer = NuiWriter(
        supportDirResolver: () async => tmp,
        encoder: _StubEncoder(),
      );

      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [
          [1, 2, 3, 4, 5, 6, 7, 8]
        ],
        markedStart: DateTime.utc(2100, 1, 2, 6, 30, 15),
        markedEnd: DateTime.utc(2100, 1, 2, 6, 30, 45),
      );

      final snapshot = jsonDecode(
        await File('${result.bundleDirPath}/snapshot.json').readAsString(),
      ) as Map<String, Object?>;

      expect(
        snapshot.keys,
        containsAll(<String>[
          'schema_version',
          'trigger',
          'point_of_time',
          'difficulty',
          'audio_format',
          'span',
          'marked_window',
        ]),
        reason: 'NuiReader parses these by name out of bundles already on '
            'the device',
      );
      expect(snapshot['trigger'], 'autodetected');
    });

    test('analysis store still has the incident_ref column', () async {
      final store = AnalysisStore(
        backend: _FfiBackend(),
        keyProvider: () async => 'test-key',
        path: '${tmp.path}/analysis.db',
      );
      await store.open();
      addTearDown(store.close);

      await store.addEvent(AnalysisEvent(
        tsMillis: DateTime.utc(2100, 1, 2, 6, 30, 45).millisecondsSinceEpoch,
        difficulty: true,
        freqSummaryDb: List<double>.filled(8, 0),
        nuiRef: '21000102T063045Z-autodetected',
      ));

      final columns =
          (await store.schemaColumns()).map((c) => c['name']).toList();
      expect(columns, contains('incident_ref'),
          reason: 'the column name is the link to bundles already stored on '
              'the device');
      expect((await store.events()).single.nuiRef,
          '21000102T063045Z-autodetected');
    });

    test('settings.json keys keep their spelling in both directions', () {
      const settings = AppSettings(
        nuiPersistenceEnabled: false,
        nuiRetentionMaxBundles: 200,
      );

      final json = settings.toJson();
      expect(json['incidentPersistenceEnabled'], isFalse);
      expect(json['incidentRetentionMaxBundles'], 200);

      final restored = AppSettings.fromJson(const <String, Object?>{
        'incidentPersistenceEnabled': false,
        'incidentRetentionMaxBundles': 200,
      });
      expect(restored.nuiPersistenceEnabled, isFalse);
      expect(restored.nuiRetentionMaxBundles, 200,
          reason: 'a stored settings.json written before the rename must '
              'still load the operator\'s retention cap');
    });
  });
}
