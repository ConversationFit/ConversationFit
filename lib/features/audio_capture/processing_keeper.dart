import 'package:flutter/foundation.dart' show debugPrint;

import 'capture_service.dart';

/// Keeps the process in a foreground service while after-stop or on-demand
/// transcription work runs.
///
/// Without a foreground service a backgrounded or screen-off app is moved to
/// the little cores and whisper runs about 2.5 times slower. Capture's own
/// microphone service covers capture; this covers the work after it.
///
/// Leases are counted: the service starts with the first [acquire] and stops
/// with the last [release]. It is never started while another service runs,
/// and capture starting takes it over ([CaptureService.start]); a later
/// release then leaves capture's service alone. Every method swallows its
/// errors, so work never fails because the notification could not be shown.
class ProcessingKeeper {
  final CaptureService _service;
  int _leases = 0;

  /// The keeper the app shares between the engine (which takes a lease at
  /// stop, before capture's service would end) and the review pass.
  static final ProcessingKeeper shared = ProcessingKeeper();

  ProcessingKeeper({CaptureService? service})
      : _service = service ?? CaptureService();

  /// Leases currently held, for tests.
  int get leases => _leases;

  /// Takes a lease; [text] is the notification text. [adoptRunning] makes
  /// the first lease take over a service that already runs (capture's, at
  /// stop) instead of leaving it alone, so there is no gap without a
  /// foreground service between capture and the work after it.
  Future<void> acquire(String text, {bool adoptRunning = false}) async {
    _leases++;
    if (_leases != 1) return;
    try {
      await _service.init();
      await _service.startProcessing(text: text, adoptRunning: adoptRunning);
    } catch (e) {
      debugPrint('ProcessingKeeper: not started: $e');
    }
  }

  /// App start: stops a foreground service that runs with no capture and no
  /// lease behind it, one the OS left up when it killed the process. Returns
  /// whether it stopped one. Never throws.
  Future<bool> stopOrphan() async {
    if (_leases > 0 || CaptureService.processingActive) return false;
    try {
      await _service.init();
      if (!await _service.isRunning()) return false;
      await _service.stop();
      return true;
    } catch (e) {
      debugPrint('ProcessingKeeper: orphan service not stopped: $e');
      return false;
    }
  }

  /// Replaces the notification text while a lease is held.
  Future<void> updateText(String text) async {
    if (_leases == 0) return;
    await _service.updateText(text);
  }

  /// Gives a lease back; the last one stops the processing service.
  Future<void> release() async {
    if (_leases == 0) return;
    _leases--;
    if (_leases != 0) return;
    await _service.stopProcessing();
  }
}
