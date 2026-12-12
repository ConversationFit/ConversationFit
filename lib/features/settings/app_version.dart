import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The installed app's version name as the platform reports it, so the About
/// line matches the build.
/// Null when it cannot be read; the caller then leaves the line out.
Future<String?> readAppVersion() async {
  try {
    return await const MethodChannel('org.openlabs.conversationfit/app_info')
        .invokeMethod<String>('versionName');
  } catch (e) {
    debugPrint('readAppVersion: $e');
    return null;
  }
}
