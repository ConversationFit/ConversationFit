import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'cfit_log.dart';
import '../settings/settings_service.dart';
import 'mic_recorder.dart' show micChannels, micSampleRateHz;

/// File name of the dev-only test audio source, looked up in the app's
/// external files directory.
const String testInputFileName = 'test_input.wav';

/// What every surface shows as the microphone while the file is the source.
const String testInputLabel = 'Test input file';

/// Chunk the feed delivers per tick. The `record` plugin's own chunk size is
/// platform-chosen; 100 ms is the same order and keeps the pace smooth.
const Duration testFeedChunk = Duration(milliseconds: 100);

/// Where the file runs out: low-level noise instead of digital zeros, so the
/// gate, the level meter and the no-audio check see a quiet room, not a dead
/// input. Uniform in +-18 is about -70 dBFS RMS.
const int testFeedDitherAmplitude = 18;

/// A validated `test_input.wav`: where the PCM starts and how long it is.
class TestWavInfo {
  final int dataOffset;
  final int dataBytes;
  const TestWavInfo(this.dataOffset, this.dataBytes);

  int get samples => dataBytes ~/ 2;
}

/// Reads the RIFF header in [head] (the first bytes of the file) and returns
/// where the PCM data is. Only 16 kHz mono 16-bit PCM is accepted: no
/// resampling is done, so any other format throws a [FormatException] saying
/// what was found. [fileLength] clamps a data size that overstates the file
/// (streamed WAVs).
TestWavInfo parseTestWavHeader(Uint8List head, {required int fileLength}) {
  if (head.length < 12 ||
      String.fromCharCodes(head.sublist(0, 4)) != 'RIFF' ||
      String.fromCharCodes(head.sublist(8, 12)) != 'WAVE') {
    throw const FormatException('not a RIFF/WAVE file');
  }
  final view = ByteData.sublistView(head);
  int? format, channels, rate, bits;
  var pos = 12;
  while (pos + 8 <= head.length) {
    final id = String.fromCharCodes(head.sublist(pos, pos + 4));
    final size = view.getUint32(pos + 4, Endian.little);
    final body = pos + 8;
    if (id == 'fmt ') {
      if (size < 16 || body + 16 > head.length) {
        throw const FormatException('truncated fmt chunk');
      }
      format = view.getUint16(body, Endian.little);
      channels = view.getUint16(body + 2, Endian.little);
      rate = view.getUint32(body + 4, Endian.little);
      bits = view.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      if (format == null) {
        throw const FormatException('data chunk before fmt chunk');
      }
      if (format != 1 ||
          channels != micChannels ||
          rate != micSampleRateHz ||
          bits != 16) {
        throw FormatException('unsupported format (PCM=$format, '
            '$channels ch, $rate Hz, $bits bit); need 16 kHz mono 16-bit PCM');
      }
      final available = fileLength - body;
      final bytes = math.min(size, available < 0 ? 0 : available);
      return TestWavInfo(body, bytes & ~1);
    }
    pos = body + size + (size & 1);
  }
  throw const FormatException('no data chunk in the first 64 KB');
}

/// Real-time PCM from a WAV, shaped like the microphone stream: 16-bit
/// little-endian chunks delivered on a timer at the audio's own pace. Past
/// the end it keeps delivering dither noise and never loops.
class TestAudioFeed {
  final TestWavInfo info;

  /// Reads [length] bytes at [offset] of the file; may return fewer.
  final Uint8List Function(int offset, int length) _read;
  final Duration chunk;

  /// Releases the file; called when the stream is cancelled.
  final void Function()? _onClose;
  final math.Random _noise = math.Random(7);

  TestAudioFeed({
    required this.info,
    required Uint8List Function(int offset, int length) read,
    this.chunk = testFeedChunk,
    void Function()? onClose,
  })  : _read = read,
        _onClose = onClose;

  int get chunkBytes => (micSampleRateHz * chunk.inMilliseconds ~/ 1000) * 2;

  /// Starts at the first sample; cancel the subscription to stop.
  Stream<Uint8List> stream() {
    late StreamController<Uint8List> controller;
    Timer? timer;
    var consumed = 0;
    var ended = false;
    controller = StreamController<Uint8List>(
      onListen: () {
        timer = Timer.periodic(chunk, (_) {
          final remaining = info.dataBytes - consumed;
          Uint8List out;
          if (remaining > 0) {
            final n = math.min(remaining, chunkBytes);
            final got = _read(info.dataOffset + consumed, n);
            consumed += n;
            out = got.length == chunkBytes ? got : _pad(got);
          } else {
            if (!ended) {
              ended = true;
              cfitLog('test input: end of file, feeding dither noise');
            }
            out = _dither();
          }
          controller.add(out);
        });
      },
      onCancel: () {
        timer?.cancel();
        _onClose?.call();
      },
    );
    return controller.stream;
  }

  /// A short final read, completed with dither so a chunk is always full.
  Uint8List _pad(Uint8List part) {
    final out = _dither();
    out.setRange(0, part.length, part);
    return out;
  }

  Uint8List _dither() {
    final out = Uint8List(chunkBytes);
    final view = ByteData.sublistView(out);
    for (var i = 0; i < out.length; i += 2) {
      view.setInt16(
          i,
          _noise.nextInt(2 * testFeedDitherAmplitude + 1) -
              testFeedDitherAmplitude,
          Endian.little);
    }
    return out;
  }
}

/// Decides whether the test file is the audio source, and opens it.
///
/// Active only when test-session recording is on AND [fileResolver] finds the
/// file AND its header is a supported format. A rejected file is logged and
/// the microphone is used, and the router label then says so.
class TestInputProbe {
  final Future<bool> Function() _enabled;
  final Future<File?> Function() _fileResolver;

  TestInputProbe({
    required Future<bool> Function() enabled,
    Future<File?> Function()? fileResolver,
  })  : _enabled = enabled,
        _fileResolver = fileResolver ?? _externalTestFile;

  /// The app's probe: the saved test-session setting and the file in the
  /// external files directory.
  factory TestInputProbe.production() => TestInputProbe(
        enabled: () async =>
            (await SettingsService().load()).testSessionRecordingEnabled,
      );

  static Future<File?> _externalTestFile() async {
    final dir = await getExternalStorageDirectory();
    if (dir == null) return null;
    final file = File('${dir.path}/$testInputFileName');
    return await file.exists() ? file : null;
  }

  String? _lastRejected;

  /// The header check of an active file, or null. Never throws.
  Future<({File file, TestWavInfo info})?> check() async {
    try {
      if (!await _enabled()) return null;
      final file = await _fileResolver();
      if (file == null) return null;
      final length = await file.length();
      final raf = await file.open();
      Uint8List head;
      try {
        head = await raf.read(math.min(length, 65536));
      } finally {
        await raf.close();
      }
      return (file: file, info: parseTestWavHeader(head, fileLength: length));
    } on FormatException catch (e) {
      final msg = e.message;
      if (_lastRejected != msg) {
        _lastRejected = msg;
        cfitLog('test input rejected, using the microphone: $msg');
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  Future<bool> isActive() async => await check() != null;

  /// The feed for a starting capture, or null when the source is not active.
  Future<TestAudioFeed?> open() async {
    final found = await check();
    if (found == null) return null;
    final raf = found.file.openSync();
    cfitLog('test input: feeding ${found.info.samples ~/ micSampleRateHz} s '
        'of $testInputFileName at real time');
    return TestAudioFeed(
      info: found.info,
      read: (offset, length) {
        raf.setPositionSync(offset);
        return raf.readSync(length);
      },
      onClose: raf.closeSync,
    );
  }
}
