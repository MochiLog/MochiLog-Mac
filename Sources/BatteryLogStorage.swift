import Foundation

struct StoredBatteryLog: Identifiable {
  let id: String
  let url: URL
  let deviceID: UUID
  let deviceName: String
  let kind: String
  let source: String?
  let size: Int64
  let storedAt: Date
  let pending: Bool

  var name: String { url.lastPathComponent }
  var logDay: String { String(name.dropFirst("Analytics-".count).prefix(10)) }
}

struct VerifiedBatteryReceipt: Codable {
  let kind: String
  let source: String?
  let day: String
}

enum BatteryLogStorage {
  private static let archiveName = "BatteryLogArchive"
  private static let capacityKey = "BatteryLogArchiveLimitMB"
  private static let monthsKey = "BatteryLogArchiveRetentionMonths"
  private static let retainKey = "BatteryLogArchiveAfterDelivery"
  private static let formatterLock = NSLock()
  private static let storageLock = NSRecursiveLock()
  private static let tokyoDayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
  }()
  private static let utcDayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
  }()
  private static let utcCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
  }()
  private static let gregorianCalendar = Calendar(identifier: .gregorian)
  static var archiveRoot: URL {
    Collector.root.appendingPathComponent(archiveName, isDirectory: true)
  }
  private static func receiptsURL(for device: PairedDevice) -> URL {
    Collector.root.appendingPathComponent(
      "verified-receipts-\(device.physicalDeviceID.uuidString).json")
  }

  private static func receipts(for device: PairedDevice) -> [VerifiedBatteryReceipt] {
    guard let data = try? Data(contentsOf: receiptsURL(for: device)),
      let values = try? JSONDecoder().decode([VerifiedBatteryReceipt].self, from: data)
    else { return [] }
    return values
  }

  private static func recordReceipt(
    _ receipt: VerifiedBatteryReceipt,
    for device: PairedDevice
  ) throws {
    let url = receiptsURL(for: device)
    let cutoff =
      gregorianCalendar.date(
        byAdding: .day, value: -14,
        to: Date()) ?? .distantPast
    formatterLock.lock()
    let oldestDay = tokyoDayFormatter.string(from: cutoff)
    formatterLock.unlock()
    var values = receipts(for: device).filter { $0.day >= oldestDay }
    if !values.contains(where: {
      $0.kind == receipt.kind && $0.source == receipt.source && $0.day == receipt.day
    }) {
      values.append(receipt)
    }
    try JSONEncoder().encode(values).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  static var retainsAfterDelivery: Bool {
    get { UserDefaults.standard.bool(forKey: retainKey) }
    set { UserDefaults.standard.set(newValue, forKey: retainKey) }
  }

  static var limitMB: Int {
    get { max(1, UserDefaults.standard.object(forKey: capacityKey) as? Int ?? 500) }
    set { UserDefaults.standard.set(max(1, newValue), forKey: capacityKey); try? prune() }
  }

  static var retentionMonths: Int {
    get { max(1, UserDefaults.standard.object(forKey: monthsKey) as? Int ?? 1) }
    set { UserDefaults.standard.set(max(1, newValue), forKey: monthsKey); try? prune() }
  }

  static func archiveAcknowledged(_ file: URL, device: PairedDevice) throws {
    storageLock.lock()
    defer { storageLock.unlock() }
    let resendMarker = URL(fileURLWithPath: file.path + ".force-resend")
    let autoRepairMarker = URL(fileURLWithPath: file.path + ".auto-repair")
    let queue = try Collector.directory(for: device).standardizedFileURL
    let source = file.standardizedFileURL
    guard source.path.hasPrefix(queue.path + "/") else {
      throw CollectorError.failed("Invalid battery log queue path")
    }
    let relative = String(source.path.dropFirst(queue.path.count + 1))
    let parts = relative.split(separator: "/").map(String.init)
    guard
      parts.count == 1
        || ((parts.count == 2 || parts.count == 3) && ["Host", "Watch"].contains(parts[0])),
      let name = parts.last, name.hasPrefix("Analytics-"), name.count >= 20
    else {
      throw CollectorError.failed("Invalid battery log queue path")
    }
    let kind = parts.count == 1 ? "Host" : parts[0]
    let sourceName = parts.count == 3 ? parts[1] : nil
    try recordReceipt(
      VerifiedBatteryReceipt(
        kind: kind,
        source: sourceName,
        day: String(name.dropFirst("Analytics-".count).prefix(10))), for: device)
    guard retainsAfterDelivery else {
      try FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: resendMarker)
      try? FileManager.default.removeItem(at: autoRepairMarker)
      return
    }
    let destination = archiveRoot.appendingPathComponent(device.physicalDeviceID.uuidString)
      .appendingPathComponent(relative)
    try FileManager.default.createDirectory(
      at: destination.deletingLastPathComponent(),
      withIntermediateDirectories: true)
    if FileManager.default.fileExists(atPath: destination.path) {
      try FileManager.default.removeItem(at: source)
    } else {
      try FileManager.default.moveItem(at: source, to: destination)
      try FileManager.default.setAttributes(
        [.modificationDate: Date(), .posixPermissions: 0o600],
        ofItemAtPath: destination.path)
    }
    try? FileManager.default.removeItem(at: resendMarker)
    try? FileManager.default.removeItem(at: autoRepairMarker)
    // ローテーション時の競合や一時エラーで ACK 応答自体を失敗させない
    try? prune()
  }

  static func list(devices: [PairedDevice]) -> [StoredBatteryLog] {
    var rows: [StoredBatteryLog] = []
    let names = devices.reduce(into: [UUID: String]()) { result, device in
      result[device.physicalDeviceID] = device.name
    }
    for device in devices {
      if let queue = try? Collector.directory(for: device) {
        rows += scan(
          queue, deviceID: device.physicalDeviceID,
          deviceName: device.name, pending: true)
      }
    }
    if let folders = try? FileManager.default.contentsOfDirectory(
      at: archiveRoot,
      includingPropertiesForKeys: [.isDirectoryKey])
    {
      for folder in folders {
        guard let deviceID = UUID(uuidString: folder.lastPathComponent) else { continue }
        rows += scan(
          folder, deviceID: deviceID,
          deviceName: names[deviceID] ?? deviceID.uuidString, pending: false)
      }
    }
    return rows.sorted { $0.storedAt > $1.storedAt }
  }

  /// 特定 1 台分のキューとアーカイブのみを走査する（他端末のディレクトリ走査を回避）
  static func list(for device: PairedDevice) -> [StoredBatteryLog] {
    var rows: [StoredBatteryLog] = []
    if let queue = try? Collector.directory(for: device) {
      rows += scan(
        queue, deviceID: device.physicalDeviceID,
        deviceName: device.name, pending: true)
    }
    let folder = archiveRoot.appendingPathComponent(
      device.physicalDeviceID.uuidString, isDirectory: true)
    if FileManager.default.fileExists(atPath: folder.path) {
      rows += scan(
        folder, deviceID: device.physicalDeviceID,
        deviceName: device.name, pending: false)
    }
    return rows.sorted { $0.storedAt > $1.storedAt }
  }

  /// base（例: `Host::Analytics-...` / `Watch::<source>::Analytics-...`）からアーカイブファイルを O(1) で直接解決する
  static func archiveFile(for base: String, deviceID: UUID) -> URL? {
    let parts = base.components(separatedBy: "::")
    guard (parts.count == 2 && parts[0] == "Host") || (parts.count == 3 && parts[0] == "Watch"),
      let name = parts.last, name.hasPrefix("Analytics-"), name.hasSuffix(".ips.ca.synced")
    else { return nil }
    let root = archiveRoot.appendingPathComponent(deviceID.uuidString, isDirectory: true)
      .standardizedFileURL
    var candidate = root
    for part in parts {
      candidate.appendPathComponent(part)
    }
    let standardized = candidate.standardizedFileURL
    guard standardized.path.hasPrefix(root.path + "/"),
      FileManager.default.fileExists(atPath: standardized.path)
    else { return nil }
    return standardized
  }

  // Only verified battery logs reach the queue or archive. Do not infer a
  // watch-free iPhone from an empty Watch folder: its log may arrive later.
  static func hasRequiredDailyLogs(for device: PairedDevice, on day: String) -> Bool {
    hasRequiredDailyLogs(
      model: device.model, rows: list(for: device), on: day,
      receipts: receipts(for: device))
  }

  static func hasRequiredDailyLogs(
    model: String, rows: [StoredBatteryLog],
    on day: String, receipts: [VerifiedBatteryReceipt] = []
  ) -> Bool {
    guard
      rows.contains(where: { $0.kind == "Host" && $0.logDay == day })
        || receipts.contains(where: { $0.kind == "Host" && $0.day == day })
    else {
      return false
    }
    if model.hasPrefix("iPad") { return true }
    guard model.hasPrefix("iPhone") else { return false }
    formatterLock.lock()
    let date = utcDayFormatter.date(from: day)
    let oldestRelevantDay: String? = date.flatMap { d in
      utcCalendar.date(byAdding: .day, value: -6, to: d).map { utcDayFormatter.string(from: $0) }
    }
    formatterLock.unlock()
    guard let oldestRelevantDay else { return false }
    let expectedWatches = Set(
      rows.filter {
        $0.kind == "Watch" && $0.logDay >= oldestRelevantDay && $0.logDay <= day
      }.compactMap(\.source)
        + receipts.filter {
          $0.kind == "Watch" && $0.day >= oldestRelevantDay && $0.day <= day
        }.compactMap(\.source))
    guard !expectedWatches.isEmpty else { return false }
    let todayWatches = Set(
      rows.filter {
        $0.kind == "Watch" && $0.logDay == day
      }.compactMap(\.source)
        + receipts.filter {
          $0.kind == "Watch" && $0.day == day
        }.compactMap(\.source))
    return expectedWatches.isSubset(of: todayWatches)
  }

  private static func scan(
    _ root: URL, deviceID: UUID, deviceName: String,
    pending: Bool
  ) -> [StoredBatteryLog] {
    guard
      let files = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
    else { return [] }
    let rootPrefix = root.standardizedFileURL.path + "/"
    return files.compactMap { element -> StoredBatteryLog? in
      guard let url = element as? URL,
        url.lastPathComponent.hasPrefix("Analytics-"),
        url.lastPathComponent.hasSuffix(".ips.ca.synced"),
        let values = try? url.resourceValues(forKeys: [
          .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
        ]),
        values.isRegularFile == true
      else { return nil }
      let filePath = url.standardizedFileURL.path
      guard filePath.hasPrefix(rootPrefix) else { return nil }
      let relative = String(filePath.dropFirst(rootPrefix.count))
      let parts = relative.split(separator: "/").map(String.init)
      guard
        parts.count == 1
          || ((parts.count == 2 || parts.count == 3) && ["Host", "Watch"].contains(parts[0]))
      else { return nil }
      let kind = parts.count == 1 ? "Host" : parts[0]
      return StoredBatteryLog(
        id: "\(pending ? "pending" : "archive")/\(deviceID.uuidString)/\(relative)",
        url: url, deviceID: deviceID, deviceName: deviceName, kind: kind,
        source: parts.count == 3 ? parts[1] : nil,
        size: Int64(values.fileSize ?? 0),
        storedAt: values.contentModificationDate ?? .distantPast,
        pending: pending)
    }
  }

  static func delete(_ items: [StoredBatteryLog]) throws {
    storageLock.lock()
    defer { storageLock.unlock() }
    for item in items {
      guard !item.pending else { continue }
      try FileManager.default.removeItem(at: item.url)
    }
  }

  static func requeue(_ items: [StoredBatteryLog], devices: [PairedDevice]) throws -> Int {
    storageLock.lock()
    defer { storageLock.unlock() }
    var copied = 0
    for item in items where !item.pending {
      guard let device = devices.first(where: { $0.physicalDeviceID == item.deviceID }) else {
        continue
      }
      let archived = archiveRoot.appendingPathComponent(item.deviceID.uuidString)
      let archivePath = archived.standardizedFileURL.path
      let filePath = item.url.standardizedFileURL.path
      guard filePath.hasPrefix(archivePath + "/") else { continue }
      let relative = String(filePath.dropFirst(archivePath.count + 1))
      let destination = try Collector.directory(for: device).appendingPathComponent(relative)
      guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
      try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true)
      do {
        try FileManager.default.copyItem(at: item.url, to: destination)
        try Data().write(
          to: URL(fileURLWithPath: destination.path + ".force-resend"),
          options: .atomic)
      } catch {
        try? FileManager.default.removeItem(at: destination)
        throw error
      }
      copied += 1
    }
    return copied
  }

  /// 修復再送（アーカイブ自動再送）の完了マーカーファイルURL
  private static func repairMarkerURL(for device: PairedDevice, version: String) -> URL {
    Collector.root.appendingPathComponent(
      "archive-repair-v\(version)-\(device.physicalDeviceID.uuidString).json")
  }

  /// 修復対応版モバイルアプリとの初回接続時に、保管庫の過去ログを1回だけ強制再送キューへ投入する
  /// 完了マーカーが既にある場合は再投入せず、何度接続されても安全に冪等動作する
  @discardableResult
  static func requeueArchiveForRepairIfNeeded(
    for device: PairedDevice,
    version: String = "1"
  ) throws -> Int {
    try requeueArchiveOnce(for: device, version: version) { _ in true }
  }

  /// 片方のセルだけを保存した過去の記録を修復するため、対象端末の保管庫を一度だけ再送する。
  @discardableResult
  static func requeueArchiveForDualCellRepairIfNeeded(
    for device: PairedDevice,
    version: String = "2"
  ) throws -> Int {
    try requeueArchiveOnce(for: device, version: version) { logs in
      if device.model == "iPhone19,4" { return true }
      let recent = logs.sorted {
        if $0.storedAt == $1.storedAt { return $0.name > $1.name }
        return $0.storedAt > $1.storedAt
      }.prefix(3)
      return try recent.contains { try hasSecondBatteryPack(in: $0.url) }
    }
  }

  private static func hasSecondBatteryPack(in file: URL) throws -> Bool {
    let data = try Data(contentsOf: file, options: .mappedIfSafe)
    for key in [#""BatteryPackID":1"#, #""BatteryPackID": 1"#] {
      let pattern = Data(key.utf8)
      var start = data.startIndex
      while let match = data.range(of: pattern, in: start..<data.endIndex) {
        start = match.upperBound
        // 10 など、先頭の数字だけが一致する値は除外する。
        if start == data.endIndex || ",}] \t\r\n".utf8.contains(data[start]) { return true }
      }
    }
    return false
  }

  private static func requeueArchiveOnce(
    for device: PairedDevice, version: String,
    shouldRequeue: ([StoredBatteryLog]) throws -> Bool
  ) throws -> Int {
    storageLock.lock()
    defer { storageLock.unlock() }
    let marker = repairMarkerURL(for: device, version: version)
    guard !FileManager.default.fileExists(atPath: marker.path) else { return 0 }

    let archivedDir = archiveRoot.appendingPathComponent(device.physicalDeviceID.uuidString)
    let archivedLogs = scan(
      archivedDir, deviceID: device.physicalDeviceID, deviceName: device.name, pending: false)
    // 対象外でも 0 件の完了マーカーを残し、次回からは保管庫の走査を省く。
    let queued =
      try shouldRequeue(archivedLogs)
      ? enqueueRepairLogs(archivedLogs, from: archivedDir, for: device) : 0
    let payload = try JSONSerialization.data(withJSONObject: [
      "version": version,
      "requeued": queued,
      "completedAt": ISO8601DateFormatter().string(from: Date()),
    ])
    // 権限の設定まで成功したファイルだけを同じディレクトリ内で完了マーカーに切り替える。
    let temporary = marker.appendingPathExtension(UUID().uuidString)
    try payload.write(to: temporary, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
    try FileManager.default.moveItem(at: temporary, to: marker)
    return queued
  }

  private static func enqueueRepairLogs(
    _ archivedLogs: [StoredBatteryLog], from archivedDir: URL, for device: PairedDevice
  ) throws -> Int {
    let archivePath = archivedDir.standardizedFileURL.path
    let queueRoot = try Collector.directory(for: device)
    var queued = 0

    for item in archivedLogs {
      let filePath = item.url.standardizedFileURL.path
      guard filePath.hasPrefix(archivePath + "/") else { continue }
      let relative = String(filePath.dropFirst(archivePath.count + 1))
      let destination = queueRoot.appendingPathComponent(relative)
      try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true)
      if !FileManager.default.fileExists(atPath: destination.path) {
        try FileManager.default.copyItem(at: item.url, to: destination)
      }
      let forceMarker = URL(fileURLWithPath: destination.path + ".force-resend")
      if !FileManager.default.fileExists(atPath: forceMarker.path) {
        try Data().write(to: forceMarker, options: .atomic)
      }
      // スマホ側で自動修復の進捗バナーを表示できるよう、自動修復由来マーカーを付与する
      let autoRepairMarker = URL(fileURLWithPath: destination.path + ".auto-repair")
      if !FileManager.default.fileExists(atPath: autoRepairMarker.path) {
        try Data().write(to: autoRepairMarker, options: .atomic)
      }
      queued += 1
    }

    return queued
  }

  static func export(_ items: [StoredBatteryLog], to directory: URL) throws {
    // 送信待ちと保管済みで同一ログが同時に選択された場合は重複コピーをスキップする
    var exportedDestinations: Set<String> = []
    for item in items {
      let subfolder = directory.appendingPathComponent(item.deviceID.uuidString)
        .appendingPathComponent(item.kind)
        .appendingPathComponent(item.source ?? "")
      try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
      let destination = subfolder.appendingPathComponent(item.name)
      guard exportedDestinations.insert(destination.path).inserted else { continue }
      guard !FileManager.default.fileExists(atPath: destination.path) else {
        throw CocoaError(.fileWriteFileExists)
      }
      try FileManager.default.copyItem(at: item.url, to: destination)
    }
  }

  /// 削除対象が並行 prune 等で既に消えていた場合は正常扱いとする
  private static func removeIgnoringMissing(_ url: URL) throws {
    do {
      try FileManager.default.removeItem(at: url)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return
    } catch let error as NSError
      where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
    {
      return
    }
  }

  static func prune(now: Date = Date()) throws {
    storageLock.lock()
    defer { storageLock.unlock() }
    let root = archiveRoot
    guard FileManager.default.fileExists(atPath: root.path),
      let files = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
    else { return }
    let cutoff = Calendar.current.date(byAdding: .month, value: -retentionMonths, to: now) ?? now
    var retained: [(URL, Int64, Date)] = []
    for case let url as URL in files {
      guard url.lastPathComponent.hasSuffix(".ips.ca.synced"),
        let values = try? url.resourceValues(forKeys: [
          .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
        ]),
        values.isRegularFile == true
      else { continue }
      let date = values.contentModificationDate ?? .distantPast
      if date < cutoff {
        try removeIgnoringMissing(url)
      } else {
        retained.append((url, Int64(values.fileSize ?? 0), date))
      }
    }
    let limit = Int64(limitMB) * 1_000_000
    var total = retained.reduce(Int64(0)) { $0 + $1.1 }
    guard total > limit else { return }
    for (url, size, _) in retained.sorted(by: { $0.2 < $1.2 }) {
      guard total > limit else { break }
      try removeIgnoringMissing(url)
      total -= size
    }
  }
}
