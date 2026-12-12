import 'package:conversationfit/features/audio_capture/mic_permission.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';

void main() {
  group('MicPermission', () {
    test('already-granted bypasses the prompt', () async {
      var requestedCount = 0;
      final gate = MicPermission(
        checker: () async => PermissionStatus.granted,
        requester: () async {
          requestedCount++;
          return PermissionStatus.granted;
        },
      );
      expect(await gate.request(), MicPermissionStatus.granted);
      expect(requestedCount, 0,
          reason: 'must not prompt when status is already granted');
      expect(gate.askedThisSession, false);
    });

    test('first-time prompt → granted', () async {
      final gate = MicPermission(
        checker: () async => PermissionStatus.denied,
        requester: () async => PermissionStatus.granted,
      );
      expect(await gate.request(), MicPermissionStatus.granted);
      expect(gate.askedThisSession, true);
    });

    test('first-time prompt → denied; second call does NOT re-prompt',
        () async {
      var requestedCount = 0;
      final gate = MicPermission(
        checker: () async => PermissionStatus.denied,
        requester: () async {
          requestedCount++;
          return PermissionStatus.denied;
        },
      );
      expect(await gate.request(), MicPermissionStatus.denied);
      expect(requestedCount, 1);

      // Second call within same session must not re-prompt (spec).
      expect(await gate.request(), MicPermissionStatus.denied);
      expect(requestedCount, 1, reason: 'no re-prompt within session');
    });

    test('permanentlyDenied is reported as such, no prompt attempted',
        () async {
      var requestedCount = 0;
      final gate = MicPermission(
        checker: () async => PermissionStatus.permanentlyDenied,
        requester: () async {
          requestedCount++;
          return PermissionStatus.granted;
        },
      );
      expect(await gate.request(), MicPermissionStatus.permanentlyDenied);
      expect(requestedCount, 0);
    });

    test('restricted (parental/MDM) maps to restricted, no prompt', () async {
      final gate = MicPermission(
        checker: () async => PermissionStatus.restricted,
        requester: () async => PermissionStatus.granted,
      );
      expect(await gate.request(), MicPermissionStatus.restricted);
    });

    test('limited platform status maps to restricted', () async {
      final gate = MicPermission(
        checker: () async => PermissionStatus.limited,
        requester: () async => PermissionStatus.granted,
      );
      expect(await gate.request(), MicPermissionStatus.restricted);
    });
  });
}
