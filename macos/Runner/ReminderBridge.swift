import Cocoa
import FlutterMacOS
import Foundation
import UserNotifications

/// macOS native MethodChannel bridge (`com.tallyisle/reminders`) backed by
/// `UNUserNotificationCenter` (`UNCalendarNotificationTrigger`) so both daily
/// repeating reminders and one-shot financial due reminders fire via macOS
/// `usernoted` even after quitting TallyIsle (`Cmd+Q`).
final class ReminderBridge: NSObject, UNUserNotificationCenterDelegate {
  static let shared = ReminderBridge()

  static let channelName = "com.tallyisle/reminders"
  private static let requestIdentifierPrefix = "com.tallyisle.reminder."
  private static let launchRouteKey = "launch_route"
  private static let pendingLaunchRouteDefaultsKey = "com.tallyisle.reminder.pendingLaunchRoute"
  private static let defaultReminderTip = "是时候来记账啦！"
  private static let defaultLaunchRoute = "/record/new"
  private static let exactAllowedRoutes: Set<String> = [
    "/",
    "/calendar",
    "/record/new",
    "/reminders",
    "/periodic",
    "/automation/auto-bill",
    "/automation/auto-bill?tab=drafts",
    "/automation/smart-bill",
    "/automation/ocr",
  ]

  private let stateLock = NSLock()
  private var channel: FlutterMethodChannel?
  private var pendingLaunchRoute: String?
  private var isDartChannelReady = false
  private var flushGeneration: UInt64 = 0
  private weak var previousDelegate: UNUserNotificationCenterDelegate?

  private override init() {
    super.init()
    let stored = UserDefaults.standard.string(forKey: Self.pendingLaunchRouteDefaultsKey)
    if let valid = Self.sanitizeExternalLaunchRoute(stored) {
      pendingLaunchRoute = valid
    } else if stored != nil {
      UserDefaults.standard.removeObject(forKey: Self.pendingLaunchRouteDefaultsKey)
    }
    installNotificationCenterDelegate()
  }

  private func persistPendingRouteLocked(_ route: String?) {
    pendingLaunchRoute = route
    if let route = route, !route.isEmpty {
      UserDefaults.standard.set(route, forKey: Self.pendingLaunchRouteDefaultsKey)
    } else {
      UserDefaults.standard.removeObject(forKey: Self.pendingLaunchRouteDefaultsKey)
    }
  }

  static func sanitizeExternalLaunchRoute(_ rawRoute: String?) -> String? {
    guard let trimmed = rawRoute?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty,
      trimmed.utf8.count <= 256,
      trimmed.hasPrefix("/"),
      !trimmed.hasPrefix("//")
    else {
      return nil
    }
    for scalar in trimmed.unicodeScalars {
      if scalar.value <= 0x20 || scalar.value == 0x7F {
        return nil
      }
    }
    if exactAllowedRoutes.contains(trimmed) {
      return trimmed
    }
    for prefix in ["/assets/", "/debts/", "/deposits?assetId=", "/automation/auto-bill?draftId="] {
      if trimmed.hasPrefix(prefix) {
        let digits = String(trimmed.dropFirst(prefix.count))
        return isPositiveIntegerDigits(digits) ? trimmed : nil
      }
    }
    let capturePrefix = "/automation/auto-bill?captureId="
    if trimmed.hasPrefix(capturePrefix) {
      let token = String(trimmed.dropFirst(capturePrefix.count))
      return isSafeCaptureToken(token) ? trimmed : nil
    }
    let recordPrefix = "/record/"
    if trimmed.hasPrefix(recordPrefix) {
      let tail = String(trimmed.dropFirst(recordPrefix.count))
      let idPart = tail.hasSuffix("/edit") ? String(tail.dropLast("/edit".count)) : tail
      return isSafeRecordIdToken(idPart) ? trimmed : nil
    }
    return nil
  }

  private static func isPositiveIntegerDigits(_ text: String) -> Bool {
    guard !text.isEmpty, text.utf8.count <= 18, let first = text.unicodeScalars.first else {
      return false
    }
    guard first.value >= 49 && first.value <= 57 else {
      return false
    }
    for scalar in text.unicodeScalars.dropFirst() {
      if scalar.value < 48 || scalar.value > 57 {
        return false
      }
    }
    return true
  }

  private static func isSafeCaptureToken(_ text: String) -> Bool {
    guard !text.isEmpty, text.utf8.count <= 128 else {
      return false
    }
    for scalar in text.unicodeScalars {
      let v = scalar.value
      let ok = (v >= 48 && v <= 57)
        || (v >= 65 && v <= 90)
        || (v >= 97 && v <= 122)
        || v == 45 || v == 46 || v == 95 || v == 58 || v == 37
      if !ok {
        return false
      }
    }
    return true
  }

