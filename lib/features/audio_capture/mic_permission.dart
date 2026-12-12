import 'package:permission_handler/permission_handler.dart';

/// Outcome of a microphone permission request.
enum MicPermissionStatus {
  /// User granted the permission. Capture may proceed.
  granted,

  /// User denied this time but may be asked again later.
  denied,

  /// User selected "Don't ask again" (Android) / denied permanently (iOS).
  /// The app must NOT re-prompt; show an explanation and route the user
  /// to system settings if they want to change their mind.
  permanentlyDenied,

  /// Platform restricts the user from changing the setting (parental
  /// controls, MDM). Treated as a refusal — no capture, no further prompts.
  restricted,
}

/// Microphone permission gate for the audio_capture pipeline (spec
/// audio-capture/spec.md Requirement 2). Wraps `permission_handler` so
/// the rest of the app deals in a closed `enum` instead of plugin types,
/// and enforces the once-per-session rule from the deny scenario.
class MicPermission {
  /// Override hook for tests. In production, leave null.
  final Future<PermissionStatus> Function()? _checker;
  final Future<PermissionStatus> Function()? _requester;

  bool _askedThisSession = false;

  MicPermission({
    Future<PermissionStatus> Function()? checker,
    Future<PermissionStatus> Function()? requester,
  })  : _checker = checker,
        _requester = requester;

  /// Whether the user has already been asked once in this app session.
  /// Spec deny-scenario: "no further permission prompt is issued in the
  /// same session" once the user has declined.
  bool get askedThisSession => _askedThisSession;

  /// Request mic permission. Returns the current status, or
  /// [MicPermissionStatus.denied] without prompting if the user has
  /// already been asked once this session and declined.
  Future<MicPermissionStatus> request() async {
    final current = await _check();
    if (current == PermissionStatus.granted) {
      return MicPermissionStatus.granted;
    }
    if (current == PermissionStatus.permanentlyDenied) {
      return MicPermissionStatus.permanentlyDenied;
    }
    if (current == PermissionStatus.restricted ||
        current == PermissionStatus.limited) {
      return MicPermissionStatus.restricted;
    }
    if (_askedThisSession) {
      // Already declined once this session — do not re-prompt.
      return MicPermissionStatus.denied;
    }
    _askedThisSession = true;
    final after = await _request();
    return _map(after);
  }

  Future<PermissionStatus> _check() =>
      _checker?.call() ?? Permission.microphone.status;

  Future<PermissionStatus> _request() =>
      _requester?.call() ?? Permission.microphone.request();

  MicPermissionStatus _map(PermissionStatus s) {
    switch (s) {
      case PermissionStatus.granted:
      case PermissionStatus.provisional:
        return MicPermissionStatus.granted;
      case PermissionStatus.permanentlyDenied:
        return MicPermissionStatus.permanentlyDenied;
      case PermissionStatus.restricted:
      case PermissionStatus.limited:
        return MicPermissionStatus.restricted;
      case PermissionStatus.denied:
        return MicPermissionStatus.denied;
    }
  }
}
