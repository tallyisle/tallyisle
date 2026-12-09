import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private weak var attachedController: FlutterViewController?
  private var fileChannel: FlutterMethodChannel?
  private var automationChannel: FlutterMethodChannel?
  private var pendingDeepLinkUri: String?

  override init() {
    super.init()
    // Ensure UNUserNotificationCenter.current().delegate is registered before AppKit
    // dispatches cold-launch notification responses from usernoted.
    _ = ReminderBridge.shared
  }

  override func applicationWillFinishLaunching(_ notification: Notification) {
    _ = ReminderBridge.shared
    super.applicationWillFinishLaunching(notification)
  }

  func attachChannelsIfNeeded(to controller: FlutterViewController) {
    guard attachedController !== controller else {
      return
    }
    attachedController = controller
    let messenger = controller.engine.binaryMessenger
    let channel = FlutterMethodChannel(
      name: "com.tallyisle/files",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleFileMethodCall(call, result: result)
    }
    self.fileChannel = channel

    let autoChannel = FlutterMethodChannel(
      name: "com.tallyisle/automation",
      binaryMessenger: messenger
    )
    autoChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleAutomationMethodCall(call, result: result)
    }
    self.automationChannel = autoChannel

    ReminderBridge.shared.attach(messenger: messenger)
    SpeechBridge.shared.attach(messenger: messenger)
    BiometricBridge.shared.attach(messenger: messenger)

    if let pending = pendingDeepLinkUri {
      autoChannel.invokeMethod("onDeepLink", arguments: pending) { [weak self] reply in
        if let accepted = reply as? Bool, accepted, self?.pendingDeepLinkUri == pending {
          self?.pendingDeepLinkUri = nil
        }
      }
    }
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    if let controller = mainFlutterWindow?.contentViewController as? FlutterViewController {
      attachChannelsIfNeeded(to: controller)
    }
    super.applicationDidFinishLaunching(notification)
  }

  override func application(_ application: NSApplication, open urls: [URL]) {
    guard let targetUrl = urls.first(where: { $0.scheme?.lowercased() == "tallyisle" }) else {
      return
    }
    let rawUri = targetUrl.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rawUri.isEmpty,
      rawUri.utf8.count <= 4096,
      rawUri.rangeOfCharacter(from: .controlCharacters) == nil
    else {
      return
    }

    pendingDeepLinkUri = rawUri
    NSApp.activate(ignoringOtherApps: true)
    if let window = mainFlutterWindow {
      if window.isMiniaturized {
        window.deminiaturize(nil)
      }
      window.makeKeyAndOrderFront(nil)
    }

    automationChannel?.invokeMethod("onDeepLink", arguments: rawUri) { [weak self] reply in
      if let accepted = reply as? Bool, accepted, self?.pendingDeepLinkUri == rawUri {
        self?.pendingDeepLinkUri = nil
      }
    }
  }

  private func handleAutomationMethodCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "peekPendingDeepLink":
      result(pendingDeepLinkUri)
    case "consumePendingDeepLink":
      let uri = pendingDeepLinkUri
      pendingDeepLinkUri = nil
      result(uri)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func handleFileMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "openExternalUrl":
      handleOpenExternalUrl(call: call, result: result)
    case "pickBackupDirectory":
      handlePickBackupDirectory(call: call, result: result)
    case "checkDirectoryAccessible":
      handleCheckDirectoryAccessible(call: call, result: result)
    case "listDirectoryBackups":
      handleListDirectoryBackups(call: call, result: result)
    case "writeDirectoryBackup":
      handleWriteDirectoryBackup(call: call, result: result)
    case "readDirectoryBackup":
      handleReadDirectoryBackup(call: call, result: result)
    case "deleteDirectoryBackup":
      handleDeleteDirectoryBackup(call: call, result: result)
    case "openBackupDirectory":
      handleOpenBackupDirectory(call: call, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func isValidMailtoUrl(_ rawUrl: String, url: URL) -> Bool {
    guard url.scheme?.lowercased() == "mailto" else { return false }
    let unsafeChars = CharacterSet.controlCharacters
      .union(.whitespacesAndNewlines)
      .union(CharacterSet(charactersIn: "\"'`$|&;<>\\?#"))
    if rawUrl.rangeOfCharacter(from: unsafeChars) != nil { return false }
    let address = String(rawUrl.dropFirst("mailto:".count))
    return address.range(
      of: "^[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}$",
      options: .regularExpression
    ) != nil
  }

  private func handleOpenExternalUrl(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard
      let args = call.arguments as? [String: Any],
      let rawUrl = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      let url = URL(string: rawUrl),
      let scheme = url.scheme?.lowercased()
    else {
      result(
        FlutterError(
          code: "INVALID_URL",
          message: "仅支持打开 HTTP/HTTPS 或邮件链接",
          details: nil
        )
      )
      return
    }
    let isHttp = (scheme == "http" || scheme == "https") && !(url.host?.isEmpty ?? true)
    let isMailto = isValidMailtoUrl(rawUrl, url: url)
    guard isHttp || isMailto else {
      result(
        FlutterError(
          code: "INVALID_URL",
          message: "仅支持打开 HTTP/HTTPS 或邮件链接",
          details: nil
        )
      )
      return
    }
    if NSWorkspace.shared.open(url) {
      result(nil)
    } else {
      result(
        FlutterError(
          code: "OPEN_FAILED",
          message: isMailto ? "无法调起系统邮件应用" : "无法调起系统浏览器",
          details: nil
        )
      )
    }
  }

  private func handlePickBackupDirectory(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    let initialDir = (args?["initialDirectory"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines)

    DispatchQueue.main.async { [weak self] in
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.canCreateDirectories = true
      panel.allowsMultipleSelection = false
      panel.prompt = "选择此备份文件夹"
      panel.message = "选择用于保存帐屿 (.tally) 备份文件的外部文件夹"
      if let initialDir = initialDir, !initialDir.isEmpty {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: initialDir, isDirectory: &isDir), isDir.boolValue {
          panel.directoryURL = URL(fileURLWithPath: initialDir, isDirectory: true)
        }
      }

      let completion: (NSApplication.ModalResponse) -> Void = { response in
        guard response == .OK, let folderURL = panel.url else {
          result(
            FlutterError(
              code: "CANCELLED",
              message: "已取消选择备份目录",
              details: nil
            )
          )
          return
        }
        do {
          let bookmarkData = try folderURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
          )
          result([
            "mode": "appleBookmark",
            "locator": bookmarkData.base64EncodedString(),
            "displayPath": folderURL.path,
          ])
        } catch {
          result(
            FlutterError(
              code: "IO_ERROR",
              message: "无法保存文件夹安全书签：\(error.localizedDescription)",
              details: nil
            )
          )
        }
      }

      if let window = self?.mainFlutterWindow {
        panel.beginSheetModal(for: window, completionHandler: completion)
      } else {
        panel.begin(completionHandler: completion)
      }
    }
  }

  private static let renewedBookmarksLock = NSLock()
  private static var renewedBookmarksByLocator: [String: String] = [:]

  private static func lookupRenewedBookmark(_ locator: String) -> String? {
    renewedBookmarksLock.lock()
    defer { renewedBookmarksLock.unlock() }
    return renewedBookmarksByLocator[locator]
  }

  private static func storeRenewedBookmark(oldLocator: String, freshLocator: String) {
    renewedBookmarksLock.lock()
    renewedBookmarksByLocator[oldLocator] = freshLocator
    renewedBookmarksLock.unlock()
  }

  private func handleCheckDirectoryAccessible(
    call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard
      let args = call.arguments as? [String: Any],
      let locator = (args["locator"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !locator.isEmpty
    else {
      result(false)
      return
    }
    let mode = (args["mode"] as? String) ?? "appleBookmark"
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        var displayPath: String?
        let accessible = try Self.withResolvedDirectory(mode: mode, locator: locator) { dirURL in
          var isDir: ObjCBool = false
          guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir),
            isDir.boolValue
          else {
            return false
          }
          _ = try FileManager.default.contentsOfDirectory(atPath: dirURL.path)
          displayPath = dirURL.path
          return true
        }
        if accessible, let refreshed = Self.lookupRenewedBookmark(locator) {
          var payload: [String: Any] = [
            "accessible": true,
            "refreshedLocator": refreshed,
          ]
          if let dp = displayPath, !dp.isEmpty {
            payload["displayPath"] = dp
          }
          DispatchQueue.main.async { result(payload) }
        } else {
          DispatchQueue.main.async { result(accessible) }
        }
      } catch {
        DispatchQueue.main.async { result(false) }
      }
    }
  }

  private func handleListDirectoryBackups(
    call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard
      let args = call.arguments as? [String: Any],
      let locator = (args["locator"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !locator.isEmpty
    else {
      result(FlutterError(code: "INVALID_ARGS", message: "缺少目录定位标识", details: nil))
      return
    }
    let mode = (args["mode"] as? String) ?? "appleBookmark"
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let entries = try Self.withResolvedDirectory(mode: mode, locator: locator) { dirURL in
          let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .fileSizeKey,
            .contentModificationDateKey,
          ]
          // P1-05: Omit `.skipsHiddenFiles` so iCloud Drive evicted ubiquity
          // placeholders (`.backup_*.tally.icloud`) remain visible in listings.
          let urls = try FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: keys,
            options: []
          )
          var byName: [String: (item: [String: Any], isPlaceholder: Bool)] = [:]
          for fileURL in urls {
            let rawName = fileURL.lastPathComponent
            let isPlaceholder: Bool
            let logicalName: String
            if rawName.hasPrefix("."),
              rawName.lowercased().hasSuffix(".icloud"),
              rawName.count > 8
            {
              let start = rawName.index(after: rawName.startIndex)
              let end = rawName.index(rawName.endIndex, offsetBy: -7)
              logicalName = String(rawName[start..<end])
              isPlaceholder = true
            } else if rawName.hasPrefix(".") {
              continue
            } else {
              logicalName = rawName
              isPlaceholder = false
            }
            let lower = logicalName.lowercased()
            if lower.isEmpty || lower.hasSuffix(".tmp") { continue }
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
              values.isRegularFile == true
            else { continue }
            let size = values.fileSize ?? 0
            if !isPlaceholder && size <= 0 && (lower.hasSuffix(".tally") || lower.hasSuffix(".tallyzip")) {
              continue
            }
            if let existing = byName[logicalName], !existing.isPlaceholder && isPlaceholder {
              continue
            }
            let modMs = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000.0)
            byName[logicalName] = (
              item: [
                "fileName": logicalName,
                "sizeBytes": size,
                "modifiedAtMs": modMs,
              ],
              isPlaceholder: isPlaceholder
            )
          }
          return byName.values.map { $0.item }
        }
        DispatchQueue.main.async { result(entries) }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "IO_ERROR",
              message: error.localizedDescription,
              details: nil
            )
          )
        }
      }
    }
  }

  private func handleWriteDirectoryBackup(
    call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard
      let args = call.arguments as? [String: Any],
      let locator = (args["locator"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !locator.isEmpty,
      let data = Self.extractBytes(args["bytes"])
    else {
      result(FlutterError(code: "INVALID_ARGS", message: "写入外部备份目录参数无效", details: nil))
      return
    }
    let safeName = Self.sanitizeFileName(args["fileName"] as? String, fallback: "")
    guard !safeName.isEmpty else {
      result(FlutterError(code: "INVALID_ARGS", message: "非法的备份文件名", details: nil))
      return
    }
    let mode = (args["mode"] as? String) ?? "appleBookmark"
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try Self.withResolvedDirectory(mode: mode, locator: locator) { dirURL in
          var isDir: ObjCBool = false
          guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir),
            isDir.boolValue
          else {
            throw NSError(
              domain: "TallyIsleFileBridge",
              code: 1,
              userInfo: [NSLocalizedDescriptionKey: "外部备份目录不存在或不可访问"]
            )
          }
          let targetURL = dirURL.appendingPathComponent(safeName)
          try data.write(to: targetURL, options: .atomic)
        }
        DispatchQueue.main.async { result(nil) }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "IO_ERROR",
              message: error.localizedDescription,
              details: nil
            )
          )
        }
      }
    }
  }

  private func handleReadDirectoryBackup(
    call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard
      let args = call.arguments as? [String: Any],
      let locator = (args["locator"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !locator.isEmpty
    else {
      result(FlutterError(code: "INVALID_ARGS", message: "读取外部备份文件参数无效", details: nil))
      return
    }
    let safeName = Self.sanitizeFileName(args["fileName"] as? String, fallback: "")
    guard !safeName.isEmpty else {
      result(FlutterError(code: "INVALID_ARGS", message: "非法的备份文件名", details: nil))
      return
    }
    let mode = (args["mode"] as? String) ?? "appleBookmark"
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let bytes = try Self.withResolvedDirectory(mode: mode, locator: locator) { dirURL in
          let targetURL = dirURL.appendingPathComponent(safeName)
          let placeholderURL = dirURL.appendingPathComponent(".\(safeName).icloud")
          if !FileManager.default.fileExists(atPath: targetURL.path),
            FileManager.default.fileExists(atPath: placeholderURL.path)
          {
            try? FileManager.default.startDownloadingUbiquitousItem(at: targetURL)
          }
          var coordError: NSError?
          var readResult: Result<Data, Error>?
          let coordinator = NSFileCoordinator(filePresenter: nil)
          coordinator.coordinate(readingItemAt: targetURL, options: [], error: &coordError) { coordinatedURL in
            readResult = Result { try Data(contentsOf: coordinatedURL) }
          }
          if let err = coordError {
            throw err
          }
          guard let finalResult = readResult else {
            throw NSError(
              domain: "TallyIsleFileBridge",
              code: 3,
              userInfo: [NSLocalizedDescriptionKey: "无法协调读取外部备份文件"]
            )
          }
          return try finalResult.get()
        }
        DispatchQueue.main.async { result(FlutterStandardTypedData(bytes: bytes)) }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "IO_ERROR",
              message: error.localizedDescription,
              details: nil
            )
          )
        }
      }
    }
  }

  private func handleDeleteDirectoryBackup(
    call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard
      let args = call.arguments as? [String: Any],
      let locator = (args["locator"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !locator.isEmpty
    else {
      result(FlutterError(code: "INVALID_ARGS", message: "删除外部备份文件参数无效", details: nil))
      return
    }
    let safeName = Self.sanitizeFileName(args["fileName"] as? String, fallback: "")
    guard !safeName.isEmpty else {
      result(FlutterError(code: "INVALID_ARGS", message: "非法的备份文件名", details: nil))
      return
    }
    let mode = (args["mode"] as? String) ?? "appleBookmark"
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try Self.withResolvedDirectory(mode: mode, locator: locator) { dirURL in
          let targetURL = dirURL.appendingPathComponent(safeName)
          let placeholderURL = dirURL.appendingPathComponent(".\(safeName).icloud")
          if FileManager.default.fileExists(atPath: targetURL.path) {
            try FileManager.default.removeItem(at: targetURL)
          } else if FileManager.default.fileExists(atPath: placeholderURL.path) {
            try FileManager.default.removeItem(at: placeholderURL)
          }
        }
        DispatchQueue.main.async { result(nil) }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "IO_ERROR",
              message: error.localizedDescription,
              details: nil
            )
          )
        }
      }
    }
  }

  private func handleOpenBackupDirectory(
    call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard
      let args = call.arguments as? [String: Any],
      let locator = (args["locator"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !locator.isEmpty
    else {
      result(FlutterError(code: "INVALID_ARGS", message: "缺少目录定位标识", details: nil))
      return
    }
    let mode = (args["mode"] as? String) ?? "appleBookmark"
    DispatchQueue.main.async {
      do {
        let opened = try Self.withResolvedDirectory(mode: mode, locator: locator) { dirURL in
          var isDir: ObjCBool = false
          guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir),
            isDir.boolValue
          else {
            return false
          }
          return NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dirURL.path)
        }
        if opened {
          result(nil)
        } else {
          result(
            FlutterError(
              code: "OPEN_FAILED",
              message: "无法在访达中打开备份目录",
              details: nil
            )
          )
        }
      } catch {
        result(
          FlutterError(
            code: "OPEN_FAILED",
            message: error.localizedDescription,
            details: nil
          )
        )
      }
    }
  }

  private static func withResolvedDirectory<T>(
    mode: String,
    locator: String,
    body: (URL) throws -> T
  ) throws -> T {
    if mode == "path" {
      return try body(URL(fileURLWithPath: locator, isDirectory: true))
    }
    let effectiveLocator = lookupRenewedBookmark(locator) ?? locator
    guard let bookmarkData = Data(base64Encoded: effectiveLocator) else {
      throw NSError(
        domain: "TallyIsleFileBridge",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "文件夹安全书签格式无效"]
      )
    }
    var isStale = false
    let dirURL = try URL(
      resolvingBookmarkData: bookmarkData,
      options: [.withSecurityScope, .withoutUI],
      relativeTo: nil,
      bookmarkDataIsStale: &isStale
    )
    let accessed = dirURL.startAccessingSecurityScopedResource()
    defer {
      if accessed {
        dirURL.stopAccessingSecurityScopedResource()
      }
    }
    if isStale {
      if let freshData = try? dirURL.bookmarkData(
        options: [.withSecurityScope],
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      ) {
        storeRenewedBookmark(oldLocator: locator, freshLocator: freshData.base64EncodedString())
      }
    }
    return try body(dirURL)
  }

  private static func extractBytes(_ raw: Any?) -> Data? {
    if let typed = raw as? FlutterStandardTypedData {
      return typed.data
    }
    if let data = raw as? Data {
      return data
    }
    return nil
  }

  private static func sanitizeFileName(_ raw: String?, fallback: String) -> String {
    let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      return fallback
    }
    let forbidden = CharacterSet(charactersIn: "/\\:\0")
    let cleaned = trimmed.components(separatedBy: forbidden).joined(separator: "_")
    if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
      return fallback
    }
    return cleaned
  }

  override func applicationWillTerminate(_ notification: Notification) {
    BiometricBridge.shared.detach()
    SpeechBridge.shared.detach()
    super.applicationWillTerminate(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
