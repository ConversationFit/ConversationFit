import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';

import 'disk_write_audit.dart';

/// Stub encoder: writes a small file at the path it is given, so the audit
/// observes an audio write from inside the recorder's own module without the
/// platform AAC channel.
class _StubEncoder implements SnippetEncoder {
  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final path = '$outPathWithoutExtension.m4a';
    await File(path).writeAsBytes(const [0, 1, 2, 3], flush: true);
    return EncodeResult(path: path, format: EncodeResult.formatAac);
  }
}

AudioSnippet _snippet(DateTime capturedAt) => AudioSnippet(
      samples: List<int>.filled(1600, 7),
      sampleRateHz: 16000,
      capturedAt: capturedAt,
    );

/// Test session recordings are on-device, capped and deletable.
///
/// This mode is the app's only writer that persists audio without a trigger,
/// so the suite has to name it rather than let a second audio tree grow
/// outside every allowlist the other privacy tests enumerate.
void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('test_session_privacy_');
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  String sessionsPrefix() => '${tmp.path}/${SessionRecorder.sessionsDirName}';
  String tmpPrefix() => '${tmp.path}/${SessionRecorder.tmpDirName}';

  SessionRecorder buildRecorder({int maxSessions = 3}) => SessionRecorder(
        supportDirResolver: () async => tmp,
        encoder: _StubEncoder(),
        maxSessions: maxSessions,
      );

  test('recording off writes nothing at all: no tree, no attributed writes',
      () async {
    // The mode being off is the engine never calling the recorder, which is
    // modelled here by not calling it: the recorder is inert on its own.
    final audit = DiskWriteAudit(allowedPathPrefixes: const []);

    await IOOverrides.runZoned(
      () async {
        buildRecorder();
      },
      createFile: audit.createFile,
    );

    expect(audit.violations, isEmpty);
    expect(Directory(sessionsPrefix()).existsSync(), isFalse);
  });

  test('recording on confines every write to the test-session tree', () async {
    final audit = DiskWriteAudit(
      allowedPathPrefixes: [sessionsPrefix(), tmpPrefix()],
    );

    await IOOverrides.runZoned(
      () async {
        final recorder = buildRecorder();
        await recorder.beginSession(DateTime.utc(2026, 1, 15, 19));
        for (var i = 1; i <= 3; i++) {
          final end = DateTime.utc(2026, 1, 15, 19, 0, 30 * i);
          await recorder.recordCycle(
            snippet: _snippet(end),
            windowStart: end.subtract(const Duration(seconds: 30)),
            windowEnd: end,
            outcome: SessionRecorder.outcomeClean,
            rawTranscript: 'invented cycle text',
          );
        }
        await recorder.drain();
      },
      createFile: audit.createFile,
    );

    expect(audit.violations, isEmpty,
        reason: 'violations: ${audit.violations.map((w) => w.path).toList()}');

    // And the writes really happened, so the assertion above is not vacuous.
    final attributed =
        audit.writes.where((w) => w.attributedModule != null).toList();
    expect(attributed, isNotEmpty);
    for (final write in attributed) {
      expect(
        write.path.startsWith(sessionsPrefix()) ||
            write.path.startsWith(tmpPrefix()),
        isTrue,
        reason: '${write.path} escaped the test-session tree',
      );
    }
  });

  test('the tree holds only what the mode is documented to store', () async {
    final recorder = buildRecorder();
    await recorder.beginSession(DateTime.utc(2026, 1, 15, 19));
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 0, 30)),
      windowStart: DateTime.utc(2026, 1, 15, 19),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 0, 30),
      outcome: SessionRecorder.outcomeClean,
      rawTranscript: 'invented cycle text',
    );
    await recorder.drain();

    final names = Directory(sessionsPrefix())
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.path.split('/').last)
        .toSet();
    expect(names, {'audio.m4a', 'transcript.txt', 'snapshot.json'});
  });

  test('the cap bounds growth across sessions', () async {
    final recorder = buildRecorder(maxSessions: 2);
    for (var i = 0; i < 5; i++) {
      await recorder.beginSession(DateTime.utc(2026, 1, 15, 19 + i));
      await recorder.drain();
    }
    expect((await recorder.summary()).sessionCount, 2);
  });

  test('deleting from Settings leaves an empty tree', () async {
    final recorder = buildRecorder();
    await recorder.beginSession(DateTime.utc(2026, 1, 15, 19));
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 0, 30)),
      windowStart: DateTime.utc(2026, 1, 15, 19),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 0, 30),
      outcome: SessionRecorder.outcomeClean,
    );
    await recorder.drain();
    expect((await recorder.summary()).sessionCount, 1);

    await recorder.deleteAll();

    expect(Directory(sessionsPrefix()).existsSync(), isFalse);
    expect(Directory(tmpPrefix()).existsSync(), isFalse);
    expect((await recorder.summary()).bytes, 0);
  });
}
