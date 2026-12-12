import 'dart:io';
import 'dart:typed_data';

import 'package:conversationfit/features/audio_capture/mic_recorder.dart';
import 'package:conversationfit/features/audio_capture/mic_route.dart';
import 'package:conversationfit/features/audio_capture/mic_router.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/audio_capture/test_audio_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';

Uint8List wav(List<int> samples,
    {int rate = 16000, int channels = 1, int bits = 16, int format = 1}) {
  final data = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    data.setInt16(i * 2, samples[i], Endian.little);
  }
  final b = BytesBuilder();
  void str(String s) => b.add(s.codeUnits);
  void u32(int v) => b.add(
      (ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List());
  void u16(int v) => b.add(
      (ByteData(2)..setUint16(0, v, Endian.little)).buffer.asUint8List());
  str('RIFF');
  u32(36 + data.lengthInBytes);
  str('WAVE');
  str('fmt ');
  u32(16);
  u16(format);
  u16(channels);
  u32(rate);
  u32(rate * channels * bits ~/ 8);
  u16(channels * bits ~/ 8);
  u16(bits);
  str('data');
  u32(data.lengthInBytes);
  b.add(data.buffer.asUint8List());
  return b.toBytes();
}

Int16List pcm(Uint8List bytes) =>
    Int16List.sublistView(Uint8List.fromList(bytes));

void main() {
  group('parseTestWavHeader', () {
    test('accepts 16 kHz mono 16-bit PCM', () {
      final bytes = wav(List.filled(100, 5));
      final info = parseTestWavHeader(bytes, fileLength: bytes.length);
      expect(info.dataOffset, 44);
      expect(info.samples, 100);
    });

    test('rejects other formats with the found format named', () {
      for (final bad in [
        wav([1, 2], rate: 44100),
        wav([1, 2], channels: 2),
        wav([1, 2], bits: 8),
        wav([1, 2], format: 3),
      ]) {
        expect(
            () => parseTestWavHeader(bad, fileLength: bad.length),
            throwsA(isA<FormatException>().having(
                (e) => e.message, 'message', contains('16 kHz mono'))));
      }
      expect(() => parseTestWavHeader(Uint8List(4), fileLength: 4),
          throwsFormatException);
    });

    test('clamps a data size larger than the file', () {
      final bytes = wav(List.filled(100, 5));
      final info = parseTestWavHeader(bytes, fileLength: 44 + 50);
      expect(info.dataBytes, 50);
    });
  });

  group('TestAudioFeed', () {
    TestAudioFeed feedOf(List<int> samples) {
      final bytes = wav(samples);
      return TestAudioFeed(
        info: parseTestWavHeader(bytes, fileLength: bytes.length),
        read: (o, n) => Uint8List.sublistView(bytes, o, o + n),
      );
    }

    test('delivers one chunk per interval, 100 ms of audio by default',
        () async {
      expect(feedOf([1]).chunkBytes, 3200);
      final bytes = wav(List.generate(16000, (i) => i % 1000 + 100));
      final feed = TestAudioFeed(
        info: parseTestWavHeader(bytes, fileLength: bytes.length),
        read: (o, n) => Uint8List.sublistView(bytes, o, o + n),
        chunk: const Duration(milliseconds: 50),
      );
      final chunks = <Uint8List>[];
      final sub = feed.stream().listen(chunks.add);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(chunks, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 280));
      await sub.cancel();
      // Paced by the timer, not delivered at once.
      expect(chunks.length, inInclusiveRange(4, 6));
      expect(chunks.first.length, 1600);
      expect(pcm(chunks.first).first, 100);
    });

    test('after the end it delivers quiet noise, never zeros, no loop',
        () async {
      final bytes = wav(List.filled(800, 9000));
      final feed = TestAudioFeed(
        info: parseTestWavHeader(bytes, fileLength: bytes.length),
        read: (o, n) => Uint8List.sublistView(bytes, o, o + n),
        chunk: const Duration(milliseconds: 50),
      );
      final chunks = <Uint8List>[];
      final sub = feed.stream().listen(chunks.add);
      await Future<void>.delayed(const Duration(milliseconds: 330));
      await sub.cancel();
      expect(chunks.length, greaterThan(2));
      expect(pcm(chunks.first).every((v) => v == 9000), isTrue);
      final tail = pcm(chunks.last);
      expect(tail.any((v) => v != 0), isTrue);
      expect(tail.every((v) => v.abs() <= testFeedDitherAmplitude), isTrue);
    });
  });

  group('TestInputProbe activation', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('cfit_probe'));
    tearDown(() => dir.deleteSync(recursive: true));

    TestInputProbe probe({required bool on, bool file = true, Uint8List? b}) {
      final f = File('${dir.path}/$testInputFileName');
      if (file) f.writeAsBytesSync(b ?? wav(List.filled(1600, 3)));
      return TestInputProbe(
        enabled: () async => on,
        fileResolver: () async => f.existsSync() ? f : null,
      );
    }

    test('needs setting on AND a valid file', () async {
      expect(await probe(on: true).isActive(), isTrue);
      expect(await probe(on: false).isActive(), isFalse);
      File('${dir.path}/$testInputFileName').deleteSync();
      expect(await probe(on: true, file: false).isActive(), isFalse);
    });

    test('an unsupported file is not active', () async {
      expect(await probe(on: true, b: wav([1], rate: 8000)).isActive(),
          isFalse);
      expect(await probe(on: true).open(), isNotNull);
    });

    test('router label reads Test input file only when active', () async {
      final on = MicRouter(enabled: false, testInput: probe(on: true));
      expect((await on.acquire()).label, 'Test input file');
      expect(on.current.value.line, 'Mic: Test input file');
      final off = MicRouter(enabled: false, testInput: probe(on: false));
      expect((await off.acquire()).label, 'phone');
    });

    test('recorder fills the buffer from the file, not the plugin', () async {
      final buffer =
          RingBuffer(windowSize: const Duration(seconds: 60), sampleRateHz: 16000);
      final rec = MicRecorder(
        buffer: buffer,
        recorder: _NoPlugin(),
        testInput: probe(on: true, b: wav(List.filled(16000, 700))),
      );
      rec.useInput(MicChoice.testInput);
      await rec.start();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      final snip = await rec.latestSnippet(length: const Duration(seconds: 1));
      expect(snip.samples, isNotEmpty);
      expect(snip.samples.every((v) => v == 700), isTrue);
      await rec.stop();
    });
  });
}

/// Grants permission but fails if the microphone stream is ever opened.
class _NoPlugin implements AudioRecorder {
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #hasPermission) return Future.value(true);
    if (i.memberName == #stop) return Future.value(null);
    throw StateError('microphone stream opened: ${i.memberName}');
  }
}
