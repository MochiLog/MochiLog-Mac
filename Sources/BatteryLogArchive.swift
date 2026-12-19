import Foundation

/// 原子的置換後に索引の更新が中断された場合も、同サイズの旧世代と区別する。
private struct ArchiveFileStamp: Codable, Equatable {
  let inode: UInt64
  let size: Int64
  let modified: Date

  init(_ url: URL) throws {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      let number = attributes[.systemFileNumber] as? NSNumber,
      let size = attributes[.size] as? NSNumber,
      let modified = attributes[.modificationDate] as? Date
    else { throw CocoaError(.fileReadCorruptFile) }
    inode = number.uint64Value
    self.size = size.int64Value
    self.modified = modified
  }
}

private struct ArchiveEntry: Codable, Equatable {
  let relativePath: String
  let kind: String
  let source: String?
  let name: String
  let logDay: String
  let sha256: String
  let rawSize: Int64
  var compressedSize: Int64
  let storedAt: Date
  let packFileName: String?
  var stamp: ArchiveFileStamp?
  var packCount: Int?

  init(_ path: BatteryLogPath, bytes: Data, storedAt: Date, pack: String? = nil) {
    relativePath = path.relative
    kind = path.kind
    source = path.source
    name = path.name
    logDay = path.day
    sha256 = RawBatteryField.sha256Hex(bytes)
    rawSize = Int64(bytes.count)
    compressedSize = 0
    self.storedAt = storedAt
    packFileName = pack
  }

  /// 端数を最後の項目に割り当て、表示の合計を必ず実ファイル長に合わせる。
  static func allocate(_ stamp: ArchiveFileStamp, to entries: inout [ArchiveEntry]) {
    let total = entries.reduce(Int64(0)) { $0 + max(1, $1.rawSize) }
    var remaining = stamp.size
    for index in entries.indices {
      let share = Double(max(1, entries[index].rawSize)) / Double(total)
      let size =
        index == entries.count - 1 ? remaining : min(remaining, Int64(Double(stamp.size) * share))
      entries[index].compressedSize = size
      entries[index].stamp = stamp
      entries[index].packCount = entries.count
      remaining -= size
    }
  }
}

struct BatteryLogArchive {
  let deviceID: UUID
  let deviceName: String
  var root: URL { BatteryLogStorage.archiveRoot.appendingPathComponent(deviceID.uuidString) }
  private var indexURL: URL { root.appendingPathComponent("archive-index.json") }
  private let manager = FileManager.default

  private func index() -> [ArchiveEntry] {
    guard let data = try? Data(contentsOf: indexURL),
      let entries = try? JSONDecoder().decode([ArchiveEntry].self, from: data)
    else { return [] }
    return entries
  }

  private func save(_ entries: [ArchiveEntry]) throws {
    try BatteryLogCodec.write(try JSONEncoder().encode(entries), to: indexURL)
  }

  func store(_ source: URL, path: BatteryLogPath, compress: Bool) throws {
    let plain = root.appendingPathComponent(path.relative)
    let single = root.appendingPathComponent(path.relative + BatteryLogCodec.suffix)
    var entries = index()
    // 再送の ACK では保存日時を変えず、既存パックを再圧縮しない。
    let bytes = try Data(contentsOf: source, options: .mappedIfSafe)
    if manager.fileExists(atPath: plain.path) {
      guard try Data(contentsOf: plain, options: .mappedIfSafe) == bytes else {
        throw CocoaError(.fileWriteFileExists)
      }
      return
    }
    if manager.fileExists(atPath: single.path) {
      guard try BatteryLogCodec.readSingle(single, maximum: Int64(bytes.count)) == bytes else {
        throw CocoaError(.fileWriteFileExists)
      }
      return
    }
    let pack = root.appendingPathComponent("Packs/" + path.packName)
    if manager.fileExists(atPath: pack.path) {
      let stamp = try ArchiveFileStamp(pack)
      if let entry = entries.first(where: {
        $0.relativePath == path.relative && $0.packFileName == path.packName && $0.stamp == stamp
      }) {
        guard entry.sha256 == RawBatteryField.sha256Hex(bytes) else {
          throw CocoaError(.fileWriteFileExists)
        }
        return
      }
    }
    guard compress else {
      try BatteryLogCodec.write(bytes, to: plain)
      return
    }
    try BatteryLogCodec.writeSingle(bytes, to: single)
    let stamp = try ArchiveFileStamp(single)
    var entry = ArchiveEntry(path, bytes: bytes, storedAt: stamp.modified)
    entry.stamp = stamp
    entry.compressedSize = stamp.size
    entries.removeAll { $0.relativePath == path.relative && $0.packFileName == nil }
    entries.append(entry)
    // 単体ファイルだけでも完全に復元できるため、索引の失敗は次回走査で修復する。
    try? save(entries)
  }

