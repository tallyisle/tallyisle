import Flutter
import Foundation
import LocalAuthentication
import UIKit

/// iOS native MethodChannel bridge (`com.tallyisle/biometrics`) backed by
/// Apple's `LocalAuthentication` framework (Face ID / Touch ID) with zero
/// external dependencies (`F-024`, `ADR-008`).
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
  private weak var attachedMessenger: AnyObject?
  private var activeSession: AuthSession?
  private var backgroundObserver: NSObjectProtocol?

  private override init() {
    super.init()
    // Observe only `didEnterBackgroundNotification` (actual app backgrounding).
    // Never cancel on `willResignActiveNotification`, which iOS fires transiently
    // when presenting the system Face ID / Touch ID sheet or Face ID TCC alert.
    backgroundObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self = self else { return }
      let reason = Self.isChineseLocale()
        ? "应用已切入后台，已取消生物识别验证"
        : "App entered background; biometric verification cancelled"
      self.cancelCurrentSession(reason: reason)
    }
  }

  deinit {
    if let obs = backgroundObserver {
      NotificationCenter.default.removeObserver(obs)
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
      self.attachedMessenger = messenger as AnyObject
    }
    if Thread.isMainThread {
      bind()
    } else {
      DispatchQueue.main.async(execute: bind)
    }
  }

  func attachIfNeeded(messenger: FlutterBinaryMessenger) {
    let bindIfNeeded = {
      if self.channel == nil || self.attachedMessenger !== (messenger as AnyObject) {
        self.attach(messenger: messenger)
      }
    }
    if Thread.isMainThread {
      bindIfNeeded()
    } else {
      DispatchQueue.main.async(execute: bindIfNeeded)
    }
  }

  func detach() {
    let unbind = {
      self.channel?.setMethodCallHandler(nil)
      self.channel = nil
      self.attachedMessenger = nil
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
      let reason: String
      switch biometryType {
      case .faceID:
        reason = isZh ? "可使用系统面容 ID 解锁" : "Face ID is ready to unlock TallyIsle"
      case .touchID:
        reason = isZh ? "可使用系统触控 ID 解锁" : "Touch ID is ready to unlock TallyIsle"
      default:
        reason = isZh ? "可使用系统生物识别解锁" : "Biometric authentication is ready"
      }
      return [
        "status": Self.statusAvailable,
        "reason": reason,
        "deviceSecure": deviceSecure,
      ]
    }

    let extracted = Self.extractLAErrorCode(authError)
    if let code = extracted.code {
      switch code {
      case .biometryNotEnrolled:
        let reason: String
        switch biometryType {
        case .faceID:
          reason = isZh
            ? "系统尚未录入面容 ID，请先在系统设置中录入"
            : "Face ID is not set up; please enroll Face ID in iOS Settings"
        case .touchID:
          reason = isZh
            ? "系统尚未录入触控 ID，请先在系统设置中录入"
            : "Touch ID is not set up; please enroll Touch ID in iOS Settings"
        case .none:
          reason = isZh
            ? "系统尚未录入指纹或面容，请先在系统设置中录入"
            : "Biometrics is not enrolled; please set it up in iOS Settings"
        default:
          reason = isZh
            ? "系统尚未录入生物特征，请先在系统设置中录入"
            : "Biometrics is not enrolled; please set it up in iOS Settings"
        }
        return [
          "status": Self.statusNotEnrolled,
          "reason": reason,
          "deviceSecure": deviceSecure,
        ]
      case .passcodeNotSet:
        return [
          "status": Self.statusNotEnrolled,
          "reason": isZh
            ? "系统尚未设置锁屏密码，请先在系统设置中开启"
            : "Device passcode is not set; please configure a passcode in iOS Settings",
          "deviceSecure": false,
        ]
      case .biometryLockout:
        return [
          "status": Self.statusTemporarilyUnavailable,
          "reason": isZh
            ? "生物识别尝试次数过多已被系统暂时锁定，请使用数字密码"
            : "Biometrics is temporarily locked after too many attempts; please use PIN",
          "deviceSecure": deviceSecure,
        ]
      case .biometryNotAvailable:
        switch biometryType {
        case .faceID:
          return [
            "status": Self.statusTemporarilyUnavailable,
            "reason": isZh
              ? "面容 ID 权限未开启或当前不可用，请在系统「设置 → 帐屿」中允许面容 ID"
              : "Face ID permission is disabled or unavailable; allow Face ID for TallyIsle in Settings",
            "deviceSecure": deviceSecure,
          ]
        case .touchID:
          return [
            "status": Self.statusTemporarilyUnavailable,
            "reason": isZh
              ? "触控 ID 当前暂不可用，请使用数字密码"
              : "Touch ID is temporarily unavailable; please use PIN",
            "deviceSecure": deviceSecure,
          ]
        case .none:
          return [
            "status": Self.statusNoHardware,
            "reason": isZh
              ? "当前设备无触控 ID 或面容 ID 硬件"
              : "This device does not have Touch ID or Face ID hardware",
            "deviceSecure": deviceSecure,
          ]
        default:
          return [
            "status": Self.statusTemporarilyUnavailable,
            "reason": isZh
              ? "生物识别当前暂不可用，请使用数字密码"
              : "Biometric authentication is temporarily unavailable; please use PIN",
            "deviceSecure": deviceSecure,
          ]
        }
      default:
        break
      }
    }

    if biometryType == .none {
      return [
        "status": Self.statusNoHardware,
        "reason": isZh
          ? "当前设备无触控 ID 或面容 ID 硬件"
          : "This device does not have Touch ID or Face ID hardware",
        "deviceSecure": deviceSecure,
      ]
    }
    return [
      "status": Self.statusTemporarilyUnavailable,
      "reason": isZh
        ? "生物识别硬件暂不可用，请使用数字密码"
        : "Biometric authentication is temporarily unavailable; please use PIN",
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
      let fallbackMessage = isZh ? "生物识别当前不可用，请使用数字密码" : "Biometrics is currently unavailable; please use PIN"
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
