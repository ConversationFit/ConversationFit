import 'dart:async';
import 'dart:io';

import 'package:conversationfit/debug/demo_seed.dart';
import 'package:conversationfit/features/analysis/noise_level.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
          version: version, onCreate: onCreate, onUpgrade: onUpgrade),
    );
  }
}

void main() {
  // maybeSeedDemoData's NUI path goes through the real
  // AacMethodChannelEncoder for bundle A, which touches a MethodChannel —
  // needs the binding initialized (same convention as detection_engine_test
  // /synthetic_pipeline.dart). No mock handler is registered, so it falls
  // back to WAV, same as the widget-test harness in nuis_screen_test.
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AnalysisStore store;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('demo_seed_test');
    store = AnalysisStore(
      backend: _FfiBackend(),
      keyProvider: () async => 'demo-seed-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
  });

  tearDown(() async {
    await store.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  File marker() => File('${tmp.path}/seed_demo_marker');

  Future<void> seed() => maybeSeedDemoData(
        supportDirResolver: () async => tmp,
        store: store,
      );

  test('no-op when the marker is absent', () async {
    await seed();

    expect(await store.count(), 0);
    expect(Directory('${tmp.path}/incidents').existsSync(), isFalse);
  });

  test('seeds two NUI bundles (autodetected + manualflag) with their '
      'ref\'d event rows', () async {
    marker().createSync();

    await seed();

    final writer = NuiWriter(supportDirResolver: () async => tmp);
    final names = await writer.listBundleNames();
    expect(names, hasLength(2));
    final autodetected =
        names.singleWhere((n) => n.endsWith('-autodetected'));
    final manualflag = names.singleWhere((n) => n.endsWith('-manualflag'));

    final reader = NuiReader(supportDirResolver: () async => tmp);

    final detailA = await reader.readNui(autodetected);
    expect(detailA.snapshot['rms_dbfs'], -21.5);
    expect(File(detailA.audioPath).existsSync(), isTrue);
    // The demo set exists to exercise the review surfaces, so it has to
    // carry the marker: bundle A's window is the last 1.2 s of its 3 s span
    // (an auto-detection's suffix shape), over a full transcript whose
    // `[m:ss–m:ss]` lines the marker can actually match.
    expect(
      detailA.markedWindow,
      const MarkedWindow(
        start: Duration(milliseconds: 1800),
        end: Duration(seconds: 3),
      ),
    );
    expect(detailA.transcriptIsProvisional, isFalse);
    expect(detailA.transcriptText, contains('[0:02–0:03]'));

    // Bundle B is forced through the WAV fallback regardless of the
    // (unmocked, hence already-falling-back) platform channel.
    final detailB = await reader.readNui(manualflag);
    expect(detailB.snapshot['rms_dbfs'], -37.0);
    expect(detailB.audioFormat, EncodeResult.formatWav);
    expect(detailB.audioPath, endsWith('/audio.wav'));
    expect(File(detailB.audioPath).existsSync(), isTrue);
    // Bundle B is the manual-flag shape: a point mark at the audio's end.
    expect(detailB.markedWindow!.isPoint, isTrue);
    expect(detailB.markedWindow!.start, const Duration(seconds: 3));

    final events = await store.events();
    final refs =
        events.map((e) => e.nuiRef).whereType<String>().toSet();
    expect(refs, {autodetected, manualflag});

    final eventA = events.singleWhere((e) => e.nuiRef == autodetected);
    expect(eventA.source, EventSource.detector);
    expect(eventA.noiseLevel, NoiseLevel.loud);
    expect(eventA.difficulty, isTrue);

    final eventB = events.singleWhere((e) => e.nuiRef == manualflag);
    expect(eventB.source, EventSource.user);
    expect(eventB.noiseLevel, NoiseLevel.moderate);
    expect(eventB.difficulty, isTrue);

    // The marker is consumed same as the pre-existing event-only seed.
    expect(marker().existsSync(), isFalse);
  });

  test('re-running with the marker re-touched does not duplicate bundles',
      () async {
    marker().createSync();
    await seed();

    final writer = NuiWriter(supportDirResolver: () async => tmp);
    final firstNames = await writer.listBundleNames();
    expect(firstNames, hasLength(2));

    marker().createSync(); // host re-touches the marker on a later launch
    await seed();

    final secondNames = await writer.listBundleNames();
    expect(secondNames, firstNames,
        reason: 'a bundle already on disk must not be recreated');
  });
}
