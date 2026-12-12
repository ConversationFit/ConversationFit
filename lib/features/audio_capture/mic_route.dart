import 'package:record/record.dart';

import 'mic_recorder.dart' show micChannels, micSampleRateHz;

/// Android `AudioDeviceInfo` type constants the route decision reads.
/// Plain ints so the decision runs
/// on the host VM with no platform code.
abstract final class AudioDeviceType {
  static const int builtinMic = 15;
  static const int wiredHeadset = 3;
  static const int bluetoothSco = 7;
  static const int bluetoothA2dp = 8;
  static const int usbHeadset = 22;
  static const int hearingAid = 23;
  static const int bleHeadset = 26;
  static const int bleSpeaker = 27;
}

/// One audio device as the native mic-route channel reports it.
class AudioDevice {
  final int id;
  final int type;
  final String name;
  final String address;

  /// An input (`isSource`) or an output (`isSink`) device.
  final bool isSource;
  final bool isSink;

  /// Listed in `AudioManager.availableCommunicationDevices` (SDK >= 31).
  final bool isCommunicationDevice;

  /// The device's address is on the ASHA hearing aid profile.
  final bool onHearingAidProfile;

  /// The device carries the LE Hearing Access Service.
  final bool hasHearingAccess;

  const AudioDevice({
    required this.id,
    required this.type,
    this.name = '',
    this.address = '',
    this.isSource = false,
    this.isSink = false,
    this.isCommunicationDevice = false,
    this.onHearingAidProfile = false,
    this.hasHearingAccess = false,
  });

  factory AudioDevice.fromMap(Map<Object?, Object?> m) => AudioDevice(
        id: (m['id'] as num?)?.toInt() ?? -1,
        type: (m['type'] as num?)?.toInt() ?? 0,
        name: (m['name'] as String?) ?? '',
        address: (m['address'] as String?) ?? '',
        isSource: m['source'] == true,
        isSink: m['sink'] == true,
        isCommunicationDevice: m['comm'] == true,
        onHearingAidProfile: m['ashaProfile'] == true,
        hasHearingAccess: m['hearingAccess'] == true,
      );

  bool get isBluetooth => const {
        AudioDeviceType.bluetoothSco,
        AudioDeviceType.bluetoothA2dp,
        AudioDeviceType.hearingAid,
        AudioDeviceType.bleHeadset,
        AudioDeviceType.bleSpeaker,
      }.contains(type);
}

/// What the native side knows when the decision runs.
class MicEnvironment {
  final int sdkInt;
  final bool bluetoothPermission;

  /// Null when the adapter state could not be read.
  final bool? bluetoothOn;
  final List<AudioDevice> devices;

  const MicEnvironment({
    required this.sdkInt,
    this.bluetoothPermission = true,
    this.bluetoothOn,
    this.devices = const [],
  });

  factory MicEnvironment.fromMap(Map<Object?, Object?> m) => MicEnvironment(
        sdkInt: (m['sdkInt'] as num?)?.toInt() ?? 0,
        bluetoothPermission: m['btPermission'] != false,
        bluetoothOn: m['btOn'] as bool?,
        devices: [
          for (final d in (m['devices'] as List?) ?? const [])
            if (d is Map) AudioDevice.fromMap(d),
        ],
      );
}

enum MicKind {
  hearingAid,
  bluetoothHeadset,
  wiredHeadset,
  phone,

  /// Dev-only: capture reads `test_input.wav` instead of a microphone.
  testInput,
}

/// How the native side brings the chosen microphone up.
enum MicRouteMethod {
  /// No route: the input id (if any) is the recorder's preferred device.
  none,

  /// `startBluetoothSco` + `setBluetoothScoOn` (SDK <= 30).
  sco,

  /// `setCommunicationDevice` (SDK >= 31).
  communicationDevice,
}

/// The microphone capture uses and why.
class MicChoice {
  final MicKind kind;

  /// Device name; shown for Bluetooth devices.
  final String? name;

  /// Why the phone microphone is used, or null.
  final String? reason;
  final MicRouteMethod method;

  /// The input device handed to the recorder as its preferred device, or
  /// null for the platform default.
  final int? inputDeviceId;

  /// The device the route targets (SCO: the input; communication device:
  /// the listed communication device), or null without a route.
  final int? routeDeviceId;

