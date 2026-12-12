import 'dart:convert';
import 'dart:io';

import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_transcription_service.dart';
import 'package:conversationfit/features/nuis/transcript_format.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/stt/speech_region_detector.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_engine.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:conversationfit/features/stt/wav_writer.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whisper_ggml/whisper_ggml.dart' show WhisperModel;

/// A constant-amplitude square wave. Used to fabricate valid PCM16 WAV audio
/// for fixture bundles and decode-fake output.
List<int> _wave(int count, int amp) =>
    List<int>.generate(count, (i) => i.isEven ? amp : -amp);

/// Segment canned by a test's fake STT seam.
const _cannedSegments = <SttSegment>[
  SttSegment(
    from: Duration(seconds: 0),
    to: Duration(seconds: 5),
    text: 'Hallo, wie geht es dir?',
  ),
  SttSegment(
    from: Duration(seconds: 5),
    to: Duration(seconds: 7),
    text: 'Mir geht es gut.',
  ),
];

void main() {
  group('NUITranscriptionService', () {
    late Directory support;
    late Directory cache;
    late Directory modelDir;
    late SttSerialChain chain;
    late DateTime clock;

    // en-dash (U+2013), matching transcript_format + NuiReader.
    const enDash = '–';

    // The `<model>-<quant>` label the injected engine (spec: defaultSttModel)
    // stamps into the transcript header — derived so it tracks the default
    // model instead of hardcoding it (tiny -> base).
    final modelLabel = '${defaultSttModel.model.modelName}'
        '-${defaultSttModel.quantization.fileSuffix}';

    setUp(() async {
      support = await Directory.systemTemp.createTemp('inc_txn_support_');
      cache = await Directory.systemTemp.createTemp('inc_txn_cache_');
      chain = SttSerialChain();
      clock = DateTime.utc(2100, 1, 1, 0, 5);

      // A pre-staged fake model so the engine's warmUp short-circuits without
      // touching the network or assets (same trick as whisper_stt_engine_test).
      modelDir = Directory('${support.path}/models');
      await modelDir.create();
      // Derive the slot name from defaultSttModel so this stays correct when
      // the default model changes (tiny -> base).
      await File('${modelDir.path}/${defaultSttModel.whisperGgmlFileName}')
          .writeAsBytes(const [0]);
      await File('${modelDir.path}/${defaultSttModel.whisperGgmlFileName}.variant')
          .writeAsString(defaultSttModel.quantization.fileSuffix);
    });

    tearDown(() async {
      if (await support.exists()) await support.delete(recursive: true);
      if (await cache.exists()) await cache.delete(recursive: true);
    });

    Directory bundleDir(String name) =>
        Directory('${support.path}/incidents/$name');

    Directory inboxDir() => Directory('${cache.path}/$sttInboxDirName');

    /// Writes a minimal fixture bundle the [NuiReader] can resolve:
    /// snapshot.json (with the audio-format label), transcript.txt, and an
    /// audio file matching that format.
    Future<void> writeBundle(
      String name, {
      required String audioFormat,
      required String transcript,
    }) async {
      final dir = bundleDir(name);
      await dir.create(recursive: true);
      await File('${dir.path}/snapshot.json').writeAsString(
        jsonEncode(<String, Object?>{
          'env_label': 'Restaurant',
          'audio_format': audioFormat,
        }),
      );
      await File('${dir.path}/transcript.txt').writeAsString(transcript);
      final ext = audioFormat == EncodeResult.formatWav ? 'wav' : 'm4a';
      // A `.wav` bundle is read in place by STT; a `.m4a` bundle is only ever
      // handed to the (fake) decode seam and is never WAV-parsed, so its
      // bytes stay opaque.
      final List<int> audioBytes = audioFormat == EncodeResult.formatWav
          ? buildPcm16WavBytes(samples: _wave(16000, 8000), sampleRateHz: 16000)
          : const [1, 2, 3, 4];
      await File('${dir.path}/audio.$ext').writeAsBytes(audioBytes);
    }

    /// Builds the fake STT engine the service will use: canned/failing
    /// segments, sharing the test's [chain] so the service's `chain.run`
    /// reentrantly runs `transcribeWavFile` inline.
    WhisperSttEngine engineWith(WhisperSegmentsCall segments) {
      final store = SttModelStore(
        modelDirResolver: () async => modelDir.path,
        downloadBytes: (_) async => throw 'must not download',
        loadAsset: (_) async => throw 'must not consult assets',
      );
      return WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: SttInbox(cacheDirResolver: () async => cache, chain: chain),
        chain: chain,
        segments: segments,
      );
    }

    NuiTranscriptionService serviceWith({
      required WhisperSegmentsCall segments,
      required NuiAudioDecodeCall decode,
      SpeechRegionDetector? detector,
    }) {
      final engine = engineWith(segments);
      return NuiTranscriptionService(
        supportDirResolver: () async => support,
        cacheDirResolver: () async => cache,
        engineProvider: () async => engine,
        decode: decode,
        clock: () => clock,
        chain: chain,
        // Explicit `null` ⇒ speech-region gating disabled (pass-through); the
        // gating group below injects a fake. The production Silero detector
        // needs the native runtime and cannot run on the host.
        detector: detector,
      );
    }

    /// A decode seam that writes a canned WAV to the requested output path
    /// and records the calls it saw.
    ({NuiAudioDecodeCall call, List<String> inputs}) recordingDecode() {
      final inputs = <String>[];
      Future<bool> decode({required File input, required File output}) async {
        inputs.add(input.path);
        await output.writeAsBytes(
          buildPcm16WavBytes(samples: _wave(16000, 8000), sampleRateHz: 16000),
        );
        return true;
      }

      return (call: decode, inputs: inputs);
    }

    test('m4a happy path: decodes, replaces transcript.txt, returns body',
        () async {
      const name = '21000101T000100Z-autodetected';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatAac,
        transcript: '# provisional: per-cycle transcript\n'
            '2100-01-01T00:00:00.000Z Musik\n',
      );

      String? wavSeenByStt;
      final decode = recordingDecode();
      final service = serviceWith(
        decode: decode.call,
        segments: ({required model, required audioPath, required language, required threads}) async {
          wavSeenByStt = audioPath;
          return _cannedSegments;
        },
      );

      final body = await service.transcribeBundle(name);

      // Decode ran against the bundle's own m4a, into the stt_inbox allowlist.
      expect(decode.inputs, ['${bundleDir(name).path}/audio.m4a']);
      expect(wavSeenByStt, '${inboxDir().path}/incident_decode.wav');

      final expectedBody =
          '[0:00${enDash}0:05] Hallo, wie geht es dir?\n'
          '[0:05${enDash}0:07] Mir geht es gut.\n';
      expect(body, expectedBody, reason: 'return value is header-stripped');

      final onDisk =
          await File('${bundleDir(name).path}/transcript.txt').readAsString();
      final header = onDisk.split('\n').first;
      expect(
        header,
        matches(RegExp('^# transcribed from audio: $modelLabel '
            r'2100-01-01T00:05:00\.000Z decode_ms=\d+$')),
      );
      expect(transcriptDecodeMsOf(onDisk), isNotNull);
      expect(onDisk.substring(header.length + 1), expectedBody);

      // Inbox swept, no partial tmp left behind.
      expect(inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty);
      expect(File('${bundleDir(name).path}/transcript.txt.tmp').existsSync(),
          isFalse);
    });

    // A recorded cycle's saved audio, transcribed
    // after the fact into its own file; the live transcript stays as it was.
    test('a recorded cycle is transcribed into review_transcript.txt',
        () async {
      final dir = Directory('${support.path}/sessions/s/c-speech_gated')
        ..createSync(recursive: true);
      await File('${dir.path}/transcript.txt').writeAsString('');
      await File('${dir.path}/audio.m4a').writeAsBytes(const [1, 2, 3, 4]);
      final decode = recordingDecode();
      final service = serviceWith(
        decode: decode.call,
        segments: ({required model, required audioPath, required language, required threads}) async =>
            _cannedSegments,
      );

      final body = await service.transcribeCycle(
        cycleDirPath: dir.path,
        audioPath: '${dir.path}/audio.m4a',
        audioFormat: EncodeResult.formatAac,
      );

      expect(decode.inputs, ['${dir.path}/audio.m4a']);
      expect(body, contains('Hallo, wie geht es dir?'));
      final review =
          await File('${dir.path}/review_transcript.txt').readAsString();
      expect(review, startsWith('# transcribed from audio: $modelLabel '));
      expect(await File('${dir.path}/transcript.txt').readAsString(), '');
      expect(inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty);
    });

    test('wav-fallback path: no decode, reads audio.wav in place', () async {
      const name = '21000101T000100Z-manualflag';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatWav,
        transcript: '# provisional: per-cycle transcript\n(silence)\n',
      );

      var decodeCalled = false;
      String? wavSeenByStt;
      final service = serviceWith(
        decode: ({required input, required output}) async {
          decodeCalled = true;
          return true;
        },
        segments: ({required model, required audioPath, required language, required threads}) async {
          wavSeenByStt = audioPath;
          return _cannedSegments;
        },
      );

      final body = await service.transcribeBundle(name);

      expect(decodeCalled, isFalse, reason: 'wav bundle skips decode');
      expect(wavSeenByStt, '${bundleDir(name).path}/audio.wav',
          reason: 'wav read in place, not copied to the inbox');
      expect(body, contains('Hallo, wie geht es dir?'));
      final onDisk =
          await File('${bundleDir(name).path}/transcript.txt').readAsString();
      expect(onDisk, startsWith('# transcribed from audio: $modelLabel '));
      expect(inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty);
    });

    test('decode failure leaves transcript.txt byte-identical, inbox empty',
        () async {
      const name = '21000101T000100Z-autodetected';
      const original = '# provisional: per-cycle transcript\n'
          '2100-01-01T00:00:00.000Z Musik\n';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatAac,
        transcript: original,
      );

      final service = serviceWith(
        decode: ({required input, required output}) async => false,
        segments: ({required model, required audioPath, required language, required threads}) async {
          fail('STT must not run when decode fails');
        },
      );

      await expectLater(
        service.transcribeBundle(name),
        throwsA(isA<NuiTranscriptionException>()),
      );

      final onDisk =
          await File('${bundleDir(name).path}/transcript.txt').readAsString();
      expect(onDisk, original, reason: 'provisional transcript untouched');
      expect(inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty);
      expect(File('${bundleDir(name).path}/transcript.txt.tmp').existsSync(),
          isFalse);
    });

    test('STT failure leaves transcript.txt byte-identical, inbox empty',
        () async {
      const name = '21000101T000100Z-autodetected';
      const original = '# provisional: per-cycle transcript\n'
          '2100-01-01T00:00:00.000Z Musik\n';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatAac,
        transcript: original,
      );

      final decode = recordingDecode();
      final service = serviceWith(
        decode: decode.call,
        segments: ({required model, required audioPath, required language, required threads}) async {
          throw StateError('whisper exploded');
        },
      );

      await expectLater(
        service.transcribeBundle(name),
        throwsA(isA<NuiTranscriptionException>()),
      );

      final onDisk =
          await File('${bundleDir(name).path}/transcript.txt').readAsString();
      expect(onDisk, original, reason: 'provisional transcript untouched');
      expect(inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty, reason: 'decoded wav swept even on STT failure');
      expect(File('${bundleDir(name).path}/transcript.txt.tmp').existsSync(),
          isFalse);
    });

    test('no words keep a quick transcript that holds some, byte-identical',
        () async {
      const name = '21000101T000100Z-autodetected';
      const original = '# provisional: per-cycle transcript\n'
          '2100-01-01T00:00:00.000Z Musik\n';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatAac,
        transcript: original,
      );

      final decode = recordingDecode();
      final service = serviceWith(
        decode: decode.call,
        segments: ({required model, required audioPath, required language, required threads}) async =>
            const [],
      );

      await expectLater(
        service.transcribeBundle(name),
        throwsA(isA<NuiTranscriptionException>()),
      );
      final onDisk =
          await File('${bundleDir(name).path}/transcript.txt').readAsString();
      expect(onDisk, original, reason: 'quick transcript kept');
      expect(File('${bundleDir(name).path}/transcript.txt.tmp').existsSync(),
          isFalse);
    });

    test('no words over an empty quick transcript are written as full',
        () async {
      const name = '21000101T000100Z-autodetected';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatAac,
        transcript: '# provisional: per-cycle transcript\n',
      );

      final decode = recordingDecode();
      final service = serviceWith(
        decode: decode.call,
        segments: ({required model, required audioPath, required language, required threads}) async =>
            const [],
      );

      expect(await service.transcribeBundle(name), '');
      final onDisk =
          await File('${bundleDir(name).path}/transcript.txt').readAsString();
      expect(onDisk, startsWith('# transcribed from audio: '));
    });

    test('legacy headerless bundle is upgraded to a full transcript',
        () async {
      const name = '21000101T000100Z-autodetected';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatAac,
        transcript: '2100-01-01T00:00:00.000Z old headerless line\n',
      );

      final decode = recordingDecode();
      final service = serviceWith(
        decode: decode.call,
        segments: ({required model, required audioPath, required language, required threads}) async =>
            _cannedSegments,
      );

      await service.transcribeBundle(name);

      final onDisk =
          await File('${bundleDir(name).path}/transcript.txt').readAsString();
      expect(onDisk, startsWith('# transcribed from audio: '));
      expect(onDisk, isNot(contains('old headerless line')));
    });

    test('empty-text segments are skipped', () async {
      const name = '21000101T000100Z-autodetected';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatAac,
        transcript: '# provisional: per-cycle transcript\n',
      );

      final decode = recordingDecode();
      final service = serviceWith(
        decode: decode.call,
        segments: ({required model, required audioPath, required language, required threads}) async =>
            const [
          SttSegment(
              from: Duration(seconds: 0),
              to: Duration(seconds: 2),
              text: '  '),
          SttSegment(
              from: Duration(seconds: 2),
              to: Duration(seconds: 4),
              text: 'Ja.'),
        ],
      );

      final body = await service.transcribeBundle(name);
      expect(body, '[0:02${enDash}0:04] Ja.\n',
          reason: 'blank segment dropped, non-blank kept');
    });

    test('re-running an already-full bundle re-transcribes (retry semantics)',
        () async {
      const name = '21000101T000100Z-autodetected';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatAac,
        transcript:
            '# transcribed from audio: tiny-q5_1 2100-01-01T00:03:00.000Z\n'
            '[0:00${enDash}0:03] alte Fassung\n',
      );

      final decode = recordingDecode();
      final service = serviceWith(
        decode: decode.call,
        segments: ({required model, required audioPath, required language, required threads}) async =>
            _cannedSegments,
      );

      final body = await service.transcribeBundle(name);
      expect(body, contains('Hallo, wie geht es dir?'));
      final onDisk =
          await File('${bundleDir(name).path}/transcript.txt').readAsString();
      expect(onDisk, isNot(contains('alte Fassung')),
          reason: 'the service re-transcribes regardless of prior state');
      expect(onDisk, contains('2100-01-01T00:05:00.000Z'),
          reason: 'header carries the new run timestamp');
    });

    test('minute-boundary offsets format as m:ss', () async {
      const name = '21000101T000100Z-autodetected';
      await writeBundle(
        name,
        audioFormat: EncodeResult.formatAac,
        transcript: '# provisional: per-cycle transcript\n',
      );

      final decode = recordingDecode();
      final service = serviceWith(
        decode: decode.call,
        segments: ({required model, required audioPath, required language, required threads}) async =>
            const [
          SttSegment(
            from: Duration(minutes: 1, seconds: 5),
            to: Duration(minutes: 12, seconds: 0),
            text: 'lang',
          ),
        ],
      );

      final body = await service.transcribeBundle(name);
      expect(body, '[1:05${enDash}12:00] lang\n');
    });

    test('review-path spec is driven by reviewSttModel, not the live sttModel',
        () {
      // Distinct live vs review models: the review path must pick the review
      // model. reviewSttSpec is the wiring the default engine uses.
      const settings = AppSettings(
        nuiPersistenceEnabled: true,
        sttModel: WhisperModel.base,
        reviewSttModel: WhisperModel.small,
        sttVariant: SttQuantization.q8_0,
      );
      final spec = NuiTranscriptionService.reviewSttSpec(settings);
      expect(spec.model, WhisperModel.small,
          reason: 'review path takes reviewSttModel, not sttModel');
      expect(spec.model, isNot(WhisperModel.base),
          reason: 'the live model must not leak into the review path');
      expect(spec.quantization, SttQuantization.q8_0,
          reason: 'quantization is the shared sttVariant');
    });

    group('VAD speech-region gating (fake detector)', () {
      // A lead-in segment (in the non-speech region) and a later real-speech
      // segment, plus one that only partially overlaps a region boundary.
      const gatingSegments = <SttSegment>[
        SttSegment(
          from: Duration(seconds: 0),
          to: Duration(seconds: 5),
          text: 'noise lead-in hallucination',
        ),
        SttSegment(
          from: Duration(seconds: 18),
          to: Duration(seconds: 22),
          text: 'partially overlapping onset',
        ),
        SttSegment(
          from: Duration(seconds: 22),
          to: Duration(seconds: 26),
          text: 'clearly in the speech region',
        ),
      ];

      test('segments outside all regions dropped; overlapping ones kept — '
          'and the detector is handed the decoded wav path', () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatAac,
          transcript: '# provisional: per-cycle transcript\n',
        );

        // Speech only from 0:20; the 0:00–0:05 lead-in is non-speech.
        final detector = FakeSpeechRegionDetector(const [
          SpeechRegion(start: Duration(seconds: 20), end: Duration(seconds: 30)),
        ]);
        final decode = recordingDecode();
        final service = serviceWith(
          decode: decode.call,
          detector: detector,
          segments: ({required model, required audioPath, required language, required threads}) async =>
              gatingSegments,
        );

        final body = await service.transcribeBundle(name);

        expect(body, isNot(contains('noise lead-in hallucination')),
            reason: 'the 0:00–0:05 lead-in falls outside every region');
        expect(body, contains('partially overlapping onset'),
            reason: 'overlap (18–22 vs 20–30), not containment, keeps it');
        expect(body, contains('clearly in the speech region'));
        // The detector re-reads the same already-decoded wav STT used.
        expect(detector.seenWavPaths, ['${inboxDir().path}/incident_decode.wav']);
      });

      test('trailing segment with minority speech survives the absolute '
          'overlap gate', () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatAac,
          transcript: '# provisional: per-cycle transcript\n',
        );

        // Two synthetic regions total 2 s of speech in a 10 s segment.
        // The absolute overlap keeps it even though speech is not a majority.
        final detector = FakeSpeechRegionDetector(const [
          SpeechRegion(
            start: Duration(seconds: 1),
            end: Duration(seconds: 2),
          ),
          SpeechRegion(
            start: Duration(seconds: 4),
            end: Duration(seconds: 5),
          ),
        ]);
        final service = serviceWith(
          decode: recordingDecode().call,
          detector: detector,
          segments: ({required model, required audioPath, required language, required threads}) async =>
              const [
            SttSegment(
              from: Duration.zero,
              to: Duration(seconds: 10),
              text: 'synthetic speech followed by silence',
            ),
          ],
        );

        final body = await service.transcribeBundle(name);
        expect(body, contains('synthetic speech followed by silence'),
            reason: '2 s of speech meets the absolute overlap threshold '
                'despite covering only 20% of the segment');
      });

      test('a segment grazing a region below the floor is still dropped',
          () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatAac,
          transcript: '# provisional: per-cycle transcript\n',
        );

        // 400 ms of speech in a 10 s segment: 4 %, and under the absolute
        // floor - the ambient-noise hallucination case the gate exists for.
        final service = serviceWith(
          decode: recordingDecode().call,
          detector: FakeSpeechRegionDetector(const [
            SpeechRegion(
              start: Duration(milliseconds: 9600),
              end: Duration(milliseconds: 10000),
            ),
          ]),
          segments: ({required model, required audioPath, required language, required threads}) async =>
              const [
            SttSegment(
              from: Duration.zero,
              to: Duration(seconds: 10),
              text: 'noise hallucination that only grazes speech',
            ),
          ],
        );

        final body = await service.transcribeBundle(name);
        expect(body, isEmpty,
            reason: 'below both the majority bar and the absolute floor');
      });

      test('a segment carrying exactly the floor of speech is kept', () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatAac,
          transcript: '# provisional: per-cycle transcript\n',
        );

        // 500 ms in a 10 s segment: 5 %, exactly the floor.
        final service = serviceWith(
          decode: recordingDecode().call,
          detector: FakeSpeechRegionDetector(const [
            SpeechRegion(
              start: Duration(milliseconds: 9500),
              end: Duration(milliseconds: 10000),
            ),
          ]),
          segments: ({required model, required audioPath, required language, required threads}) async =>
              const [
            SttSegment(
              from: Duration.zero,
              to: Duration(seconds: 10),
              text: 'a short utterance at the end of a long window',
            ),
          ],
        );

        final body = await service.transcribeBundle(name);
        expect(body, contains('a short utterance at the end of a long window'),
            reason: 'the floor is inclusive');
      });

      test('empty regions ⇒ all segments dropped ⇒ header-only transcript, '
          'no throw', () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatAac,
          transcript: '# provisional: per-cycle transcript\n',
        );

        final decode = recordingDecode();
        final service = serviceWith(
          decode: decode.call,
          detector: FakeSpeechRegionDetector(const []),
          segments: ({required model, required audioPath, required language, required threads}) async =>
              _cannedSegments,
        );

        final body = await service.transcribeBundle(name);
        expect(body, isEmpty, reason: 'no segment overlaps a (nonexistent) '
            'speech region');
        final onDisk =
            await File('${bundleDir(name).path}/transcript.txt').readAsString();
        expect(
          onDisk,
          matches(RegExp('^# transcribed from audio: $modelLabel '
              r'2100-01-01T00:05:00\.000Z decode_ms=\d+\n$')),
          reason: 'header-only file, body empty — non-speech produced no text',
        );
      });

      test('detector null ⇒ pass-through (all segments kept)', () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatAac,
          transcript: '# provisional: per-cycle transcript\n',
        );

        final decode = recordingDecode();
        final service = serviceWith(
          decode: decode.call,
          detector: null,
          segments: ({required model, required audioPath, required language, required threads}) async =>
              gatingSegments,
        );

        final body = await service.transcribeBundle(name);
        expect(body, contains('noise lead-in hallucination'));
        expect(body, contains('partially overlapping onset'));
        expect(body, contains('clearly in the speech region'));
      });

      test('detector throws ⇒ graceful pass-through (all kept, no exception)',
          () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatAac,
          transcript: '# provisional: per-cycle transcript\n',
        );

        final decode = recordingDecode();
        final service = serviceWith(
          decode: decode.call,
          detector: ThrowingSpeechRegionDetector('device VAD blew up'),
          segments: ({required model, required audioPath, required language, required threads}) async =>
              gatingSegments,
        );

        // No exception surfaces; every segment survives (un-gated fallback).
        final body = await service.transcribeBundle(name);
        expect(body, contains('noise lead-in hallucination'));
        expect(body, contains('partially overlapping onset'));
        expect(body, contains('clearly in the speech region'));
      });
    });

    group('in-flight de-duplication', () {
      test('overlapping calls for the same bundle share one decode',
          () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatWav,
          transcript: '# provisional: per-cycle transcript\n(silence)\n',
        );

        var sttCalls = 0;
        final service = serviceWith(
          decode: ({required input, required output}) async => true,
          segments: ({required model, required audioPath, required language, required threads}) async {
            sttCalls++;
            return _cannedSegments;
          },
        );

        final first = service.transcribeBundle(name);
        final second = service.transcribeBundle(name);
        expect(identical(first, second), isTrue,
            reason: 'a decode already in flight for this bundle is joined, '
                'not duplicated');

        final results = await Future.wait([first, second]);
        expect(results[0], results[1]);
        expect(sttCalls, 1);
      });

      test(
          'a later call for the same name, after the first finished, runs a '
          'fresh decode', () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatWav,
          transcript: '# provisional: per-cycle transcript\n(silence)\n',
        );

        var sttCalls = 0;
        final service = serviceWith(
          decode: ({required input, required output}) async => true,
          segments: ({required model, required audioPath, required language, required threads}) async {
            sttCalls++;
            return _cannedSegments;
          },
        );

        await service.transcribeBundle(name);
        await service.transcribeBundle(name);

        expect(sttCalls, 2,
            reason: 'de-duplication only joins overlapping calls, a '
                'sequential retry still runs its own decode');
      });

      test(
          'overlapping calls for different bundle names both run, on the '
          'shared chain', () async {
        const nameA = '21000101T000100Z-autodetected';
        const nameB = '21000101T000200Z-autodetected';
        await writeBundle(nameA,
            audioFormat: EncodeResult.formatWav,
            transcript: '# provisional: per-cycle transcript\n(silence)\n');
        await writeBundle(nameB,
            audioFormat: EncodeResult.formatWav,
            transcript: '# provisional: per-cycle transcript\n(silence)\n');

        final seenPaths = <String>[];
        final service = serviceWith(
          decode: ({required input, required output}) async => true,
          segments: ({required model, required audioPath, required language, required threads}) async {
            seenPaths.add(audioPath);
            return _cannedSegments;
          },
        );

        final results = await Future.wait([
          service.transcribeBundle(nameA),
          service.transcribeBundle(nameB),
        ]);

        expect(results, everyElement(isNotEmpty));
        expect(seenPaths, unorderedEquals([
          '${bundleDir(nameA).path}/audio.wav',
          '${bundleDir(nameB).path}/audio.wav',
        ]));
      });
    });

    group('on-demand Turbo run', () {
      final turbo = NuiTranscriptionService.turboSpec;

      Future<NuiTranscriptionService> turboService(
          List<WhisperModel> modelsSeen) async {
        // A pre-staged fake Turbo model: warmUp finds it and downloads nothing.
        await File('${modelDir.path}/${turbo.whisperGgmlFileName}')
            .writeAsBytes(const [0]);
        await File('${modelDir.path}/${turbo.whisperGgmlFileName}.variant')
            .writeAsString(turbo.effectiveQuantization.fileSuffix);
        final store = SttModelStore(
          modelDirResolver: () async => modelDir.path,
          downloadBytes: (_) async => throw 'must not download',
          loadAsset: (_) async => throw 'must not consult assets',
        );
        final engine = WhisperSttEngine(
          spec: turbo,
          store: store,
          inbox: SttInbox(cacheDirResolver: () async => cache, chain: chain),
          chain: chain,
          segments: ({required model, required audioPath, required language, required threads}) async {
            modelsSeen.add(model);
            return _cannedSegments;
          },
        );
        return NuiTranscriptionService(
          supportDirResolver: () async => support,
          cacheDirResolver: () async => cache,
          // The review engine must NOT be used by a Turbo run.
          engineProvider: () async => throw 'review engine must not be used',
          turboEngineProvider: () async => engine,
          modelStaged: (spec) async => spec.model == WhisperModel.turbo,
          clock: () => clock,
          chain: chain,
          detector: null,
        );
      }

      test('the spec is Turbo with q5_0', () {
        expect(turbo.model, WhisperModel.turbo);
        expect(turbo.effectiveQuantization, SttQuantization.q5_0);
        expect(NuiTranscriptionService.turboLabel, 'large-v3-turbo-q5_0');
      });

      test('a bundle is transcribed with Turbo and the header names it',
          () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(name,
            audioFormat: EncodeResult.formatWav,
            transcript: '# transcribed from audio: small-q5_1 x\n'
                '[0:00${enDash}0:02] old\n');
        final seen = <WhisperModel>[];
        final service = await turboService(seen);
        expect(await service.isTurboModelStaged(), true);

        final body = await service.transcribeBundleWithTurbo(name);

        expect(seen, [WhisperModel.turbo]);
        expect(body, contains('Hallo, wie geht es dir?'));
        final onDisk = await File(
                '${bundleDir(name).path}/${NuiReader.turboTranscriptName}')
            .readAsString();
        expect(
            onDisk.split('\n').first,
            matches(RegExp('^# transcribed from audio: large-v3-turbo-q5_0 '
                r'2100-01-01T00:05:00\.000Z decode_ms=\d+$')));
        // The small transcript is kept, not replaced.
        final small =
            await File('${bundleDir(name).path}/transcript.txt').readAsString();
        expect(small, contains('small-q5_1'));
        expect(small, contains('old'));
      });

      test('a cycle Turbo transcript gets its own file beside the review one',
          () async {
        final cycleDir = Directory('${support.path}/cycle')..createSync();
        File('${cycleDir.path}/review_transcript.txt')
            .writeAsStringSync('# transcribed from audio: small-q5_1 x\nkept\n');
        final wav = File('${cycleDir.path}/audio.wav')
          ..writeAsBytesSync(buildPcm16WavBytes(
              samples: _wave(16000, 8000), sampleRateHz: 16000));
        final seen = <WhisperModel>[];
        final service = await turboService(seen);

        await service.transcribeCycleWithTurbo(
          cycleDirPath: cycleDir.path,
          audioPath: wav.path,
          audioFormat: EncodeResult.formatWav,
        );

        expect(seen, [WhisperModel.turbo]);
        final turboRaw =
            File('${cycleDir.path}/transcript_turbo.txt').readAsStringSync();
        expect(turboRaw.split('\n').first, contains('large-v3-turbo-q5_0'));
        expect(transcriptDecodeMsOf(turboRaw), isNotNull);
        expect(File('${cycleDir.path}/review_transcript.txt')
            .readAsStringSync(), contains('kept'));
      });

      test('a model that cannot be staged fails with a readable error',
          () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(name,
            audioFormat: EncodeResult.formatWav, transcript: '');
        final service = NuiTranscriptionService(
          supportDirResolver: () async => support,
          cacheDirResolver: () async => cache,
          turboEngineProvider: () async => WhisperSttEngine(
            spec: turbo,
            store: SttModelStore(
              modelDirResolver: () async => modelDir.path,
              downloadBytes: (_) async => throw 'offline',
              loadAsset: (_) async => throw 'no assets',
            ),
            inbox: SttInbox(cacheDirResolver: () async => cache, chain: chain),
            chain: chain,
          ),
          chain: chain,
          detector: null,
        );
        await expectLater(service.transcribeBundleWithTurbo(name),
            throwsA(isA<NuiTranscriptionException>()));
      });
    });
  });
}
