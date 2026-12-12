import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../settings/feature_flags.dart';
import 'mic_route.dart';
import 'test_audio_source.dart';

/// Events the native side pushes.
enum MicRouteEvent {
  /// An audio device was added or removed.
  devicesChanged,

  /// The Bluetooth route the router holds went down.
  routeLost,
}

/// The platform calls [MicRouter] makes; a fake in tests.
abstract class MicRouteChannel {
  Future<MicEnvironment> snapshot();

  /// Asks for the runtime Bluetooth permission; true when granted.
  Future<bool> requestBluetoothPermission();

  /// Brings [choice]'s route up; true when it is up. A choice with
  /// [MicRouteMethod.none] needs no route and answers true.
  Future<bool> route(MicChoice choice);

  /// Releases any route (SCO off, communication device cleared).
  Future<void> release();

  Stream<MicRouteEvent> get events;
}

/// Production [MicRouteChannel] over `MainActivity`'s mic-route channel.
class MethodChannelMicRouteChannel implements MicRouteChannel {
  static const MethodChannel _channel =
      MethodChannel('org.openlabs.conversationfit/mic_route');

  final StreamController<MicRouteEvent> _events =
      StreamController<MicRouteEvent>.broadcast();

  MethodChannelMicRouteChannel() {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'devicesChanged':
          _events.add(MicRouteEvent.devicesChanged);
        case 'routeLost':
          _events.add(MicRouteEvent.routeLost);
      }
      return null;
    });
  }

  @override
  Stream<MicRouteEvent> get events => _events.stream;

  @override
  Future<MicEnvironment> snapshot() async {
    final m = await _channel.invokeMapMethod<Object?, Object?>('snapshot');
    return MicEnvironment.fromMap(m ?? const {});
  }

  @override
  Future<bool> requestBluetoothPermission() async =>
      (await Permission.bluetoothConnect.request()).isGranted;

  @override
  Future<bool> route(MicChoice choice) async {
    if (choice.method == MicRouteMethod.none) return true;
    final ok = await _channel.invokeMethod<bool>('route', {
      'method': choice.method == MicRouteMethod.sco ? 'sco' : 'communication',
      'deviceId': choice.routeDeviceId,
    });
    return ok ?? false;
  }

  @override
  Future<void> release() => _channel.invokeMethod<void>('release');
}

/// Chooses the microphone, holds its route while capture runs and follows
/// device changes.
///
/// [current] is what every surface shows: idle, the microphone a start
/// would use; acquired, the one in use. Every operation runs one at a time,
/// and no failure escapes: a channel that cannot answer means the phone
/// microphone, never a blocked recording.
class MicRouter {
  MicRouter({
    MicRouteChannel? channel,
    this.enabled = FeatureFlags.preferHeadsetMic,
    this.debounce = const Duration(milliseconds: 400),
    TestInputProbe? testInput,
  })  : _channelOverride = channel,
        _testInput = testInput;

  /// The router the app shares between the Record tab and the engine.
  static final MicRouter shared = MicRouter(
    testInput: TestInputProbe.production(),
  );

  /// Dev-only test audio source: when it is
  /// active the microphone in use is [MicChoice.testInput] and no route is
  /// touched. Null in every test that does not exercise it.
  final TestInputProbe? _testInput;

  Future<bool> _testInputActive() async =>
      await _testInput?.isActive() ?? false;

  final MicRouteChannel? _channelOverride;
  MicRouteChannel? _channelLazy;
  MicRouteChannel get _channel =>
      _channelOverride ?? (_channelLazy ??= MethodChannelMicRouteChannel());

  /// `FeatureFlags.preferHeadsetMic`; off, the answer is always the phone.
  final bool enabled;
  final Duration debounce;

  final ValueNotifier<MicChoice> current =
      ValueNotifier<MicChoice>(MicChoice.phone);

  bool _acquired = false;
  bool _asked = false;
  final Set<String> _failed = <String>{};
  final Set<String> _silent = <String>{};
  String _btSignature = '';
  StreamSubscription<MicRouteEvent>? _sub;
  Timer? _debounceTimer;
  Future<void> _tail = Future<void>.value();

  /// Whether a route is held for a running capture.
  bool get acquired => _acquired;

