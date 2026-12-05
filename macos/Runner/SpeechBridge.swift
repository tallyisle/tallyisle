import AVFoundation
import Cocoa
import FlutterMacOS

/// macOS native MethodChannel bridge (`com.tallyisle/speech`):
/// - Honestly reports `unsupported` for built-in streaming STT (`getCapability`);
/// - Captures `16kHz 16-bit mono LinearPCM .wav` via `AVAudioRecorder` so macOS
///   supports `SpeechEngineMode.customHttp` (Whisper / SenseVoice) out of the box.
final class SpeechBridge: NSObject {
  static let shared = SpeechBridge()
  static let channelName = "com.tallyisle/speech"

  private var channel: FlutterMethodChannel?
  private var wavRecorder: AVAudioRecorder?
  private var wavTempUrl: URL?
  private var sessionGen: UInt64 = 0

  private override init() {
    super.init()
  }

  func attach(messenger: FlutterBinaryMessenger) {
    channel?.setMethodCallHandler(nil)
    let mc = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: messenger
    )
    mc.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
    channel = mc
  }

  func detach() {
    channel?.setMethodCallHandler(nil)
    channel = nil
    cancelWavRecording()
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getCapability":
      result([
        "supported": false,
        "permissionGranted": false,
        "offlineAvailable": false,
        "statusLabel": "当前平台支持配置自定义语音接口",
      ])
    case "startListening":
      result(
        FlutterError(
          code: "UNSUPPORTED",
          message: "macOS 请在智能识别引擎设置中配置自定义语音接口后使用语音记账",
          details: nil
        )
      )
    case "stopListening", "cancelListening":
      result(nil)
    case "getWavCaptureCapability":
      let hasDevice = AVCaptureDevice.default(for: .audio) != nil
      let status = AVCaptureDevice.authorizationStatus(for: .audio)
      let granted = hasDevice && (status == .authorized)
      let supported = hasDevice && (status != .restricted)
      let label: String
      if !hasDevice {
        label = "未检测到麦克风输入设备"
      } else if granted {
        label = "麦克风录音就绪"
      } else {
        label = "需要授予麦克风权限"
      }
      result([
        "supported": supported,
        "permissionGranted": granted,
        "statusLabel": label,
      ])
    case "startWavRecording":
      startWavRecording(result: result)
    case "stopWavRecording":
      stopWavRecording(result: result)
    case "cancelWavRecording":
      cancelWavRecording()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startWavRecording(result: @escaping FlutterResult) {
    guard AVCaptureDevice.default(for: .audio) != nil else {
      result(
        FlutterError(
          code: "NO_DEVICE",
          message: "未检测到麦克风输入设备，请连接麦克风后重试",
          details: nil
        )
      )
      return
    }
    sessionGen &+= 1
    let myGen = sessionGen
    AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
      DispatchQueue.main.async {
        guard let self = self else { return }
        if self.sessionGen != myGen {
          result(false)
          return
        }
        guard granted else {
          result(
            FlutterError(
              code: "PERMISSION_DENIED",
              message: "未获得麦克风权限，请在系统设置 -> 隐私与安全性 -> 麦克风中授权帐屿",
              details: nil
            )
          )
          return
        }
        self.cancelWavRecording(bumpGen: false)

        let fileUrl = FileManager.default.temporaryDirectory
          .appendingPathComponent("tallyisle_macos_speech_\(UUID().uuidString).wav")
        let settings: [String: Any] = [
          AVFormatIDKey: Int(kAudioFormatLinearPCM),
          AVSampleRateKey: 16000.0,
          AVNumberOfChannelsKey: 1,
          AVLinearPCMBitDepthKey: 16,
          AVLinearPCMIsBigEndianKey: false,
          AVLinearPCMIsFloatKey: false,
        ]
        do {
          let recorder = try AVAudioRecorder(url: fileUrl, settings: settings)
          recorder.prepareToRecord()
          guard recorder.record(forDuration: 60.0) else {
            try? FileManager.default.removeItem(at: fileUrl)
            result(
              FlutterError(
                code: "RECORD_START_FAILED",
                message: "无法启动麦克风录音，请检查系统输入设备",
                details: nil
              )
            )
            return
          }
          self.wavRecorder = recorder
          self.wavTempUrl = fileUrl
          result(true)
        } catch {
          try? FileManager.default.removeItem(at: fileUrl)
          result(
            FlutterError(
              code: "RECORD_INIT_FAILED",
              message: "初始化麦克风录音失败：\(error.localizedDescription)",
              details: nil
            )
          )
        }
      }
    }
  }

  private func stopWavRecording(result: @escaping FlutterResult) {
    let recorder = wavRecorder
    let fileUrl = wavTempUrl
    wavRecorder = nil
    wavTempUrl = nil
    recorder?.stop()

    guard let url = fileUrl else {
      result(FlutterError(code: "NOT_RECORDING", message: "当前没有进行中的录音", details: nil))
      return
    }
    defer {
      try? FileManager.default.removeItem(at: url)
    }
    guard let data = try? Data(contentsOf: url), Self.hasMeaningfulWavPcmData(data) else {
      result(FlutterError(code: "EMPTY_AUDIO", message: "未采集到有效语音，请按住说话稍长一些", details: nil))
      return
    }
    result(FlutterStandardTypedData(bytes: data))
  }

  private func cancelWavRecording(bumpGen: Bool = true) {
    if bumpGen {
      sessionGen &+= 1
    }
    let recorder = wavRecorder
    let fileUrl = wavTempUrl
    wavRecorder = nil
    wavTempUrl = nil
    recorder?.stop()
    if let url = fileUrl {
      try? FileManager.default.removeItem(at: url)
    }
  }

  private static func hasMeaningfulWavPcmData(_ data: Data) -> Bool {
    guard data.count >= 44 else { return false }
    return data.withUnsafeBytes { rawBuf -> Bool in
      guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
        return false
      }
      let len = rawBuf.count
      guard base[0] == 0x52, base[1] == 0x49, base[2] == 0x46, base[3] == 0x46,
        base[8] == 0x57, base[9] == 0x41, base[10] == 0x56, base[11] == 0x45
      else {
        return false
      }
      var offset = 12
      while offset + 8 <= len {
        let isData = base[offset] == 0x64 && base[offset + 1] == 0x61 &&
          base[offset + 2] == 0x74 && base[offset + 3] == 0x61
        let chunkSize = Int(base[offset + 4]) |
          (Int(base[offset + 5]) << 8) |
          (Int(base[offset + 6]) << 16) |
          (Int(base[offset + 7]) << 24)
        if chunkSize < 0 { return false }
        let payloadStart = offset + 8
        if isData {
          let available = min(chunkSize, len - payloadStart)
          return available >= 3200
        }
        let padded = chunkSize + (chunkSize & 1)
        if padded < 0 || payloadStart + padded > len { break }
        offset = payloadStart + padded
      }
      return false
    }
  }
}