  /// Bluetooth address, the key a failed route is remembered by.
  final String? address;

  const MicChoice({
    required this.kind,
    this.name,
    this.reason,
    this.method = MicRouteMethod.none,
    this.inputDeviceId,
    this.routeDeviceId,
    this.address,
  });

  static const MicChoice phone = MicChoice(kind: MicKind.phone);
  static const MicChoice testInput = MicChoice(kind: MicKind.testInput);

  bool get usesBluetooth =>
      kind == MicKind.hearingAid || kind == MicKind.bluetoothHeadset;

  /// The kind and device without the fallback reason, the key Insights
  /// counts by.
  String get device => micDeviceLabel(kind, name);

  /// "hearing aid (Name)", "phone (Bluetooth off)", ...
  String get label => reason == null ? device : '$device ($reason)';

  /// "Mic: ..." as every surface shows it.
  String get line => micLine(label);

  /// Same microphone, same route: no switch needed.
  bool sameRouteAs(MicChoice other) =>
      kind == other.kind &&
      method == other.method &&
      inputDeviceId == other.inputDeviceId &&
      routeDeviceId == other.routeDeviceId;

  @override
  bool operator ==(Object other) =>
      other is MicChoice && sameRouteAs(other) && other.label == label;

  @override
  int get hashCode =>
      Object.hash(kind, method, inputDeviceId, routeDeviceId, label);

  @override
  String toString() => 'MicChoice($label, $method, in: $inputDeviceId, '
      'route: $routeDeviceId)';
}

String micDeviceLabel(MicKind kind, String? name) {
  final n = (name == null || name.trim().isEmpty) ? 'unnamed' : name.trim();
  return switch (kind) {
    MicKind.hearingAid => 'hearing aid ($n)',
    MicKind.bluetoothHeadset => 'Bluetooth headset ($n)',
    MicKind.wiredHeadset => 'wired headset',
    MicKind.phone => 'phone',
    MicKind.testInput => 'Test input file',
  };
}

/// "Mic: L", or "Mic: not recorded" for a cycle or NUI stored before the
/// microphone was.
String micLine(String? label) =>
    'Mic: ${label == null || label.isEmpty ? 'not recorded' : label}';

/// The device part of a stored label: the fallback reason after "phone"
/// dropped, so Insights counts one phone row.
String micDeviceOfLabel(String label) =>
    label.startsWith('phone') ? 'phone' : label;

const String reasonAshaNoMic = 'hearing aid has no mic over Bluetooth';
const String reasonPermissionRefused = 'Bluetooth permission refused';
const String reasonHeadsetUnavailable = 'Bluetooth headset not available';
const String reasonBluetoothOff = 'Bluetooth off';

/// Suffix after the device label when its route opened but sent only
/// silence, for example "hearing aid (Name) sent no audio".
const String reasonSentNoAudio = 'sent no audio';

