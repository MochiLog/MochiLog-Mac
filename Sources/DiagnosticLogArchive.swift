import Foundation

/// Versioned feature files plus an append-only stream for older diagnostic peers.
/// Keep this Foundation-only format aligned with the desktop implementations.
enum DiagnosticLogArchive {
  static let formatVersion = 2
  static let categories = [
    "background", "local-collection", "pc-transfer", "live-battery", "cloud-sync", "pairing",
    "general",
  ]
  static let categorySet = Set(categories)
  private static let lock = NSLock()
  private static let allowedIdentityCharacters = Set(
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
  private static var ensuredDirectories = Set<String>()
  private static var ensuredPermissionPaths = Set<String>()

  /// YYYY-MM-DD 形式の日付文字列を正規表現なしで高速検証する
  static func isValidDay(_ day: String) -> Bool {
    let bytes = Array(day.utf8)
    guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45 else { return false }
    for index in [0, 1, 2, 3, 5, 6, 8, 9] {
      let b = bytes[index]
      if b < 48 || b > 57 { return false }
    }
    return true
  }

  static func category(for message: String) -> String {
    let text = message.lowercased()
    if text.contains("local scheduler:") || text.contains("background") || text.contains("os wake")
    {
      return "background"
    }
    if text.contains("live battery") || text.contains("current battery")
      || text.contains("battery snapshot")
    {
      return "live-battery"
    }
    if text.contains("pairing") || text.contains("usb trust") || text.contains("ペアリング") {
      return "pairing"
    }
    if text.contains("cloud sharing") || text.contains("cloudkit") || text.contains("icloud") {
      return "cloud-sync"
    }
    if text.contains("local diagnostics") || text.contains("local collection") {
      return "local-collection"
    }
    if text.contains("connection:") || text.contains("transfer") || text.contains("preflight:")
      || text.contains("bonjour") || text.contains("collection") || text.contains("受信")
    {
      return "pc-transfer"
    }
    return "general"
  }

  private static func safe(_ value: String) -> String {
    let cleaned = String(value.filter { allowedIdentityCharacters.contains($0) }.prefix(64))
    return cleaned.isEmpty ? "unknown" : cleaned
  }

  @discardableResult static func append(
    _ event: String, root: URL,
    appVersion: String, build: String, legacy: Bool = false
  ) -> Bool {
    let day = String(event.prefix(10))
    guard isValidDay(day) else { return false }
    lock.lock(); defer { lock.unlock() }
    let category = category(for: event)
    let version = legacy ? 1 : formatVersion
    let identity = legacy ? "legacy" : safe(appVersion) + "-" + safe(build)
    let folder = root.appendingPathComponent(day, isDirectory: true)
    let file = folder.appendingPathComponent("\(category)-v\(version)-\(identity).log")
    let aggregate = root.appendingPathComponent("\(day).log")
    let marker = folder.appendingPathComponent(".compat-v\(version)-\(identity)")
    let fm = FileManager.default
    do {
      if !ensuredDirectories.contains(folder.path) || !fm.fileExists(atPath: folder.path) {
        try fm.createDirectory(
          at: folder, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        if ensuredDirectories.count >= 64 { ensuredDirectories.removeAll(keepingCapacity: true) }
        ensuredDirectories.insert(folder.path)
      }
      let needsFileHeader = !fm.fileExists(atPath: file.path)
      let needsCompatHeader = !fm.fileExists(atPath: marker.path)
      var sharedMetadata: [String: Any]?
      func makeMetadata() -> [String: Any] {
        if let existing = sharedMetadata { return existing }
        let created: [String: Any] = [
          "type": "mochilog-diagnostic-log", "formatVersion": version,
          "category": category, "appVersion": legacy ? "unknown" : appVersion,
          "build": legacy ? "unknown" : build, "recordLayout": "timestamp | message",
          "createdAt": String(event.prefix(while: { $0 != " " })),
          "timeZone": TimeZone.autoupdatingCurrent.identifier,
        ]
        sharedMetadata = created
        return created
      }
      let initialHeader: Data
      if needsFileHeader {
        initialHeader =
          Data("# ".utf8)
          + (try JSONSerialization.data(withJSONObject: makeMetadata(), options: .sortedKeys))
          + Data("\n".utf8)
      } else {
        initialHeader = Data()
      }
      let body = Data((event + "\n").utf8)
      try appendBytes(body, to: file, initialHeader: initialHeader, created: needsFileHeader)
      // 既存の交換オフセットはこのストリームを参照するため、再構築や並び替えは禁止
      if needsCompatHeader {
        var combinedMetadata = makeMetadata()
        combinedMetadata["category"] = "combined"
        let combinedHeader =
          Data("# ".utf8)
          + (try JSONSerialization.data(withJSONObject: combinedMetadata, options: .sortedKeys))
          + Data("\n".utf8)
        let aggregateCreated = !fm.fileExists(atPath: aggregate.path)
        try appendBytes(combinedHeader, to: aggregate, created: aggregateCreated)
        try combinedHeader.write(to: marker, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
      }
      let aggregateCreated = !fm.fileExists(atPath: aggregate.path)
      try appendBytes(body, to: aggregate, created: aggregateCreated)
      return true
    } catch { return false }  // 診断ログの失敗で収集や転送を中断させない
  }

  private static func appendBytes(
    _ bytes: Data, to url: URL, initialHeader: Data = Data(), created: Bool
  ) throws {
    let fm = FileManager.default
    if created {
      try initialHeader.write(to: url, options: .atomic)
      ensuredPermissionPaths.remove(url.path)
    }
    if !ensuredPermissionPaths.contains(url.path) {
      try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
      if ensuredPermissionPaths.count >= 256 {
        ensuredPermissionPaths.removeAll(keepingCapacity: true)
      }
      ensuredPermissionPaths.insert(url.path)
    }
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd(); try handle.write(contentsOf: bytes)
  }

  /// 検証済み日付のみ削除対象にする
  static func removeDay(_ day: String, root: URL) {
    guard isValidDay(day) else { return }
    let aggregate = root.appendingPathComponent("\(day).log")
    let folder = root.appendingPathComponent(day, isDirectory: true)
    lock.lock()
    defer { lock.unlock() }
    ensuredDirectories.remove(folder.path)
    ensuredPermissionPaths.remove(aggregate.path)
    let folderPrefix = folder.path + "/"
    ensuredPermissionPaths = ensuredPermissionPaths.filter { !$0.hasPrefix(folderPrefix) }
    try? FileManager.default.removeItem(at: aggregate)
    try? FileManager.default.removeItem(at: folder)
  }
}
