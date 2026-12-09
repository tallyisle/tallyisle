import Cocoa
import FlutterMacOS
import Foundation
import LocalAuthentication

/// macOS native MethodChannel bridge (`com.tallyisle/biometrics`) backed by
/// Apple's `LocalAuthentication` framework (Touch ID) with zero external
/// dependencies (`F-024`, `ADR-008`).
final class BiometricBridge: NSObject {
  static let shared = BiometricBridge()
  static let channelName = "com.tallyisle/biometrics"

  private static let statusAvailable = "available"
  private static let statusNotEnrolled = "notEnrolled"
  private static let statusNoHardware = "noHardware"
  private static let statusTemporarilyUnavailable = "temporarilyUnavailable"

  private static let outcomeAuthenticated = "authenticated"
  private static let outcomeCancelled = "cancelled"
  private static let outcomeLockout = "lockout"
  private static let outcomeUnavailable = "unavailable"
  private static let outcomeFailed = "failed"

  /// Raw `LAPublicDefines.h` codes for Magic Keyboard Touch ID pairing/connection
  /// on macOS 11.2+ (`kLAErrorBiometryNotPaired = -12`, `kLAErrorBiometryDisconnected = -13`).
  private static let rawCodeBiometryNotPaired = -12
  private static let rawCodeBiometryDisconnected = -13

  private final class AuthSession {
    let context: LAContext
    private let result: FlutterResult
    private let lock = NSLock()
    private var finished = false

    init(context: LAContext, result: @escaping FlutterResult) {
      self.context = context
      self.result = result
    }

    private func deliverPayload(outcome: String, message: String) {
      let payload: [String: Any] = [
        "outcome": outcome,
        "message": message,
      ]
      let callback = self.result
      if Thread.isMainThread {
        callback(payload)
      } else {
        DispatchQueue.main.async {
          callback(payload)
        }
      }
    }

    @discardableResult
    func complete(outcome: String, message: String) -> Bool {
      lock.lock()
      if finished {
        lock.unlock()
        return false
      }
      finished = true
      lock.unlock()

      deliverPayload(outcome: outcome, message: message)
      return true
    }

    func cancel(reason: String) {
      lock.lock()
      if finished {
        lock.unlock()
        return
      }
      finished = true
      lock.unlock()

      context.invalidate()
      deliverPayload(outcome: BiometricBridge.outcomeCancelled, message: reason)
    }
  }

  private var channel: FlutterMethodChannel?
  private var activeSession: AuthSession?
  private var workspaceObservers: [NSObjectProtocol] = []
  private var appObservers: [NSObjectProtocol] = []

  private override init() {
    super.init()
    // Never cancel on `NSApplication.willResignActiveNotification` or
    // `didResignActiveNotification`: presenting the system `SecurityAgent`
    // Touch ID dialog temporarily takes key focus from `NSApp`.
    // Only cancel when the user explicitly hides/miniaturizes TallyIsle or
    // when the Mac enters sleep / switches user session.
    let wsCenter = NSWorkspace.shared.notificationCenter
    let sessionEvents: [Notification.Name] = [
      NSWorkspace.willSleepNotification,
      NSWorkspace.screensDidSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification,
    ]
    for name in sessionEvents {
      workspaceObservers.append(
        wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          guard let self = self else { return }
          let reason = Self.isChineseLocale()
            ? "系统会话已挂起，已取消触控 ID 验证"
            : "System session suspended; Touch ID verification cancelled"
          self.cancelCurrentSession(reason: reason)
        }
      )
    }

