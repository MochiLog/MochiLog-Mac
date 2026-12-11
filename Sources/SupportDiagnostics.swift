import Foundation

enum SupportDiagnostics {
  private static var eventsURL: URL { Collector.root.appendingPathComponent("support-events.json") }
  private static var archiveDirectory: URL {
    Collector.root.appendingPathComponent("DebugLogs", isDirectory: true)
  }
  private static var phoneArchiveDirectory: URL {
    Collector.root.appendingPathComponent("PhoneDebugLogs", isDirectory: true)
  }
  private static let retentionKey = "MochiLogDebugRetentionDays"
  private static let migratedKey = "MochiLogDebugArchiveMigrated"
  private static let eventLock = NSLock()
  private static let snapshotLock = NSLock()
  private static let formatterLock = NSLock()
  private static var manifestSnapshots: [UUID: (Date, [String: Int])] = [:]
  private static let nativeStore = DiagnosticSnapshotStore(root: Collector.root)
  /// `eventLock` 保護下の最新イベントキャッシュ（パス変更や削除時に無効化）
  private static var cachedEventsPath: String?
  private static var cachedEvents: [String]?
  private static var lastPrunedDay: String?
  private static var lastPrunedRootPath: String?
  private static let dayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = .autoupdatingCurrent
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
  }()
  private static let localISOFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = .autoupdatingCurrent
    return formatter
  }()
  private static let utcISOFormatter = ISO8601DateFormatter()

  private static func recentEvents() -> [String] {
    let path = eventsURL.path
    if cachedEventsPath == path, let cachedEvents {
      return cachedEvents
    }
    guard let data = BoundedDiagnosticFile.read(eventsURL, maximum: 1_048_576),
      let events = try? JSONDecoder().decode([String].self, from: data)
    else {
      cachedEventsPath = path
      cachedEvents = []
      return []
    }
    let trimmed = events.suffix(500).map { String($0.prefix(1200)) }
    cachedEventsPath = path
    cachedEvents = trimmed
    return trimmed
  }

  static func nativeSnapshot(status: String, devices: [PairedDevice]) -> NativeDiagnostics.Snapshot
  {
    let summaries = devices.prefix(NativeDiagnostics.maxDevices + 1).map { device in
      let collection = BoundedDiagnosticFile.read(file("collection", for: device), maximum: 8192)
        .flatMap { try? JSONDecoder().decode(NativeDiagnostics.Collection.self, from: $0) }
      return NativeDiagnostics.Device(
        physicalDeviceID: device.physicalDeviceID,
        name: device.name, model: device.model, pairingConfirmed: device.confirmedAt != nil,
        automaticPauseUntil: device.automaticPauseUntil.map(localTime),
        routes: DiagnosticRoutes.describe(device), collection: collection)
    }
    eventLock.lock()
    let events = recentEvents()
    eventLock.unlock()
    return NativeDiagnostics.capture(status: status, devices: summaries, events: events)
  }

  static func saveNativeSnapshot(_ snapshot: NativeDiagnostics.Snapshot) throws {
    try nativeStore.save(snapshot, retentionDays: retentionDays)
  }

  static var retentionDays: Int {
    get {
      let saved = UserDefaults.standard.integer(forKey: retentionKey)
      return saved == 0 ? 30 : min(365, max(7, saved))
    }
    set {
      eventLock.lock()
      defer { eventLock.unlock() }
      UserDefaults.standard.set(min(365, max(7, newValue)), forKey: retentionKey)
      lastPrunedDay = nil
      pruneArchive()
      prunePhoneArchives()
      nativeStore.prune(retentionDays: retentionDays)
    }
  }

  static func archiveDays() -> [String] {
    eventLock.lock()
    defer { eventLock.unlock() }
    migrateLegacyEvents()
    return storedDays()
  }

  static func logText(for day: String) -> String {
    eventLock.lock()
    defer { eventLock.unlock() }
    migrateLegacyEvents()
    guard validDay(day) else { return "" }
    return BoundedDiagnosticFile.read(archiveURL(for: day), maximum: 64_000_000)
      .map { String(decoding: $0, as: UTF8.self) } ?? ""
  }

  static func phoneArchiveDays(for device: PairedDevice) -> [String] {
    let folder = phoneArchiveDirectory.appendingPathComponent(
      device.physicalDeviceID.uuidString, isDirectory: true)
    return archiveDays(in: folder)
  }

  static func phoneLogText(for device: PairedDevice, day: String) -> String {
    guard validDay(day) else { return "" }
    let folder = phoneArchiveDirectory.appendingPathComponent(
      device.physicalDeviceID.uuidString, isDirectory: true)
    return BoundedDiagnosticFile.read(
      folder.appendingPathComponent("\(day).log"), maximum: 64_000_000
    )
    .map { String(decoding: $0, as: UTF8.self) } ?? ""
  }

  static func deleteLogs() {
    snapshotLock.lock()
    manifestSnapshots.removeAll()
    snapshotLock.unlock()
    eventLock.lock()
    defer { eventLock.unlock() }
    for day in storedDays() { DiagnosticLogArchive.removeDay(day, root: archiveDirectory) }
    // iPhone 側から同期された日別デバッグログおよびサポートスナップショットも合わせて削除する
    try? FileManager.default.removeItem(at: phoneArchiveDirectory)
    if let rootFiles = try? FileManager.default.contentsOfDirectory(
      at: Collector.root, includingPropertiesForKeys: nil)
    {
      for file in rootFiles
      where file.lastPathComponent.hasPrefix("support-")
        && file.lastPathComponent.hasSuffix("-iphone.json")
      {
        try? FileManager.default.removeItem(at: file)
      }
    }
    try? FileManager.default.removeItem(at: eventsURL)
    cachedEventsPath = nil
    cachedEvents = nil
    lastPrunedDay = nil
    nativeStore.clear()
    UserDefaults.standard.set(true, forKey: migratedKey)
  }

  static func dayString(_ date: Date) -> String {
    formatterLock.lock()
    defer { formatterLock.unlock() }
    dayFormatter.timeZone = .autoupdatingCurrent
    return dayFormatter.string(from: date)
  }

  private static func validDay(_ day: String) -> Bool {
    DiagnosticLogArchive.isValidDay(day)
  }

  private static func archiveURL(for day: String) -> URL {
    archiveDirectory.appendingPathComponent("\(day).log")
  }

  private static func storedDays() -> [String] {
    archiveDays(in: archiveDirectory)
  }

  private static func archiveDays(in directory: URL) -> [String] {
    let files =
      (try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil)) ?? []
    return files.compactMap { file in
      guard file.pathExtension == "log" else { return nil }
      let day = file.deletingPathExtension().lastPathComponent
      return validDay(day) ? day : nil
    }.sorted(by: >)
  }

  @discardableResult
  private static func appendArchivedEvent(_ event: String, legacy: Bool = false) -> Bool {
    DiagnosticLogArchive.append(
      event, root: archiveDirectory,
      appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
      build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown", legacy: legacy)
  }

  private static func migrateLegacyEvents() {
    guard !UserDefaults.standard.bool(forKey: migratedKey) else { return }
    let events = recentEvents()
    guard events.allSatisfy({ appendArchivedEvent($0, legacy: true) }) else { return }
    UserDefaults.standard.set(true, forKey: migratedKey)
    pruneArchive()
  }

  private static func pruneArchive() {
    let now = Date()
    let today = dayString(now)
    let rootPath = archiveDirectory.path
    if lastPrunedDay == today && lastPrunedRootPath == rootPath { return }
    let cutoff = dayString(
      Calendar.current.date(
        byAdding: .day,
        value: 1 - retentionDays, to: now) ?? now)
    for day in storedDays() where day < cutoff {
      DiagnosticLogArchive.removeDay(day, root: archiveDirectory)
    }
    lastPrunedDay = today
    lastPrunedRootPath = rootPath
  }

  private static func prunePhoneArchives() {
    let cutoff = dayString(
      Calendar.current.date(
        byAdding: .day,
        value: 1 - retentionDays, to: Date()) ?? Date())
    let folders =
      (try? FileManager.default.contentsOfDirectory(
        at:
          phoneArchiveDirectory, includingPropertiesForKeys: nil)) ?? []
    for folder in folders where folder.hasDirectoryPath {
      for day in archiveDays(in: folder) where day < cutoff {
        try? FileManager.default.removeItem(
          at:
            folder.appendingPathComponent("\(day).log"))
      }
    }
  }

  static func localTime(_ date: Date) -> String {
    formatterLock.lock()
    defer { formatterLock.unlock() }
    localISOFormatter.timeZone = .autoupdatingCurrent
    return localISOFormatter.string(from: date)
  }

  private static func utcTime(_ date: Date) -> String {
    formatterLock.lock()
    defer { formatterLock.unlock() }
    return utcISOFormatter.string(from: date)
  }

  static func record(_ message: String) {
    eventLock.lock()
    defer { eventLock.unlock() }
    migrateLegacyEvents()
    let normalized = String(message.replacingOccurrences(of: "\n", with: " ").prefix(1024))
    var events = recentEvents()
    guard events.last?.hasSuffix(" | \(normalized)") != true else { return }
    let event = "\(localTime(Date())) | \(normalized)"
    events.append(event)
    if events.count > 500 { events.removeFirst(events.count - 500) }
    cachedEventsPath = eventsURL.path
    cachedEvents = events
    try? JSONEncoder().encode(events).write(to: eventsURL, options: .atomic)
    if appendArchivedEvent(event) { pruneArchive() }
  }

  static func macLogText() -> String {
    eventLock.lock()
    let events = recentEvents()
    eventLock.unlock()
    return ([CrashDiagnostics.summary()].compactMap { $0 } + events).joined(separator: "\n")
  }

  private static func file(_ name: String, for device: PairedDevice) -> URL {
    Collector.root.appendingPathComponent(
      "support-\(device.physicalDeviceID.uuidString)-\(name).json")
  }

  static func savePhoneReport(_ data: Data, for device: PairedDevice) throws {
    guard data.count <= 16_384,
      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      object["schema"] as? Int == 1
    else { return }
    if object["archiveRefresh"] as? Bool == true {
      snapshotLock.lock()
      manifestSnapshots.removeValue(forKey: device.physicalDeviceID)
      snapshotLock.unlock()
    }
    if let chunk = object["archiveChunk"] as? [String: Any] {
      receiveArchiveChunk(
        chunk,
        directory: phoneArchiveDirectory.appendingPathComponent(
          device.physicalDeviceID.uuidString, isDirectory: true),
        manifest: object["archiveManifest"] as? [String: Int], deviceID: device.physicalDeviceID)
    }
    let destination = file("iphone", for: device)
    var saved = object
    saved.removeValue(forKey: "archiveChunk")
    try JSONSerialization.data(withJSONObject: saved).write(
      to: destination,
      options: .atomic)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: destination.path)
  }

  static func phoneReport(for device: PairedDevice) -> URL? {
    let url = file("iphone", for: device)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  static func saveCollection(_ report: CollectionReport?, error: Error?, for device: PairedDevice) {
    let category: String
    if let error = error as? CollectorError {
      switch error {
      case .timeout: category = "timeout"
      case .signal: category = "helper_signal"
      default: category = "collection_error"
      }
    } else if error != nil {
      category = "collection_error"
    } else {
      category = report?.acquisitionComplete == true ? "completed" : "partial_failure"
    }
    var object: [String: Any] = [
      "schema": 1,
      "collectedAt": utcTime(Date()),
      "result": category,
      "saved": report?.saved ?? 0,
      "excluded": report?.skipped ?? 0,
      "deferred": report?.deferred ?? 0,
      "failed": report?.failed ?? (error == nil ? 0 : 1),
      "retryHeld": report?.retryHeld ?? 0,
      "listingFailures": report?.listingFailures ?? 0,
      "acquisitionComplete": report?.acquisitionComplete ?? false,
    ]
    if let newest = report?.newestHostAnalyticsAt {
      object["newestHostAnalyticsAt"] = utcTime(newest)
    }
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    let destination = file("collection", for: device)
    try? data.write(to: destination, options: .atomic)
  }

  static func macReport(for device: PairedDevice) -> Data {
    let collection = file("collection", for: device)
    let lastCollection =
      BoundedDiagnosticFile.read(collection, maximum: 8192)
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    var recentEvents = Array(macLogText().split(separator: "\n").suffix(30)).map(String.init)
    var object: [String: Any] = [
      "schema": 1,
      "generatedAt": utcTime(Date()),
      "platform": "macOS",
      "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
      "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        ?? "unknown",
      "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown",
      "deviceModel": device.model,
      "pairingConfirmed": device.confirmedAt != nil,
      "pendingFiles": (try? Collector.pending(for: device).count) ?? -1,
      "deliveredFiles": Collector.delivered(for: device).count,
      "lastCollection": lastCollection,
      "recentEvents": recentEvents,
    ]
    object["settingsSnapshot"] = try? JSONSerialization.jsonObject(
      with: MacSupportSettings.capture())
    object["lastAppDiagnostic"] = CrashDiagnostics.summary()
    let phone = phoneReport(for: device).flatMap { BoundedDiagnosticFile.read($0, maximum: 16_384) }
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let phoneDirectory = phoneArchiveDirectory.appendingPathComponent(
      device.physicalDeviceID.uuidString, isDirectory: true)
    object["diagnosticLogFormatVersion"] = DiagnosticLogArchive.formatVersion
    object["archiveManifest"] = snapshotManifest(for: device)
    if let manifest = phone?["archiveManifest"] as? [String: Int],
      let request = archiveRequest(manifest: manifest, directory: phoneDirectory)
    {
      object["archiveRequest"] = request
    }
    if let request = phone?["archiveRequest"] as? [String: Any],
      let chunk = archiveChunk(
        request: request, directory: archiveDirectory,
        limit: 8_192)
    {
      object["archiveChunk"] = chunk
    }
    while true {
      let data =
        (try? JSONSerialization.data(
          withJSONObject: object,
          options: [.sortedKeys])) ?? Data("{}".utf8)
      if data.count <= 16_384 { return data }
      if !recentEvents.isEmpty {
        recentEvents.removeFirst()
        object["recentEvents"] = recentEvents
      } else if var chunk = object["archiveChunk"] as? [String: Any],
        let encoded = chunk["data"] as? String,
        let bytes = Data(base64Encoded: encoded), bytes.count > 128
      {
        chunk["data"] = Data(bytes.prefix(bytes.count / 2)).base64EncodedString()
        object["archiveChunk"] = chunk
      } else {
        object.removeValue(forKey: "archiveChunk")
        object.removeValue(forKey: "lastAppDiagnostic")
        object.removeValue(forKey: "settingsSnapshot")
        return
          (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys])) ?? Data("{}".utf8)
      }
    }
  }

  private static func compactDay(_ day: String) -> String {
    day.replacingOccurrences(of: "-", with: "")
  }

  private static func expandedDay(_ compact: String) -> String? {
    let bytes = Array(compact.utf8)
    guard bytes.count == 8, bytes.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
    let day =
      String(compact.prefix(4)) + "-" + String(compact.dropFirst(4).prefix(2)) + "-"
      + String(compact.suffix(2))
    return validDay(day) ? day : nil
  }

  private static func archiveManifest(in directory: URL) -> [String: Int] {
    Dictionary(
      uniqueKeysWithValues: archiveDays(in: directory).compactMap { day in
        let url = directory.appendingPathComponent("\(day).log")
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
          (0...64_000_000).contains(size)
        else { return nil }
        return (compactDay(day), size)
      })
  }

  private static func snapshotManifest(for device: PairedDevice) -> [String: Int] {
    snapshotLock.lock()
    defer { snapshotLock.unlock() }
    if let saved = manifestSnapshots[device.physicalDeviceID],
      Date().timeIntervalSince(saved.0) < 600
    {
      return saved.1
    }
    let manifest = archiveManifest(in: archiveDirectory)
    manifestSnapshots[device.physicalDeviceID] = (Date(), manifest)
    return manifest
  }

  private static func archiveRequest(manifest: [String: Int], directory: URL)
    -> [String: Any]?
  {
    let cutoff = dayString(
      Calendar.current.date(
        byAdding: .day,
        value: 1 - retentionDays, to: Date()) ?? Date())
    for compact in manifest.keys.sorted(by: >) {
      guard let day = expandedDay(compact), let size = manifest[compact],
        day >= cutoff, (0...64_000_000).contains(size)
      else { continue }
      let url = directory.appendingPathComponent("\(day).log")
      let current = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
      if current < size { return ["day": compact, "offset": current, "end": size] }
    }
    return nil
  }

  private static func archiveChunk(
    request: [String: Any], directory: URL,
    limit: Int
  ) -> [String: Any]? {
    guard let compact = request["day"] as? String,
      let day = expandedDay(compact), let offset = request["offset"] as? Int,
      offset >= 0, offset <= 64_000_000
    else { return nil }
    let url = directory.appendingPathComponent("\(day).log")
    let count: Int
    if let end = request["end"] as? Int {
      guard end > offset, end <= 64_000_000 else { return nil }
      count = min(limit, end - offset)
    } else {
      count = limit
    }
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
      let bytes = try? handle.read(upToCount: count), !bytes.isEmpty
    else { return nil }
    return [
      "day": compact, "offset": offset,
      "data": bytes.base64EncodedString(),
    ]
  }

  private static func receiveArchiveChunk(
    _ chunk: [String: Any],
    directory: URL, manifest: [String: Int]?, deviceID: UUID
  ) {
    guard let compact = chunk["day"] as? String,
      let day = expandedDay(compact), let offset = chunk["offset"] as? Int,
      let encoded = chunk["data"] as? String,
      let bytes = Data(base64Encoded: encoded), !bytes.isEmpty,
      bytes.count <= 8_192, offset >= 0,
      offset + bytes.count <= 64_000_000
    else { return }
    do {
      try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true)
      let url = directory.appendingPathComponent("\(day).log")
      let result = try DiagnosticArchiveChunk.append(bytes, offset: offset, to: url)
      switch result {
      case .duplicate: return  // A valid retry is not an error or additional progress.
      case .rejected:
        record(
          "Debug archive sync: phone chunk rejected; device=\(deviceID.uuidString), day=\(day), offset=\(offset); conflicting bytes or missing earlier data"
        )
        return
      case .appended: break
      }
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600],
        ofItemAtPath: url.path)
      let total = offset + bytes.count
      let expected = manifest?[compact]
      let caughtUp = expected.map { offset < $0 && total >= $0 } ?? false
      if offset == 0 || offset / 65_536 != total / 65_536 || caughtUp {
        record(
          "Debug archive sync: phone chunk stored; device=\(deviceID.uuidString), day=\(day), offset=\(offset), bytes=\(bytes.count), total=\(total), snapshotEnd=\(expected.map { String($0) } ?? "unknown"), snapshotCaughtUp=\(caughtUp)"
        )
      }
      let cutoff = dayString(
        Calendar.current.date(
          byAdding: .day,
          value: 1 - retentionDays, to: Date()) ?? Date())
      for old in archiveDays(in: directory) where old < cutoff {
        try? FileManager.default.removeItem(
          at:
            directory.appendingPathComponent("\(old).log"))
      }
    } catch {
      record(
        "Debug archive sync: phone chunk write failed; device=\(deviceID.uuidString), day=\(day), offset=\(offset); error=\(error.localizedDescription)"
      )
    }
  }

  static func mailAttachments(for device: PairedDevice?, incidentDate: Date) throws -> [URL] {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("MochiLog-Support-\(UUID().uuidString)", isDirectory: true)
    let selected = device.map { [$0] } ?? []
    let snapshot = try NativeDiagnostics.encode(
      nativeSnapshot(status: "support export", devices: selected))
    var diagnostics = [
      SupportLogExport.Diagnostic(
        name: "mochilog-mac-diagnostics.json", data: device.map { macReport(for: $0) } ?? snapshot),
      .init(name: "mochilog-mac-native-diagnostics.json", data: snapshot),
      .init(
        name: "mochilog-mac-settings.json",
        data: SupportSettingsSnapshot.formatted(MacSupportSettings.capture())),
    ]
    var sources = [SupportLogExport.Source(name: "mochilog-mac", directory: archiveDirectory)]
    var unavailable: [String] = []
    if let device {
      sources.append(
        .init(
          name: "mochilog-iphone",
          directory: phoneArchiveDirectory.appendingPathComponent(
            device.physicalDeviceID.uuidString)))
      if let file = phoneReport(for: device),
        let data = BoundedDiagnosticFile.read(file, maximum: 16_384)
      {
        diagnostics.append(.init(name: "mochilog-iphone-diagnostics.json", data: data))
        if let settings = SupportSettingsSnapshot.extract(from: data) {
          diagnostics.append(
            .init(
              name: "mochilog-iphone-settings.json",
              data: SupportSettingsSnapshot.formatted(settings)))
        } else {
          unavailable.append("iphone: settings snapshot not received, omitted or from an older app")
        }
      } else {
        unavailable.append("iphone: remote diagnostics not yet received or unreadable")
      }
    } else {
      unavailable.append(
        "iphone: app pairing not completed; remote logs/diagnostics have not been received")
    }
    if let diagnostic = CrashDiagnostics.latest() {
      diagnostics.append(.init(name: "mochilog-mac-app-diagnostic.json", data: diagnostic))
    }
    let files = try SupportLogExport.prepare(
      sources: sources, days: SupportLogExport.days(around: incidentDate), diagnostics: diagnostics,
      unavailable: unavailable, directory: directory)
    return [try SupportArchive.create(files: files, directory: directory)]
  }
}
