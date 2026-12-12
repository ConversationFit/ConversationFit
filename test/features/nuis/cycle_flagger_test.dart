import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/analysis/noise_level.dart';
import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/nuis/cycle_flagger.dart';
import 'package:conversationfit/features/nuis/cycle_redetector.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/nuis/transcript_format.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';

/// Writes a distinctive, deterministic payload instead of encoding, so the
/// byte-copy assertion has something to compare that no other file in the
/// tree could coincidentally equal.
class _StubEncoder implements SnippetEncoder {
  final String format;

  _StubEncoder({this.format = EncodeResult.formatAac});

  static List<int> bytesFor(int seed) =>
      List<int>.generate(512, (i) => (i * 7 + seed) % 251);

  int _seed = 1;

  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final path = format == EncodeResult.formatWav
        ? '$outPathWithoutExtension.wav'
        : '$outPathWithoutExtension.m4a';
    await File(path).writeAsBytes(bytesFor(_seed++), flush: true);
    return EncodeResult(path: path, format: format);
  }
}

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
  late Directory tmp;
  late AnalysisStore store;
  late NuiWriter writer;
  late SessionRecorder recorder;
  late CycleFlagger flagger;

  final sessionStart = DateTime.utc(2026, 1, 15, 19, 0, 0);
  final windowStart = DateTime.utc(2026, 1, 15, 19, 0, 30);
  final windowEnd = DateTime.utc(2026, 1, 15, 19, 1, 30);

  Future<Directory> resolver() async => tmp;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('cycle_flagger_test');
    store = AnalysisStore(
      backend: _FfiBackend(),
      keyProvider: () async => 'cycle-flagger-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
    writer = NuiWriter(supportDirResolver: resolver);
    recorder = SessionRecorder(
      supportDirResolver: resolver,
      encoder: _StubEncoder(),
    );
    flagger = CycleFlagger(
      supportDirResolver: resolver,
      writer: writer,
      settingsLoader: () async => const AppSettings(nuiPersistenceEnabled: true),
    );
  });

  tearDown(() async {
    await store.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Directory nuisDir() => Directory('${tmp.path}/${NuiWriter.nuisDirName}');

  /// Records one cycle through the real recorder (which owns the layout)
  /// and reads it back the way the screen does.
  Future<RecordedCycle> recordCycle({
    String outcome = SessionRecorder.outcomeClean,
    String transcript = 'ich habe dich nicht verstanden',
    String? gateReason,
    double? rmsDbfs,
    SessionRecorder? withRecorder,
  }) async {
    final rec = withRecorder ?? recorder;
    await rec.beginSession(sessionStart);
    await rec.recordCycle(
      snippet: AudioSnippet(
        samples: List<int>.filled(1600, 3),
        sampleRateHz: 16000,
        capturedAt: windowEnd,
      ),
      windowStart: windowStart,
      windowEnd: windowEnd,
      outcome: outcome,
      detectedSpeech: const Duration(milliseconds: 4200),
      gateReason: gateReason,
      rawTranscript: transcript,
      rmsDbfs: rmsDbfs,
      difficulty: false,
    );
    await rec.drain();
    final ref = (await rec.indexCycles())[SessionRecorder.stamp(windowEnd)]!;
    return RecordedCycle.read(ref);
  }

  bool nuiDirEmpty() => !nuisDir().existsSync() || nuisDir().listSync().isEmpty;

  Map<String, Object?> snapshotOf(String bundleName) => jsonDecode(
        File('${nuisDir().path}/$bundleName/snapshot.json').readAsStringSync(),
      ) as Map<String, Object?>;

  test('the bundle is named by the point of time the operator reached',
      () async {
    final cycle = await recordCycle();

    final result = await flagger.flag(
      cycle: cycle,
      position: const Duration(seconds: 12),
      store: store,
    );

    expect(result.bundleName, '20260115T190042Z-manualflag');
    expect(result.pointOfTime, DateTime.utc(2026, 1, 15, 19, 0, 42));
    expect(Directory('${nuisDir().path}/${result.bundleName}').existsSync(),
        isTrue);
    expect(result.bundleDirPath,
        '${nuisDir().path}/${result.bundleName}');
  });

  test('flagging without playback marks the cycle window end', () async {
    final cycle = await recordCycle();

    final result = await flagger.flag(cycle: cycle, store: store);

    expect(result.pointOfTime, windowEnd);
    expect(result.bundleName, '20260115T190130Z-manualflag');
  });

  test('a position past the window end is clamped into the window', () async {
    final cycle = await recordCycle();

    final result = await flagger.flag(
      cycle: cycle,
      position: const Duration(minutes: 5),
      store: store,
    );

    expect(result.pointOfTime, windowEnd);
  });

  test('the bundle audio is a byte copy of the cycle audio', () async {
    final cycle = await recordCycle();

    final result = await flagger.flag(cycle: cycle, store: store);

    final source = File(cycle.audioPath).readAsBytesSync();
    final copied =
        File('${result.bundleDirPath}/audio.m4a').readAsBytesSync();
    expect(copied, source);
    expect(source, _StubEncoder.bytesFor(1),
        reason: 'the cycle file itself is what was copied');
    expect(File(cycle.audioPath).existsSync(), isTrue,
        reason: 'the cycle recording is left in place');
  });

  test('a wav cycle produces a wav bundle', () async {
    final wavRecorder = SessionRecorder(
      supportDirResolver: resolver,
      encoder: _StubEncoder(format: EncodeResult.formatWav),
    );
    final cycle = await recordCycle(withRecorder: wavRecorder);

    final result = await flagger.flag(cycle: cycle, store: store);

    expect(File('${result.bundleDirPath}/audio.wav').existsSync(), isTrue);
    expect(File('${result.bundleDirPath}/audio.m4a').existsSync(), isFalse);
    expect(snapshotOf(result.bundleName)['audio_format'],
        EncodeResult.formatWav);
  });

  test('the transcript is provisional, one line stamped with the window start',
      () async {
    final cycle = await recordCycle(transcript: 'wie bitte was hast du gesagt');

    final result = await flagger.flag(cycle: cycle, store: store);

    final lines = File('${result.bundleDirPath}/transcript.txt')
        .readAsStringSync()
        .trimRight()
        .split('\n');
    expect(lines.first, provisionalTranscriptHeader);
    expect(lines, hasLength(2));
    expect(lines[1],
        '${windowStart.toIso8601String()} wie bitte was hast du gesagt');
  });

  test('a gated cycle writes the header and no transcript line', () async {
    final cycle = await recordCycle(
      outcome: SessionRecorder.outcomeSpeechGated,
      transcript: '',
      gateReason: 'speech_gated',
    );

    final result = await flagger.flag(cycle: cycle, store: store);

    expect(File('${result.bundleDirPath}/transcript.txt').readAsStringSync(),
        '$provisionalTranscriptHeader\n');
  });

  test('the snapshot describes the whole file and a point mark', () async {
    final cycle = await recordCycle();

    final result = await flagger.flag(
      cycle: cycle,
      position: const Duration(seconds: 12),
      store: store,
    );

    final snapshot = snapshotOf(result.bundleName);
    expect(snapshot['schema_version'], NuiWriter.schemaVersion);
    expect(snapshot['trigger'], 'manualflag');
    expect(snapshot['point_of_time'], '2026-01-15T19:00:42.000Z');
    expect(snapshot.containsKey('env_label'), isFalse);
    expect(snapshot.containsKey('env_source'), isFalse);
    expect(snapshot['difficulty'], isTrue);
    expect(snapshot['audio_format'], EncodeResult.formatAac);
    expect(snapshot['span'], {
      'requested_offset_ms': 0,
      'requested_length_ms': 60000,
      'covered_offset_ms': 0,
      'covered_length_ms': 60000,
      'clamped': false,
    });
    expect(snapshot['marked_window'], {'start_ms': 12000, 'end_ms': 12000});
    expect(snapshot['decision'],
        {'source': 'user', 'reason': 'flagged_from_recording'});
    expect(snapshot['freq_summary_series_db'], isEmpty);
  });

  test('severity comes from the cycle transcript and level', () async {
    final one = await flagger.flag(cycle: await recordCycle(), store: store);
    expect(snapshotOf(one.bundleName)['severity'], 'low');
  });

  test('three cues in a loud cycle flag as high', () async {
    final cycle = await recordCycle(
      transcript: 'Hä? Wie bitte? Was meinst du?',
      rmsDbfs: -20,
    );
    final result = await flagger.flag(cycle: cycle, store: store);
    expect(snapshotOf(result.bundleName)['severity'], 'high');
  });

  test('a flag on a cycle without a cue is low', () async {
    final cycle = await recordCycle(transcript: 'Wir essen heute Fisch.');
    final result = await flagger.flag(cycle: cycle, store: store);
    expect(snapshotOf(result.bundleName)['severity'], 'low');
  });

  test('the snapshot names the cycle the bundle was made from', () async {
    final cycle = await recordCycle();

    final result = await flagger.flag(cycle: cycle, store: store);

    expect(snapshotOf(result.bundleName)['source_cycle'], {
      'session': '20260115T190000Z',
      'cycle': '20260115T190130Z-clean',
    });
  });

  test('sourceCycleOf reads the link back, and nothing else', () {
    expect(
        CycleFlagger.sourceCycleOf(const {
          'source_cycle': {'session': 's', 'cycle': 'c'}
        }),
        (session: 's', cycle: 'c'));
    expect(CycleFlagger.sourceCycleOf(const {}), isNull,
        reason: 'a bundle from any other path carries no link');
    expect(CycleFlagger.sourceCycleOf(const {'source_cycle': 'nonsense'}),
        isNull);
    expect(
        CycleFlagger.sourceCycleOf(const {
          'source_cycle': {'session': 's'}
        }),
        isNull);
  });

  test('a same-second collision takes the numbered suffix', () async {
    final cycle = await recordCycle();

    final first = await flagger.flag(cycle: cycle, store: store);
    final second = await flagger.flag(cycle: cycle, store: store);

    expect(first.bundleName, '20260115T190130Z-manualflag');
    expect(second.bundleName, '20260115T190130Z-2-manualflag');
    expect(Directory(first.bundleDirPath).existsSync(), isTrue);
    expect(Directory(second.bundleDirPath).existsSync(), isTrue);
  });

  test('one user event lands, referencing the bundle', () async {
    final cycle = await recordCycle();

    final result = await flagger.flag(
      cycle: cycle,
      position: const Duration(seconds: 12),
      store: store,
    );

    final events = await store.events();
    expect(events, hasLength(1));
    final event = events.single;
    expect(event.source, EventSource.user);
    expect(event.difficulty, isTrue);
    expect(event.nuiRef, result.bundleName);
    expect(event.tsMillis, result.pointOfTime.millisecondsSinceEpoch);
    expect(event.freqSummaryDb, List<double>.filled(8, 0));
    expect(event.gateReason, isNull);
  });

  test('a cycle with old env keys flags without them, level kept',
      () async {
    final cycle = await recordCycle(rmsDbfs: -24);
    // An older build wrote both keys into the cycle's snapshot.
    final file = File('${cycle.ref.dirPath}/snapshot.json');
    final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>
      ..['env_label'] = 'Restaurant'
      ..['env_source'] = 'user';
    file.writeAsStringSync(jsonEncode(json));
    final old = await RecordedCycle.read(cycle.ref);

    final result = await flagger.flag(cycle: old, store: store);

    final snapshot = snapshotOf(result.bundleName);
    expect(snapshot.containsKey('env_label'), isFalse);
    expect(snapshot.containsKey('env_source'), isFalse);
    expect(snapshot['rms_dbfs'], -24);
    expect((await store.events()).single.noiseLevel, NoiseLevel.loud);
  });

  test('retention prunes with the settings cap and never the new bundle',
      () async {
    final cycle = await recordCycle();
    // Two older bundles already stored, cap of 2: one of them must go and the
    // flag's own bundle must survive its own retention pass.
    for (final name in [
      '20260115T180000Z-autodetected',
      '20260115T181000Z-autodetected',
    ]) {
      Directory('${nuisDir().path}/$name').createSync(recursive: true);
    }
    await store.addEvent(AnalysisEvent(
      tsMillis: DateTime.utc(2026, 1, 15, 18).millisecondsSinceEpoch,
      difficulty: true,
      freqSummaryDb: List<double>.filled(8, 0),
      nuiRef: '20260115T180000Z-autodetected',
    ));
    final capped = CycleFlagger(
      supportDirResolver: resolver,
      writer: writer,
      settingsLoader: () async => const AppSettings(
        nuiPersistenceEnabled: true,
        nuiRetentionMaxBundles: 2,
      ),
    );

    final result = await capped.flag(cycle: cycle, store: store);

    final remaining = await writer.listBundleNames();
    expect(remaining, contains(result.bundleName));
    expect(remaining, isNot(contains('20260115T180000Z-autodetected')));
    expect(remaining, hasLength(2));
    final pruned = (await store.events())
        .firstWhere((e) => e.tsMillis ==
            DateTime.utc(2026, 1, 15, 18).millisecondsSinceEpoch);
    expect(pruned.nuiRef, isNull,
        reason: 'a pruned bundle leaves no dangling reference');
  });

  test('the staging area is empty once the bundle is published', () async {
    final cycle = await recordCycle();

    await flagger.flag(cycle: cycle, store: store);

    final staging = Directory('${tmp.path}/${NuiWriter.tmpDirName}');
    expect(staging.existsSync() ? staging.listSync() : const [], isEmpty);
  });

  test('a cycle whose audio is gone fails without publishing a bundle',
      () async {
    final cycle = await recordCycle();
    File(cycle.audioPath).deleteSync();

    await expectLater(
        flagger.flag(cycle: cycle, store: store), throwsA(isA<Exception>()));

    expect(nuisDir().existsSync() ? nuisDir().listSync() : const [], isEmpty);
    expect(await store.events(), isEmpty);
  });

  group('CycleNuiLinker', () {
    late CycleNuiLinker linker;

    setUp(() {
      linker = CycleNuiLinker(reader: NuiReader(supportDirResolver: resolver));
    });

    SpanRead span() => SpanRead(
          samples: List<int>.generate(10, (i) => i),
          sampleRateHz: 16000,
          requestedOffset: Duration.zero,
          requestedLength: const Duration(seconds: 60),
          coveredOffset: Duration.zero,
          coveredLength: const Duration(seconds: 60),
          clamped: false,
        );

    Future<String> writeBundle(NuiTrigger trigger, DateTime pointOfTime) async {
      final bundle = await NuiWriter(
        supportDirResolver: resolver,
        encoder: _StubEncoder(),
      ).capture(
        trigger: trigger,
        span: span(),
        pointOfTime: pointOfTime,
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      return bundle.bundleName;
    }

    test('an auto-detected bundle at the window end is the cycle that fired',
        () async {
      final cycle = await recordCycle();
      final name = await writeBundle(NuiTrigger.autodetected, windowEnd);

      final link = await linker.findFor(cycle);

      expect(link!.bundleName, name);
      expect(link.trigger, NuiTrigger.autodetected);
      expect(link.fromRecording, isFalse);
    });

    test('a flag made from this recording is found through source_cycle',
        () async {
      final cycle = await recordCycle();
      final result = await flagger.flag(
        cycle: cycle,
        position: const Duration(seconds: 12),
        store: store,
      );

      final link = await linker.findFor(cycle);

      expect(link!.bundleName, result.bundleName);
      expect(link.trigger, NuiTrigger.manualflag);
      expect(link.fromRecording, isTrue);
    });

    test('a live manual flag inside the window is not claimed as this '
        "cycle's", () async {
      final cycle = await recordCycle();
      await writeBundle(
          NuiTrigger.manualflag, windowStart.add(const Duration(seconds: 10)));

      expect(await linker.findFor(cycle), isNull,
          reason: 'only a bundle naming this cycle was made from it');
    });

    test('a bundle of a different cycle is not claimed either', () async {
      final cycle = await recordCycle();
      await writeBundle(NuiTrigger.autodetected,
          windowEnd.add(const Duration(minutes: 5)));

      expect(await linker.findFor(cycle), isNull);
    });

    test('no bundles at all reads as no link', () async {
      expect(await linker.findFor(await recordCycle()), isNull);
    });
  });

  group('re-detection after the session', () {
    const positive = 'Ich habe dich nicht verstanden, kannst du das '
        'bitte wiederholen?';
    const negative = 'Wir gehen morgen einkaufen und kochen dann.';

    late CycleRedetector redetector;

    CycleRedetector build({AppSettings settings = const AppSettings(nuiPersistenceEnabled: true)}) =>
        CycleRedetector(
          classify: ComprehensionDispatcher(llmClassify: null).classify,
          flagger: CycleFlagger(
            supportDirResolver: resolver,
            writer: writer,
            settingsLoader: () async => settings,
          ),
          linker: CycleNuiLinker(reader: NuiReader(supportDirResolver: resolver)),
          store: () async => store,
        );

    setUp(() => redetector = build());

    Future<RecordedCycle> withReview(RecordedCycle cycle, String body) async {
      File('${cycle.ref.dirPath}/${RecordedCycle.reviewTranscriptName}')
          .writeAsStringSync('$fullTranscriptHeaderPrefix large-v3-turbo-q5_0 '
              '2026-01-15T19:05:00Z\n$body\n');
      return RecordedCycle.read(cycle.ref);
    }

    test('a detection-positive review transcript creates an NUI found '
        'after the session', () async {
      final cycle = await withReview(await recordCycle(), positive);
      await store.addEvent(AnalysisEvent(
        tsMillis: windowEnd.millisecondsSinceEpoch + 250,
        difficulty: false,
        freqSummaryDb: List<double>.filled(8, 0),
      ));

      final bundle = await redetector.redetect(cycle, positive);

      expect(bundle, '20260115T190130Z-autodetected');
      final snap = snapshotOf(bundle!);
      expect(snap['trigger'], 'autodetected');
      expect((snap['decision'] as Map)['reason'],
          CycleFlagger.foundAfterSessionReason);
      expect((snap['source_cycle'] as Map)['cycle'], cycle.ref.cycleName);
      expect((snap['marked_window'] as Map)['start_ms'], 0);
      final transcript =
          File('${nuisDir().path}/$bundle/transcript.txt').readAsStringSync();
      expect(transcriptIsProvisional(transcript), isFalse,
          reason: 'the review transcript becomes the bundle transcript');
      expect(transcriptModelOf(transcript), 'large-v3-turbo-q5_0');
      final events = await store.events();
      expect(events, hasLength(1), reason: 'the cycle event is updated');
      expect(events.single.nuiRef, bundle);
      expect(events.single.difficulty, isTrue);
    });

    test('no event row yet adds one', () async {
      final cycle = await withReview(await recordCycle(), positive);
      final bundle = await redetector.redetect(cycle, positive);
      final events = await store.events();
      expect(events.single.nuiRef, bundle);
    });

    test('a negative transcript creates nothing', () async {
      final cycle = await withReview(await recordCycle(), negative);
      expect(await redetector.redetect(cycle, negative), isNull);
      expect(nuiDirEmpty(), isTrue);
    });

    test('a second pass never duplicates', () async {
      final cycle = await withReview(await recordCycle(), positive);
      expect(await redetector.redetect(cycle, positive), isNotNull);
      expect(await redetector.redetect(cycle, positive), isNull);
      expect(nuisDir().listSync(), hasLength(1));
    });

    test('a cycle that fired live is left alone', () async {
      final fired = await withReview(
          await recordCycle(outcome: SessionRecorder.outcomeFired), positive);
      expect(await redetector.redetect(fired, positive), isNull);
      expect(nuiDirEmpty(), isTrue);
    });

    test('an existing live bundle for the cycle blocks a second one',
        () async {
      final cycle = await withReview(await recordCycle(), positive);
      Directory('${nuisDir().path}/20260115T190130Z-autodetected')
          .createSync(recursive: true);
      File('${nuisDir().path}/20260115T190130Z-autodetected/snapshot.json')
          .writeAsStringSync('{}');
      expect(await redetector.redetect(cycle, positive), isNull);
      expect(nuisDir().listSync(), hasLength(1));
    });

    test('gated cycles and thin speech are not candidates', () async {
      final gated = await recordCycle(
          outcome: SessionRecorder.outcomeSpeechGated);
      expect(CycleRedetector.isCandidate(gated), isFalse);
    });

    test('nothing is written when saving NUIs is off', () async {
      final off = build(
          settings: const AppSettings(nuiPersistenceEnabled: false));
      final cycle = await withReview(await recordCycle(), positive);
      expect(await off.redetect(cycle, positive), isNull);
      expect(nuiDirEmpty(), isTrue);
    });
  });
}