  Future<T> _serial<T>(Future<T> Function() op) {
    final done = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        done.complete(await op());
      } catch (e, s) {
        done.completeError(e, s);
      }
    });
    return done.future;
  }

  void _listen() {
    if (!enabled || _sub != null) return;
    try {
      _sub = _channel.events.listen(_onEvent);
    } catch (e) {
      debugPrint('MicRouter: no device events: $e');
    }
  }

  void _onEvent(MicRouteEvent event) {
    if (event == MicRouteEvent.routeLost && _acquired) {
      final key = current.value.address;
      if (key != null) _failed.add(key);
    }
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, () => unawaited(refresh()));
  }

  Future<MicEnvironment?> _snapshot() async {
    try {
      var env = await _channel.snapshot();
      // A failed route is retried once the Bluetooth device list changes.
      final sig = ([
        for (final d in env.devices)
          if (d.isBluetooth) '${d.address}/${d.type}'
      ]..sort())
          .join(',');
      if (sig != _btSignature) {
        _btSignature = sig;
        _failed.clear();
        _silent.clear();
      }
      if (!_asked && bluetoothPermissionWorthAsking(env)) {
        _asked = true;
        if (await _channel.requestBluetoothPermission()) {
          env = await _channel.snapshot();
        }
      }
      return env;
    } catch (e) {
      debugPrint('MicRouter: device snapshot unavailable: $e');
      return null;
    }
  }

  /// Decides again from the current device list. Idle this only updates
  /// [current]; while acquired it also moves the route.
  Future<MicChoice> refresh() => _serial(() async {
        _listen();
        if (await _testInputActive()) return current.value = MicChoice.testInput;
        if (!enabled) return current.value = MicChoice.phone;
        final env = await _snapshot();
        if (env == null) return current.value = MicChoice.phone;
        if (!_acquired) {
          return current.value =
              chooseMic(env, failed: _failed, silent: _silent);
        }
        return _routeBest(env);
      });

  /// Holds the best route for a starting capture and returns the
  /// microphone in use.
  Future<MicChoice> acquire() => _serial(() async {
        _listen();
        _acquired = true;
        if (await _testInputActive()) return current.value = MicChoice.testInput;
        if (!enabled) return current.value = MicChoice.phone;
        final env = await _snapshot();
        if (env == null) return current.value = MicChoice.phone;
        return _routeBest(env, force: true);
      });

  /// Routes the best choice for [env], falling through failed routes.
  Future<MicChoice> _routeBest(MicEnvironment env, {bool force = false}) async {
    final held = current.value;
    for (var attempt = 0; attempt < 4; attempt++) {
      final choice = chooseMic(env, failed: _failed, silent: _silent);
      if (!force && choice.sameRouteAs(held)) return current.value = choice;
      if (held.method != MicRouteMethod.none || force) await _safeRelease();
      bool ok;
      try {
        ok = await _channel.route(choice);
      } catch (e) {
        debugPrint('MicRouter: route failed: $e');
        ok = false;
      }
      if (ok || choice.method == MicRouteMethod.none) {
        return current.value = choice;
      }
      final key = choice.address;
      if (key == null || !_failed.add(key)) break;
      force = true;
    }
    await _safeRelease();
    final fallback = chooseMic(env, failed: _failed, silent: _silent);
    return current.value = fallback.method == MicRouteMethod.none
        ? fallback
        : const MicChoice(kind: MicKind.phone, reason: reasonHeadsetUnavailable);
  }

  /// The held Bluetooth route opened but delivers only silence: skip it
  /// like a failed route and move capture to the next microphone. It is
  /// tried again once the Bluetooth device list changes.
  Future<MicChoice> reportNoAudio() => _serial(() async {
        final held = current.value;
        final key = held.address;
        if (!_acquired || !held.usesBluetooth || key == null) return held;
        _failed.add(key);
        _silent.add(key);
        final env = await _snapshot();
        if (env == null) {
          await _safeRelease();
          return current.value = MicChoice(
              kind: MicKind.phone, reason: '${held.device} $reasonSentNoAudio');
        }
        return _routeBest(env, force: true);
      });

  Future<void> _safeRelease() async {
    try {
      await _channel.release();
    } catch (e) {
      debugPrint('MicRouter: release failed: $e');
    }
  }

  /// Releases the route when capture stops or the engine is torn down;
  /// [current] goes back to the idle preview.
  Future<void> release() async {
    await _serial(() async {
      _acquired = false;
      // A silent route gets another chance at the next start.
      _failed.removeAll(_silent);
      _silent.clear();
      if (enabled) await _safeRelease();
    });
    await refresh();
  }

  /// For tests: stops listening.
  Future<void> dispose() async {
    _debounceTimer?.cancel();
    await _sub?.cancel();
    _sub = null;
  }
}
