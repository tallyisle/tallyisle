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
      let status = AVCaptureDevice.authorizationStatus(for: .audio)
      let granted = (status == .authorized)
      let supported = (status != .restricted)
      result([
        "supported": supported,
        "permissionGranted": granted,
        "statusLabel": granted ? "麦克风录音就绪" : "需要授予麦克风权限",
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
    AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
      DispatchQueue.main.async {
        guard let self = self else { return }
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
        self.cancelWavRecording()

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
    guard let data = try? Data(contentsOf: url), data.count > 44 else {
      result(FlutterError(code: "EMPTY_AUDIO", message: "未采集到有效语音，请按住说话稍长一些", details: nil))
      return
    }
    result(FlutterStandardTypedData(bytes: data))
  }

  private func cancelWavRecording() {
    let recorder = wavRecorder
    let fileUrl = wavTempUrl
    wavRecorder = nil
    wavTempUrl = nil
    recorder?.stop()
    if let url = fileUrl {
      try? FileManager.default.removeItem(at: url)
    }
  }
}
