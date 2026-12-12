import 'dart:io';

import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'disk_write_audit.dart';
import 'synthetic_pipeline.dart';

/// Privacy-invariants two-branch matrix:
///
///   - Persistence OFF ⇒ the no-persistence posture holds bit-identically: zero
///     module-attributed writes outside the `stt_inbox/` allowlist, and the
///     `incidents/` tree is never created.
///   - Persistence ON ⇒ every audio/transcript write is confined to the
///     `incidents/` tree (published `incidents/` or its transient
///     `incidents_tmp/` staging dir) plus the `stt_inbox/` allowlist, and
///     nowhere else; per-NUI delete and wipe leave the tree empty.
///
/// Both branches drive the REAL [DetectionEngine] (via [EngineDrivenPipeline])
/// with a [SpanReadableSource] recorder, so the OFF branch genuinely proves
/// the persistence flag gates the writer — not that the harness structurally
/// can't write NUIs.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The real NuiWriter uses the production AAC MethodChannel encoder.
  // Under `flutter test` there is no platform codec; a null reply drives the
  // encoder's deterministic WAV fallback, so bundle audio is a
  // real `snippet_encoder.dart` WAV write attributed to the NUIs module.
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel(AacMethodChannelEncoder.channelName),
      (call) async => null,
    );
  });

  late Directory tmpDir;
  EngineDrivenPipeline? pipeline;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('privacy_matrix_');
  });

  tearDown(() async {
    await pipeline?.dispose();
    pipeline = null;
    if (await tmpDir.exists()) {
      await tmpDir.delete(recursive: true);
    }
  });

  List<RecordedWrite> attributedTo(DiskWriteAudit audit, String module) =>
      audit.writes.where((w) => w.attributedModule == module).toList();

  group('Branch OFF — persistence disabled keeps the no-disk posture', () {
    test(
        'a multi-cycle run + a manual flag write nothing outside stt_inbox, '
        'and incidents/ is never created', () async {
      pipeline = await EngineDrivenPipeline.build(
        tmpRoot: tmpDir,
        persistenceEnabled: false,
      );
      final p = pipeline!;

      // Strict no-persistence allowlist: the STT inbox is the ONLY sanctioned
      // audio-bearing disk location when persistence is off.
      final audit = DiskWriteAudit(allowedPathPrefixes: [p.sttInboxPrefix]);

      await IOOverrides.runZoned(
        () async {
          await p.start();
          await p.runCycles(6);
          // A manual flag with persistence off must also write no bundle.
          await p.flag();
          await p.stop();
        },
        createFile: audit.createFile,
      );

      // Pre-existing assertion, unchanged in meaning: no module-attributed
      // write escaped the stt_inbox allowlist.
      if (audit.violations.isNotEmpty) {
        final report = audit.violations
            .map((w) => '  - [${w.attributedModule}] ${w.path}')
            .join('\n');
        fail('No-disk invariant violated with persistence OFF:\n'
            '$report\nallowed prefixes: ${audit.allowedPathPrefixes}');
      }

      // The STT hot path genuinely ran (guards against a vacuous pass).
      expect(attributedTo(audit, 'stt'), isNotEmpty,
          reason: 'expected the STT inbox WAV writes to be recorded');
      // No NUIs-module write happened at all.
      expect(attributedTo(audit, 'nuis'), isEmpty,
          reason: 'persistence OFF must not invoke the NUI writer');

      // incidents/ does not exist (or is empty).
      final nuisDir = Directory('${tmpDir.path}/incidents');
      final live =
          nuisDir.existsSync() ? nuisDir.listSync() : const [];
      expect(live, isEmpty,
          reason: 'the NUI tree must never be created with persistence '
              'OFF');

      // The pipeline still persisted its metadata events (proves it ran) —
      // none carrying an incident_ref.
      final events = await p.store.events();
      expect(events, isNotEmpty);
      expect(events.where((e) => e.nuiRef != null), isEmpty,
          reason: 'no event may reference a bundle when none was written');
    });
  });

  group('Branch ON — persistence enabled confines writes to the bundle tree',
      () {
    test(
        'auto + manual triggers write only inside incidents/ (or its '
        'incidents_tmp/ staging dir) and the stt_inbox/ allowlist', () async {
      pipeline = await EngineDrivenPipeline.build(
        tmpRoot: tmpDir,
        persistenceEnabled: true,
        retrospectWindowSeconds: 60,
      );
      final p = pipeline!;

      final audit = DiskWriteAudit(allowedPathPrefixes: [
        p.sttInboxPrefix,
        p.nuisPrefix,
        p.nuisTmpPrefix,
      ]);

      await IOOverrides.runZoned(
        () async {
          await p.start();
          await p.runCycles(3);
          // A manual flag mid-run also lands inside the allowlist.
          await p.flag();
          await p.stop();
        },
        createFile: audit.createFile,
      );

      // Every module-attributed write resolved inside the allowlist.
      if (audit.violations.isNotEmpty) {
        final report = audit.violations
            .map((w) => '  - [${w.attributedModule}] ${w.path}')
            .join('\n');
        fail('NUI-bundle disk allowlist violated with persistence ON:\n'
            '$report\nallowed prefixes: ${audit.allowedPathPrefixes}');
      }

      // The NUI writer genuinely wrote audio/transcript/snapshot, and
      // every such write physically landed in the transient staging dir
      // (the atomic-rename pattern) before being published under incidents/.
      final nuisWrites = attributedTo(audit, 'nuis');
      expect(nuisWrites, isNotEmpty,
          reason: 'persistence ON must invoke the NUI writer/encoder');
      for (final w in nuisWrites) {
        expect(w.path, startsWith(p.nuisTmpPrefix),
            reason: 'a bundle is assembled in incidents_tmp/ then renamed '
                'into incidents/, so writes are observed in the staging dir');
      }
      // The staged audio/transcript/snapshot files are all accounted for.
      final writtenBasenames =
          nuisWrites.map((w) => w.path.split('/').last).toSet();
      expect(writtenBasenames,
          containsAll(<String>{'audio.wav', 'transcript.txt', 'snapshot.json'}));

      // STT hot path still ran and stayed in its inbox.
      expect(attributedTo(audit, 'stt'), isNotEmpty);

      // After the run the staging dir is empty (every bundle was renamed out).
      final tmpRoot = Directory('${tmpDir.path}/incidents_tmp');
      final tmpEntries = tmpRoot.existsSync() ? tmpRoot.listSync() : const [];
      expect(tmpEntries, isEmpty,
          reason: 'incidents_tmp/ is transient by design — empty post-run');

      // Bundles exist under incidents/ with the expected files: 3 auto +
      // 1 manual.
      final names = await p.nuiWriter.listBundleNames();
      expect(names, hasLength(4));
      expect(names.where((n) => n.endsWith('-autodetected')), hasLength(3));
      expect(names.where((n) => n.endsWith('-manualflag')), hasLength(1));
      for (final name in names) {
        final dir = '${tmpDir.path}/incidents/$name';
        expect(File('$dir/audio.wav').existsSync(), isTrue,
            reason: '$name is missing its audio file');
        expect(File('$dir/transcript.txt').existsSync(), isTrue,
            reason: '$name is missing its transcript');
        expect(File('$dir/snapshot.json').existsSync(), isTrue,
            reason: '$name is missing its snapshot');
      }

      // Every persisted event's incident_ref resolves to a real bundle dir.
      final events = await p.store.events();
      final refs = events
          .map((e) => e.nuiRef)
          .whereType<String>()
          .toSet();
      expect(refs, isNotEmpty);
      for (final ref in refs) {
        expect(names, contains(ref),
            reason: 'incident_ref $ref must name a bundle under incidents/');
      }
    });

    test('deletion restores a clean tree — per-NUI delete then wipe',
        () async {
      pipeline = await EngineDrivenPipeline.build(
        tmpRoot: tmpDir,
        persistenceEnabled: true,
        retrospectWindowSeconds: 60,
      );
      final p = pipeline!;

      await p.start();
      await p.runCycles(3);
      await p.flag();
      await p.stop();

      final names = await p.nuiWriter.listBundleNames();
      expect(names, isNotEmpty);
      // Every bundle is referenced by at least one event before deletion.
      var events = await p.store.events();
      expect(events.map((e) => e.nuiRef).whereType<String>().toSet(),
          isNotEmpty);

      // Per-NUI delete nulls the matching store ref and removes the dir.
      final first = names.first;
      expect(await p.nuiWriter.deleteBundle(first), isTrue);
      await p.store.nullNuiRef(first);
      events = await p.store.events();
      expect(events.where((e) => e.nuiRef == first), isEmpty,
          reason: 'the deleted bundle\'s store references must be nulled');
      expect(Directory('${tmpDir.path}/incidents/$first').existsSync(), isFalse);

      // Wipe empties the whole tree and reconciles every surviving ref.
      await p.nuiWriter.wipeAll();
      await p.store.reconcileNuiRefs(const {});

      final nuisDir = Directory('${tmpDir.path}/incidents');
      final live =
          nuisDir.existsSync() ? nuisDir.listSync() : const [];
      expect(live, isEmpty, reason: 'wipe must empty the NUIs tree');
      events = await p.store.events();
      expect(events.where((e) => e.nuiRef != null), isEmpty,
          reason: 'wipe must leave no dangling store reference');
    });
  });
}
