import 'dart:async';
import 'dart:typed_data';

import 'package:conversationfit/features/nuis/buffer_replay_player.dart';
import 'package:flutter_test/flutter_test.dart';

/// Host-side coverage for the RAM-only replay seam. The
/// `JustAudioBufferReplayPlayer` itself is not exercised here: everything
/// past rendering the WAV bytes and computing the byte-range response
/// needs a real platform audio session (`AudioPlayer.setAudioSource`),
/// which isn't available in a host test — same reasoning as
/// `snippet_encoder_test.dart` faking the platform channel, except here
/// there's no channel to fake, so the pure pieces
/// (`renderSnapshotWav`, `InMemoryWavAudioSource.request`,
/// `clampSeekPosition`) are pulled out and tested directly instead.
void main() {
  group('renderSnapshotWav', () {
    test('produces a RIFF/WAVE, mono, 16-bit header at the given rate', () {
      const sampleRateHz = 22050;
      final bytes = renderSnapshotWav(
        samples: List<int>.filled(100, 7),
        sampleRateHz: sampleRateHz,
      );

      expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(bytes.sublist(8, 12)), 'WAVE');
      final view = ByteData.sublistView(bytes);
      expect(view.getUint16(22, Endian.little), 1, reason: 'mono');
      expect(view.getUint32(24, Endian.little), sampleRateHz,
          reason: 'sample rate');
      expect(view.getUint16(34, Endian.little), 16, reason: 'bits per sample');
    });

    test('data payload length matches the sample count (16-bit mono)', () {
      const sampleCount = 4000;
      final bytes = renderSnapshotWav(
        samples: List<int>.filled(sampleCount, 0),
        sampleRateHz: 16000,
      );

      // 44-byte canonical PCM-WAV header + 2 bytes/sample.
      expect(bytes.length, 44 + sampleCount * 2);
    });
  });

  group('InMemoryWavAudioSource.request', () {
    test('full request (no range) returns the entire buffer', () async {
      final bytes = renderSnapshotWav(
        samples: [0, 1, -1, 32767, -32768],
        sampleRateHz: 16000,
      );
      final source = InMemoryWavAudioSource(bytes);

      final response = await source.request();

      expect(response.sourceLength, bytes.length);
      expect(response.offset, 0);
      expect(response.contentLength, bytes.length);
      expect(response.contentType, 'audio/wav');
      final streamed = await response.stream.expand((chunk) => chunk).toList();
      expect(streamed, bytes.toList());
    });

    test('mid-range request returns exactly that slice', () async {
      final bytes = renderSnapshotWav(
        samples: List<int>.generate(1000, (i) => i % 100 - 50),
        sampleRateHz: 16000,
      );
      final source = InMemoryWavAudioSource(bytes);
      const start = 44; // just past the header, into the data chunk
      final end = bytes.length - 10;

      final response = await source.request(start, end);

      expect(response.sourceLength, bytes.length,
          reason: 'sourceLength is always the full buffer, not the slice');
      expect(response.offset, start);
      expect(response.contentLength, end - start);
      final streamed = await response.stream.expand((chunk) => chunk).toList();
      expect(streamed, bytes.sublist(start, end));
    });
  });

  group('clampSeekPosition', () {
    const duration = Duration(seconds: 30);

    test('passes through a position inside the range', () {
      expect(
        clampSeekPosition(const Duration(seconds: 12), duration),
        const Duration(seconds: 12),
      );
    });

    test('clamps a negative position up to zero', () {
      expect(
        clampSeekPosition(const Duration(seconds: -5), duration),
        Duration.zero,
      );
    });

    test('clamps a position past the end down to duration', () {
      expect(
        clampSeekPosition(const Duration(seconds: 45), duration),
        duration,
      );
    });

    test('leaves the boundaries themselves untouched', () {
      expect(clampSeekPosition(Duration.zero, duration), Duration.zero);
      expect(clampSeekPosition(duration, duration), duration);
    });
  });

  group('StubBufferReplayPlayer', () {
    test('records load/play/pause/seek calls in call order', () async {
      final stub = StubBufferReplayPlayer();

      await stub.load(samples: [1, 2, 3], sampleRateHz: 16000);
      await stub.play();
      await stub.seek(const Duration(seconds: 5));
      await stub.pause();

      expect(stub.calls, hasLength(4));
      expect(stub.calls[0], isA<LoadCall>());
      expect((stub.calls[0] as LoadCall).samples, [1, 2, 3]);
      expect((stub.calls[0] as LoadCall).sampleRateHz, 16000);
      expect(stub.calls[1], isA<PlayCall>());
      expect(stub.calls[2], isA<SeekCall>());
      expect((stub.calls[2] as SeekCall).position, const Duration(seconds: 5));
      expect(stub.calls[3], isA<PauseCall>());
    });

    test('duration is settable directly by the test', () {
      final stub = StubBufferReplayPlayer();
      expect(stub.duration, Duration.zero);

      stub.duration = const Duration(seconds: 42);

      expect(stub.duration, const Duration(seconds: 42));
    });

    test('positionStream emits whatever the injected controller is fed',
        () async {
      final controller = StreamController<Duration>.broadcast();
      final stub = StubBufferReplayPlayer(positionController: controller);

      final emitted = <Duration>[];
      final sub = stub.positionStream.listen(emitted.add);

      controller.add(const Duration(seconds: 1));
      controller.add(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);

      expect(emitted, [const Duration(seconds: 1), const Duration(seconds: 2)]);
      await sub.cancel();
    });

    test('dispose closes the position stream and is recorded', () async {
      final stub = StubBufferReplayPlayer();
      expect(stub.disposed, isFalse);

      await stub.dispose();

      expect(stub.disposed, isTrue);
      expect(stub.positionController.isClosed, isTrue);
    });
  });
}
