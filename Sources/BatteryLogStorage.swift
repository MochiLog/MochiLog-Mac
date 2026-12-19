import Foundation
import ZIPFoundation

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

  let rawSize: Int64
  let relativePath: String
  let packFileName: String?
  let sha256: String?
  var isCompressed: Bool {
    packFileName != nil || url.lastPathComponent.hasSuffix(BatteryLogCodec.suffix)
  }
  var name: String { (relativePath as NSString).lastPathComponent }

  init(
    id: String, url: URL, deviceID: UUID, deviceName: String, kind: String, source: String?,
    size: Int64, storedAt: Date, pending: Bool, rawSize: Int64? = nil, relativePath: String? = nil,
    packFileName: String? = nil, sha256: String? = nil
  ) {
    self.id = id
    self.url = url
    self.deviceID = deviceID
    self.deviceName = deviceName
    self.kind = kind
    self.source = source
    self.size = size
    self.storedAt = storedAt
    self.pending = pending
    self.rawSize = rawSize ?? size
    self.relativePath =
      relativePath
      ?? [kind, source, url.lastPathComponent].compactMap { $0 }.joined(separator: "/")
    self.packFileName = packFileName
    self.sha256 = sha256
  }

  init(
    url: URL, deviceID: UUID, deviceName: String, path: BatteryLogPath, size: Int64,
    storedAt: Date, pending: Bool, rawSize: Int64? = nil, packFileName: String? = nil,
    sha256: String? = nil
  ) {
    self.init(
      id: "\(pending ? "pending" : "archive")/\(deviceID.uuidString)/\(path.relative)",
      url: url, deviceID: deviceID, deviceName: deviceName, kind: path.kind, source: path.source,
      size: size, storedAt: storedAt, pending: pending, rawSize: rawSize,
      relativePath: path.relative, packFileName: packFileName, sha256: sha256)
  }

  func verify(_ bytes: Data) throws {
    guard bytes.count == rawSize, sha256.map({ $0 == RawBatteryField.sha256Hex(bytes) }) ?? true
    else { throw CocoaError(.fileReadCorruptFile) }
  }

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
  private static let compressionKey = "BatteryLogArchiveCompressionEnabled"
  static let storageLock = NSRecursiveLock()
  private static let maintenanceLock = NSRecursiveLock()
  private static let maintenanceQueue = DispatchQueue(label: "MochiLog.archive", qos: .background)
  private static var scheduled = false
  static let maintenanceFinished = Notification.Name("BatteryLogArchiveMaintenanceFinished")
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
    get { UserDefaults.standard.object(forKey: retainKey) as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: retainKey) }
  }

  static var compressionEnabled: Bool {
    get { UserDefaults.standard.object(forKey: compressionKey) as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: compressionKey) }
  }

  static var limitMB: Int {
    get { max(0, UserDefaults.standard.integer(forKey: capacityKey)) }
    set {
      UserDefaults.standard.set(max(0, newValue), forKey: capacityKey)
      try? prune()
    }
  }

  static var retentionMonths: Int {
    get { max(0, UserDefaults.standard.integer(forKey: monthsKey)) }
    set {
      UserDefaults.standard.set(max(0, newValue), forKey: monthsKey)
      try? prune()
    }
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
    guard let path = BatteryLogPath(relative) else {
      throw CollectorError.failed("Invalid battery log queue path")
    }
    try recordReceipt(
      VerifiedBatteryReceipt(kind: path.kind, source: path.source, day: path.day), for: device)
    guard retainsAfterDelivery else {
      try FileManager.default.removeItem(at: file)
      try? FileManager.default.removeItem(at: resendMarker)
      try? FileManager.default.removeItem(at: autoRepairMarker)
      return
    }
    try archive(for: device).store(source, path: path, compress: compressionEnabled)
    try FileManager.default.removeItem(at: source)
    try? FileManager.default.removeItem(at: resendMarker)
    try? FileManager.default.removeItem(at: autoRepairMarker)
    // 連続受信をまとめ、ACK では月次の再圧縮や剪定を待たない。
    if !scheduled {
      scheduled = true
      maintenanceQueue.asyncAfter(deadline: .now() + 30) {
        storageLock.withLock { scheduled = false }
        performMaintenance()
      }
    }
  }

  static func performMaintenance() {
    do { try compactArchives() } catch {
      SupportDiagnostics.record("Battery archive: compression failed (\((error as NSError).code))")
    }
    do { try prune() } catch {
      SupportDiagnostics.record("Battery archive: pruning failed (\((error as NSError).code))")
    }
    DispatchQueue.main.async {
      NotificationCenter.default.post(name: maintenanceFinished, object: nil)
    }
  }

  private static func archive(for device: PairedDevice) -> BatteryLogArchive {
    BatteryLogArchive(deviceID: device.physicalDeviceID, deviceName: device.name)
  }

  private static func archives(_ devices: [PairedDevice] = []) -> [BatteryLogArchive] {
    let folders =
      (try? FileManager.default.contentsOfDirectory(
        at: archiveRoot, includingPropertiesForKeys: nil)) ?? []
    return folders.compactMap { folder in
      guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
      let name = devices.first { $0.physicalDeviceID == id }?.name ?? id.uuidString
      return BatteryLogArchive(deviceID: id, deviceName: name)
    }
  }

  static func list(devices: [PairedDevice]) -> [StoredBatteryLog] {
    storageLock.withLock {
      let rows = devices.flatMap(pendingRows) + archives(devices).flatMap { (try? $0.rows()) ?? [] }
      return rows.sorted { $0.storedAt > $1.storedAt }
    }
  }

  static func list(for device: PairedDevice) -> [StoredBatteryLog] {
    storageLock.withLock {
      let archived = (try? archive(for: device).rows()) ?? []
      return (pendingRows(device) + archived).sorted { $0.storedAt > $1.storedAt }
    }
  }

  private static func archivedRow(for base: String, deviceID: UUID) throws -> StoredBatteryLog? {
    let parts = base.components(separatedBy: "::")
    guard !base.contains("/"), (2...3).contains(parts.count) else { return nil }
    let path = parts.joined(separator: "/")
    guard BatteryLogPath(path) != nil else { return nil }
    let rows = try BatteryLogArchive(deviceID: deviceID, deviceName: "").rows()
    return rows.first { $0.relativePath == path }
      ?? rows.first { "Host/" + $0.relativePath == path }
  }

  static func readRawData(for item: StoredBatteryLog) throws -> Data {
    try storageLock.withLock {
      guard let row = try currentRows([item]).first else { throw CocoaError(.fileReadNoSuchFile) }
      return try BatteryLogArchive.read(row)
    }
  }

  static func readArchivedData(for base: String, deviceID: UUID) throws -> Data? {
    try storageLock.withLock {
      guard let row = try archivedRow(for: base, deviceID: deviceID) else { return nil }
      return try BatteryLogArchive.read(row)
    }
  }

  private static var cacheRoot: URL { Collector.root.appendingPathComponent("SharedLogCache") }

  private static func cleanCache() {
    let manager = FileManager.default
    guard
      let files = manager.enumerator(
        at: cacheRoot, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
    else { return }
    let cutoff = Date().addingTimeInterval(-24 * 3600)
    for case let url as URL in files {
      if let info = try? url.resourceValues(forKeys: [
        .contentModificationDateKey, .isRegularFileKey,
      ]),
        info.isRegularFile == true, let date = info.contentModificationDate, date < cutoff
      {
        try? manager.removeItem(at: url)
      }
    }
  }

  static func materializeArchivedFile(for base: String, deviceID: UUID) -> URL? {
    storageLock.withLock {
      guard let row = try? archivedRow(for: base, deviceID: deviceID),
        row.rawSize <= 64 * 1024 * 1024
      else { return nil }
      guard let digest = row.sha256 else { return row.url }
      let url = cacheRoot.appendingPathComponent(deviceID.uuidString)
        .appendingPathComponent(digest).appendingPathComponent(row.relativePath)
      if let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
        info.fileSize == Int(row.rawSize), let date = info.contentModificationDate,
        date >= row.storedAt, let bytes = try? Data(contentsOf: url, options: .mappedIfSafe),
        RawBatteryField.sha256Hex(bytes) == digest
      {
        return url
      }
      do {
        try BatteryLogCodec.write(try BatteryLogArchive.read(row), to: url)
        return url
      } catch { return nil }
    }
  }

  static func archiveFile(for base: String, deviceID: UUID) -> URL? {
    materializeArchivedFile(for: base, deviceID: deviceID)
  }

  // Watch のログは遅れて届くことがあるため、空のフォルダだけで未使用と判断しない。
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

  private static func pendingRows(_ device: PairedDevice) -> [StoredBatteryLog] {
    guard let root = try? Collector.directory(for: device),
      let files = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
    else { return [] }
    let prefix = root.standardizedFileURL.path + "/"
    return files.compactMap { element in
      guard let url = element as? URL,
        url.standardizedFileURL.path.hasPrefix(prefix),
        let path = BatteryLogPath(String(url.standardizedFileURL.path.dropFirst(prefix.count))),
        let values = try? url.resourceValues(forKeys: [
          .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
        ]),
        values.isRegularFile == true
      else { return nil }
      return StoredBatteryLog(
        url: url, deviceID: device.physicalDeviceID, deviceName: device.name,
        path: path, size: Int64(values.fileSize ?? 0),
        storedAt: values.contentModificationDate ?? .distantPast, pending: true)
    }
  }

  /// 一覧を開いたまま保管形式が変わっても、論理パスから現在の原本を取得する。
  private static func currentRows(_ items: [StoredBatteryLog]) throws -> [StoredBatteryLog] {
    var result: [StoredBatteryLog] = []
    for (id, group) in Dictionary(grouping: items, by: \.deviceID) {
      let archive = BatteryLogArchive(deviceID: id, deviceName: group[0].deviceName)
      let rows = group.allSatisfy(\.pending) ? [] : try archive.rows()
      let current = Dictionary(uniqueKeysWithValues: rows.map { ($0.relativePath, $0) })
      var seen = Set<String>()
      let selected = try group.compactMap { item -> StoredBatteryLog? in
        guard seen.insert(item.relativePath).inserted else { return nil }
        guard let row = item.pending ? item : current[item.relativePath],
          BatteryLogPath(row.relativePath) != nil
        else { throw CocoaError(.fileReadNoSuchFile) }
        return row
      }
      result += selected
    }
    return result
  }

  static func requeue(_ items: [StoredBatteryLog], devices: [PairedDevice]) throws -> Int {
    storageLock.lock()
    defer { storageLock.unlock() }
    var copied = 0
    let selected = items.filter { item in
      !item.pending && devices.contains { $0.physicalDeviceID == item.deviceID }
    }
    try BatteryLogArchive.visit(currentRows(selected)) { item, bytes in
      guard let device = devices.first(where: { $0.physicalDeviceID == item.deviceID }) else {
        return
      }
      let destination = try Collector.directory(for: device).appendingPathComponent(
        item.relativePath)
      guard !FileManager.default.fileExists(atPath: destination.path) else { return }
      try BatteryLogCodec.write(bytes, to: destination, overwrite: false)
      do {
        try Data().write(
          to: URL(fileURLWithPath: destination.path + ".force-resend"), options: .atomic)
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
      return try recent.contains { try hasSecondBatteryPack(in: $0) }
    }
  }

  private static func hasSecondBatteryPack(in item: StoredBatteryLog) throws -> Bool {
    let data = try readRawData(for: item)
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

    let archivedLogs = try archive(for: device).rows()
    // 対象外でも 0 件の完了マーカーを残し、次回からは保管庫の走査を省く。
    let queued =
      try shouldRequeue(archivedLogs)
      ? enqueueRepairLogs(archivedLogs, for: device) : 0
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
    _ archivedLogs: [StoredBatteryLog], for device: PairedDevice
  ) throws -> Int {
    let queueRoot = try Collector.directory(for: device)
    var queued = 0
    try BatteryLogArchive.visit(archivedLogs) { item, bytes in
      let destination = queueRoot.appendingPathComponent(item.relativePath)
      if !FileManager.default.fileExists(atPath: destination.path) {
        try BatteryLogCodec.write(bytes, to: destination, overwrite: false)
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

  private static func exportEntries(
    _ items: [StoredBatteryLog], body: (String, Data) throws -> Void
  ) throws {
    // 書き出し中はパックの置換だけを止め、別ログの ACK は受け付ける。
    try maintenanceLock.withLock {
      let selected = try storageLock.withLock { try currentRows(items) }
      var seen = Set<String>()
      try BatteryLogArchive.visit(selected) { item, bytes in
        let path = [item.deviceID.uuidString, item.kind, item.source, item.name].compactMap { $0 }
          .joined(separator: "/")
        guard seen.insert(path).inserted else { return }
        try body(path, bytes)
      }
    }
  }

  static func export(_ items: [StoredBatteryLog], to directory: URL) throws {
    try exportEntries(items) { path, bytes in
      try BatteryLogCodec.write(bytes, to: directory.appendingPathComponent(path), overwrite: false)
    }
  }

  static func exportZIP(_ items: [StoredBatteryLog], to zipURL: URL) throws {
    let temporary = try BatteryLogCodec.temporary(beside: zipURL)
    defer { try? FileManager.default.removeItem(at: temporary) }
    do {
      let zip = try Archive(url: temporary, accessMode: .create)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: temporary.path)
      try exportEntries(items) { path, bytes in
        try zip.addEntry(
          with: path, type: .file, uncompressedSize: Int64(bytes.count),
          permissions: 0o600, compressionMethod: .deflate
        ) { position, count in
          let start = Int(position)
          return bytes.subdata(in: start..<min(start + count, bytes.count))
        }
      }
    }
    try BatteryLogCodec.replace(zipURL, with: temporary)
  }

  static func compactArchives(devices: [PairedDevice]? = nil) throws {
    try maintenanceLock.withLock {
      storageLock.withLock { cleanCache() }
      guard compressionEnabled else { return }
      for archive in devices?.map(archive(for:)) ?? archives() {
        let rows = try storageLock.withLock { try archive.rows(recovering: true) }
        let buckets = try Dictionary(grouping: rows) { row in
          guard let path = BatteryLogPath(row.relativePath) else {
            throw CocoaError(.fileReadInvalidFileName)
          }
          return path.packName
        }
        for (name, items) in buckets {
          try Task.checkCancellation()
          guard compressionEnabled else { return }
          guard items.contains(where: { $0.packFileName == nil }) else { continue }
          try archive.rewrite(items, packName: name, excluding: [])
        }
      }
    }
  }

  static func delete(_ items: [StoredBatteryLog]) throws {
    try maintenanceLock.withLock {
      for (id, group) in Dictionary(grouping: items.filter { !$0.pending }, by: \.deviceID) {
        let archive = BatteryLogArchive(deviceID: id, deviceName: group[0].deviceName)
        let removed = Set(group.map(\.relativePath))
        let rows = try storageLock.withLock { try archive.rows() }
        for (pack, members) in Dictionary(grouping: rows, by: \.packFileName) {
          let targets = members.filter { removed.contains($0.relativePath) }
          guard !targets.isEmpty else { continue }
          if let pack {
            try archive.rewrite(members, packName: pack, excluding: removed)
          } else {
            try storageLock.withLock {
              for row in targets { try archive.removeLoose(row.relativePath) }
              _ = try archive.rows()
            }
          }
          for row in targets {
            if let digest = row.sha256 {
              let file = cacheRoot.appendingPathComponent(id.uuidString)
                .appendingPathComponent(digest).appendingPathComponent(row.relativePath)
              try? FileManager.default.removeItem(at: file)
            }
          }
        }
      }
    }
  }

  static func archiveDiskUsage() -> (compressedBytes: Int64, rawBytes: Int64, count: Int) {
    let rows = list(devices: [])
    return (rows.reduce(0) { $0 + $1.size }, rows.reduce(0) { $0 + $1.rawSize }, rows.count)
  }

  static func prune(now: Date = Date()) throws {
    let months = retentionMonths
    let megabytes = limitMB
    guard months > 0 || megabytes > 0 else { return }
    try maintenanceLock.withLock {
      if months > 0, let cutoff = Calendar.current.date(byAdding: .month, value: -months, to: now) {
        try delete(list(devices: []).filter { $0.storedAt < cutoff })
      }
      guard megabytes > 0, megabytes <= Int64.max / 1_000_000 else { return }
      let limit = Int64(megabytes) * 1_000_000
      // Solid 圧縮では一件を消した後のサイズを按分値から予測できないため、再圧縮後に実測する。
      while true {
        let rows = list(devices: [])
        var total = rows.reduce(Int64(0)) { $0 + $1.size }
        guard total > limit else { return }
        var targets: [StoredBatteryLog] = []
        for row in rows.sorted(by: { $0.storedAt < $1.storedAt }) where total > limit {
          targets.append(row)
          if row.packFileName != nil { break }
          total -= row.size
        }
        try delete(targets)
      }
    }
  }
}