  private func row(_ entry: ArchiveEntry, url: URL) -> StoredBatteryLog? {
    guard let path = BatteryLogPath(entry.relativePath), entry.rawSize >= 0,
      entry.compressedSize >= 0, RawBatteryField.isHex64(entry.sha256)
    else { return nil }
    return StoredBatteryLog(
      url: url, deviceID: deviceID, deviceName: deviceName, path: path,
      size: entry.compressedSize, storedAt: entry.storedAt, pending: false,
      rawSize: entry.rawSize, packFileName: entry.packFileName, sha256: entry.sha256)
  }

  /// ディスク上に存在するファイルを正とし、置換途中の古い索引だけを再構築する。
  func rows(recovering: Bool = false) throws -> [StoredBatteryLog] {
    guard manager.fileExists(atPath: root.path) else { return [] }
    let previous = index()
    let packs = Dictionary(grouping: previous, by: \.packFileName)
    let singles = Dictionary(
      grouping: previous.filter { $0.packFileName == nil }, by: \.relativePath)
    var entries: [ArchiveEntry] = []
    var result: [String: StoredBatteryLog] = [:]
    var packURLs: [URL] = []
    var duplicates = Set<String>()
    var scanError: Error?
    guard
      let files = manager.enumerator(
        at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
        options: [],
        errorHandler: { _, error in
          scanError = error
          return false
        })
    else { throw CocoaError(.fileReadUnknown) }
    let prefix = root.standardizedFileURL.path + "/"
    for case let url as URL in files {
      let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
      guard url.standardizedFileURL.path.hasPrefix(prefix) else {
        throw CocoaError(.fileReadInvalidFileName)
      }
      let relative = String(url.standardizedFileURL.path.dropFirst(prefix.count))
      if relative == "Packs/" + url.lastPathComponent, url.pathExtension == "mlogpack" {
        packURLs.append(url)
        continue
      }
      if recovering, url.lastPathComponent.hasPrefix(".mlog-"), url.pathExtension == "tmp",
        UUID(uuidString: String(url.deletingPathExtension().lastPathComponent.dropFirst(6))) != nil
      {
        try manager.removeItem(at: url)
        continue
      }
      let compressed = relative.hasSuffix(BatteryLogCodec.suffix)
      let original = compressed ? String(relative.dropLast(BatteryLogCodec.suffix.count)) : relative
      guard let path = BatteryLogPath(original) else { continue }
      let stamp = try ArchiveFileStamp(url)
      if compressed {
        var entry: ArchiveEntry
        if let cached = singles[original]?.first, cached.stamp == stamp,
          row(cached, url: url) != nil
        {
          entry = cached
        } else {
          entry = ArchiveEntry(
            path, bytes: try BatteryLogCodec.readSingle(url), storedAt: stamp.modified)
          entry.compressedSize = stamp.size
          entry.stamp = stamp
        }
        entries.append(entry)
        result[original] = row(entry, url: url)
      } else if result[original] == nil {
        result[original] = StoredBatteryLog(
          url: url, deviceID: deviceID, deviceName: deviceName, path: path, size: stamp.size,
          storedAt: stamp.modified, pending: false)
      }
    }
    if let scanError { throw scanError }

    for url in packURLs {
      let name = url.lastPathComponent
      let stamp = try ArchiveFileStamp(url)
      let cached = packs[name] ?? []
      var packed = cached
      let valid =
        !cached.isEmpty
        && cached.allSatisfy {
          $0.stamp == stamp && $0.packCount == cached.count && row($0, url: url) != nil
            && (!recovering || result[$0.relativePath] == nil)
        }
      if !valid {
        packed = []
        try BatteryLogCodec.readPack(url) { relative, bytes in
          guard let path = BatteryLogPath(relative), path.packName == name else {
            throw CocoaError(.fileReadCorruptFile)
          }
          let old = cached.first { $0.relativePath == relative }
          let date = old?.storedAt ?? result[relative]?.storedAt ?? stamp.modified
          let entry = ArchiveEntry(path, bytes: bytes, storedAt: date, pack: name)
          if let old, old.sha256 != entry.sha256 { throw CocoaError(.fileReadCorruptFile) }
          packed.append(entry)
        }
        ArchiveEntry.allocate(stamp, to: &packed)
      }
      entries += packed
      for entry in packed {
        if let loose = result[entry.relativePath] {
          let digest =
            try loose.sha256
            ?? RawBatteryField.sha256Hex(Data(contentsOf: loose.url, options: .mappedIfSafe))
          guard digest == entry.sha256 else { throw CocoaError(.fileReadCorruptFile) }
          duplicates.insert(entry.relativePath)
        }
        result[entry.relativePath] = row(entry, url: url)
      }
    }
    if recovering && !duplicates.isEmpty {
      // 旧ファイルが残った場合も、パックを読み戻して索引を確定してから回収する。
      entries.removeAll { $0.packFileName == nil && duplicates.contains($0.relativePath) }
      try save(entries)
      for relative in duplicates { try removeLoose(relative) }
    } else if entries != previous {
      try? save(entries)
    }
    return Array(result.values)
  }

