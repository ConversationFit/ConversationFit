/// Microphone route decision: every device
/// type, every SDK branch, the fallback reasons and the record config.
library;

import 'package:conversationfit/features/audio_capture/mic_route.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';

const _builtin = AudioDevice(
    id: 1, type: AudioDeviceType.builtinMic, name: 'ONEPLUS', isSource: true);

/// Classic HFP headset: SCO input + SCO output (communication device from
/// SDK 31) + A2DP output, one address.
List<AudioDevice> _hfp(String name, String address,
        {bool asha = false, bool has = false, int base = 10}) =>
    [
      AudioDevice(
          id: base,
          type: AudioDeviceType.bluetoothSco,
          name: name,
          address: address,
          isSource: true,
          onHearingAidProfile: asha,
          hasHearingAccess: has),
      AudioDevice(
          id: base + 1,
          type: AudioDeviceType.bluetoothSco,
          name: name,
          address: address,
          isSink: true,
          isCommunicationDevice: true,
          onHearingAidProfile: asha,
          hasHearingAccess: has),
      AudioDevice(
          id: base + 2,
          type: AudioDeviceType.bluetoothA2dp,
          name: name,
          address: address,
          isSink: true),
    ];

/// LE Audio headset (SDK >= 31): BLE input + BLE output listed as a
/// communication device.
List<AudioDevice> _le(String name, String address,
        {bool has = false, int base = 30}) =>
    [
      AudioDevice(
          id: base,
          type: AudioDeviceType.bleHeadset,
          name: name,
          address: address,
          isSource: true,
          hasHearingAccess: has),
      AudioDevice(
          id: base + 1,
          type: AudioDeviceType.bleHeadset,
          name: name,
          address: address,
          isSink: true,
          isCommunicationDevice: true,
          hasHearingAccess: has),
    ];

const _ashaAid = AudioDevice(
    id: 40,
    type: AudioDeviceType.hearingAid,
    name: 'Aid',
    address: 'AA:00',
    isSink: true,
    onHearingAidProfile: true);

const _wired = AudioDevice(
    id: 50, type: AudioDeviceType.wiredHeadset, name: 'Jack', isSource: true);
const _usb = AudioDevice(
    id: 51, type: AudioDeviceType.usbHeadset, name: 'USB-C', isSource: true);

MicEnvironment _env(int sdk, List<AudioDevice> devices,
        {bool permission = true, bool? btOn = true}) =>
    MicEnvironment(
      sdkInt: sdk,
      bluetoothPermission: permission,
      bluetoothOn: btOn,
      devices: [_builtin, ...devices],
    );