/// The route decision. Pure: same environment, same answer.
///
/// [failed] holds the addresses (or `id:<n>` keys for devices without one)
/// whose route did not come up for the current device list; they are
/// skipped and the fallback names them. Keys also in [silent] opened but
/// delivered no audio, and the fallback says so.
MicChoice chooseMic(
  MicEnvironment env, {
  Set<String> failed = const {},
  Set<String> silent = const {},
}) {
  final devices = env.devices;
  final modern = env.sdkInt >= 31;

  bool isHearingAid(AudioDevice d) =>
      d.onHearingAidProfile || (env.sdkInt >= 33 && d.hasHearingAccess);

  String keyOf(AudioDevice d) => d.address.isEmpty ? 'id:${d.id}' : d.address;

  // The input-side device sharing [d]'s address and type, for the
  // recorder's preferred device.
  AudioDevice? inputFor(AudioDevice d) {
    for (final i in devices) {
      if (i.isSource && i.type == d.type && i.address == d.address) return i;
    }
    return null;
  }

  // Bluetooth microphone candidates for this SDK.
  final bt = <AudioDevice>[
    for (final d in devices)
      if (modern
          ? (d.isCommunicationDevice &&
              (d.type == AudioDeviceType.bluetoothSco ||
                  d.type == AudioDeviceType.bleHeadset))
          : (d.isSource && d.type == AudioDeviceType.bluetoothSco))
        d,
  ];
  // Hearing aid's own flags may sit on the output entry of the same address.
  bool anyHearingAid(AudioDevice d) =>
      isHearingAid(d) ||
      devices.any((o) =>
          o.address.isNotEmpty && o.address == d.address && isHearingAid(o));

  final failedBt = env.bluetoothPermission
      ? [for (final d in bt) if (failed.contains(keyOf(d))) d]
      : const <AudioDevice>[];
  if (env.bluetoothPermission) {
    final ok = [for (final d in bt) if (!failed.contains(keyOf(d))) d];
    // Hearing aids first; otherwise the platform's listing order.
    final hearingAids = ok.where(anyHearingAid).toList();
    if (hearingAids.isNotEmpty) ok.insertAll(0, hearingAids);
    if (ok.isNotEmpty) {
      final d = ok.first;
      return MicChoice(
        kind: anyHearingAid(d) ? MicKind.hearingAid : MicKind.bluetoothHeadset,
        name: d.name,
        method:
            modern ? MicRouteMethod.communicationDevice : MicRouteMethod.sco,
        inputDeviceId: modern ? inputFor(d)?.id : d.id,
        routeDeviceId: d.id,
        address: keyOf(d),
      );
    }
  }

  for (final d in devices) {
    if (d.isSource &&
        (d.type == AudioDeviceType.wiredHeadset ||
            d.type == AudioDeviceType.usbHeadset)) {
      return MicChoice(
        kind: MicKind.wiredHeadset,
        name: d.name,
        inputDeviceId: d.id,
      );
    }
  }

  String? reason;
  if (failedBt.isNotEmpty) {
    final d = failedBt.first;
    final kind =
        anyHearingAid(d) ? MicKind.hearingAid : MicKind.bluetoothHeadset;
    final why =
        silent.contains(keyOf(d)) ? reasonSentNoAudio : 'not available';
    reason = '${micDeviceLabel(kind, d.name)} $why';
  } else if (devices.any((d) => d.type == AudioDeviceType.hearingAid)) {
    reason = reasonAshaNoMic;
  } else if (!env.bluetoothPermission) {
    reason = reasonPermissionRefused;
  } else if (devices.any((d) => d.isBluetooth)) {
    reason = reasonHeadsetUnavailable;
  } else if (env.bluetoothOn == false) {
    reason = reasonBluetoothOff;
  }
  return MicChoice(kind: MicKind.phone, reason: reason);
}

/// Whether [env] lists a Bluetooth device a permission request could make
/// usable, so permission is requested only when it matters.
bool bluetoothPermissionWorthAsking(MicEnvironment env) =>
    env.sdkInt >= 31 &&
    !env.bluetoothPermission &&
    env.devices.any((d) => d.isBluetooth);

/// The capture source for [choice]. Only the communication
/// device route (SDK >= 31) records VOICE_COMMUNICATION. A classic SCO
/// route keeps VOICE_RECOGNITION: up to Android 11 the Qualcomm audio HAL
/// picks the input of a VOICE_COMMUNICATION stream from the current
/// OUTPUT device, so with nothing playing over Bluetooth it records the
/// phone's speaker mic while Android reports the headset as routed.
AndroidAudioSource audioSourceFor(MicChoice choice) =>
    choice.method == MicRouteMethod.communicationDevice
        ? AndroidAudioSource.voiceCommunication
        : AndroidAudioSource.voiceRecognition;

/// The record plugin configuration for [choice]: 16 kHz mono PCM16, no
/// audio focus, the plugin's own Bluetooth handling off, the
/// source from [audioSourceFor] and the input as preferred device.
RecordConfig recordConfigFor(MicChoice choice) => RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: micSampleRateHz,
      numChannels: micChannels,
      device: choice.inputDeviceId == null
          ? null
          : InputDevice(
              id: '${choice.inputDeviceId}', label: choice.name ?? ''),
      audioInterruption: AudioInterruptionMode.none,
      androidConfig: AndroidRecordConfig(
        audioSource: audioSourceFor(choice),
        manageBluetooth: false,
      ),
    );

/// The `mic` label a bundle or recorded cycle snapshot carries, or null
/// when it predates the field.
String? snapshotMic(Map<String, Object?> snapshot) {
  final mic = snapshot['mic'];
  return mic is String && mic.isNotEmpty ? mic : null;
}
