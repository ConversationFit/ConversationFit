import AVFoundation
import Flutter
import UIKit

/// Hosts the app's own method channels on iOS with the same names, methods
/// and result shapes as MainActivity.kt and MicRoute.kt on Android.
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var micRoute: MicRouteChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ConversationFitChannels")
    else { return }
    let messenger = registrar.messenger()

    FlutterMethodChannel(name: Channels.nuiAudio, binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        switch call.method {
        case "encodePcm16ToM4a": NuiAudioEncoder.handle(call, result)
        default: result(FlutterMethodNotImplemented)
        }
      }

    FlutterMethodChannel(name: Channels.battery, binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        switch call.method {
        case "getStatus": AppDelegate.batteryStatus(result)
        default: result(FlutterMethodNotImplemented)
        }
      }

    FlutterMethodChannel(name: Channels.timezone, binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        switch call.method {
        case "localTimeZoneId": result(TimeZone.current.identifier)
        default: result(FlutterMethodNotImplemented)
        }
      }

    FlutterMethodChannel(name: Channels.appInfo, binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        switch call.method {
        case "versionName":
          if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            result(v)
          } else {
            result(FlutterError(code: "version_unavailable", message: nil, details: nil))
          }
        default: result(FlutterMethodNotImplemented)
        }
      }

    let micChannel = FlutterMethodChannel(name: MicRouteChannel.name, binaryMessenger: messenger)
    micRoute?.dispose()
    let route = MicRouteChannel(channel: micChannel)
    micRoute = route
    micChannel.setMethodCallHandler { call, result in route.handle(call, result) }
  }

  /// {"level": 0..100, "charging": Bool}, as on Android. An unknown level is
  /// an error, which the Dart side reads as "no reading".
  private static func batteryStatus(_ result: FlutterResult) {
    let device = UIDevice.current
    device.isBatteryMonitoringEnabled = true
    let level = device.batteryLevel
    if level < 0 {
      result(FlutterError(code: "battery_unavailable", message: "level unknown", details: nil))
      return
    }
    let charging = device.batteryState == .charging || device.batteryState == .full
    result(["level": min(100, max(0, Int((level * 100).rounded()))), "charging": charging])
  }
}

private enum Channels {
  static let nuiAudio = "org.openlabs.conversationfit/incident_audio"
  static let battery = "org.openlabs.conversationfit/battery"
  static let timezone = "org.openlabs.conversationfit/timezone"
  static let appInfo = "org.openlabs.conversationfit/app_info"
}

/// Encodes signed 16-bit little-endian mono PCM to AAC-LC in an MPEG-4
/// container, off the main thread; answers true or "encode_failed", so the
/// Dart side falls back to WAV on failure exactly as on Android.
private enum NuiAudioEncoder {
  private static let queue = DispatchQueue(label: "org.openlabs.conversationfit.encoder")

  static func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
          let pcm = args["pcm"] as? FlutterStandardTypedData,
          let sampleRate = args["sampleRateHz"] as? Int,
          let bitRate = args["bitRateBps"] as? Int,
          let outPath = args["outPath"] as? String
    else {
      result(FlutterError(
        code: "bad_args",
        message: "encodePcm16ToM4a requires pcm, sampleRateHz, bitRateBps, outPath",
        details: nil))
      return
    }
    queue.async {
      do {
        try encode(pcm.data, sampleRate: sampleRate, bitRate: bitRate, outPath: outPath)
        DispatchQueue.main.async { result(true) }
      } catch {
        try? FileManager.default.removeItem(atPath: outPath)
        DispatchQueue.main.async {
          result(FlutterError(code: "encode_failed", message: error.localizedDescription, details: nil))
        }
      }
    }
  }

  private static func encode(_ pcm: Data, sampleRate: Int, bitRate: Int, outPath: String) throws {
    let frames = pcm.count / 2
    guard frames > 0,
          let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
            channels: 1, interleaved: true),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
          let dst = buffer.int16ChannelData?[0]
    else { throw EncodeError.badInput }
    buffer.frameLength = AVAudioFrameCount(frames)
    // Little-endian PCM16 is the native layout on arm64: copy the bytes.
    pcm.copyBytes(
      to: UnsafeMutableRawPointer(dst).assumingMemoryBound(to: UInt8.self), count: frames * 2)
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatMPEG4AAC,
      AVSampleRateKey: sampleRate,
      AVNumberOfChannelsKey: 1,
      AVEncoderBitRateKey: bitRate,
    ]
    let file = try AVAudioFile(
      forWriting: URL(fileURLWithPath: outPath), settings: settings,
      commonFormat: .pcmFormatInt16, interleaved: true)
    try file.write(from: buffer)
  }

  private enum EncodeError: Error { case badInput }
}

