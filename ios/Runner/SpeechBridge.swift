import AVFoundation
import Flutter
import Foundation
import Speech

/// iOS native MethodChannel bridge (`com.tallyisle/speech`) providing:
/// 1. Streaming speech recognition via `SFSpeechRecognizer` (preferring on-device recognition);
/// 2. `16kHz 16-bit mono WAV` capture via `AVAudioRecorder` for custom HTTP STT.
final class SpeechBridge: NSObject {
  static let shared = SpeechBridge()
  static let channelName = "com.tallyisle/speech"

  private var channel: FlutterMethodChannel?
  private let audioEngine = AVAudioEngine()
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private var lastTranscript: String = ""
  private var sttActive = false
  private var tapInstalled = false

  private var wavRecorder: AVAudioRecorder?
  private var wavTempUrl: URL?
  private var sessionGen: UInt64 = 0
  private var interruptionObserver: NSObjectProtocol?

  private override init() {
    super.init()
    interruptionObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification,
      object: AVAudioSession.sharedInstance(),
      queue: .main
    ) { [weak self] notification in
      self?.handleAudioInterruption(notification)
    }
  }

  deinit {
    if let obs = interruptionObserver {
      NotificationCenter.default.removeObserver(obs)
    }
  }

  private func handleAudioInterruption(_ notification: Notification) {
    guard let info = notification.userInfo,
      let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: rawType),
      type == .began
    else {
      return
    }
    let wasActive = sttActive || wavRecorder != nil
    guard wasActive else { return }
    let fallback = lastTranscript
    sessionGen &+= 1
    cancelListening(bumpGen: false)
    cancelWavRecording(bumpGen: false)
    if !fallback.isEmpty {
      channel?.invokeMethod("onSpeechFinal", arguments: ["text": fallback])
    } else {
      channel?.invokeMethod(
        "onSpeechError",
        arguments: [
          "code": "AUDIO_INTERRUPTED",
          "message": "录音被来电或系统音频中断，请稍后重试",
        ]
      )
    }
  }

  func attach(messenger: FlutterBinaryMessenger) {
    let bind = {
      self.channel?.setMethodCallHandler(nil)
      let mc = FlutterMethodChannel(
        name: Self.channelName,
        binaryMessenger: messenger
      )
      mc.setMethodCallHandler { [weak self] call, result in
        self?.handleMethodCall(call, result: result)
      }
      self.channel = mc
    }
    if Thread.isMainThread {
      bind()
    } else {
      DispatchQueue.main.async(execute: bind)
    }
  }

  func attachIfNeeded(messenger: FlutterBinaryMessenger) {
    let bindIfNeeded = {
      if self.channel == nil {
        self.attach(messenger: messenger)
      }
    }
    if Thread.isMainThread {
      bindIfNeeded()
    } else {
      DispatchQueue.main.async(execute: bindIfNeeded)
    }
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getCapability":
      let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
      let supported = recognizer?.isAvailable ?? false
      let speechAuth = SFSpeechRecognizer.authorizationStatus() == .authorized
      let micAuth = AVAudioSession.sharedInstance().recordPermission == .granted
      let onDevice: Bool
      if #available(iOS 13.0, *) {
        onDevice = recognizer?.supportsOnDeviceRecognition ?? false
      } else {
        onDevice = false
      }
      result([
        "supported": recognizer != nil,
        "permissionGranted": speechAuth && micAuth,
        "offlineAvailable": onDevice || supported,
        "statusLabel": (speechAuth && micAuth) ? "系统语音识别就绪" : "需要授予麦克风与语音识别权限",
      ])
    case "startListening":
      let args = call.arguments as? [String: Any]
      let locale = (args?["locale"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      startListening(locale: (locale?.isEmpty == false) ? locale! : "zh-CN", result: result)
    case "stopListening":
      stopListening()
      result(nil)
    case "cancelListening":
      cancelListening()
      result(nil)
    case "getWavCaptureCapability":
      let micAuth = AVAudioSession.sharedInstance().recordPermission == .granted
      result([
        "supported": true,
        "permissionGranted": micAuth,
        "statusLabel": micAuth ? "麦克风录音就绪" : "需要授予麦克风权限",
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

  private func startListening(locale: String, result: @escaping FlutterResult) {
    sessionGen &+= 1
    let myGen = sessionGen
    SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
      guard let self = self else { return }
      guard authStatus == .authorized else {
        DispatchQueue.main.async {
          if self.sessionGen != myGen {
            result(false)
            return
          }
          result(
            FlutterError(
              code: "PERMISSION_DENIED",
              message: "未获得语音识别权限，请在系统设置中开启",
              details: nil
            )
          )
        }
        return
      }
      AVAudioSession.sharedInstance().requestRecordPermission { micGranted in
        DispatchQueue.main.async {
          if self.sessionGen != myGen {
            result(false)
            return
          }
          guard micGranted else {
            result(
              FlutterError(
                code: "PERMISSION_DENIED",
                message: "未获得麦克风权限，请在系统设置中开启",
                details: nil
              )
            )
            return
          }
          self.beginStreamingSession(locale: locale, expectedGen: myGen, result: result)
        }
      }
    }
  }

  private func beginStreamingSession(
    locale: String,
    expectedGen: UInt64,
    result: @escaping FlutterResult
  ) {
    if sessionGen != expectedGen {
      result(false)
      return
    }
    cancelWavRecording(bumpGen: false)
    cancelListening(bumpGen: false)

    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)),
      recognizer.isAvailable
    else {
      result(
        FlutterError(
          code: "UNSUPPORTED",
          message: "当前语言语音识别服务暂不可用，可切换自定义语音接口",
          details: nil
        )
      )
      return
    }

    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(
        .playAndRecord,
        mode: .measurement,
        options: [.defaultToSpeaker, .allowBluetooth]
      )
      try session.setActive(true, options: .notifyOthersOnDeactivation)
    } catch {
      result(
        FlutterError(
          code: "AUDIO_SESSION_FAILED",
          message: "无法激活音频会话：\(error.localizedDescription)",
          details: nil
        )
      )
      return
    }

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    if #available(iOS 13.0, *), recognizer.supportsOnDeviceRecognition {
      request.requiresOnDeviceRecognition = true
    }
    recognitionRequest = request
    lastTranscript = ""
    sttActive = true

    let inputNode = audioEngine.inputNode
    if tapInstalled {
      inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    let inputFormat = inputNode.inputFormat(forBus: 0)
    let recordingFormat = inputNode.outputFormat(forBus: 0)
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
      recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0
    else {
      sttActive = false
      cleanupStreamingEngine()
      result(
        FlutterError(
          code: "AUDIO_ROUTE_BUSY",
          message: "当前音频输入通道被占用或不可用（如通话中），请稍后重试",
          details: nil
        )
      )
      return
    }
    let localRequest = request
    inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
      localRequest.append(buffer)
    }
    tapInstalled = true

    audioEngine.prepare()
    do {
      try audioEngine.start()
    } catch {
      cleanupStreamingEngine()
      result(
        FlutterError(
          code: "AUDIO_START_FAILED",
          message: "无法启动麦克风采集：\(error.localizedDescription)",
          details: nil
        )
      )
      return
    }

    recognitionTask = recognizer.recognitionTask(with: request) { [weak self] res, err in
      DispatchQueue.main.async {
        guard let self = self, self.sttActive else { return }
        if let res = res {
          let text = res.bestTranscription.formattedString.trimmingCharacters(
            in: .whitespacesAndNewlines
          )
          if !text.isEmpty {
            self.lastTranscript = text
            self.channel?.invokeMethod("onSpeechPartial", arguments: ["text": text])
          }
          if res.isFinal {
            self.sttActive = false
            self.cleanupStreamingEngine()
            self.channel?.invokeMethod("onSpeechFinal", arguments: ["text": self.lastTranscript])
            return
          }
        }
        if err != nil {
          self.sttActive = false
          let fallback = self.lastTranscript
          self.cleanupStreamingEngine()
          if !fallback.isEmpty {
            self.channel?.invokeMethod("onSpeechFinal", arguments: ["text": fallback])
          } else {
            self.channel?.invokeMethod(
              "onSpeechError",
              arguments: [
                "code": "SPEECH_FAILED",
                "message": "未听到清晰语音，请靠近麦克风重试",
              ]
            )
          }
        }
      }
    }

    result(true)
  }

  private func stopListening() {
    if audioEngine.isRunning {
      audioEngine.stop()
    }
    if tapInstalled {
      audioEngine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    recognitionRequest?.endAudio()
  }

  private func cancelListening(bumpGen: Bool = true) {
    if bumpGen {
      sessionGen &+= 1
    }
    sttActive = false
    lastTranscript = ""
    cleanupStreamingEngine()
  }

  private func cleanupStreamingEngine() {
    if audioEngine.isRunning {
      audioEngine.stop()
    }
    if tapInstalled {
      audioEngine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    recognitionRequest?.endAudio()
    recognitionTask?.cancel()
    recognitionRequest = nil
    recognitionTask = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func startWavRecording(result: @escaping FlutterResult) {
    sessionGen &+= 1
    let myGen = sessionGen
    AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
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
              message: "未获得麦克风录音权限，请在系统设置中开启",
              details: nil
            )
          )
          return
        }
        self.cancelListening(bumpGen: false)
        self.cancelWavRecording(bumpGen: false)

        do {
          let session = AVAudioSession.sharedInstance()
          try session.setCategory(
            .playAndRecord,
            mode: .measurement,
            options: [.defaultToSpeaker, .allowBluetooth]
          )
          try session.setActive(true, options: .notifyOthersOnDeactivation)

          let fileUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("tallyisle_speech_\(UUID().uuidString).wav")
          let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
          ]
          let recorder = try AVAudioRecorder(url: fileUrl, settings: settings)
          recorder.prepareToRecord()
          guard recorder.record(forDuration: 60.0) else {
            try? FileManager.default.removeItem(at: fileUrl)
            result(
              FlutterError(
                code: "RECORD_START_FAILED",
                message: "启动麦克风录音失败",
                details: nil
              )
            )
            return
          }
          self.wavRecorder = recorder
          self.wavTempUrl = fileUrl
          result(true)
        } catch {
          result(
            FlutterError(
              code: "RECORD_INIT_FAILED",
              message: "无法启动录音：\(error.localizedDescription)",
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
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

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
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  /// Verifies that a RIFF/WAVE container holds at least `3,200` bytes (`>= 100ms`
  /// at 16kHz 16-bit mono) inside its `"data"` chunk, skipping Apple's `4,096`-byte
  /// `FLLR` alignment header when 0 samples were recorded (`P2-1.3`).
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
