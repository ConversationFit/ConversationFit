import 'dart:async';
import 'dart:typed_data';

import 'package:conversationfit/detection_engine.dart';
import 'package:conversationfit/features/audio_capture/mic_recorder.dart';
import 'package:conversationfit/features/audio_capture/mic_route.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';

/// Stand-in for the `record` package's [AudioRecorder] that hands out a
/// stream the TEST drives, the only way to reproduce a mic stream dying,
/// which on a device is the plugin erroring or closing its own controller.
/// Only the four members [MicRecorder] actually calls are implemented; the
/// rest of the plugin's wide surface is left to the implicit `noSuchMethod`
/// forwarders rather than stubbed one member at a time.
class _FakeAudioRecorder implements AudioRecorder {
  /// Every stream handed out so far, newest last, so a test can drive the
  /// current one and a restart test can prove the old one is let go.
  final controllers = <StreamController<Uint8List>>[];

  int stopCount = 0;

  /// The real `AudioRecorder.startStream` stops the previous record stream on
  /// its way in, which closes the controller a stale listener is attached to.
  /// Set false to model a plugin that does NOT clean up after itself. That
  /// is what pins [MicRecorder]'s own half of the contract, that a restart
  /// abandons the old stream rather than relying on someone else to.
  bool closePreviousStream;

  _FakeAudioRecorder({this.closePreviousStream = true});

  /// The config of the most recent [startStream], so a test can pin what this
  /// recorder actually asks the platform for.
  RecordConfig? lastConfig;

  StreamController<Uint8List> get current => controllers.last;

  @override
  Future<bool> hasPermission({bool request = true}) async => true;

  @override
  Future<Stream<Uint8List>> startStream(RecordConfig config) async {
    lastConfig = config;
    // Not awaited: a single-subscription controller whose listener was
    // already cancelled never settles its `done` future here.
    if (closePreviousStream &&
        controllers.isNotEmpty &&
        !controllers.last.isClosed) {
      unawaited(controllers.last.close());
    }
    final controller = StreamController<Uint8List>();
    controllers.add(controller);
    return controller.stream;
  }

  @override
  Future<String?> stop() async {
    stopCount++;
    return null;
  }

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The engine's production watchdog threshold, so these tests exercise the
/// value that actually ships rather than a convenient one.
const Duration _gap = DetectionEngine.maxSilentStreamGap;

/// The smallest buffer `RingBuffer` accepts (its 60 s floor), at the one
/// sample rate `MicRecorder` allows.
RingBuffer _buffer() => RingBuffer(
    windowSize: const Duration(seconds: 60), sampleRateHz: micSampleRateHz);

/// Redirects `debugPrint` into a list for the duration of one test, so the
/// stream-death log line can be asserted.
List<String> _captureDebugPrint() {
  final lines = <String>[];
  final original = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) => lines.add(message ?? '');
  addTearDown(() => debugPrint = original);
  return lines;
}

Uint8List _pcm(List<int> samples) {
  final bytes = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    bytes.setInt16(i * 2, samples[i], Endian.little);
  }
  return bytes.buffer.asUint8List();
}

