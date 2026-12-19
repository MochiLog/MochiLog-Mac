import CryptoKit
import Foundation

/// 同意はメモリ内だけで保持し、再起動後は改めて確認する。
final class CloudLogSharing {
  private var grants: [UUID: (scope: String, at: Date)] = [:]
  private var lastDecision: [String: String] = [:]
  private var digests: [String: (size: Int64, modified: Date, digest: String, lastUsed: Date)] = [:]
  private static let maxDigestCacheEntries = 4_096
  static let lease: TimeInterval = 15 * 60
  func update(_ id: UUID, scope: String?, now: Date) {
    let was = self.scope(id, now: now)
    if was != (scope.flatMap { CloudSharedLogToken.validScope($0) ? $0 : nil }) {
      SupportDiagnostics.record(
        "Cloud sharing: consent changed device=\(id.uuidString), state=\(scope.flatMap { CloudSharedLogToken.validScope($0) ? $0 : nil } == nil ? "off/unavailable" : "confirmed"), leaseSeconds=\(Int(Self.lease))"
      )
    }
    if let scope, CloudSharedLogToken.validScope(scope) {
      grants[id] = (scope, now)
    } else {
      grants.removeValue(forKey: id)
    }
  }
  func scope(_ id: UUID, now: Date) -> String? {
    guard let grant = grants[id], now.timeIntervalSince(grant.at) >= 0,
      now.timeIntervalSince(grant.at) < Self.lease
    else { return nil }
    return grant.scope
  }
  func eligible(
    _ token: CloudSharedLogToken, recipient: UUID,
    devices: [PairedDevice], now: Date
  ) -> Bool {
    let reason: String
    if token.origin == recipient { return false }
    if !devices.contains(where: { $0.physicalDeviceID == token.origin }) {
      reason = "source no longer paired"
    } else if !devices.contains(where: { $0.physicalDeviceID == recipient }) {
      reason = "recipient no longer paired"
    } else if scope(recipient, now: now) == nil {
      reason = "recipient consent absent/expired"
    } else if scope(token.origin, now: now) == nil {
      reason = "source consent absent/expired"
    } else if scope(recipient, now: now) != token.scope
      || scope(token.origin, now: now) != token.scope
    {
      reason = "account scopes differ"
    } else {
      reason = "allowed: both sync settings and same account confirmed"
    }
    let key = "\(token.origin.uuidString)|\(recipient.uuidString)"
    if lastDecision[key] != reason {
      lastDecision[key] = reason
      SupportDiagnostics.record(
        "Cloud sharing: source=\(token.origin.uuidString), recipient=\(recipient.uuidString), pairedDevices=\(devices.count), decision=\(reason)"
      )
    }
    return reason.hasPrefix("allowed:")
  }
  func resolve(_ token: String, recipient: UUID, devices: [PairedDevice], now: Date) -> URL? {
    guard let parsed = CloudSharedLogToken.parse(token),
      eligible(parsed, recipient: recipient, devices: devices, now: now),
      let source = devices.first(where: { $0.physicalDeviceID == parsed.origin })
    else { return nil }
    if let queued = try? Collector.queueFile(for: parsed.base, device: source),
      FileManager.default.fileExists(atPath: queued.path)
    {
      return queued
    }
    // 旧バージョンのフラットキュー（Host::<name> -> queueRoot/<name>）にもフォールバックする
    if parsed.base.hasPrefix("Host::") {
      let name = String(parsed.base.dropFirst("Host::".count))
      if !name.isEmpty, !name.contains("/"), !name.contains(".."),
        name.hasPrefix("Analytics-"), name.hasSuffix(".ips.ca.synced"),
        let flat = try? Collector.directory(for: source).appendingPathComponent(name),
        FileManager.default.fileExists(atPath: flat.path)
      {
        return flat
      }
    }
    return BatteryLogStorage.materializeArchivedFile(for: parsed.base, deviceID: parsed.origin)
  }
  private func base(_ row: StoredBatteryLog) -> String {
    ([row.kind] + (row.source.map { [$0] } ?? []) + [row.name]).joined(separator: "::")
  }
  private static func receiptKey(_ token: String, digest: String) -> String {
    guard let parsed = CloudSharedLogToken.parse(token) else { return "invalid" }
    return "\(parsed.origin.uuidString)|\(parsed.base)|\(digest)"
  }
  private func ledgerURL(_ recipient: UUID) -> URL {
    Collector.root.appendingPathComponent("cloud-delivered-\(recipient.uuidString).json")
  }
  private func receipts(_ recipient: UUID) throws -> [String: Double] {
    let url = ledgerURL(recipient)
    if !FileManager.default.fileExists(atPath: url.path) { return [:] }
    return try JSONDecoder().decode([String: Double].self, from: Data(contentsOf: url))
  }
  private func digest(_ file: URL) throws -> String {
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    let size = (attributes[.size] as? NSNumber)?.int64Value ?? Int64.max
    let modified = attributes[.modificationDate] as? Date ?? .distantPast
    guard size <= 64 * 1024 * 1024 else {
      throw CollectorError.failed("Shared log exceeds size limit")
    }
    let now = Date()
    if let cached = digests[file.path], cached.size == size, cached.modified == modified {
      digests[file.path] = (size, modified, cached.digest, now)
      return cached.digest
    }
    let value = RawBatteryField.sha256Hex(try Data(contentsOf: file, options: .mappedIfSafe))
    if digests.count >= Self.maxDigestCacheEntries {
      // 全消去による毎回全件再ハッシュを防ぐため、まず失効パスを掃除し、なお超過分のみ古い順に間引く
      let fm = FileManager.default
      digests = digests.filter { fm.fileExists(atPath: $0.key) }
      if digests.count >= Self.maxDigestCacheEntries {
        let removeCount = max(1, digests.count - (Self.maxDigestCacheEntries * 3 / 4))
        for key in digests.sorted(by: { $0.value.lastUsed < $1.value.lastUsed })
          .prefix(removeCount)
          .map(\.key)
        {
          digests.removeValue(forKey: key)
        }
      }
    }
    digests[file.path] = (size, modified, value, now)
    return value
  }
  func acknowledge(_ token: String, file: URL, recipient: UUID) throws {
    // ACK ではキャッシュしたダイジェストを使わず、実際の原本を検証する。
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    guard ((attributes[.size] as? NSNumber)?.int64Value ?? Int64.max) <= 64 * 1024 * 1024 else {
      throw CollectorError.failed("Shared log exceeds size limit")
    }
    let digest = RawBatteryField.sha256Hex(try Data(contentsOf: file, options: .mappedIfSafe))
    var values = try receipts(recipient)
    values[Self.receiptKey(token, digest: digest)] = Date().timeIntervalSince1970
    if values.count > 10_000 {
      for entry in values.sorted(by: { $0.value < $1.value }).prefix(values.count - 10_000) {
        values.removeValue(forKey: entry.key)
      }
    }
    let url = ledgerURL(recipient)
    try JSONEncoder().encode(values).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    // 共有先の ACK では送信元のキューや日別の受領記録を消さない。
  }
  func next(recipient: UUID, devices: [PairedDevice], now: Date) -> (token: String, file: URL)? {
    guard let scope = scope(recipient, now: now) else { return nil }
    guard let receipts = try? receipts(recipient) else {
      SupportDiagnostics.record(
        "Cloud sharing: recipient=\(recipient.uuidString), blocked: receipt ledger unreadable")
      return nil
    }
    for row in BatteryLogStorage.list(devices: devices).sorted(by: { $0.url.path < $1.url.path }) {
      let token = CloudSharedLogToken(scope: scope, origin: row.deviceID, base: base(row))
      guard CloudSharedLogToken.validBase(token.base),
        eligible(token, recipient: recipient, devices: devices, now: now),
        row.rawSize <= 64 * 1024 * 1024
      else { continue }
      if let sha = row.sha256, receipts[Self.receiptKey(token.value, digest: sha)] != nil {
        continue
      }
      let candidate =
        row.isCompressed
        ? resolve(token.value, recipient: recipient, devices: devices, now: now) : row.url
      guard let file = candidate, let digest = try? digest(file),
        receipts[Self.receiptKey(token.value, digest: digest)] == nil
      else { continue }
      return (token.value, file)
    }
    return nil
  }
}
