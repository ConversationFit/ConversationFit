import 'dart:io';

import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:flutter_test/flutter_test.dart';

import 'disk_write_audit.dart';
import 'synthetic_pipeline.dart';

void main() {
  late Directory tmpDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('no_disk_audit_');
  });

  tearDown(() async {
    if (await tmpDir.exists()) {
      await tmpDir.delete(recursive: true);
    }
  });

  test(
      'no module-attributed writes outside the STT inbox during a 60 s '
      'pipeline coverage run', () async {
    final inboxAllowlist = '${tmpDir.path}/$sttInboxDirName/';
    final audit = DiskWriteAudit(
      allowedPathPrefixes: [inboxAllowlist],
    );

    await IOOverrides.runZoned(
      () async {
        final pipeline = await SyntheticPipeline.build(tmpRoot: tmpDir);
        await pipeline.runSequence(n: 6);
        // Spec scenario: every transcription leaves the inbox empty.
        expect(await pipeline.sttInbox.isEmpty(), true,
            reason: 'inbox must be empty at sequence end');
      },
      createFile: audit.createFile,
    );

    if (audit.violations.isNotEmpty) {
      final report = audit.violations
          .map((w) => '  - [${w.attributedModule}] ${w.path}')
          .join('\n');
      fail(
        'no-disk-write privacy invariant violated:\n$report\n'
        'allowed prefixes: ${audit.allowedPathPrefixes}',
      );
    }
  });

  test(
      'every audited write that hit disk landed inside the allowlisted '
      'STT inbox directory', () async {
    final inboxAllowlist = '${tmpDir.path}/$sttInboxDirName/';
    final audit = DiskWriteAudit(
      allowedPathPrefixes: [inboxAllowlist],
    );

    await IOOverrides.runZoned(
      () async {
        final pipeline = await SyntheticPipeline.build(tmpRoot: tmpDir);
        await pipeline.runOnce();
      },
      createFile: audit.createFile,
    );

    final sttWrites =
        audit.writes.where((w) => w.attributedModule == 'stt').toList();
    expect(sttWrites, isNotEmpty,
        reason: 'expected the STT inbox WAV write to be recorded');
    for (final w in sttWrites) {
      expect(
        w.path,
        startsWith(inboxAllowlist),
        reason: 'STT write must land inside the allowlisted inbox',
      );
    }
  });
}