/// Mic-route channel on iOS. Reports
/// the audio session inputs in the Android device shape, so `chooseMic` in
/// Dart decides unchanged, and brings the chosen Bluetooth input up as the
/// session's preferred input.
///
/// `sdkInt` is 0, which puts the Dart side on its classic `sco` path: a
/// Bluetooth input reports type 7 (hands-free) and a Bluetooth LE input
/// type 7 with `ashaProfile`, so it ranks as the hearing aid.
final class MicRouteChannel {
  static let name = "org.openlabs.conversationfit/mic_route"

  private enum DeviceType {
    static let wiredHeadset = 3
    static let bluetoothSco = 7
    static let builtinMic = 15
    static let usbHeadset = 22
  }

  private let channel: FlutterMethodChannel
  private let session = AVAudioSession.sharedInstance()
  /// Port UIDs in first-seen order; a device id is an index into it, so
  /// ids stay valid for the whole process.
  private var uids: [String] = []
  private var heldUid: String?
  private var pending: FlutterResult?
  private var timeout: DispatchWorkItem?
  private var observer: NSObjectProtocol?

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    observer = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.routeChanged() }
  }

  func dispose() {
    release()
    if let o = observer { NotificationCenter.default.removeObserver(o) }
    observer = nil
  }

  func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "snapshot":
      do { result(try snapshot()) } catch {
        result(FlutterError(code: "snapshot_failed", message: error.localizedDescription, details: nil))
      }
    case "route":
      let args = call.arguments as? [String: Any]
      route(method: args?["method"] as? String, deviceId: args?["deviceId"] as? Int, result)
    case "release":
      release()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// The same category and options the record plugin sets when it starts,
  /// so starting the recorder later does not change the route.
  private func prepareSession() throws {
    try session.setCategory(
      .playAndRecord, options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP])
  }

  private func idFor(_ uid: String) -> Int {
    if let i = uids.firstIndex(of: uid) { return i }
    uids.append(uid)
    return uids.count - 1
  }

  private func snapshot() throws -> [String: Any] {
    try prepareSession()
    var devices: [[String: Any]] = []
    for port in session.availableInputs ?? [] {
      let type: Int
      var hearing = false
      switch port.portType {
      case .builtInMic: type = DeviceType.builtinMic
      case .headsetMic: type = DeviceType.wiredHeadset
      case .usbAudio: type = DeviceType.usbHeadset
      case .bluetoothHFP: type = DeviceType.bluetoothSco
      case .bluetoothLE:
        type = DeviceType.bluetoothSco
        hearing = true
      default: continue
      }
      devices.append([
        "id": idFor(port.uid),
        "type": type,
        "name": port.portName,
        "address": port.uid,
        "source": true,
        "sink": false,
        "comm": false,
        "ashaProfile": hearing,
        "hearingAccess": false,
      ])
    }
    return ["sdkInt": 0, "btPermission": true, "devices": devices]
  }

  private func route(method: String?, deviceId: Int?, _ result: @escaping FlutterResult) {
    release()
    switch method {
    case "sco":
      guard let id = deviceId, id >= 0, id < uids.count else {
        result(false)
        return
      }
      let uid = uids[id]
      guard let port = (session.availableInputs ?? []).first(where: { $0.uid == uid }) else {
        result(false)
        return
      }
      do {
        try prepareSession()
        try session.setPreferredInput(port)
        try session.setActive(true)
      } catch {
        result(false)
        return
      }
      heldUid = uid
      if currentInputUid() == uid {
        result(true)
        return
      }
      pending = result
      let work = DispatchWorkItem { [weak self] in self?.answer(false) }
      timeout = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    case "communication":
      result(false)
    default:
      result(true)
    }
  }

  private func release() {
    answer(false)
    if heldUid != nil {
      try? session.setPreferredInput(nil)
      heldUid = nil
    }
  }

  private func answer(_ ok: Bool) {
    timeout?.cancel()
    timeout = nil
    guard let p = pending else { return }
    pending = nil
    if !ok { heldUid = nil }
    p(ok)
  }

  private func currentInputUid() -> String? { session.currentRoute.inputs.first?.uid }

  private func routeChanged() {
    channel.invokeMethod("devicesChanged", arguments: nil)
    guard let uid = heldUid else { return }
    if pending != nil {
      if currentInputUid() == uid { answer(true) }
      return
    }
    let available = (session.availableInputs ?? []).contains { $0.uid == uid }
    if currentInputUid() != uid && !available {
      channel.invokeMethod("routeLost", arguments: nil)
    }
  }
}
