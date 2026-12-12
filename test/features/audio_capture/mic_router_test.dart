/// MicRouter over a fake channel:
/// preview, routing per SDK branch, route failure, permission, device
/// changes while acquired, release and the flag.
library;

import 'dart:async';

import 'package:conversationfit/features/audio_capture/mic_route.dart';
import 'package:conversationfit/features/audio_capture/mic_router.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeMicRouteChannel implements MicRouteChannel {
  MicEnvironment env;
  bool routeOk = true;
  bool grantOnRequest = false;
  int permissionRequests = 0;
  final routes = <MicChoice>[];
  int releases = 0;
  bool throwOnSnapshot = false;
  final _events = StreamController<MicRouteEvent>.broadcast();

  FakeMicRouteChannel(this.env);

  void emit(MicRouteEvent e) => _events.add(e);

  @override
  Stream<MicRouteEvent> get events => _events.stream;

  @override
  Future<MicEnvironment> snapshot() async {
    if (throwOnSnapshot) throw StateError('no channel');
    return env;
  }

  @override
  Future<bool> requestBluetoothPermission() async {
    permissionRequests++;
    if (grantOnRequest) {
      env = MicEnvironment(
          sdkInt: env.sdkInt,
          bluetoothPermission: true,
          bluetoothOn: env.bluetoothOn,
          devices: env.devices);
    }
    return grantOnRequest;
  }

  @override
  Future<bool> route(MicChoice choice) async {
    routes.add(choice);
    return choice.method == MicRouteMethod.none || routeOk;
  }

  @override
  Future<void> release() async => releases++;
}

const _builtin = AudioDevice(
    id: 1, type: AudioDeviceType.builtinMic, name: 'ONEPLUS', isSource: true);

const _scoIn = AudioDevice(
    id: 10,
    type: AudioDeviceType.bluetoothSco,
    name: 'Jabra',
    address: 'BB:01',
    isSource: true);
const _scoOut = AudioDevice(
    id: 11,
    type: AudioDeviceType.bluetoothSco,
    name: 'Jabra',
    address: 'BB:01',
    isSink: true,
    isCommunicationDevice: true);
const _wired = AudioDevice(
    id: 50, type: AudioDeviceType.wiredHeadset, name: 'Jack', isSource: true);

MicEnvironment _env(int sdk, List<AudioDevice> devices,
        {bool permission = true}) =>
    MicEnvironment(
        sdkInt: sdk,
        bluetoothPermission: permission,
        bluetoothOn: true,
        devices: [_builtin, ...devices]);

