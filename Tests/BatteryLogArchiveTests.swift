import Foundation
import ZIPFoundation

enum BatteryLogArchiveTests {
  private static func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !value() { throw CollectorError.failed(message) }
  }

  static func run() throws {
    let manager = FileManager.default
    let defaults = UserDefaults.standard
    let keys = [
      "BatteryLogArchiveAfterDelivery", "BatteryLogArchiveCompressionEnabled",
      "BatteryLogArchiveLimitMB", "BatteryLogArchiveRetentionMonths",
    ]
    let previous = keys.map { defaults.object(forKey: $0) }
    defer {
      for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) }
    }
    for key in keys { defaults.removeObject(forKey: key) }
    typealias Storage = BatteryLogStorage
    try check(
      Storage.retainsAfterDelivery && Storage.compressionEnabled && Storage.limitMB == 0
        && Storage.retentionMonths == 0, "新規ユーザーの保管設定")
    let settings =
      try JSONSerialization.jsonObject(with: MacSupportSettings.capture()) as! [String: Any]
    let limits = settings["limits"] as! [String: Int]
    try check(
      (settings["toggles"] as? [String: Bool])?["batteryArchiveCompressionEnabled"] == true
        && limits["batteryArchiveLimitMB"] == 0 && limits["batteryArchiveRetentionMonths"] == 0,
      "無制限の設定スナップショット")
    defaults.set(false, forKey: keys[0])
    defaults.set(false, forKey: keys[1])
    defaults.set(723, forKey: keys[2])
    defaults.set(17, forKey: keys[3])
    try check(
      !Storage.retainsAfterDelivery && !Storage.compressionEnabled && Storage.limitMB == 723
        && Storage.retentionMonths == 17, "既存の明示設定を維持")
    for key in keys { defaults.removeObject(forKey: key) }

    let id = UUID()
    let device = PairedDevice(
      udid: "archive-test", name: "保管テスト", model: "iPhone18,3",
      physicalDeviceID: id, secret: Data(repeating: 12, count: 32))
    let queue = try Collector.directory(for: device)
    let root = Storage.archiveRoot.appendingPathComponent(id.uuidString)
    let index = root.appendingPathComponent("archive-index.json")
    defer {
      try? manager.removeItem(at: root)
      try? manager.removeItem(at: queue)
    }
    func put(_ path: String, _ data: Data, into folder: URL) throws -> URL {
      let url = folder.appendingPathComponent(path)
      try manager.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url)
      return url
    }
    let first = "Host/Analytics-2026-10-01-090000.ips.ca.synced"
    let second = "Host/Analytics-2026-10-02-090000.ips.ca.synced"
    let third = "Host/Analytics-2026-10-03-090000.ips.ca.synced"
    let watch = "Watch/ProxiedDevice-ab12/Analytics-2026-10-01-090000.ips.ca.synced"
    let base = first.replacingOccurrences(of: "/", with: "::")
    let bytes =
      Data(String(repeating: "{\"BatteryPackID\":1,\"充電\":80}\n", count: 6400).utf8)
      + Data([0, 255, 3])
    let other = Data(repeating: 113, count: 190000)
    let firstFile = try put(first, bytes, into: queue)
    try Storage.archiveAcknowledged(firstFile, device: device)
    let single = try require(Storage.list(for: device).first)
    try check(
      single.isCompressed && single.packFileName == nil && single.relativePath == first
        && single.size < bytes.count && single.rawSize == bytes.count
        && single.url.path.hasSuffix(first + ".mlog.lzma"), "単体 LZMA の保存")
    try check(
      try manager.attributesOfItem(atPath: single.url.path)[.posixPermissions] as? Int == 0o600,
      "単体ファイルの権限")
    try check(
      try (NSData(contentsOf: single.url)!.decompressed(using: .lzma) as Data) == bytes
        && Storage.readArchivedData(for: base, deviceID: id) == bytes, "単体の可逆性")
    let cache = try require(Storage.materializeArchivedFile(for: base, deviceID: id))
    try check(
      try Data(contentsOf: cache) == bytes && cache.path.contains("/SharedLogCache/"), "共有用の原本")
    try Data(repeating: 21, count: bytes.count).write(to: cache)
    try check(
      try Data(contentsOf: require(Storage.materializeArchivedFile(for: base, deviceID: id)))
        == bytes,
      "同サイズの壊れたキャッシュを再作成")
    try check(
      try Storage.requeueArchiveForDualCellRepairIfNeeded(for: device, version: "single") == 1
        && Data(contentsOf: firstFile) == bytes, "単体からのマルチセル修復")
    try Storage.archiveAcknowledged(firstFile, device: device)
    try check(
      try Storage.requeue([single], devices: [device]) == 1 && Data(contentsOf: firstFile) == bytes,
      "単体からの手動再送")
    try Storage.archiveAcknowledged(firstFile, device: device)
    Storage.compressionEnabled = false
    let legacy = try put(second, other, into: root)
    let oldDate = Date().addingTimeInterval(-120 * 86400)
    try manager.setAttributes([.modificationDate: oldDate], ofItemAtPath: legacy.path)
    let watchFile = try put(watch, bytes, into: queue)
    try Storage.archiveAcknowledged(watchFile, device: device)
    try Storage.compactArchives(devices: [device])
    try check(
      try Storage.readArchivedData(
        for: second.replacingOccurrences(of: "/", with: "::"), deviceID: id) == other
        && manager.fileExists(atPath: legacy.path)
        && manager.fileExists(atPath: root.appendingPathComponent(watch).path),
      "圧縮オフと従来形式の読み取り")
    let oldIndex = try Data(contentsOf: index)
    Storage.compressionEnabled = true
    try Storage.compactArchives(devices: [device])
    let pack = root.appendingPathComponent("Packs/Host_2026-10.mlogpack")
    let watchPack = root.appendingPathComponent("Packs/Watch_ProxiedDevice-ab12_2026-10.mlogpack")
    try check(
      !manager.fileExists(atPath: single.url.path) && !manager.fileExists(atPath: legacy.path)
        && manager.fileExists(atPath: watchPack.path), "種別・ソース別の移行")
    // 本体のパーサーを使わず、単一エントリの全バイトとリトルエンディアンの長さを検査する。
    let pathBytes = Data(watch.utf8)
    var expected =
      Data("MLOGPK01".utf8) + Data([1, 0, 0, 0, UInt8(pathBytes.count), 0]) + pathBytes
    for shift in [0, 8, 16, 24] { expected.append(UInt8(truncatingIfNeeded: bytes.count >> shift)) }
    expected.append(bytes)
    try check(
      try NSData(contentsOf: watchPack)!.decompressed(using: .lzma) as Data == expected,
      "MLOGPK01 の互換性")
    try check(try Storage.readRawData(for: single) == bytes, "移行前に選択した項目も展開可能")
    // パックの置換後、索引更新と旧ファイル削除の前に強制終了した状態を再現する。
    try oldIndex.write(to: index, options: .atomic)
    _ = try put(second, other, into: root)
    try manager.setAttributes([.modificationDate: oldDate], ofItemAtPath: legacy.path)
    let packed = Storage.list(for: device)
    try check(packed.count == 3 && packed.allSatisfy { $0.packFileName != nil }, "古い索引から重複なく復旧")
    let orphan = root.appendingPathComponent("Packs/.mlog-\(UUID().uuidString).tmp")
    try Data([0]).write(to: orphan)
    try manager.setAttributes([.modificationDate: oldDate], ofItemAtPath: cache.path)
    try Storage.compactArchives(devices: [device])
    try check(
      !manager.fileExists(atPath: legacy.path) && !manager.fileExists(atPath: orphan.path)
        && !manager.fileExists(atPath: cache.path), "中断した移行の旧ファイル、一時ファイル、古い共有キャッシュを回収")
    let restored =
      try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [[String: Any]]
    try check(
      restored.count == 3
        && restored.contains {
          $0["relativePath"] as? String == first
            && $0["sha256"] as? String == RawBatteryField.sha256Hex(bytes)
            && $0["packFileName"] as? String == pack.lastPathComponent
        }, "復旧した索引の相対パスと原本 SHA-256")
    let usage = Storage.archiveDiskUsage()
    let disk = try Data(contentsOf: pack).count + Data(contentsOf: watchPack).count
    try check(
      usage.count == 3 && usage.compressedBytes == disk
        && usage.rawBytes == bytes.count * 2 + other.count
        && usage.compressedBytes < usage.rawBytes, "実圧縮サイズと原本サイズ")
    try check(
      try Storage.requeue(packed, devices: [device]) == 3 && Data(contentsOf: firstFile) == bytes
        && Data(contentsOf: watchFile) == bytes, "パックからの手動再送")
    for file in try Collector.pending(for: device) {
      try Storage.archiveAcknowledged(file, device: device)
    }
    try check(
      try Storage.requeueArchiveForDualCellRepairIfNeeded(for: device) == 3
        && Data(contentsOf: firstFile) == bytes
        && Data(contentsOf: queue.appendingPathComponent(second)) == other,
      "パックからのマルチセル修復")
    for file in try Collector.pending(for: device) {
      try Storage.archiveAcknowledged(file, device: device)
    }
    try check(
      try Storage.requeueArchiveForRepairIfNeeded(for: device) == 3
        && Data(contentsOf: firstFile) == bytes && Data(contentsOf: watchFile) == bytes,
      "パックからの通常修復")
    let folder = Collector.root.appendingPathComponent("export-archive")
    let zipURL = folder.appendingPathComponent("logs.zip")
    try Storage.export(packed, to: folder)
    try Storage.exportZIP(packed + Storage.list(for: device), to: zipURL)
    let zip = try Archive(url: zipURL, accessMode: .read)
    try check(Array(zip).count == 3, "キューと保管庫の重複を除去")
    for (relative, raw) in [first: bytes, second: other, watch: bytes] {
      let path = id.uuidString + "/" + relative
      let entry = try require(zip[path])
      var extracted = Data()
      _ = try zip.extract(entry) { extracted.append($0) }
      try check(
        try Data(contentsOf: folder.appendingPathComponent(path)) == raw && extracted == raw,
        "フォルダと ZIP の原本が一致")
    }
    for file in try Collector.pending(for: device) {
      try Storage.archiveAcknowledged(file, device: device)
    }
    try Storage.prune(now: Date().addingTimeInterval(500 * 86400))
    try check(Storage.list(for: device).count == 3, "期間と容量の無制限")
    let thirdBytes = Data((0..<8192).map { UInt8(truncatingIfNeeded: $0 &* ($0 >> 4)) })
    try Storage.archiveAcknowledged(put(third, thirdBytes, into: queue), device: device)
    try Storage.compactArchives(devices: [device])
    let enlarged = try Data(contentsOf: pack).count
    let staleIndex = try Data(contentsOf: index)
    try Storage.delete(Storage.list(for: device).filter { $0.relativePath == third })
    try staleIndex.write(to: index, options: .atomic)
    try check(
      try Data(contentsOf: pack).count < enlarged && Storage.list(for: device).count == 3
        && Storage.readRawData(for: single) == bytes, "一日だけ削除して容量を削減し、旧索引でも復活させない")
    Storage.retentionMonths = 1
    try check(
      Storage.list(for: device).count == 2 && !manager.fileExists(atPath: legacy.path),
      "保管日時を引き継ぎ、期限切れの一件だけ剪定")
    Storage.retentionMonths = 0
    try Storage.delete(packed)
    try check(
      Storage.list(for: device).isEmpty && !manager.fileExists(atPath: pack.path)
        && !manager.fileExists(atPath: watchPack.path), "最終項目の削除時にパックを削除")

    // 圧縮しにくい原本で実ファイル長による容量制限を確認する。
    var random = Data(count: 600000)
    random.withUnsafeMutableBytes { buffer in arc4random_buf(buffer.baseAddress!, buffer.count) }
    let oldest = try put(first, random, into: root)
    try manager.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldest.path)
    _ = try put(second, Data(random.reversed()), into: root)
    try Storage.compactArchives(devices: [device])
    try Storage.prune()
    try check(Storage.archiveDiskUsage().compressedBytes > 1_000_000, "容量無制限")
    Storage.limitMB = 1
    try check(
      Storage.list(for: device).map(\.relativePath) == [second]
        && Storage.archiveDiskUsage().compressedBytes < 1_000_000, "実容量の超過分だけ古い順に剪定")
    print("PASS: 保管設定、LZMA、月別パック、復旧、修復再送、選択削除、剪定、原本と ZIP")
  }

  private static func require<T>(_ value: T?, line: UInt = #line) throws -> T {
    guard let value else { throw CollectorError.failed("保管テストの対象が見つかりません (行 \(line))") }
    return value
  }
}
