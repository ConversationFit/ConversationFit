import 'package:flutter/foundation.dart' show debugPrint;

/// Developer log line that also reaches `adb logcat` in a release build
/// (`debugPrint` is not stripped there; it lands under the `flutter` tag).
/// Every line starts with `cfit:`, so
/// `adb logcat -s flutter | grep cfit:` shows exactly these.
///
/// Carries counts, durations and verdicts only. NEVER pass transcript text
/// or audio-derived content.
void cfitLog(String message) => debugPrint('cfit: $message');
