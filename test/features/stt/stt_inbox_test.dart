import 'dart:io';

import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tmpDir;
  late SttInbox inbox;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('stt_inbox_test_');
    // Fresh per-test chain (not SttSerialChain.shared) — the shared chain's
    // doc warns a globally-shared chain left mid-flight can wedge later
    // tests' STT calls under FakeAsync.
    inbox = SttInbox(
      cacheDirResolver: () async => tmpDir,
      chain: SttSerialChain(),
    );
  });

  tearDown(() async {
    if (await tmpDir.exists()) {
      await tmpDir.delete(recursive: true);
    }
  });

  test('stageWav writes into <cache>/stt_inbox/audio.wav', () async {
    final path = await inbox.stageWav(const [1, 2, 3, 4]);
    expect(path, '${tmpDir.path}/$sttInboxDirName/audio.wav');
    expect(await File(path).readAsBytes(), [1, 2, 3, 4]);
  });

  test('clearAll removes every file in the inbox', () async {
    await inbox.stageWav(const [1, 2, 3]);
    // Simulate whisper_ggml's ffmpeg sibling output.
    final sibling = File(
        '${tmpDir.path}/$sttInboxDirName/audio.wav.wav');
    await sibling.writeAsBytes(const [9, 9, 9]);
    expect(await inbox.isEmpty(), false);

    await inbox.clearAll();
    expect(await inbox.isEmpty(), true);
    expect(
      await File('${tmpDir.path}/$sttInboxDirName/audio.wav').exists(),
      false,
    );
    expect(await sibling.exists(), false);
  });

  test('isEmpty true on a fresh directory', () async {
    expect(await inbox.isEmpty(), true);
  });

  test('clearAll is idempotent (empty directory)', () async {
    await inbox.clearAll();
    await inbox.clearAll();
    expect(await inbox.isEmpty(), true);
  });
}
