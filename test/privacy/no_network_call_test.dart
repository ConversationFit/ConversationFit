import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'network_audit.dart';
import 'synthetic_pipeline.dart';

void main() {
  late Directory tmpDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('no_net_audit_');
  });

  tearDown(() async {
    if (await tmpDir.exists()) {
      await tmpDir.delete(recursive: true);
    }
  });

  test(
      'no module-attributed network calls during a 60 s pipeline coverage '
      'run', () async {
    final audit = NetworkAudit();

    await HttpOverrides.runZoned(
      () async {
        final pipeline = await SyntheticPipeline.build(tmpRoot: tmpDir);
        await pipeline.runSequence(n: 6);
      },
      createHttpClient: audit.createHttpClient,
    );

    if (audit.violations.isNotEmpty) {
      final report = audit.violations
          .map((c) => '  - [${c.attributedModule}] ${c.destination}')
          .join('\n');
      fail('no-network-call privacy invariant violated:\n$report');
    }
  });
}
