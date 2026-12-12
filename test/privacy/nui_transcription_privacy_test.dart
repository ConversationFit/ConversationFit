import 'dart:convert';
import 'dart:io';

import 'package:conversationfit/features/nuis/nui_transcription_service.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/stt/speech_region_detector.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_engine.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:conversationfit/features/stt/wav_writer.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'disk_write_audit.dart';
import 'network_audit.dart';

/// Review-time re-transcription extends the two-branch persistence matrix
/// (nui_persistence_matrix_test.dart). Re-transcription is allowed regardless of the capture
/// switch, but must stay confined to the target bundle's own directory plus
/// the STT `stt_inbox/` allowlist.
///
/// This drives the REAL [NuiTranscriptionService.transcribeBundle]
/// against a persisted fixture bundle written directly to a temp
/// `<support>/incidents/<name>/` tree (mirroring
/// nui_transcription_service_test.dart's fixture), with the same
/// instrumented seams that unit test uses:
///
///   - a recording `decode` fake that writes only to the exact output path
///     the service hands it, and records both the input it was asked to
///     decode and the output path it was told to write — proving reads
///     resolve only to the bundle's own audio and writes land only inside
///     the inbox allowlist;
///   - a `segments` fake that records the WAV path the service handed to
///     STT — proving the transcribed audio is either the bundle's own
///     `audio.wav` (in-place) or the inbox-decoded copy, never anything
///     else.
///
/// A [DiskWriteAudit] wrapped around every run independently proves the
/// negative: no write of any kind escapes {bundle dir, `stt_inbox/`}, on
/// both the success path (asserting the `.tmp` + `rename` atomic replace
/// lands exactly on the bundle's `transcript.txt`) and the failure paths
/// (asserting zero bundle-dir writes — the provisional transcript is left
/// untouched, per nui_transcription_service_test.dart's own coverage).
/// A [NetworkAudit] wrapped around the same run proves no outbound call is
/// made. The `stt_inbox/` allowlist is asserted empty when each run
/// completes, success or failure.
///
/// This deliberately does NOT touch
/// nui_persistence_matrix_test.dart's persistence-OFF branch — that
/// matrix is unrelated to the capture-time persistence toggle (review-time
/// re-transcription runs regardless of it) and must stay byte-identical.
void main() {
  group('NUITranscriptionService privacy', () {
    late Directory support;
    late Directory cache;
    late Directory modelDir;
    late SttSerialChain chain;

    setUp(() async {
      support =
          await Directory.systemTemp.createTemp('inc_txn_privacy_support_');
      cache = await Directory.systemTemp.createTemp('inc_txn_privacy_cache_');

      // Fresh chain per test (task instruction; see SttSerialChain's own
      // class doc and nui_writer.dart's `_serialTails` doc for the
      // shared reasoning): a genuinely shared/static chain left mid-flight
      // when one `flutter_test` case ends would wedge every later test's
      // STT calls in the same isolate waiting on a tail under a `FakeAsync`
      // zone that can never advance.
      chain = SttSerialChain();

      // A pre-staged fake model matching the default spec's quantization so
      // `WhisperSttEngine.warmUp` -> `SttModelStore.ensureStaged` short-
      // circuits on its "already the active occupant" branch — no model
      // writes, no network — the same trick
      // nui_transcription_service_test.dart uses.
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

    /// Writes a minimal fixture bundle the [NuiReader] can resolve —
    /// same shape as nui_transcription_service_test.dart's own
    /// `writeBundle`, duplicated here rather than imported since that
    /// helper is file-private there.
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
      // A wav-fallback bundle's audio is read in place by the STT path, so it
      // must be a valid PCM16 WAV; an m4a bundle's bytes are opaque here (the
      // fake decode ignores them, writing its own).
      await File('${dir.path}/audio.$ext').writeAsBytes(
        audioFormat == EncodeResult.formatWav
            ? buildPcm16WavBytes(
                samples: List<int>.filled(16000, 8000), sampleRateHz: 16000)
            : const [1, 2, 3, 4],
      );
    }

    WhisperSttEngine engineWith(WhisperSegmentsCall segments) {
      final store = SttModelStore(
        modelDirResolver: () async => modelDir.path,
        downloadBytes: (_) async => throw 'audit: no network allowed',
        loadAsset: (_) async => throw 'audit: no assets in test',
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
      return NuiTranscriptionService(
        supportDirResolver: () async => support,
        cacheDirResolver: () async => cache,
        engineProvider: () async => engineWith(segments),
        decode: decode,
        clock: () => DateTime.utc(2100, 1, 1, 0, 5),
        chain: chain,
        // Explicit `null` ⇒ VAD gating disabled (the pre-existing cases stay
        // byte-for-byte as before); the "VAD active" group injects a fake. The
        // real Silero detector needs the native runtime.
        detector: detector,
      );
    }

    /// A decode seam that writes a canned WAV to the requested output path
    /// and records both the input it was asked to decode and the output
    /// path it was told to write to — "writing only where told" means the
    /// SERVICE, not the fake, controls both paths; the fake just proves
    /// what those paths were.
    ({NuiAudioDecodeCall call, List<String> inputs, List<String> outputs})
        recordingDecode() {
      final inputs = <String>[];
      final outputs = <String>[];
      Future<bool> decode({required File input, required File output}) async {
        inputs.add(input.path);
        outputs.add(output.path);
        // A valid PCM16 WAV, matching the wav-fallback fixture's format.
        await output.writeAsBytes(buildPcm16WavBytes(
            samples: List<int>.filled(16000, 8000), sampleRateHz: 16000));
        return true;
      }

      return (call: decode, inputs: inputs, outputs: outputs);
    }

    /// Runs [body] inside a combined write-allowlist + no-network audit,
    /// returning the write audit for further assertions. Mirrors the
    /// nesting pattern in no_network_and_nui_read_test.dart
    /// (`HttpOverrides.runZoned` outer, `IOOverrides.runZoned` inner) —
    /// distinct override registries nest cleanly, unlike two [IOOverrides]
    /// of the same kind (only the innermost would ever be consulted).
    Future<DiskWriteAudit> runAudited(
      Future<void> Function() body, {
      required List<String> allowedPathPrefixes,
    }) async {
      final writeAudit =
          DiskWriteAudit(allowedPathPrefixes: allowedPathPrefixes);
      final netAudit = NetworkAudit();
      await HttpOverrides.runZoned(
        () async {
          await IOOverrides.runZoned(body, createFile: writeAudit.createFile);
        },
        createHttpClient: netAudit.createHttpClient,
      );
      expect(netAudit.violations, isEmpty,
          reason: 'review-time re-transcription must make no outbound '
              'network call');
      return writeAudit;
    }

    void expectNoViolations(DiskWriteAudit audit) {
      if (audit.violations.isNotEmpty) {
        final report = audit.violations
            .map((w) => '  - [${w.attributedModule}] ${w.path}')
            .join('\n');
        fail('review-time re-transcription disk allowlist violated:\n'
            '$report\nallowed prefixes: ${audit.allowedPathPrefixes}');
      }
    }

    /// Every write whose path falls inside bundle [name]'s own directory —
    /// asserted directly by path prefix rather than module attribution,
    /// since the write happens from inside `SttSerialChain.run`'s async
    /// callback and this suite makes no assumption about which audited
    /// module string a causal-async stack trace resolves to across that
    /// gap; the allowlist check ([expectNoViolations]) already covers
    /// attribution-based policing.
    Set<String> bundleWritePaths(DiskWriteAudit audit, String name) => audit
        .writes
        .where((w) => w.path.startsWith('${bundleDir(name).path}/'))
        .map((w) => w.path)
        .toSet();

    group('success paths', () {
      test(
          'm4a bundle: decode reads only the bundle\'s own audio, STT reads '
          'only the inbox-decoded copy, writes are exactly the atomic '
          '.tmp+rename of transcript.txt, inbox empty at completion, no '
          'network', () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatAac,
          transcript: '# provisional: per-cycle transcript\n'
              '2100-01-01T00:00:00.000Z Musik\n',
        );

        final decode = recordingDecode();
        String? wavSeenByStt;
        final service = serviceWith(
          decode: decode.call,
          segments: (
              {required model, required audioPath, required language, required threads}) async {
            wavSeenByStt = audioPath;
            return _cannedSegments;
          },
        );

        final audit = await runAudited(
          () => service.transcribeBundle(name),
          allowedPathPrefixes: [
            '${bundleDir(name).path}/',
            '${inboxDir().path}/',
          ],
        );

        expectNoViolations(audit);
        // Guard against a vacuous pass: some module-attributed write was
        // genuinely observed (the allowlist check above proves it stayed
        // inside the allowlist; this proves it wasn't simply absent).
        expect(audit.writes.where((w) => w.attributedModule != null),
            isNotEmpty,
            reason: 'expected the service\'s atomic replace to be recorded');

        // Reads: decode was handed only the bundle's own m4a; STT was
        // handed only the inbox-decoded copy — never a fresh location.
        expect(decode.inputs, ['${bundleDir(name).path}/audio.m4a'],
            reason: 'decode must read only the target bundle\'s own audio');
        expect(decode.outputs, ['${inboxDir().path}/incident_decode.wav'],
            reason: 'decode must be told to write only inside stt_inbox/');
        expect(wavSeenByStt, '${inboxDir().path}/incident_decode.wav',
            reason: 'STT must transcribe only the inbox-staged copy, never '
                'the original bundle audio directly for an m4a bundle');

        // Writes: exactly the tmp file and its rename target inside the
        // bundle's own directory — nothing else.
        expect(bundleWritePaths(audit, name), {
          '${bundleDir(name).path}/transcript.txt.tmp',
          '${bundleDir(name).path}/transcript.txt',
        });
        expect(
          await File('${bundleDir(name).path}/transcript.txt.tmp')
              .exists(),
          isFalse,
          reason: 'the tmp file must not survive a successful rename',
        );

        // Inbox swept clean at completion.
        expect(
          inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty,
          reason: 'stt_inbox/ must be empty when the run completes',
        );
      });

      test(
          'wav-fallback bundle: no decode call, STT reads the bundle\'s own '
          'audio in place, writes are exactly transcript.txt\'s .tmp+rename, '
          'stt_inbox/ left empty, no network', () async {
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
          segments: (
              {required model, required audioPath, required language, required threads}) async {
            wavSeenByStt = audioPath;
            return _cannedSegments;
          },
        );

        final audit = await runAudited(
          () => service.transcribeBundle(name),
          allowedPathPrefixes: [
            '${bundleDir(name).path}/',
            '${inboxDir().path}/',
          ],
        );

        expectNoViolations(audit);
        expect(decodeCalled, isFalse,
            reason: 'a wav bundle is already 16 kHz mono PCM — no decode');
        expect(wavSeenByStt, '${bundleDir(name).path}/audio.wav',
            reason: 'the wav bundle\'s own audio is read in place, not '
                'copied to the inbox — the one sanctioned in-bundle audio '
                'read');

        expect(bundleWritePaths(audit, name), {
          '${bundleDir(name).path}/transcript.txt.tmp',
          '${bundleDir(name).path}/transcript.txt',
        });

        // The unconditional inbox sweep in `transcribeBundle`'s `finally`
        // (`SttInbox.clearAll`) creates stt_inbox/ as a side effect of
        // checking it even when nothing was ever staged there — so the
        // invariant this asserts is "empty", not "absent".
        expect(
          inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty,
          reason: 'stt_inbox/ must hold nothing for a wav-fallback run — no '
              'decode output was ever staged there');
      });
    });

    group('failure paths', () {
      test(
          'decode failure: zero bundle-dir writes, transcript.txt left '
          'untouched, inbox empty, no network', () async {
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
          segments: (
              {required model, required audioPath, required language, required threads}) async {
            fail('STT must not run when decode fails');
          },
        );

        final audit = await runAudited(
          () => expectLater(
            service.transcribeBundle(name),
            throwsA(isA<NuiTranscriptionException>()),
          ),
          allowedPathPrefixes: [
            '${bundleDir(name).path}/',
            '${inboxDir().path}/',
          ],
        );

        expectNoViolations(audit);
        expect(bundleWritePaths(audit, name), isEmpty,
            reason: 'a decode failure must never touch transcript.txt or '
                'its .tmp — the atomic-replace code path is never reached');

        final onDisk = await File('${bundleDir(name).path}/transcript.txt')
            .readAsString();
        expect(onDisk, original,
            reason: 'the provisional transcript is left byte-identical');
        expect(
          inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty,
        );
      });

      test(
          'STT failure: decode\'s inbox-scoped write is the only write, '
          'transcript.txt left untouched, inbox swept clean, no network',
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
          segments: (
              {required model, required audioPath, required language, required threads}) async {
            throw StateError('whisper exploded');
          },
        );

        final audit = await runAudited(
          () => expectLater(
            service.transcribeBundle(name),
            throwsA(isA<NuiTranscriptionException>()),
          ),
          allowedPathPrefixes: [
            '${bundleDir(name).path}/',
            '${inboxDir().path}/',
          ],
        );

        expectNoViolations(audit);
        expect(decode.inputs, ['${bundleDir(name).path}/audio.m4a'],
            reason: 'decode still only ever reads the bundle\'s own audio');
        expect(decode.outputs, ['${inboxDir().path}/incident_decode.wav'],
            reason: 'decode still only ever writes inside stt_inbox/');
        expect(bundleWritePaths(audit, name), isEmpty,
            reason: 'an STT failure must never touch transcript.txt or its '
                '.tmp — the atomic-replace code path is never reached');

        final onDisk = await File('${bundleDir(name).path}/transcript.txt')
            .readAsString();
        expect(onDisk, original,
            reason: 'the provisional transcript is left byte-identical');
        expect(
          inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty,
          reason: 'the decoded wav is swept from stt_inbox/ even on STT '
              'failure',
        );
      });
    });

    group('VAD active (fake detector present)', () {
      test(
          'm4a bundle with speech-region gating: no network, no write outside '
          'the bundle transcript.txt + stt_inbox/ allowlist; the detector is '
          'handed the sanctioned decoded wav and writes nothing', () async {
        const name = '21000101T000100Z-autodetected';
        await writeBundle(
          name,
          audioFormat: EncodeResult.formatAac,
          transcript: '# provisional: per-cycle transcript\n'
              '2100-01-01T00:00:00.000Z Musik\n',
        );

        final decode = recordingDecode();
        // A region spanning both canned segments (0–10s) keeps them, so the
        // run writes a full transcript exactly as the un-gated path does — the
        // point here is that the VAD step itself adds no write and no network.
        final detector = FakeSpeechRegionDetector(const [
          SpeechRegion(start: Duration.zero, end: Duration(seconds: 10)),
        ]);
        String? wavSeenByStt;
        final service = serviceWith(
          decode: decode.call,
          detector: detector,
          segments: (
              {required model, required audioPath, required language, required threads}) async {
            wavSeenByStt = audioPath;
            return _cannedSegments;
          },
        );

        final audit = await runAudited(
          () => service.transcribeBundle(name),
          allowedPathPrefixes: [
            '${bundleDir(name).path}/',
            '${inboxDir().path}/',
          ],
        );

        expectNoViolations(audit);
        // The detector re-read the same inbox-decoded wav STT transcribed — no
        // fresh audio location is introduced by the VAD step.
        expect(detector.seenWavPaths,
            ['${inboxDir().path}/incident_decode.wav']);
        expect(wavSeenByStt, '${inboxDir().path}/incident_decode.wav');

        // Writes remain exactly the atomic transcript replacement — VAD
        // contributed none of its own.
        expect(bundleWritePaths(audit, name), {
          '${bundleDir(name).path}/transcript.txt.tmp',
          '${bundleDir(name).path}/transcript.txt',
        });
        expect(
          inboxDir().existsSync() ? inboxDir().listSync() : const [],
          isEmpty,
          reason: 'stt_inbox/ empty at completion even with VAD active',
        );
      });
    });
  });
}

/// Segments canned by the fake STT seam — mirrors
/// nui_transcription_service_test.dart's own `_cannedSegments`
/// (duplicated rather than imported since it's file-private there).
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