void main() {
  group('phone only', () {
    test('no headset: phone, no reason', () {
      final c = chooseMic(_env(30, const []));
      expect(c.kind, MicKind.phone);
      expect(c.line, 'Mic: phone');
      expect(c.method, MicRouteMethod.none);
      expect(c.inputDeviceId, isNull);
    });

    test('Bluetooth off: phone with the reason', () {
      expect(chooseMic(_env(30, const [], btOn: false)).line,
          'Mic: phone (Bluetooth off)');
    });
  });

  group('SDK <= 30, classic SCO', () {
    test('HFP headset: Bluetooth headset over SCO, SCO input preferred', () {
      final c = chooseMic(_env(30, _hfp('Jabra', 'BB:01')));
      expect(c.kind, MicKind.bluetoothHeadset);
      expect(c.line, 'Mic: Bluetooth headset (Jabra)');
      expect(c.method, MicRouteMethod.sco);
      expect(c.inputDeviceId, 10);
      expect(c.routeDeviceId, 10);
      expect(c.address, 'BB:01');
    });

    test('HFP device on the ASHA profile reads as a hearing aid', () {
      final c = chooseMic(_env(30, _hfp('Phonak', 'CC:02', asha: true)));
      expect(c.kind, MicKind.hearingAid);
      expect(c.line, 'Mic: hearing aid (Phonak)');
    });

    test('Hearing Access Service is ignored below SDK 33', () {
      final c = chooseMic(_env(30, _hfp('Aid', 'CC:03', has: true)));
      expect(c.kind, MicKind.bluetoothHeadset);
    });

    test('LE Audio devices are not used up to SDK 30', () {
      final c = chooseMic(_env(30, _le('LE', 'DD:01')));
      expect(c.kind, MicKind.phone);
      expect(c.reason, reasonHeadsetUnavailable);
    });
  });

  group('SDK >= 31, communication device', () {
    test('SCO headset: communication device, SCO input preferred', () {
      final c = chooseMic(_env(31, _hfp('Jabra', 'BB:01')));
      expect(c.kind, MicKind.bluetoothHeadset);
      expect(c.method, MicRouteMethod.communicationDevice);
      expect(c.routeDeviceId, 11);
      expect(c.inputDeviceId, 10);
    });

    test('LE Audio headset is used fully', () {
      final c = chooseMic(_env(32, _le('Buds', 'DD:01')));
      expect(c.kind, MicKind.bluetoothHeadset);
      expect(c.line, 'Mic: Bluetooth headset (Buds)');
      expect(c.method, MicRouteMethod.communicationDevice);
      expect(c.routeDeviceId, 31);
      expect(c.inputDeviceId, 30);
    });

    test('LE hearing access device is a hearing aid from SDK 33', () {
      final c = chooseMic(_env(33, _le('LeAid', 'EE:01', has: true)));
      expect(c.kind, MicKind.hearingAid);
      expect(c.line, 'Mic: hearing aid (LeAid)');
    });

    test('the same device below SDK 33 is a Bluetooth headset', () {
      final c = chooseMic(_env(32, _le('LeAid', 'EE:01', has: true)));
      expect(c.kind, MicKind.bluetoothHeadset);
    });

    test('permission refused: phone with the reason', () {
      final c = chooseMic(_env(31, _hfp('Jabra', 'BB:01'), permission: false));
      expect(c.line, 'Mic: phone (Bluetooth permission refused)');
    });

    test('permission refused with a wired headset: wired, no reason', () {
      final c = chooseMic(
          _env(31, [..._hfp('Jabra', 'BB:01'), _wired], permission: false));
      expect(c.line, 'Mic: wired headset');
    });
  });

  group('priority', () {
    test('hearing aid beats a Bluetooth headset listed first', () {
      final c = chooseMic(_env(31, [
        ..._hfp('Jabra', 'BB:01'),
        ..._hfp('Phonak', 'CC:02', asha: true, base: 20),
      ]));
      expect(c.line, 'Mic: hearing aid (Phonak)');
      final le = chooseMic(_env(33, [
        ..._hfp('Jabra', 'BB:01'),
        ..._le('LeAid', 'EE:01', has: true),
      ]));
      expect(le.line, 'Mic: hearing aid (LeAid)');
    });

    test('hearing aid flag on the output entry of the same address counts',
        () {
      final c = chooseMic(_env(30, [
        ..._hfp('Phonak', 'AA:00'),
        _ashaAid,
      ]));
      expect(c.kind, MicKind.hearingAid);
    });

    test('Bluetooth headset beats wired', () {
      expect(chooseMic(_env(30, [_wired, ..._hfp('Jabra', 'BB:01')])).kind,
          MicKind.bluetoothHeadset);
    });

    test('wired headset beats phone, as preferred input', () {
      final c = chooseMic(_env(30, const [_wired]));
      expect(c.kind, MicKind.wiredHeadset);
      expect(c.line, 'Mic: wired headset');
      expect(c.method, MicRouteMethod.none);
      expect(c.inputDeviceId, 50);
    });

    test('USB headset counts as wired', () {
      expect(chooseMic(_env(31, const [_usb])).kind, MicKind.wiredHeadset);
    });
  });

  group('fallbacks', () {
    test('ASHA hearing aid alone: phone, no mic over Bluetooth', () {
      final c = chooseMic(_env(30, const [_ashaAid]));
      expect(c.line, 'Mic: phone (hearing aid has no mic over Bluetooth)');
    });

    test('ASHA hearing aid with a wired headset: wired', () {
      expect(chooseMic(_env(31, const [_ashaAid, _wired])).kind,
          MicKind.wiredHeadset);
    });

    test('A2DP-only device: Bluetooth headset not available', () {
      final c = chooseMic(_env(30, [_hfp('Speaker', 'FF:01')[2]]));
      expect(c.line, 'Mic: phone (Bluetooth headset not available)');
    });

    test('a failed route falls through and names the device', () {
      final c = chooseMic(_env(30, _hfp('Jabra', 'BB:01')),
          failed: const {'BB:01'});
      expect(c.line, 'Mic: phone (Bluetooth headset (Jabra) not available)');
    });

    test('a failed hearing aid route falls to the next headset', () {
      final c = chooseMic(
          _env(30, [
            ..._hfp('Phonak', 'CC:02', asha: true),
            ..._hfp('Jabra', 'BB:01', base: 20),
          ]),
          failed: const {'CC:02'});
      expect(c.line, 'Mic: Bluetooth headset (Jabra)');
    });

    test('unnamed device still shows a name', () {
      expect(chooseMic(_env(30, _hfp('', 'BB:01'))).line,
          'Mic: Bluetooth headset (unnamed)');
    });
  });

  group('permission prompt', () {
    test('worth asking only from SDK 31, refused and with a BT device', () {
      expect(
          bluetoothPermissionWorthAsking(
              _env(31, _hfp('J', 'B'), permission: false)),
          isTrue);
      expect(
          bluetoothPermissionWorthAsking(_env(31, const [], permission: false)),
          isFalse);
      expect(
          bluetoothPermissionWorthAsking(
              _env(30, _hfp('J', 'B'), permission: false)),
          isFalse);
      expect(bluetoothPermissionWorthAsking(_env(31, _hfp('J', 'B'))),
          isFalse);
    });
  });

  group('record config', () {
    test('phone keeps VOICE_RECOGNITION, 16 kHz mono, no focus, no device',
        () {
      final cfg = recordConfigFor(MicChoice.phone);
      expect(cfg.androidConfig.audioSource,
          AndroidAudioSource.voiceRecognition);
      expect(cfg.sampleRate, 16000);
      expect(cfg.numChannels, 1);
      expect(cfg.encoder, AudioEncoder.pcm16bits);
      expect(cfg.audioInterruption, AudioInterruptionMode.none);
      expect(cfg.androidConfig.manageBluetooth, isFalse);
      expect(cfg.device, isNull);
    });

    test('SCO records VOICE_RECOGNITION from the routed input', () {
      final c = chooseMic(_env(30, _hfp('Jabra', 'BB:01')));
      final cfg = recordConfigFor(c);
      expect(cfg.androidConfig.audioSource,
          AndroidAudioSource.voiceRecognition);
      expect(cfg.device?.id, '10');
      expect(cfg.sampleRate, 16000);
    });

    test('a communication device records VOICE_COMMUNICATION', () {
      final c = chooseMic(_env(31, _hfp('Jabra', 'BB:01')));
      expect(c.method, MicRouteMethod.communicationDevice);
      expect(recordConfigFor(c).androidConfig.audioSource,
          AndroidAudioSource.voiceCommunication);
    });

    test('wired keeps VOICE_RECOGNITION with the wired input', () {
      final cfg = recordConfigFor(chooseMic(_env(30, const [_wired])));
      expect(cfg.androidConfig.audioSource,
          AndroidAudioSource.voiceRecognition);
      expect(cfg.device?.id, '50');
    });
  });

  group('labels and parsing', () {
    test('micLine reads not recorded without a label', () {
      expect(micLine(null), 'Mic: not recorded');
      expect(micLine(''), 'Mic: not recorded');
      expect(micLine('wired headset'), 'Mic: wired headset');
    });

    test('device of a stored label drops the phone reason', () {
      expect(micDeviceOfLabel('phone (Bluetooth off)'), 'phone');
      expect(micDeviceOfLabel('Bluetooth headset (J)'),
          'Bluetooth headset (J)');
    });

    test('snapshotMic reads the bundle key', () {
      expect(snapshotMic({'mic': 'wired headset'}), 'wired headset');
      expect(snapshotMic({}), isNull);
      expect(snapshotMic({'mic': 3}), isNull);
    });

    test('environment parses the channel map', () {
      final env = MicEnvironment.fromMap({
        'sdkInt': 30,
        'btPermission': true,
        'btOn': false,
        'devices': [
          {
            'id': 10,
            'type': 7,
            'name': 'Jabra',
            'address': 'BB:01',
            'source': true,
            'sink': false,
            'comm': false,
            'ashaProfile': true,
            'hearingAccess': false,
          },
        ],
      });
      expect(env.sdkInt, 30);
      expect(env.bluetoothOn, isFalse);
      expect(env.devices.single.onHearingAidProfile, isTrue);
      expect(chooseMic(env).line, 'Mic: hearing aid (Jabra)');
    });

    test('same route ignores only the label', () {
      const a = MicChoice(kind: MicKind.phone);
      const b = MicChoice(kind: MicKind.phone, reason: reasonBluetoothOff);
      expect(a.sameRouteAs(b), isTrue);
      expect(a == b, isFalse);
    });
  });
}