void main() {
  test('idle refresh previews without routing', () async {
    final ch = FakeMicRouteChannel(_env(30, const [_scoIn, _scoOut]));
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    final c = await router.refresh();
    expect(c.line, 'Mic: Bluetooth headset (Jabra)');
    expect(router.current.value.line, 'Mic: Bluetooth headset (Jabra)');
    expect(ch.routes, isEmpty);
  });

  test('acquire on SDK 30 routes over SCO', () async {
    final ch = FakeMicRouteChannel(_env(30, const [_scoIn, _scoOut]));
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    final c = await router.acquire();
    expect(c.method, MicRouteMethod.sco);
    expect(ch.routes.single.routeDeviceId, 10);
    expect(router.acquired, isTrue);
  });

  test('acquire on SDK 31 routes the communication device', () async {
    final ch = FakeMicRouteChannel(_env(31, const [_scoIn, _scoOut]));
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    final c = await router.acquire();
    expect(c.method, MicRouteMethod.communicationDevice);
    expect(ch.routes.single.routeDeviceId, 11);
  });

  test('a route that does not come up falls back with its reason', () async {
    final ch = FakeMicRouteChannel(_env(30, const [_scoIn, _scoOut]))
      ..routeOk = false;
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    final c = await router.acquire();
    expect(c.line, 'Mic: phone (Bluetooth headset (Jabra) not available)');
    expect(ch.releases, greaterThan(0));
  });

  test('a failed Bluetooth route falls to a wired headset', () async {
    final ch = FakeMicRouteChannel(_env(30, const [_scoIn, _scoOut, _wired]))
      ..routeOk = false;
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    expect((await router.acquire()).line, 'Mic: wired headset');
  });

  test('permission refused: asked once, phone with the reason', () async {
    final ch = FakeMicRouteChannel(
        _env(31, const [_scoIn, _scoOut], permission: false));
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    expect((await router.refresh()).line,
        'Mic: phone (Bluetooth permission refused)');
    await router.acquire();
    expect(ch.permissionRequests, 1);
    expect(router.current.value.line,
        'Mic: phone (Bluetooth permission refused)');
  });

  test('permission granted on request uses the headset', () async {
    final ch = FakeMicRouteChannel(
        _env(31, const [_scoIn, _scoOut], permission: false))
      ..grantOnRequest = true;
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    expect((await router.acquire()).kind, MicKind.bluetoothHeadset);
  });

  test('a device connecting while acquired moves the route', () async {
    final ch = FakeMicRouteChannel(_env(30, const []));
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    expect((await router.acquire()).kind, MicKind.phone);
    final seen = <String>[];
    router.current.addListener(() => seen.add(router.current.value.line));
    ch.env = _env(30, const [_scoIn, _scoOut]);
    ch.emit(MicRouteEvent.devicesChanged);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await router.refresh();
    expect(router.current.value.line, 'Mic: Bluetooth headset (Jabra)');
    expect(ch.routes.last.method, MicRouteMethod.sco);
    expect(seen, contains('Mic: Bluetooth headset (Jabra)'));

    // ...and back to the phone when it goes.
    ch.env = _env(30, const []);
    ch.emit(MicRouteEvent.devicesChanged);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await router.refresh();
    expect(router.current.value.line, 'Mic: phone');
  });

  test('a lost route while acquired falls back', () async {
    final ch = FakeMicRouteChannel(_env(30, const [_scoIn, _scoOut]));
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    await router.acquire();
    ch.emit(MicRouteEvent.routeLost);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await router.refresh();
    expect(router.current.value.line,
        'Mic: phone (Bluetooth headset (Jabra) not available)');
  });

  test('a route that sends no audio falls back and is retried next start',
      () async {
    final ch = FakeMicRouteChannel(_env(30, const [_scoIn, _scoOut]));
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    await router.acquire();
    final c = await router.reportNoAudio();
    expect(c.kind, MicKind.phone);
    expect(c.line, 'Mic: phone (Bluetooth headset (Jabra) sent no audio)');
    await router.release();
    final again = await router.acquire();
    expect(again.kind, MicKind.bluetoothHeadset);
  });

  test('no audio from the phone mic changes nothing', () async {
    final ch = FakeMicRouteChannel(_env(30, const []));
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    await router.acquire();
    final c = await router.reportNoAudio();
    expect(c, MicChoice.phone);
  });

  test('release frees the route and returns to the preview', () async {
    final ch = FakeMicRouteChannel(_env(30, const [_scoIn, _scoOut]));
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    await router.acquire();
    final before = ch.releases;
    await router.release();
    expect(ch.releases, before + 1);
    expect(router.acquired, isFalse);
    expect(router.current.value.kind, MicKind.bluetoothHeadset);
  });

  test('a channel failure means the phone, never an error', () async {
    final ch = FakeMicRouteChannel(_env(30, const []))
      ..throwOnSnapshot = true;
    final router = MicRouter(channel: ch, debounce: Duration.zero);
    addTearDown(router.dispose);
    expect((await router.acquire()).line, 'Mic: phone');
  });

  test('flag off: always the phone, no route, no permission', () async {
    final ch = FakeMicRouteChannel(
        _env(31, const [_scoIn, _scoOut], permission: false));
    final router =
        MicRouter(channel: ch, enabled: false, debounce: Duration.zero);
    addTearDown(router.dispose);
    expect((await router.acquire()).line, 'Mic: phone');
    expect(ch.routes, isEmpty);
    expect(ch.permissionRequests, 0);
  });
}