  /// 同じパックの複数選択では一度の展開で全対象を処理する。
  static func visit(_ items: [StoredBatteryLog], body: (StoredBatteryLog, Data) throws -> Void)
    throws
  {
    let groups = Dictionary(grouping: items, by: \.url)
    for url in groups.keys.sorted(by: { $0.path < $1.path }) {
      try Task.checkCancellation()
      guard let group = groups[url], let item = group.first else { continue }
      if item.packFileName != nil {
        var selected = Dictionary(
          group.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        try BatteryLogCodec.readPack(url) { relative, bytes in
          guard let item = selected.removeValue(forKey: relative) else { return }
          try item.verify(bytes)
          try body(item, bytes)
        }
        guard selected.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
      } else {
        let bytes =
          try item.isCompressed
          ? BatteryLogCodec.readSingle(url, maximum: item.rawSize)
          : Data(contentsOf: url, options: .mappedIfSafe)
        try item.verify(bytes)
        try body(item, bytes)
      }
    }
  }

  static func read(_ row: StoredBatteryLog) throws -> Data {
    var result: Data?
    try visit([row]) { _, bytes in result = bytes }
    guard let result else { throw CocoaError(.fileReadNoSuchFile) }
    return result
  }

  /// 呼び出し側で保守処理を直列化する。圧縮と検証中は ACK のロックを保持しない。
  func rewrite(_ items: [StoredBatteryLog], packName: String, excluding removed: Set<String>) throws
  {
    let destination = root.appendingPathComponent("Packs/" + packName)
    let survivors = items.filter { !removed.contains($0.relativePath) }
    let temporary = try BatteryLogCodec.temporary(beside: destination)
    defer { try? manager.removeItem(at: temporary) }
    var entries: [ArchiveEntry] = []
    if !survivors.isEmpty {
      try BatteryLogCodec.writePack(to: temporary, count: survivors.count) { append in
        try Self.visit(survivors) { item, bytes in
          guard let path = BatteryLogPath(item.relativePath), path.packName == packName else {
            throw CocoaError(.fileReadCorruptFile)
          }
          try append(path.relative, bytes)
          entries.append(ArchiveEntry(path, bytes: bytes, storedAt: item.storedAt, pack: packName))
        }
      }
      var position = 0
      try BatteryLogCodec.readPack(temporary) { relative, bytes in
        guard position < entries.count, entries[position].relativePath == relative,
          entries[position].sha256 == RawBatteryField.sha256Hex(bytes)
        else { throw CocoaError(.fileReadCorruptFile) }
        position += 1
      }
      guard position == survivors.count else { throw CocoaError(.fileReadCorruptFile) }
      ArchiveEntry.allocate(try ArchiveFileStamp(temporary), to: &entries)
    }
    try BatteryLogStorage.storageLock.withLock {
      // 前回の置換直後に終了して残った単体が削除後に再出現しないようにする。
      for item in items where removed.contains(item.relativePath) {
        try removeLoose(item.relativePath)
      }
      if survivors.isEmpty {
        try manager.removeItem(at: destination)
      } else {
        try BatteryLogCodec.replace(destination, with: temporary)
      }
      let paths = Set(items.map(\.relativePath))
      var latest = index()
      latest.removeAll { $0.packFileName == packName || paths.contains($0.relativePath) }
      try save(latest + entries)
      for item in survivors { try removeLoose(item.relativePath) }
    }
  }

  func removeLoose(_ relative: String) throws {
    for suffix in ["", BatteryLogCodec.suffix] {
      let url = root.appendingPathComponent(relative + suffix)
      if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
    }
  }
}
