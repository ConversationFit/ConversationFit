import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conversationfit/features/battery/battery_reader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(MethodChannelBatteryReader.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  group('MethodChannelBatteryReader', () {
    test('parses a level/charging reply', () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return <String, Object?>{'level': 18, 'charging': false};
      });

      final status = await MethodChannelBatteryReader().read();
      expect(calls, ['getStatus']);
      expect(status, isNotNull);
      expect(status!.levelPercent, 18);
      expect(status.isCharging, isFalse);
    });

    test('reads a charging reply as charging', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        return <String, Object?>{'level': 7, 'charging': true};
      });

      final status = await MethodChannelBatteryReader().read();
      expect(status!.isCharging, isTrue);
      expect(status.levelPercent, 7);
    });

    test('returns null on a PlatformException', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'battery_unavailable');
      });

      expect(await MethodChannelBatteryReader().read(), isNull);
    });

    test('returns null when no platform implementation is registered',
        () async {
      // No mock handler installed at all: the channel raises
      // MissingPluginException, which is what a host test run and an
      // unsupported platform both look like.
      expect(await MethodChannelBatteryReader().read(), isNull);
    });

    test('returns null on a reply that is not a level/charging map', () async {
      messenger.setMockMethodCallHandler(channel, (call) async => 'nonsense');
      expect(await MethodChannelBatteryReader().read(), isNull);

      messenger.setMockMethodCallHandler(
          channel, (call) async => <String, Object?>{'charging': false});
      expect(await MethodChannelBatteryReader().read(), isNull);
    });

    test('clamps an out-of-range level into 0..100', () async {
      messenger.setMockMethodCallHandler(
          channel, (call) async => <String, Object?>{'level': 140, 'charging': false});
      expect((await MethodChannelBatteryReader().read())!.levelPercent, 100);

      messenger.setMockMethodCallHandler(
          channel, (call) async => <String, Object?>{'level': -3, 'charging': false});
      expect((await MethodChannelBatteryReader().read())!.levelPercent, 0);
    });
  });

  group('FakeBatteryStatus', () {
    test('a fixed reading repeats forever', () async {
      final reader = FakeBatteryReader.fixed(
        const BatteryStatus(levelPercent: 55, isCharging: false),
      );
      expect((await reader.read())!.levelPercent, 55);
      expect((await reader.read())!.levelPercent, 55);
      expect(reader.reads, 2);
    });

    test('a script is consumed in order and its last value repeats', () async {
      final reader = FakeBatteryReader.scripted(const [
        BatteryStatus(levelPercent: 40, isCharging: false),
        BatteryStatus(levelPercent: 19, isCharging: false),
      ]);
      expect((await reader.read())!.levelPercent, 40);
      expect((await reader.read())!.levelPercent, 19);
      expect((await reader.read())!.levelPercent, 19);
    });

    test('a null entry models an unavailable reading', () async {
      final reader = FakeBatteryReader.scripted(const [null]);
      expect(await reader.read(), isNull);
    });
  });
}
