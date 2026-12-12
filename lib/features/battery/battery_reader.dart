import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';

/// One reading of the device's power state: how full the cell is and whether
/// it is filling. Read once per detection cycle and shown as a warning only;
/// nothing acts on it.
///
/// Deliberately just these two facts. Temperature, health and instantaneous
/// current are all readable through the same Android API and none of them
/// enter the warning, so none of them are carried here.
class BatteryStatus {
  /// Remaining charge, 0 to 100 inclusive. Clamped on the way in, so a
  /// platform that answers something outside the range cannot push an
  /// impossible value into a comparison.
  final int levelPercent;

  /// Whether the device is connected to power and taking charge. A device
  /// that is charging never shows the low-battery warning, at any level.
  final bool isCharging;

  const BatteryStatus({required this.levelPercent, required this.isCharging});

  @override
  bool operator ==(Object other) =>
      other is BatteryStatus &&
      other.levelPercent == levelPercent &&
      other.isCharging == isCharging;

  @override
  int get hashCode => Object.hash(levelPercent, isCharging);

  @override
  String toString() =>
      'BatteryStatus($levelPercent%, ${isCharging ? 'charging' : 'on battery'})';
}

/// Seam for reading the device's power state, in the same shape as the app's
/// other platform-backed seams: an abstract class, a method-channel
/// implementation, and a fake that lives beside them because the engine's
/// tests need it (mirrors `SpeechRegionDetector`/`FakeSpeechRegionDetector`).
abstract class BatteryReader {
  /// The current reading, or null when there is none to be had.
  ///
  /// Null is a normal answer, not an error: it is what a host test run, a
  /// platform without the handler registered, and a platform error all
  /// produce. Every caller treats it as "carry on": a device
  /// that cannot report its battery is not a device that cannot capture.
  Future<BatteryStatus?> read();
}

/// Reads `BatteryManager` through the Android platform channel registered in
/// `MainActivity.configureFlutterEngine`.
///
/// Never throws. A [MissingPluginException] (no handler: host tests, an
/// unsupported platform), a [PlatformException] (the platform reported a
/// failure) and a reply that is not a `{level, charging}` map all return null.
/// The first failure of a process is logged; the rest are not, because a
/// channel that is missing is missing for the whole session and one line per
/// cycle would bury everything else in the log.
class MethodChannelBatteryReader implements BatteryReader {
  /// Platform channel name shared with the Android handler. A second channel
  /// beside `org.openlabs.conversationfit/incident_audio` rather than another
  /// method on it: the two have nothing to do with each other and a channel
  /// costs one `MethodChannel` construction.
  static const String channelName = 'org.openlabs.conversationfit/battery';

  final MethodChannel _channel;

  /// Whether this process has already logged a read failure. Static so the
  /// once-per-process promise survives the engine building a fresh reader.
  static bool _loggedFailure = false;

  /// [channel] defaults to the real platform channel; tests inject a mock
  /// handler on a same-named channel instead.
  MethodChannelBatteryReader({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(channelName);

  @override
  Future<BatteryStatus?> read() async {
    try {
      final reply = await _channel.invokeMapMethod<String, Object?>('getStatus');
      if (reply == null) return _fail('empty reply');
      final level = reply['level'];
      final charging = reply['charging'];
      if (level is! int || charging is! bool) {
        return _fail('unexpected reply shape: $reply');
      }
      return BatteryStatus(
        levelPercent: level.clamp(0, 100),
        isCharging: charging,
      );
    } on MissingPluginException {
      return _fail('no platform implementation registered');
    } on PlatformException catch (e) {
      return _fail('platform error: ${e.code}');
    } catch (e) {
      // invokeMapMethod also throws a plain TypeError when the reply is a
      // non-map. Same outcome as every other failure: no reading.
      return _fail('read failed: $e');
    }
  }

  static BatteryStatus? _fail(String why) {
    if (!_loggedFailure) {
      _loggedFailure = true;
      debugPrint('MethodChannelBatteryReader: no battery reading ($why). '
          'No low-battery warning this session');
    }
    return null;
  }
}

/// Scripted [BatteryReader] for tests, public beside the production
/// implementation for the same reason `FakeSpeechRegionDetector` is: the
/// engine's own tests are the seam's main consumer, and hiding the fake in a
/// test file would mean every test that needs one writes its own.
class FakeBatteryReader implements BatteryReader {
  final List<BatteryStatus?> _script;

  /// How many times [read] has been called. Lets a test assert that a
  /// threshold of 0 takes no reading at all.
  int reads = 0;

  /// Answers [status] on every read.
  FakeBatteryReader.fixed(BatteryStatus? status) : _script = [status];

  /// Answers [script] in order. The last entry repeats once the script runs
  /// out, so a test only writes the readings it cares about.
  FakeBatteryReader.scripted(List<BatteryStatus?> script)
      : assert(script.isNotEmpty, 'a scripted reader needs at least one entry'),
        _script = List.of(script);

  @override
  Future<BatteryStatus?> read() async {
    final index = reads < _script.length ? reads : _script.length - 1;
    reads++;
    return _script[index];
  }
}
