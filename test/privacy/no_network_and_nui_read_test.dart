import 'dart:io';

import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nui_read_audit.dart';
import 'network_audit.dart';
import 'synthetic_pipeline.dart';

/// Network and bundle-read checks with persisted NUIs present:
///
///   - Writing bundles (the ON-branch fixture) makes zero module-attributed
///     outbound calls.
///   - Reading those persisted bundles back makes zero outbound calls AND
///     every reader of the `incidents/` tree is the NUIs module itself
///     — no network-capable module (one that owns an `HttpClient` path)
///     reads from `incidents/`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    // Real AAC encoder → deterministic WAV fallback under `flutter test`.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel(AacMethodChannelEncoder.channelName),
      (call) async => null,
    );
  });

  late Directory tmpDir;
  EngineDrivenPipeline? pipeline;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('privacy_net_read_');
  });

  tearDown(() async {
    await pipeline?.dispose();
    pipeline = null;
    if (await tmpDir.exists()) {
      await tmpDir.delete(recursive: true);
    }
  });

  /// Builds an ON-branch pipeline and runs it to leave persisted NUI
  /// bundles on disk. Returns the persisted bundle names.
  Future<List<String>> seedPersistedNuis() async {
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
    expect(names, isNotEmpty, reason: 'the fixture must persist bundles');
    return names;
  }

  test(
      'writing NUI bundles makes zero module-attributed outbound calls',
      () async {
    final audit = NetworkAudit();
    await HttpOverrides.runZoned(
      () async {
        await seedPersistedNuis();
      },
      createHttpClient: audit.createHttpClient,
    );

    if (audit.violations.isNotEmpty) {
      final report = audit.violations
          .map((c) => '  - [${c.attributedModule}] ${c.destination}')
          .join('\n');
      fail('no-network invariant violated while writing bundles:\n$report');
    }
  });

  test(
      'reading persisted NUIs makes zero outbound calls, and every '
      'reader of incidents/ is the NUIs module — never a network-capable '
      'module', () async {
    final names = await seedPersistedNuis();
    final p = pipeline!;

    final netAudit = NetworkAudit();
    final readAudit =
        NuiReadAudit(nuisRootPrefix: '${tmpDir.path}/incidents/');

    await HttpOverrides.runZoned(
      () async {
        await IOOverrides.runZoned(
          () async {
            // The list read touches each bundle's snapshot.json; the detail
            // read touches snapshot.json + transcript.txt.
            final summaries = await p.nuiReader.listNuis();
            expect(summaries.map((s) => s.bundleName).toSet(),
                names.toSet());
            for (final summary in summaries) {
              await p.nuiReader.readNui(summary.bundleName);
            }
          },
          createFile: readAudit.createFile,
        );
      },
      createHttpClient: netAudit.createHttpClient,
    );

    // No outbound network while reading persisted bundles.
    expect(netAudit.violations, isEmpty,
        reason: 'reading incidents/ must make no module-attributed calls');

    // Reads of the NUIs tree were genuinely observed (not a vacuous
    // pass) and every one was attributed to the NUIs module.
    expect(readAudit.reads, isNotEmpty,
        reason: 'expected the reader to open bundle files under incidents/');
    expect(readAudit.reads.map((r) => r.attributedModule).toSet(),
        {'nuis'},
        reason: 'only the NUIs module (its reader/player) may read the '
            'bundle tree');
    // The explicit forbidden-reader check: no read attributed to a
    // network-capable module (stt / comprehension / audio_capture).
    expect(readAudit.forbiddenReads, isEmpty);
  });
}