  private static func isSafeRecordIdToken(_ text: String) -> Bool {
    guard !text.isEmpty, text.utf8.count <= 128, text != "new" else {
      return false
    }
    for scalar in text.unicodeScalars {
      let v = scalar.value
      let ok = (v >= 48 && v <= 57)
        || (v >= 65 && v <= 90)
        || (v >= 97 && v <= 122)
        || v == 45 || v == 95
      if !ok {
        return false
      }
    }
    return true
  }

  private func installNotificationCenterDelegate() {
    let center = UNUserNotificationCenter.current()
    if let existing = center.delegate, existing !== self {
      previousDelegate = existing
    }
    center.delegate = self
  }

  func attach(messenger: FlutterBinaryMessenger) {
    let bind = {
      self.installNotificationCenterDelegate()
      let mc = FlutterMethodChannel(
        name: Self.channelName,
        binaryMessenger: messenger
      )
      mc.setMethodCallHandler { [weak self] call, result in
        self?.handleMethodCall(call, result: result)
      }
      self.stateLock.lock()
      let oldChannel = self.channel
      self.channel = mc
      self.isDartChannelReady = false
      self.flushGeneration &+= 1
      let gen = self.flushGeneration
      let hasPending = (self.pendingLaunchRoute != nil)
      self.stateLock.unlock()

      oldChannel?.setMethodCallHandler(nil)
      if hasPending {
        self.scheduleDeferredFlush(generation: gen, delaySeconds: 0.35, remainingAttempts: 8)
      }
    }
    if Thread.isMainThread {
      bind()
    } else {
      DispatchQueue.main.async(execute: bind)
    }
  }

