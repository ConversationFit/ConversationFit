import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;

import 'package:flutter_test/flutter_test.dart';

import 'package:whisper_ggml/whisper_ggml.dart' show WhisperModel;

import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/settings/settings_service.dart';
import 'package:conversationfit/features/stt/stt_config.dart';

void main() {
  late Directory tmp;
  late SettingsService service;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('settings_test');
    service = SettingsService(supportDirResolver: () async => tmp);
  });

  tearDown(() {
    tmp.deleteSync(recursive: true);
  });

  group('load', () {
    test('missing file yields defaults', () async {
      final s = await service.load();
      expect(s.rollingWindowSeconds, 180);
      expect(s.chunkWindowSeconds, 30);
      expect(s.retrospectWindowSeconds, 120);
      expect(s.cycleIntervalSeconds, 30);
      expect(s.sttVariant, SttQuantization.q5_1);
      expect(s.sttModel, WhisperModel.base);
      expect(s.reviewSttModel, WhisperModel.small);
      expect(s.slmModel, defaultSlmModel);
      expect(s.nuiPersistenceEnabled, isFalse);
      expect(s.nuiRetentionMaxBundles, 50);
    });

    test('corrupt file yields defaults', () async {
      File('${tmp.path}/settings.json').writeAsStringSync('not { json at all');
      final s = await service.load();
      expect(s.rollingWindowSeconds, 180);
      expect(s.slmModel, defaultSlmModel);
    });

    test('non-object JSON yields defaults', () async {
      File('${tmp.path}/settings.json').writeAsStringSync('[1, 2, 3]');
      final s = await service.load();
      expect(s.rollingWindowSeconds, 180);
    });

    test('unknown keys ignored, known keys applied', () async {
      File('${tmp.path}/settings.json').writeAsStringSync(jsonEncode({
        'rollingWindowSeconds': 240,
        'somethingFromTheFuture': {'nested': true},
      }));
      final s = await service.load();
      expect(s.rollingWindowSeconds, 240);
      expect(s.chunkWindowSeconds, 30); // default: key was absent
    });
  });

  group('sanitize on load (out-of-bounds/corrupt persisted values)', () {
    Future<void> writeRaw(Map<String, dynamic> json) async {
      File('${tmp.path}/settings.json').writeAsStringSync(jsonEncode(json));
    }

    test('rolling below its own bound reverts to default', () async {
      await writeRaw({'rollingWindowSeconds': 20});
      final s = await service.load();
      expect(s.rollingWindowSeconds, 180);
    });

    test(
        'stored chunk window below the new 30s floor migrates to the '
        'default (pre-change value, e.g. the reference device\'s 5)',
        () async {
      await writeRaw({'chunkWindowSeconds': 5});
      final s = await service.load();
      expect(s.chunkWindowSeconds, 30);
    });

    test('cycleIntervalSeconds below its own bound reverts to default',
        () async {
      await writeRaw({'cycleIntervalSeconds': 10});
      final s = await service.load();
      expect(s.cycleIntervalSeconds, 30);
    });

    test('cycleIntervalSeconds above its own bound reverts to default',
        () async {
      await writeRaw({'cycleIntervalSeconds': 900});
      final s = await service.load();
      expect(s.cycleIntervalSeconds, 30);
    });

    test('retrospect above rolling (both individually in-bounds) reverts to '
        'min(default 120, rolling)', () async {
      await writeRaw({
        'retrospectWindowSeconds': 400,
        'rollingWindowSeconds': 300,
      });
      final s = await service.load();
      expect(s.retrospectWindowSeconds, 120); // min(120, 300)
      expect(s.rollingWindowSeconds, 300);
    });

    test(
        'retrospect above a small rolling reverts to rolling '
        '(min(default 120, rolling))', () async {
      await writeRaw({
        'retrospectWindowSeconds': 200,
        'rollingWindowSeconds': 60,
      });
      final s = await service.load();
      expect(s.retrospectWindowSeconds, 60); // min(120, 60)
      expect(s.rollingWindowSeconds, 60);
    });

    test('NUIRetentionMaxBundles below its own bound reverts to default',
        () async {
      await writeRaw({'incidentRetentionMaxBundles': 4});
      final s = await service.load();
      expect(s.nuiRetentionMaxBundles, 50);
    });

    test('NUIRetentionMaxBundles above its own bound reverts to default',
        () async {
      await writeRaw({'incidentRetentionMaxBundles': 501});
      final s = await service.load();
      expect(s.nuiRetentionMaxBundles, 50);
    });

    test('non-int NUIRetentionMaxBundles reverts to default', () async {
      await writeRaw({'incidentRetentionMaxBundles': 'lots'});
      final s = await service.load();
      expect(s.nuiRetentionMaxBundles, 50);
    });

    test('unknown slmModel reverts to the default', () async {
      await writeRaw({'slmModel': 'bogus'});
      final s = await service.load();
      expect(s.slmModel, defaultSlmModel);
    });

    // q5_0 is a real SttQuantization member but exists only for
    // SttModelSpec.effectiveQuantization's internal medium substitution;
    // the settings dropdown never
    // offers it, so a persisted value must not survive parsing either.
    test('q5_0 sttVariant (internal-only, never user-selectable) reverts '
        'to the default q5_1', () async {
      await writeRaw({'sttVariant': 'q5_0'});
      final s = await service.load();
      expect(s.sttVariant, SttQuantization.q5_1);
    });

    test('valid sttModel round-trips', () async {
      await writeRaw({'sttModel': 'small', 'liveModelVersion': 2});
      final s = await service.load();
      expect(s.sttModel, WhisperModel.small);
    });

    test('unknown/unsupported sttModel reverts to the live default (base)',
        () async {
      // 'medium' is offered for REVIEW only - it runs ~2.7x small and would
      // wreck the detection cadence, so the live key must still reject it.
      await writeRaw({'sttModel': 'medium'});
      final s = await service.load();
      expect(s.sttModel, WhisperModel.base);
      await writeRaw({'sttModel': 'bogus'});
      final s2 = await service.load();
      expect(s2.sttModel, WhisperModel.base);
    });

    test('settings file without sttModel key parses to the live default base '
        '(back-compat)', () async {
      await writeRaw({'sttVariant': 'q8_0'}); // legacy file, no sttModel
      final s = await service.load();
      expect(s.sttModel, WhisperModel.base);
      expect(s.sttVariant, SttQuantization.q8_0);
    });

    test('valid reviewSttModel round-trips', () async {
      await writeRaw({'reviewSttModel': 'base'});
      final s = await service.load();
      expect(s.reviewSttModel, WhisperModel.base);
    });

    test('turbo is accepted as review model, refused as live model',
        () async {
      await writeRaw({'reviewSttModel': 'turbo', 'sttModel': 'turbo'});
      final s = await service.load();
      expect(s.reviewSttModel, WhisperModel.turbo);
      expect(s.sttModel, WhisperModel.base);
    });

    test('unknown reviewSttModel reverts to the review default (small)',
        () async {
      await writeRaw({'reviewSttModel': 'bogus'});
      final s2 = await service.load();
      expect(s2.reviewSttModel, WhisperModel.small);
    });

    // A persisted medium review model falls back to small; medium is also
    // rejected on the live path.
    test('a persisted medium review model loads as small, and medium is '
        'still refused on the live key', () async {
      await writeRaw({'reviewSttModel': 'medium', 'sttModel': 'medium'});
      final s = await service.load();
      expect(s.reviewSttModel, WhisperModel.small,
          reason: 'medium is no longer offered on the device');
      expect(s.sttModel, WhisperModel.base,
          reason: 'live must not accept a model that overruns the cycle');
    });

    test('the review model set is tiny, base, small and turbo', () {
      expect(supportedReviewSttModels, const [
        WhisperModel.tiny,
        WhisperModel.base,
        WhisperModel.small,
        WhisperModel.turbo,
      ]);
      expect(supportedReviewSttModels, isNot(contains(WhisperModel.medium)));
    });

    test('legacy file without reviewSttModel key: review reads small, stored '
        'sttModel honored as-is', () async {
      // A file written before the review key existed pins only the live model.
      await writeRaw({'sttModel': 'tiny'});
      final s = await service.load();
      expect(s.reviewSttModel, WhisperModel.small);
      expect(s.sttModel, WhisperModel.tiny, reason: 'stored live value kept');
    });

    test('both STT model keys round-trip through update/reload', () async {
      final result = await service.update((c) => c.copyWith(
            sttModel: WhisperModel.tiny,
            reviewSttModel: WhisperModel.base,
          ));
      expect(result.ok, isTrue);
      final reloaded = SettingsService(supportDirResolver: () async => tmp);
      final s = await reloaded.load();
      expect(s.sttModel, WhisperModel.tiny);
      expect(s.reviewSttModel, WhisperModel.base);
    });

    test(
        'settings file without cycleIntervalSeconds key parses to default '
        '30 (back-compat)', () async {
      await writeRaw({'sttVariant': 'q8_0'}); // legacy file, no cycle interval
      final s = await service.load();
      expect(s.cycleIntervalSeconds, 30);
      expect(s.sttVariant, SttQuantization.q8_0);
    });

    test(
        'settings file without NUIRetentionMaxBundles key parses to '
        'default 50 (back-compat)', () async {
      await writeRaw({'sttVariant': 'q8_0'}); // legacy file, no retention cap
      final s = await service.load();
      expect(s.nuiRetentionMaxBundles, 50);
      expect(s.sttVariant, SttQuantization.q8_0);
    });

    test('load() output always passes validation (no-op update succeeds)',
        () async {
      for (final fixture in [
        {'rollingWindowSeconds': 20},
        {'retrospectWindowSeconds': 400, 'rollingWindowSeconds': 300},
        {'retrospectWindowSeconds': 200, 'rollingWindowSeconds': 60},
        {'slmModel': 'bogus'},
        // A stored key of a removed setting is ignored.
        {'chunkWindowSeconds': 999, 'dspChunkWindowSeconds': -5},
        {'cycleIntervalSeconds': 999},
        {'incidentRetentionMaxBundles': 999},
      ]) {
        await writeRaw(fixture);
        final loaded = await service.load();
        final result = await service.update((current) => current);
        expect(result.ok, isTrue,
            reason: 'fixture $fixture sanitized to $loaded should '
                'validate as a no-op update');
      }
    });
  });

  test('persisted value survives reload (new service instance, same dir)',
      () async {
    final result = await service.update((c) => c.copyWith(
          rollingWindowSeconds: 300,
          cycleIntervalSeconds: 120,
          nuiRetentionMaxBundles: 200,
        ));
    expect(result.ok, isTrue);

    final reloaded = SettingsService(supportDirResolver: () async => tmp);
    final s = await reloaded.load();
    expect(s.rollingWindowSeconds, 300);
    expect(s.cycleIntervalSeconds, 120);
    expect(s.nuiRetentionMaxBundles, 200);
  });

  group('bounds — just outside rejected, edge accepted', () {
    test('rolling window: 59 rejected, 60 accepted, 600 accepted, 601 rejected',
        () async {
      // Lower retrospect out of the way first so the rolling edge (60) is
      // not itself rejected by the retrospect/rolling cross-field rule.
      await service.update((c) => c.copyWith(retrospectWindowSeconds: 30));

      expect((await service.update((c) => c.copyWith(rollingWindowSeconds: 59)))
          .ok, isFalse);
      expect((await service.update((c) => c.copyWith(rollingWindowSeconds: 60)))
          .ok, isTrue);
      expect(
          (await service.update((c) => c.copyWith(rollingWindowSeconds: 600)))
              .ok,
          isTrue);
      expect(
          (await service.update((c) => c.copyWith(rollingWindowSeconds: 601)))
              .ok,
          isFalse);
    });

    test('chunk window: 29 rejected, 30 accepted, 60 accepted, 61 rejected',
        () async {
      expect((await service.update((c) => c.copyWith(chunkWindowSeconds: 29)))
          .ok, isFalse);
      expect((await service.update((c) => c.copyWith(chunkWindowSeconds: 30)))
          .ok, isTrue);
      expect((await service.update((c) => c.copyWith(chunkWindowSeconds: 60)))
          .ok, isTrue);
      expect((await service.update((c) => c.copyWith(chunkWindowSeconds: 61)))
          .ok, isFalse);
    });

    test(
        'cycle interval: 29 rejected, 30 accepted, 600 accepted, 601 rejected',
        () async {
      expect(
          (await service.update((c) => c.copyWith(cycleIntervalSeconds: 29)))
              .ok,
          isFalse);
      expect(
          (await service.update((c) => c.copyWith(cycleIntervalSeconds: 30)))
              .ok,
          isTrue);
      expect(
          (await service.update((c) => c.copyWith(cycleIntervalSeconds: 600)))
              .ok,
          isTrue);
      final rejected =
          await service.update((c) => c.copyWith(cycleIntervalSeconds: 601));
      expect(rejected.ok, isFalse);
      expect(rejected.error, contains('30'));
      expect(rejected.error, contains('600'));
      expect(rejected.settings.cycleIntervalSeconds, 600); // previous value
    });

    test(
        'max stored NUIs: 4 rejected, 5 accepted, 500 accepted, '
        '501 rejected', () async {
      expect(
          (await service
                  .update((c) => c.copyWith(nuiRetentionMaxBundles: 4)))
              .ok,
          isFalse);
      expect(
          (await service
                  .update((c) => c.copyWith(nuiRetentionMaxBundles: 5)))
              .ok,
          isTrue);
      expect(
          (await service
                  .update((c) => c.copyWith(nuiRetentionMaxBundles: 500)))
              .ok,
          isTrue);
      final rejected = await service
          .update((c) => c.copyWith(nuiRetentionMaxBundles: 501));
      expect(rejected.ok, isFalse);
      expect(rejected.error, contains('5'));
      expect(rejected.error, contains('500'));
      expect(rejected.settings.nuiRetentionMaxBundles, 500); // previous
    });

    test('retrospect window: 29 rejected, 30 accepted (lower bound)',
        () async {
      expect(
          (await service
                  .update((c) => c.copyWith(retrospectWindowSeconds: 29)))
              .ok,
          isFalse);
      expect(
          (await service
                  .update((c) => c.copyWith(retrospectWindowSeconds: 30)))
              .ok,
          isTrue);
    });

    test(
        'retrospect window: accepted at rolling window edge, rejected just above',
        () async {
      // Default rolling window is 180.
      expect(
          (await service
                  .update((c) => c.copyWith(retrospectWindowSeconds: 180)))
              .ok,
          isTrue);
      expect(
          (await service
                  .update((c) => c.copyWith(retrospectWindowSeconds: 181)))
              .ok,
          isFalse);
    });
  });

  group('cross-field: retrospect vs rolling window', () {
    test('retrospect greater than rolling rejected, explains, keeps stored',
        () async {
      await service.update((c) => c.copyWith(rollingWindowSeconds: 200));

      final result = await service
          .update((c) => c.copyWith(retrospectWindowSeconds: 250));
      expect(result.ok, isFalse);
      expect(result.error, contains('rolling'));

      final stored = await service.load();
      expect(stored.retrospectWindowSeconds, 120); // unchanged
      expect(stored.rollingWindowSeconds, 200);
    });

    test('lowering rolling below current retrospect rejected, explains, '
        'keeps stored', () async {
      await service.update((c) => c.copyWith(retrospectWindowSeconds: 150));

      final result =
          await service.update((c) => c.copyWith(rollingWindowSeconds: 100));
      expect(result.ok, isFalse);
      expect(result.error, isNotNull);
      expect(result.error, contains('rolling'));

      final stored = await service.load();
      expect(stored.rollingWindowSeconds, 180); // unchanged
      expect(stored.retrospectWindowSeconds, 150);
    });
  });

  group('the removed low-battery stop key', () {
    Future<void> writeRaw(Map<String, dynamic> json) async {
      File('${tmp.path}/settings.json').writeAsStringSync(jsonEncode(json));
    }

    Map<String, dynamic> readRaw() =>
        jsonDecode(File('${tmp.path}/settings.json').readAsStringSync())
            as Map<String, dynamic>;

    test('a settings file carrying the old key still loads, and the rest of '
        'it is untouched', () async {
      await writeRaw({
        'lowBatteryStopPercent': 20,
        'sttVariant': 'q8_0',
        'rollingWindowSeconds': 240,
      });
      final loaded = await service.load();
      expect(loaded.sttVariant, SttQuantization.q8_0);
      expect(loaded.rollingWindowSeconds, 240);
    });

    test('an out-of-bounds value of the old key is simply ignored', () async {
      await writeRaw({'lowBatteryStopPercent': 99, 'cycleIntervalSeconds': 60});
      final loaded = await service.load();
      expect(loaded.cycleIntervalSeconds, 60,
          reason: 'a key nobody reads cannot fail validation');
    });

    test('the key is never written back', () async {
      expect(const AppSettings().toJson().keys,
          isNot(contains('lowBatteryStopPercent')));

      await writeRaw({'lowBatteryStopPercent': 20});
      final result =
          await service.update((c) => c.copyWith(rollingWindowSeconds: 300));
      expect(result.ok, isTrue);
      final raw = readRaw();
      expect(raw.containsKey('lowBatteryStopPercent'), isFalse,
          reason: 'the first write after the upgrade drops the dead key');
      expect(raw['rollingWindowSeconds'], 300);
    });
  });

  group('test session recording', () {
    Future<void> writeRaw(Map<String, dynamic> json) async {
      File('${tmp.path}/settings.json').writeAsStringSync(jsonEncode(json));
    }

    test('recording defaults off and the cap to 1000, both round-trip', () {
      const d = AppSettings();
      expect(d.testSessionRecordingEnabled, equals(kDebugMode));
      expect(d.testSessionMaxSessions, 1000);

      final json = d
          .copyWith(testSessionRecordingEnabled: true, testSessionMaxSessions: 7)
          .toJson();
      final back = AppSettings.fromJson(json);
      expect(back.testSessionRecordingEnabled, isTrue);
      expect(back.testSessionMaxSessions, 7);
    });

    test('cap bounds: 0 and 11 rejected naming them, 1 and 10 accepted',
        () async {
      final tooLow = await service
          .update((c) => c.copyWith(testSessionMaxSessions: 0));
      expect(tooLow.ok, isFalse);
      expect(tooLow.error, contains('1'));
      expect(tooLow.error, contains('10'));

      expect(
          (await service.update((c) => c.copyWith(testSessionMaxSessions: 1001)))
              .ok,
          isFalse);
      expect(
          (await service.update((c) => c.copyWith(testSessionMaxSessions: 1)))
              .ok,
          isTrue);
      expect(
          (await service.update((c) => c.copyWith(testSessionMaxSessions: 1000)))
              .ok,
          isTrue);
    });

    test('legacy file leaves the mode off with a cap of 1000', () async {
      await writeRaw({'sttVariant': 'q8_0'});
      final s = await service.load();
      expect(s.testSessionRecordingEnabled, equals(kDebugMode));
      expect(s.testSessionMaxSessions, 1000);
      expect(s.sttVariant, SttQuantization.q8_0);
    });

    test('hand-edited out-of-bounds cap is sanitized to 1000', () async {
      await writeRaw({'testSessionMaxSessions': 9999});
      expect((await service.load()).testSessionMaxSessions, 1000);
    });

    test('the switch survives a reload', () async {
      expect(
          (await service
                  .update((c) => c.copyWith(testSessionRecordingEnabled: true)))
              .ok,
          isTrue);
      final reloaded = SettingsService(supportDirResolver: () async => tmp);
      expect((await reloaded.load()).testSessionRecordingEnabled, isTrue);
    });
  });

  // The setting is gone; an old file still
  // loads and drops the key on its next save.
  test('an old environment key is ignored and not written back', () async {
    File('${tmp.path}/settings.json').writeAsStringSync(jsonEncode({
      'rollingWindowSeconds': 240,
      'environment': 'Restaurant',
    }));
    expect((await service.load()).rollingWindowSeconds, 240);
    final r = await service.update((c) => c.copyWith(cycleIntervalSeconds: 60));
    expect(r.ok, isTrue);
    final raw = jsonDecode(File('${tmp.path}/settings.json')
        .readAsStringSync()) as Map<String, dynamic>;
    expect(raw.containsKey('environment'), isFalse);
    expect(raw['rollingWindowSeconds'], 240);
  });

  // The developer options switch is gone; a
  // stored key from an older version loads and is dropped on the next
  // save.
  test('a stored developer options key is ignored', () async {
    File('${tmp.path}/settings.json').writeAsStringSync(jsonEncode(
        {'developerOptionsEnabled': true, 'rollingWindowSeconds': 240}));
    expect((await service.load()).rollingWindowSeconds, 240);
    final r = await service
        .update((c) => c.copyWith(rollingWindowSeconds: 300));
    expect(r.ok, isTrue);
    final raw = jsonDecode(File('${tmp.path}/settings.json')
        .readAsStringSync()) as Map<String, dynamic>;
    expect(raw.containsKey('developerOptionsEnabled'), isFalse);
    expect(raw['rollingWindowSeconds'], 300);
  });

  // The reminder waiting state is off by
  // default, a file without the key reads as off, and it round-trips.
  test('the reminder waiting state defaults off and survives a reload',
      () async {
    expect((await service.load()).reminderAwaitingPermission, isFalse);
    final r = await service
        .update((c) => c.copyWith(reminderAwaitingPermission: true));
    expect(r.ok, isTrue);
    final reloaded = SettingsService(supportDirResolver: () async => tmp);
    expect((await reloaded.load()).reminderAwaitingPermission, isTrue);
  });

  // A field committing on focus loss can overlap
  // another save; both must land, in call order.
  test('concurrent updates run one after the other', () async {
    final results = await Future.wait([
      service.update((c) => c.copyWith(rollingWindowSeconds: 300)),
      service.update((c) => c.copyWith(chunkWindowSeconds: 45)),
    ]);
    expect(results.every((r) => r.ok), isTrue);
    final stored = await service.load();
    expect(stored.rollingWindowSeconds, 300);
    expect(stored.chunkWindowSeconds, 45);
  });

  group('live model migration', () {
    Future<void> writeRaw(Map<String, dynamic> json) async {
      File('${tmp.path}/settings.json').writeAsStringSync(jsonEncode(json));
    }

    test('a version 1 small goes back to base once and the file says so',
        () async {
      await writeRaw({'sttModel': 'small', 'liveModelVersion': 1});
      final s = await service.load();
      expect(s.sttModel, WhisperModel.base);
      expect(s.liveModelVersion, currentLiveModelVersion);
    });

    test('a file without a version and small goes back to base', () async {
      await writeRaw({'sttModel': 'small'});
      expect((await service.load()).sttModel, WhisperModel.base);
    });

    test('a later manual choice of small sticks', () async {
      await writeRaw({'sttModel': 'small', 'liveModelVersion': 1});
      final r =
          await service.update((c) => c.copyWith(sttModel: WhisperModel.small));
      expect(r.settings.sttModel, WhisperModel.small);
      final again = await service.load();
      expect(again.sttModel, WhisperModel.small);
      expect(again.liveModelVersion, currentLiveModelVersion);
    });

    test('tiny is not migrated and a fresh install defaults to base',
        () async {
      await writeRaw({'sttModel': 'tiny', 'liveModelVersion': 1});
      expect((await service.load()).sttModel, WhisperModel.tiny);
      expect(const AppSettings().sttModel, WhisperModel.base);
    });

    test('small is offered on the live list', () {
      expect(supportedLiveSttModels, contains(WhisperModel.small));
    });
  });
}