    let appCenter = NotificationCenter.default
    appObservers.append(
      appCenter.addObserver(
        forName: NSApplication.didHideNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        guard let self = self else { return }
        let reason = Self.isChineseLocale()
          ? "应用已隐藏至后台，已取消触控 ID 验证"
          : "App hidden to background; Touch ID verification cancelled"
        self.cancelCurrentSession(reason: reason)
      }
    )
    appObservers.append(
      appCenter.addObserver(
        forName: NSWindow.didMiniaturizeNotification,
        object: nil,
        queue: .main
      ) { [weak self] notification in
        guard let self = self, notification.object is MainFlutterWindow else { return }
        let reason = Self.isChineseLocale()
          ? "窗口已最小化至程序坞，已取消触控 ID 验证"
          : "Window minimized to Dock; Touch ID verification cancelled"
        self.cancelCurrentSession(reason: reason)
      }
    )
  }

  deinit {
    let wsCenter = NSWorkspace.shared.notificationCenter
    for token in workspaceObservers {
      wsCenter.removeObserver(token)
    }
    let appCenter = NotificationCenter.default
    for token in appObservers {
      appCenter.removeObserver(token)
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

  func detach() {
    let unbind = {
      self.channel?.setMethodCallHandler(nil)
      self.channel = nil
      let reason = Self.isChineseLocale()
        ? "已取消生物识别验证"
        : "Biometric verification cancelled"
      self.cancelCurrentSession(reason: reason)
    }
    if Thread.isMainThread {
      unbind()
    } else {
      DispatchQueue.main.async(execute: unbind)
    }
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let dispatchOnMain = {
      switch call.method {
      case "checkAvailability":
        result(self.queryAvailability())
      case "authenticate":
        self.handleAuthenticate(call: call, result: result)
      case "cancelAuthentication":
        let reason = Self.isChineseLocale()
          ? "已取消生物识别验证"
          : "Biometric verification cancelled"
        self.cancelCurrentSession(reason: reason)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    if Thread.isMainThread {
      dispatchOnMain()
    } else {
      DispatchQueue.main.async(execute: dispatchOnMain)
    }
  }

  private func queryAvailability() -> [String: Any] {
    let isZh = Self.isChineseLocale()

    let passcodeContext = LAContext()
    var passcodeError: NSError?
    let deviceSecure = passcodeContext.canEvaluatePolicy(
      .deviceOwnerAuthentication,
      error: &passcodeError
    )

    let context = LAContext()
    var authError: NSError?
    let canEvaluate = context.canEvaluatePolicy(
      .deviceOwnerAuthenticationWithBiometrics,
      error: &authError
    )
    let biometryType = context.biometryType

    if canEvaluate {
      return [
        "status": Self.statusAvailable,
        "reason": isZh ? "可使用系统触控 ID 解锁" : "Touch ID is ready to unlock TallyIsle",
        "deviceSecure": deviceSecure,
      ]
    }

    let extracted = Self.extractLAErrorCode(authError)
    if extracted.rawCode == Self.rawCodeBiometryNotPaired {
      return [
        "status": Self.statusNoHardware,
        "reason": isZh
          ? "当前 Mac 未配备或未配对触控 ID 硬件"
          : "No Touch ID hardware or Magic Keyboard with Touch ID is paired with this Mac",
        "deviceSecure": deviceSecure,
      ]
    }
    if extracted.rawCode == Self.rawCodeBiometryDisconnected {
      if biometryType == .none {
        return [
          "status": Self.statusNoHardware,
          "reason": isZh
            ? "当前 Mac 未连接触控 ID 硬件"
            : "Touch ID hardware is not connected on this Mac",
          "deviceSecure": deviceSecure,
        ]
      }
      return [
        "status": Self.statusTemporarilyUnavailable,
        "reason": isZh
          ? "触控 ID 当前不可用（如合盖外接显示器或妙控键盘未连接），请使用数字密码"
          : "Touch ID is currently disconnected (e.g. closed-display mode or keyboard off); please use PIN",
        "deviceSecure": deviceSecure,
      ]
    }

    if let code = extracted.code {
      switch code {
      case .biometryNotEnrolled:
        if biometryType == .none {
          return [
            "status": Self.statusNoHardware,
            "reason": isZh ? "当前 Mac 未配备触控 ID 硬件" : "This Mac does not have Touch ID hardware",
            "deviceSecure": deviceSecure,
          ]
        }
        return [
          "status": Self.statusNotEnrolled,
          "reason": isZh
            ? "系统尚未录入触控 ID，请先在系统设置中录入指纹"
            : "Touch ID is not enrolled; please add a fingerprint in macOS System Settings",
          "deviceSecure": deviceSecure,
        ]
      case .passcodeNotSet:
        if biometryType == .none {
          return [
            "status": Self.statusNoHardware,
            "reason": isZh ? "当前 Mac 未配备触控 ID 硬件" : "This Mac does not have Touch ID hardware",
            "deviceSecure": false,
          ]
        }
        return [
          "status": Self.statusNotEnrolled,
          "reason": isZh
            ? "系统尚未设置登录密码与触控 ID"
            : "System password and Touch ID are not configured",
          "deviceSecure": false,
        ]
      case .biometryLockout:
        return [
          "status": Self.statusTemporarilyUnavailable,
          "reason": isZh
            ? "触控 ID 尝试次数过多已被系统暂时锁定，请使用数字密码"
            : "Touch ID is temporarily locked after too many attempts; please use PIN",
          "deviceSecure": deviceSecure,
        ]
      case .biometryNotAvailable:
        if biometryType == .none {
          return [
            "status": Self.statusNoHardware,
            "reason": isZh ? "当前 Mac 未配备触控 ID 硬件" : "This Mac does not have Touch ID hardware",
            "deviceSecure": deviceSecure,
          ]
        }
        return [
          "status": Self.statusTemporarilyUnavailable,
          "reason": isZh
            ? "触控 ID 当前暂不可用（如合盖外接显示器或远程会话中），请使用数字密码"
            : "Touch ID is temporarily unavailable (e.g. closed-display mode or remote session); please use PIN",
          "deviceSecure": deviceSecure,
        ]
      default:
        break
      }
    }

    if biometryType == .none {
      return [
        "status": Self.statusNoHardware,
        "reason": isZh ? "当前 Mac 未配备触控 ID 硬件" : "This Mac does not have Touch ID hardware",
        "deviceSecure": deviceSecure,
      ]
    }
    return [
      "status": Self.statusTemporarilyUnavailable,
      "reason": isZh
        ? "触控 ID 当前暂不可用，请使用数字密码"
        : "Touch ID is temporarily unavailable; please use PIN",
      "deviceSecure": deviceSecure,
    ]
  }

  private func handleAuthenticate(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let isZh = Self.isChineseLocale()
    let context = LAContext()
    var precheckError: NSError?
    let canEvaluate = context.canEvaluatePolicy(
      .deviceOwnerAuthenticationWithBiometrics,
      error: &precheckError
    )
    if !canEvaluate {
      let extracted = Self.extractLAErrorCode(precheckError)
      if extracted.code == .biometryLockout {
        result([
          "outcome": Self.outcomeLockout,
          "message": isZh
            ? "生物识别尝试次数过多，请使用数字密码解锁"
            : "Too many biometric attempts; please unlock with PIN",
        ])
        return
      }
      let availability = queryAvailability()
      let fallbackMessage = isZh ? "触控 ID 当前不可用，请使用数字密码" : "Touch ID is currently unavailable; please use PIN"
      let reason = (availability["reason"] as? String) ?? fallbackMessage
      result([
        "outcome": Self.outcomeUnavailable,
        "message": reason,
      ])
      return
    }

    let supersedeReason = isZh
      ? "已开启新的生物识别请求"
      : "Started a new biometric authentication request"
    cancelCurrentSession(reason: supersedeReason)

    let defaultTitle = isZh
      ? "验证身份以解锁帐屿"
      : "Verify identity to unlock TallyIsle"
    let defaultNegative = isZh ? "使用数字密码" : "Use PIN"

    let args = call.arguments as? [String: Any]
    let rawTitle = (args?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawSubtitle = (args?["subtitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawNegative = (args?["negativeButtonText"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines)

    let chosenReason: String
    if let title = rawTitle, !title.isEmpty {
      chosenReason = String(title.prefix(200))
    } else if let subtitle = rawSubtitle, !subtitle.isEmpty {
      chosenReason = String(subtitle.prefix(200))
    } else {
      chosenReason = defaultTitle
    }
    let safeReason = chosenReason.isEmpty ? defaultTitle : chosenReason

    let negativeText: String
    if let neg = rawNegative, !neg.isEmpty {
      negativeText = String(neg.prefix(60))
    } else {
      negativeText = defaultNegative
    }

    context.localizedCancelTitle = negativeText
    context.localizedFallbackTitle = ""

    let session = AuthSession(context: context, result: result)
    activeSession = session

    context.evaluatePolicy(
      .deviceOwnerAuthenticationWithBiometrics,
      localizedReason: safeReason
    ) { [weak self] success, evaluateError in
      DispatchQueue.main.async { [weak self] in
        self?.handleEvaluationReply(
          session: session,
          success: success,
          error: evaluateError,
          isZh: isZh
        )
      }
    }
  }

  private func handleEvaluationReply(
    session: AuthSession,
    success: Bool,
    error: Error?,
    isZh: Bool
  ) {
    if success {
      finishSession(
        session,
        outcome: Self.outcomeAuthenticated,
        message: isZh ? "生物识别验证通过" : "Biometric verification succeeded"
      )
      return
    }

    let extracted = Self.extractLAErrorCode(error)
    if extracted.rawCode == Self.rawCodeBiometryNotPaired
      || extracted.rawCode == Self.rawCodeBiometryDisconnected
    {
      finishSession(
        session,
        outcome: Self.outcomeUnavailable,
        message: isZh ? "触控 ID 当前不可用，请使用数字密码" : "Touch ID is currently unavailable; please use PIN"
      )
      return
    }

    if let code = extracted.code {
      switch code {
      case .userCancel, .userFallback:
        finishSession(
          session,
          outcome: Self.outcomeCancelled,
          message: isZh ? "已切换为数字密码验证" : "Switched to PIN verification"
        )
        return
      case .systemCancel, .appCancel:
        finishSession(
          session,
          outcome: Self.outcomeCancelled,
          message: isZh ? "已取消生物识别，请输入数字密码" : "Biometric verification cancelled; please enter PIN"
        )
        return
      case .biometryLockout:
        finishSession(
          session,
          outcome: Self.outcomeLockout,
          message: isZh ? "生物识别尝试次数过多，请使用数字密码解锁" : "Too many biometric attempts; please unlock with PIN"
        )
        return
      case .biometryNotEnrolled, .passcodeNotSet, .biometryNotAvailable, .invalidContext, .notInteractive:
        finishSession(
          session,
          outcome: Self.outcomeUnavailable,
          message: isZh ? "生物识别当前不可用，请使用数字密码" : "Biometric authentication is currently unavailable; please use PIN"
        )
        return
      case .authenticationFailed:
        finishSession(
          session,
          outcome: Self.outcomeFailed,
          message: isZh ? "生物识别未通过，请使用数字密码" : "Biometric verification failed; please use PIN"
        )
        return
      default:
        break
      }
    }

    finishSession(
      session,
      outcome: Self.outcomeFailed,
      message: isZh ? "生物识别未通过，请使用数字密码" : "Biometric verification failed; please use PIN"
    )
  }

  private func finishSession(_ session: AuthSession, outcome: String, message: String) {
    if activeSession === session {
      activeSession = nil
    }
    session.complete(outcome: outcome, message: message)
  }

  private func cancelCurrentSession(reason: String) {
    guard let existing = activeSession else {
      return
    }
    activeSession = nil
    existing.cancel(reason: reason)
  }

  private static func extractLAErrorCode(_ error: Error?) -> (code: LAError.Code?, rawCode: Int?) {
    guard let error = error else {
      return (nil, nil)
    }
    if let laError = error as? LAError {
      return (laError.code, laError.code.rawValue)
    }
    let nsError = error as NSError
    if nsError.domain == LAErrorDomain {
      return (LAError.Code(rawValue: nsError.code), nsError.code)
    }
    return (nil, nil)
  }

  private static func isChineseLocale() -> Bool {
    let preferred = (Locale.preferredLanguages.first ?? Locale.current.identifier)
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    return preferred.hasPrefix("zh")
  }
}