  func attachIfNeeded(messenger: FlutterBinaryMessenger) {
    let bindIfNeeded = {
      self.installNotificationCenterDelegate()
      self.stateLock.lock()
      let alreadyBound = (self.channel != nil)
      self.stateLock.unlock()
      if !alreadyBound {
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
      self.stateLock.lock()
      let oldChannel = self.channel
      self.channel = nil
      self.isDartChannelReady = false
      self.flushGeneration &+= 1
      self.stateLock.unlock()
      oldChannel?.setMethodCallHandler(nil)
    }
    if Thread.isMainThread {
      unbind()
    } else {
      DispatchQueue.main.async(execute: unbind)
    }
  }

  // MARK: - UNUserNotificationCenterDelegate

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if notification.request.identifier.hasPrefix(Self.requestIdentifierPrefix) {
      if #available(macOS 11.0, *) {
        completionHandler([.banner, .list, .sound])
      } else {
        completionHandler([.alert, .sound])
      }
      return
    }
    if let forward = previousDelegate,
      forward.responds(
        to: #selector(
          UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:)
        )
      )
    {
      forward.userNotificationCenter?(
        center,
        willPresent: notification,
        withCompletionHandler: completionHandler
      )
    } else if #available(macOS 11.0, *) {
      completionHandler([.banner, .list, .sound])
    } else {
      completionHandler([.alert, .sound])
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    if let rawRoute = userInfo[Self.launchRouteKey] as? String {
      if let route = Self.sanitizeExternalLaunchRoute(rawRoute) {
        recordAndDispatchLaunchRoute(route)
      }
      completionHandler()
      return
    }

    if let forward = previousDelegate,
      forward.responds(
        to: #selector(
          UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:)
        )
      )
    {
      forward.userNotificationCenter?(
        center,
        didReceive: response,
        withCompletionHandler: completionHandler
      )
    } else {
      completionHandler()
    }
  }

  private func recordAndDispatchLaunchRoute(_ route: String) {
    stateLock.lock()
    persistPendingRouteLocked(route)
    flushGeneration &+= 1
    let gen = flushGeneration
    let readyNow = isDartChannelReady && (channel != nil)
    let hasChannel = (channel != nil)
    stateLock.unlock()

    DispatchQueue.main.async { [weak self] in
      NSApp.activate(ignoringOtherApps: true)
      if let window = NSApp.windows.first(where: { $0 is MainFlutterWindow })
        ?? (NSApp.delegate as? FlutterAppDelegate)?.mainFlutterWindow
        ?? NSApp.windows.first
      {
        if window.isMiniaturized {
          window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
      }
      guard let self = self else { return }
      if readyNow {
        self.flushPendingLaunchRouteIfReady(generation: gen, remainingAttempts: 8)
      } else if hasChannel {
        self.scheduleDeferredFlush(generation: gen, delaySeconds: 0.35, remainingAttempts: 8)
      }
    }
  }

  private func scheduleDeferredFlush(
    generation: UInt64,
    delaySeconds: TimeInterval,
    remainingAttempts: Int
  ) {
    guard remainingAttempts > 0 else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
      self?.flushPendingLaunchRouteIfReady(
        generation: generation,
        remainingAttempts: remainingAttempts
      )
    }
  }

  private func flushPendingLaunchRouteIfReady(
    generation: UInt64,
    remainingAttempts: Int
  ) {
    stateLock.lock()
    guard flushGeneration == generation,
      let targetRoute = pendingLaunchRoute,
      !targetRoute.isEmpty,
      let mc = channel
    else {
      stateLock.unlock()
      return
    }
    stateLock.unlock()

    mc.invokeMethod("onLaunchRoute", arguments: targetRoute) { [weak self] reply in
      guard let self = self else { return }
      if let accepted = reply as? Bool {
        self.stateLock.lock()
        self.isDartChannelReady = true
        if accepted, self.pendingLaunchRoute == targetRoute {
          self.persistPendingRouteLocked(nil)
          self.flushGeneration &+= 1
        }
        self.stateLock.unlock()
        return
      }
      if let obj = reply as? NSObject, obj === FlutterMethodNotImplemented, remainingAttempts > 1 {
        self.scheduleDeferredFlush(
          generation: generation,
          delaySeconds: 0.25,
          remainingAttempts: remainingAttempts - 1
        )
      }
    }
  }

  // MARK: - MethodChannel Dispatch

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    stateLock.lock()
    isDartChannelReady = true
    stateLock.unlock()

    switch call.method {
    case "syncReminders":
      handleSyncReminders(call: call, result: result)
    case "cancelReminder":
      handleCancelReminder(call: call, result: result)
    case "cancelAll":
      handleCancelAll(result: result)
    case "areNotificationsEnabled":
      queryNotificationsEnabled { enabled in
        DispatchQueue.main.async { result(enabled) }
      }
    case "requestPermission":
      handleRequestPermission(result: result)
    case "openNotificationSettings",
      "openExactAlarmSettings",
      "openBatteryOptimizationSettings",
      "openAutostartSettings":
      handleOpenNotificationSettings(result: result)
    case "getDeliveryDiagnostics":
      queryNotificationsEnabled { enabled in
        DispatchQueue.main.async {
          result([
            "notificationsEnabled": enabled,
            "exactAlarmGranted": true,
            "ignoringBatteryOptimizations": true,
            "canOpenOemAutostart": false,
            "isSandboxedLinux": false,
            "agentReminderDenied": false,
          ])
        }
      }
    case "consumePendingLaunchRoute":
      stateLock.lock()
      let route = Self.sanitizeExternalLaunchRoute(pendingLaunchRoute)
      persistPendingRouteLocked(nil)
      flushGeneration &+= 1
      stateLock.unlock()
      result(route)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func queryNotificationsEnabled(completion: @escaping (Bool) -> Void) {
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let status = settings.authorizationStatus
      completion(status == .authorized || status == .provisional)
    }
  }

  private func handleRequestPermission(result: @escaping FlutterResult) {
    UNUserNotificationCenter.current().requestAuthorization(
      options: [.alert, .sound, .badge]
    ) { [weak self] granted, _ in
      guard let self = self else {
        DispatchQueue.main.async { result(granted) }
        return
      }
      self.queryNotificationsEnabled { enabled in
        DispatchQueue.main.async { result(granted || enabled) }
      }
    }
  }

  private func handleOpenNotificationSettings(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      let candidates = [
        "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
        "x-apple.systempreferences:com.apple.preference.notifications",
      ]
      for raw in candidates {
        if let url = URL(string: raw), NSWorkspace.shared.open(url) {
          result(nil)
          return
        }
      }
      result(nil)
    }
  }

  private static func normalizeWeekdays(_ raw: Any?) -> [Int] {
    guard let list = raw as? [Any] else {
      return [1, 2, 3, 4, 5, 6, 7]
    }
    var seen = Set<Int>()
    for entry in list {
      if let num = entry as? NSNumber {
        let day = num.intValue
        if day >= 1 && day <= 7 {
          seen.insert(day)
        }
      }
    }
    if seen.isEmpty {
      return [1, 2, 3, 4, 5, 6, 7]
    }
    return seen.sorted()
  }

  private func handleSyncReminders(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    let rawList = (args?["reminders"] as? [[String: Any]]) ?? []
    let center = UNUserNotificationCenter.current()

    center.getPendingNotificationRequests { requests in
      let existingIds = requests
        .map(\.identifier)
        .filter { $0.hasPrefix(Self.requestIdentifierPrefix) }
      if !existingIds.isEmpty {
        center.removePendingNotificationRequests(withIdentifiers: existingIds)
      }

      let now = Date()
      let group = DispatchGroup()
      let gregorianCalendar = Calendar(identifier: .gregorian)

      for item in rawList {
        guard let idNum = item["id"] as? NSNumber else { continue }
        let id = idNum.intValue
        let rawKind = (item["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
          .lowercased()
        let isOnce = (rawKind == "once")
        let hour = min(23, max(0, (item["hour"] as? NSNumber)?.intValue ?? 20))
        let minute = min(59, max(0, (item["minute"] as? NSNumber)?.intValue ?? 0))
        let rawTitle = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle! : Self.defaultReminderTip
        let body = (item["body"] as? String) ?? ""
        let rawRoute = (item["route"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let route = (rawRoute?.isEmpty == false) ? rawRoute! : Self.defaultLaunchRoute

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = [
          Self.launchRouteKey: route,
          "reminder_id": id,
        ]

        if isOnce {
          guard
            let year = (item["year"] as? NSNumber)?.intValue,
            let month = (item["month"] as? NSNumber)?.intValue,
            let day = (item["day"] as? NSNumber)?.intValue
          else {
            continue
          }
          var dateComponents = DateComponents()
          dateComponents.calendar = gregorianCalendar
          dateComponents.year = year
          dateComponents.month = month
          dateComponents.day = day
          dateComponents.hour = hour
          dateComponents.minute = minute
          dateComponents.second = 0
          if let fireAtMs = (item["fireAtEpochMs"] as? NSNumber)?.doubleValue {
            if Date(timeIntervalSince1970: fireAtMs / 1000.0) <= now {
              continue
            }
          } else if let targetDate = Calendar.current.date(from: dateComponents), targetDate <= now {
            continue
          }

          let trigger = UNCalendarNotificationTrigger(
            dateMatching: dateComponents,
            repeats: false
          )
          let request = UNNotificationRequest(
            identifier: "\(Self.requestIdentifierPrefix)\(id)",
            content: content,
            trigger: trigger
          )
          group.enter()
          center.add(request) { _ in
            group.leave()
          }
          continue
        }

        let weekdays = Self.normalizeWeekdays(item["weekdays"])
        if weekdays.count == 7 {
          var dateComponents = DateComponents()
          dateComponents.calendar = gregorianCalendar
          dateComponents.hour = hour
          dateComponents.minute = minute
          dateComponents.second = 0

          let trigger = UNCalendarNotificationTrigger(
            dateMatching: dateComponents,
            repeats: true
          )
          let request = UNNotificationRequest(
            identifier: "\(Self.requestIdentifierPrefix)\(id)",
            content: content,
            trigger: trigger
          )
          group.enter()
          center.add(request) { _ in
            group.leave()
          }
        } else {
          for isoWeekday in weekdays {
            var dateComponents = DateComponents()
            dateComponents.calendar = gregorianCalendar
            dateComponents.weekday = (isoWeekday % 7) + 1
            dateComponents.hour = hour
            dateComponents.minute = minute
            dateComponents.second = 0

            let trigger = UNCalendarNotificationTrigger(
              dateMatching: dateComponents,
              repeats: true
            )
            let request = UNNotificationRequest(
              identifier: "\(Self.requestIdentifierPrefix)\(id).w\(isoWeekday)",
              content: content,
              trigger: trigger
            )
            group.enter()
            center.add(request) { _ in
              group.leave()
            }
          }
        }
      }

      group.notify(queue: .main) {
        result(nil)
      }
    }
  }

  private func handleCancelReminder(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    guard let id = (args?["id"] as? NSNumber)?.intValue else {
      result(nil)
      return
    }
    let baseId = "\(Self.requestIdentifierPrefix)\(id)"
    let weekdayPrefix = "\(baseId).w"
    let center = UNUserNotificationCenter.current()
    center.getPendingNotificationRequests { requests in
      var idsToRemove = requests
        .map(\.identifier)
        .filter { $0 == baseId || $0.hasPrefix(weekdayPrefix) }
      if !idsToRemove.contains(baseId) {
        idsToRemove.append(baseId)
      }
      center.removePendingNotificationRequests(withIdentifiers: idsToRemove)
      DispatchQueue.main.async {
        result(nil)
      }
    }
  }

  private func handleCancelAll(result: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    center.getPendingNotificationRequests { requests in
      let owned = requests
        .map(\.identifier)
        .filter { $0.hasPrefix(Self.requestIdentifierPrefix) }
      if !owned.isEmpty {
        center.removePendingNotificationRequests(withIdentifiers: owned)
      }
      DispatchQueue.main.async {
        result(nil)
      }
    }
  }
}