void main() {
  group('pcm16leBytesToSamples', () {
    test('decodes little-endian signed 16-bit samples', () {
      // 0x0001 (=1), 0x00FF (=-256 as signed LE: 0xFF00), 0xFFFF (=-1)
      final bytes = Uint8List.fromList([
        0x01, 0x00, // 1
        0x00, 0xFF, // -256
        0xFF, 0xFF, // -1
      ]);
      expect(pcm16leBytesToSamples(bytes).toList(), [1, -256, -1]);
    });

    test('drops a trailing odd byte', () {
      final bytes = Uint8List.fromList([0x01, 0x00, 0xAB]);
      expect(pcm16leBytesToSamples(bytes).toList(), [1]);
    });

    test('empty input yields no samples', () {
      expect(pcm16leBytesToSamples(Uint8List(0)).toList(), isEmpty);
    });

    test('handles full sample range without overflow', () {
      // Min and max for int16.
      final bytes = Uint8List.fromList([
        0x00, 0x80, // -32768
        0xFF, 0x7F, // 32767
      ]);
      expect(pcm16leBytesToSamples(bytes).toList(), [-32768, 32767]);
    });
  });

  group('no audio from a Bluetooth input', () {
    const bt = MicChoice(
        kind: MicKind.hearingAid,
        name: 'Aid',
        method: MicRouteMethod.sco,
        inputDeviceId: 10,
        routeDeviceId: 10,
        address: 'AA:01');
    final oneSecond = micSampleRateHz;

    Future<(MicRecorder, _FakeAudioRecorder, List<int>)> open(
        MicChoice choice) async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final rec = MicRecorder(buffer: _buffer(), recorder: plugin);
      final calls = <int>[];
      rec.onNoAudio = () => calls.add(1);
      rec.useInput(choice);
      await rec.start();
      return (rec, plugin, calls);
    }

    test('3 s of exact zeros is reported once', () async {
      final (_, plugin, calls) = await open(bt);
      for (var i = 0; i < 5; i++) {
        plugin.current.add(_pcm(List<int>.filled(oneSecond, 0)));
      }
      await Future<void>.delayed(Duration.zero);
      expect(calls, hasLength(1));
    });

    test('one non-zero sample means the input is alive', () async {
      final (_, plugin, calls) = await open(bt);
      plugin.current.add(_pcm([...List<int>.filled(oneSecond - 1, 0), 3]));
      for (var i = 0; i < 4; i++) {
        plugin.current.add(_pcm(List<int>.filled(oneSecond, 0)));
      }
      await Future<void>.delayed(Duration.zero);
      expect(calls, isEmpty);
    });

    test('the phone mic is never reported', () async {
      final (_, plugin, calls) = await open(MicChoice.phone);
      for (var i = 0; i < 5; i++) {
        plugin.current.add(_pcm(List<int>.filled(oneSecond, 0)));
      }
      await Future<void>.delayed(Duration.zero);
      expect(calls, isEmpty);
    });
  });

  group('the recording config', () {
    test('the stream is opened as 16 kHz mono PCM16', () async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      await MicRecorder(buffer: _buffer(), recorder: plugin).start();

      expect(plugin.lastConfig?.encoder, AudioEncoder.pcm16bits);
      expect(plugin.lastConfig?.sampleRate, micSampleRateHz);
      expect(plugin.lastConfig?.numChannels, micChannels);
    });

    // The plugin default is
    // `AudioInterruptionMode.pause`, under which record_android 1.5.1 requests
    // permanent AUDIOFOCUS_GAIN on every start (killing another app's
    // playback) and pauses the recorder thread on ANY focus loss, without ever
    // resuming. That pause is freeze mode 2: it fires no event on the PCM
    // stream, so `isRecording` stays true and the buffer simply never advances
    // again. Nothing in this suite can observe the platform side of that, so
    // the config value is pinned here directly.
    test('audio interruption is NONE, so capture never takes or yields focus',
        () async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      await MicRecorder(buffer: _buffer(), recorder: plugin).start();

      expect(plugin.lastConfig?.audioInterruption, AudioInterruptionMode.none);
    });

    // VOICE_RECOGNITION is the speech-tuned source used by this pipeline.
    // Platform behaviour is unobservable here, so pin the config directly.
    test('the android audio source is VOICE_RECOGNITION, not the default MIC',
        () async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      await MicRecorder(buffer: _buffer(), recorder: plugin).start();

      expect(plugin.lastConfig?.androidConfig.audioSource,
          AndroidAudioSource.voiceRecognition);
    });

    test('a restart re-opens the stream with the same config', () async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final recorder = MicRecorder(buffer: _buffer(), recorder: plugin);
      await recorder.start();
      await plugin.current.close();
      await pumpEventQueue();
      await recorder.start();

      expect(plugin.controllers, hasLength(2));
      expect(plugin.lastConfig?.audioInterruption, AudioInterruptionMode.none);
    });
  });

  // A dead mic stream can leave capture reporting recording with a frozen
  // buffer. The recorder must report and log stream errors and closures.
  group('a dying mic stream', () {
    test('a stream ERROR marks the recorder not recording and logs it',
        () async {
      final logs = _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final recorder = MicRecorder(buffer: _buffer(), recorder: plugin);
      await recorder.start();
      expect(recorder.isRecording, isTrue);

      plugin.current.addError(StateError('mic seized by another app'));
      await pumpEventQueue();

      expect(recorder.isRecording, isFalse);
      expect(logs.join('\n'), contains('mic seized by another app'));
    });

    test('a cleanly CLOSED stream marks the recorder not recording and logs it',
        () async {
      final logs = _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final recorder = MicRecorder(buffer: _buffer(), recorder: plugin);
      await recorder.start();

      await plugin.current.close();
      await pumpEventQueue();

      expect(recorder.isRecording, isFalse);
      expect(logs.join('\n'), contains('mic stream closed'));
    });

    test('a deliberate stop does not log a stream death', () async {
      final logs = _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final recorder = MicRecorder(buffer: _buffer(), recorder: plugin);
      await recorder.start();

      await recorder.stop();
      await pumpEventQueue();

      expect(recorder.isRecording, isFalse);
      expect(logs, isEmpty);
    });

    test('stop after a dead stream still releases the plugin and clears the '
        'buffer', () async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final buffer = _buffer();
      final recorder = MicRecorder(buffer: buffer, recorder: plugin);
      await recorder.start();
      plugin.current.add(_pcm(const [1, 2, 3, 4]));
      await pumpEventQueue();
      expect(buffer.filledSamples, 4);

      plugin.current.addError(StateError('stream died'));
      await pumpEventQueue();
      await recorder.stop();

      // The `!_started` early return used to skip all of this for exactly
      // the session that most needs the mic handed back.
      expect(plugin.stopCount, 1);
      expect(buffer.filledSamples, 0);
    });

    test('a dead stream can be restarted, and the new stream feeds the buffer',
        () async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final buffer = _buffer();
      final recorder = MicRecorder(buffer: buffer, recorder: plugin);
      await recorder.start();
      // Killed by a clean CLOSE, the case that had no handler at all: the
      // restart below is reachable only because `_started` is false by now.
      // With `_started` still true, `start()`'s own guard turned a restart
      // into a silent no-op on a stream that no longer existed.
      await plugin.current.close();
      await pumpEventQueue();
      expect(recorder.isRecording, isFalse);

      await recorder.start();
      await pumpEventQueue();

      expect(recorder.isRecording, isTrue);
      expect(plugin.controllers, hasLength(2));
      plugin.current.add(_pcm(const [7, 7]));
      await pumpEventQueue();
      expect(buffer.filledSamples, 2);
    });

    test('a restart clears staleness even though no byte has arrived yet',
        () async {
      _captureDebugPrint();
      var clock = DateTime(2026, 8, 1, 12);
      final plugin = _FakeAudioRecorder();
      final recorder =
          MicRecorder(buffer: _buffer(), recorder: plugin, now: () => clock);
      await recorder.start();
      clock = clock.add(const Duration(seconds: 5));
      expect(recorder.isStale(threshold: _gap), isTrue);

      // Stop first, because in this mode `_started` is still true and
      // `start()` alone would short-circuit. This is the sequence the engine
      // runs as its one restart attempt.
      await recorder.stop();
      await recorder.start();

      expect(recorder.isStale(threshold: _gap), isFalse);
      expect(recorder.lastBytesAt, clock);
    });

    test('a restart abandons the old stream even if the plugin leaves it open',
        () async {
      _captureDebugPrint();
      // The real plugin closes the previous stream for us; not depending on
      // that is this recorder's own business, because a stale listener is
      // still wired to the same buffer and the same `_started` flag.
      final plugin = _FakeAudioRecorder(closePreviousStream: false);
      final buffer = _buffer();
      final recorder = MicRecorder(buffer: buffer, recorder: plugin);
      await recorder.start();
      final abandoned = plugin.current;
      abandoned.addError(StateError('stream died'));
      await pumpEventQueue();
      await recorder.start();
      await pumpEventQueue();

      // Neither a late byte nor a late close from the stream we walked away
      // from may reach the live one.
      abandoned.add(_pcm(const [1, 2, 3, 4]));
      await abandoned.close();
      await pumpEventQueue();

      expect(recorder.isRecording, isTrue);
      expect(buffer.filledSamples, 0);
    });
  });

  // A stream can stop delivering bytes while remaining open and reporting
  // recording. Byte freshness detects this without an error or close event.
  group('the byte-freshness watchdog', () {
    test('a stream that stops delivering goes stale while still "recording"',
        () async {
      _captureDebugPrint();
      var clock = DateTime(2026, 8, 1, 12);
      final plugin = _FakeAudioRecorder();
      final recorder =
          MicRecorder(buffer: _buffer(), recorder: plugin, now: () => clock);
      await recorder.start();
      plugin.current.add(_pcm(const [1, 2]));
      await pumpEventQueue();
      expect(recorder.lastBytesAt, clock);
      expect(recorder.isStale(threshold: _gap), isFalse);

      clock = clock.add(const Duration(seconds: 5));

      // Neither handler fired, so the recording flag alone cannot detect it.
      expect(recorder.isRecording, isTrue);
      expect(recorder.isStale(threshold: _gap), isTrue);
    });

    test('a single delivery clears staleness', () async {
      _captureDebugPrint();
      var clock = DateTime(2026, 8, 1, 12);
      final plugin = _FakeAudioRecorder();
      final recorder =
          MicRecorder(buffer: _buffer(), recorder: plugin, now: () => clock);
      await recorder.start();
      clock = clock.add(const Duration(seconds: 5));
      expect(recorder.isStale(threshold: _gap), isTrue);

      plugin.current.add(_pcm(const [3, 4]));
      await pumpEventQueue();

      expect(recorder.isStale(threshold: _gap), isFalse);
      expect(recorder.lastBytesAt, clock);
    });

    test('a stream that has only just opened is never instantly stale',
        () async {
      _captureDebugPrint();
      final clock = DateTime(2026, 8, 1, 12);
      final plugin = _FakeAudioRecorder();
      final recorder =
          MicRecorder(buffer: _buffer(), recorder: plugin, now: () => clock);

      // Stale before anything is streaming would be a false alarm on every
      // first cycle, so a source with no stream makes no staleness claim.
      expect(recorder.isStale(threshold: _gap), isFalse);
      await recorder.start();
      expect(recorder.isStale(threshold: _gap), isFalse);
      expect(recorder.lastBytesAt, clock);
    });

    test('stopping drops the freshness stamp', () async {
      _captureDebugPrint();
      final clock = DateTime(2026, 8, 1, 12);
      final plugin = _FakeAudioRecorder();
      final recorder =
          MicRecorder(buffer: _buffer(), recorder: plugin, now: () => clock);
      await recorder.start();

      await recorder.stop();

      expect(recorder.lastBytesAt, isNull);
      expect(recorder.isStale(threshold: _gap), isFalse);
    });
  });

  group('switchInput', () {
    const headset = MicChoice(
      kind: MicKind.bluetoothHeadset,
      name: 'Jabra',
      method: MicRouteMethod.sco,
      inputDeviceId: 10,
      routeDeviceId: 10,
      address: 'BB:01',
    );

    test('moves a running stream and keeps the buffer', () async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final buffer = _buffer();
      final recorder = MicRecorder(buffer: buffer, recorder: plugin);
      await recorder.start();
      plugin.current.add(_pcm(List<int>.filled(1600, 7)));
      await pumpEventQueue();
      final before = buffer.filledSamples;
      expect(before, 1600);

      await recorder.switchInput(headset);

      expect(plugin.controllers, hasLength(2));
      expect(plugin.stopCount, 1);
      expect(buffer.filledSamples, before, reason: 'the switch keeps the audio');
      expect(recorder.isRecording, isTrue);
      expect(plugin.lastConfig?.androidConfig.audioSource,
          AndroidAudioSource.voiceRecognition);
      expect(plugin.lastConfig?.device?.id, '10');
      expect(plugin.lastConfig?.sampleRate, micSampleRateHz);

      plugin.current.add(_pcm(List<int>.filled(160, 9)));
      await pumpEventQueue();
      expect(buffer.filledSamples, before + 160);
    });

    test('before start only sets the input the start opens', () async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final recorder = MicRecorder(buffer: _buffer(), recorder: plugin);
      recorder.useInput(headset);
      expect(plugin.controllers, isEmpty);
      await recorder.start();
      expect(plugin.lastConfig?.device?.id, '10');
      await recorder.switchInput(MicChoice.phone);
      expect(plugin.lastConfig?.device, isNull);
      expect(plugin.lastConfig?.androidConfig.audioSource,
          AndroidAudioSource.voiceRecognition);
    });

    test('a stopped recorder does not open a stream on switch', () async {
      _captureDebugPrint();
      final plugin = _FakeAudioRecorder();
      final recorder = MicRecorder(buffer: _buffer(), recorder: plugin);
      await recorder.switchInput(headset);
      expect(plugin.controllers, isEmpty);
      expect(recorder.config.device?.id, '10');
    });
  });
}
