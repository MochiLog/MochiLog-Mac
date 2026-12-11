import Foundation
import CryptoKit
import CoreFoundation

struct RawBatteryField: Codable, Equatable {
  let path: [String]
  let kind: String
  let value: String
  var group: String { path.count > 1 ? path[0] : "" }
  var label: String { (path.count > 1 ? Array(path.dropFirst()) : path).joined(separator: " › ") }
  enum Failure: Error { case invalid }
  private static let validKinds: Set<String> = [
    "null", "boolean", "number", "string", "data", "date", "dictionary", "array",
  ]
  private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

  static func sha256Hex(_ data: Data) -> String {
    let digest = SHA256.hash(data: data)
    var out: [UInt8] = []
    out.reserveCapacity(64)
    for byte in digest {
      out.append(hexDigits[Int(byte >> 4)])
      out.append(hexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
  }

  static func isHex64(_ value: String) -> Bool {
    let bytes = value.utf8
    guard bytes.count == 64 else { return false }
    for b in bytes {
      let isDigit = b >= 48 && b <= 57
      let isLowerHex = b >= 97 && b <= 102
      if !isDigit && !isLowerHex { return false }
    }
    return true
  }

  static func decode(_ text: String, revision: String) throws -> [RawBatteryField] {
    let data = Data(text.utf8)
    guard data.count <= 262144,
      isHex64(revision),
      sha256Hex(data) == revision
    else { throw Failure.invalid }
    let fields = try JSONDecoder().decode([RawBatteryField].self, from: data)
    guard !fields.isEmpty, fields.count <= 10000,
      fields.allSatisfy({
        !$0.path.isEmpty && $0.path.count <= 32 && $0.path.allSatisfy({ $0.count <= 512 })
          && validKinds.contains($0.kind)
          && $0.value.utf8.count <= 524288
      })
    else { throw Failure.invalid }
    return fields
  }
}

/// Conservative display allowlist. Unknown paths and invalid representations stay in details.
struct BatterySummaryRow: Identifiable {
  let key: String
  let value: String?
  var kind = "number"
  var unit = ""
  var id: String { key }
  func display(text: (String) -> String) -> String {
    guard let value else { return text("live_missing") }
    return kind == "boolean" ? text(value == "true" ? "live_true" : "live_false") : value + unit
  }
}

enum BatteryPresentation {
  // Wire compatibility preserves legacy core fields; display uses verified exact paths only.
  static let primaryKeys = ["CycleCount", "DesignCapacity"]
  static func primary(_ field: RawBatteryField) -> BatterySummaryRow? {
    guard field.path.count == 1, let key = field.path.first, primaryKeys.contains(key),
      field.kind == "number", let value = Int(field.value),
      (key == "CycleCount" ? 0...100000 : 1...200000).contains(value)
    else { return nil }
    return BatterySummaryRow(
      key: key, value: value.formatted(), unit: key == "CycleCount" ? "" : " mAh")
  }
  static let extraKeys = [
    "IsCharging", "FullyCharged", "ExternalConnected", "ExternalChargeCapable",
    "AppleRawExternalConnected", "BatteryInstalled", "AtCriticalLevel", "Voltage", "Amperage",
    "InstantAmperage", "Serial",
  ]
  static func extra(_ field: RawBatteryField) -> BatterySummaryRow? {
    guard field.path.count == 1, let key = field.path.first, extraKeys.contains(key) else {
      return nil
    }
    if ["Voltage", "Amperage", "InstantAmperage"].contains(key) {
      guard field.kind == "number", let value = Int64(field.value),
        (key == "Voltage" ? 0...100000 : -2000000...2000000).contains(value)
      else { return nil }
      return BatterySummaryRow(key: key, value: field.value, unit: key == "Voltage" ? " mV" : " mA")
    }
    if key == "Serial" {
      guard field.kind == "string", !field.value.isEmpty else { return nil }
      return BatterySummaryRow(key: key, value: field.value, kind: "string")
    }
    guard field.kind == "boolean", ["true", "false"].contains(field.value) else { return nil }
    return BatterySummaryRow(key: key, value: field.value, kind: "boolean")
  }
  static func summary(values: [String: Int], charging: Bool?, fields: [RawBatteryField])
    -> [BatterySummaryRow]
  {
    var rows = primaryKeys.map { key in
      if let field = fields.first(where: { $0.path == [key] }), let row = primary(field) {
        return row
      }
      // Old helpers attest a root CycleCount, but their capacity fields have no provenance.
      return BatterySummaryRow(
        key: key,
        value: fields.isEmpty && key == "CycleCount" ? values[key].map { $0.formatted() } : nil,
        unit: key == "CycleCount" ? "" : " mAh")
    }
    for key in extraKeys {
      if key == "IsCharging", let charging {
        rows.append(
          BatterySummaryRow(key: key, value: charging ? "true" : "false", kind: "boolean"))
      } else if let field = fields.first(where: { $0.path == [key] }), let row = extra(field) {
        rows.append(row)
      }
    }
    return rows
  }
  static func details(values: [String: Int], charging: Bool?, fields: [RawBatteryField])
    -> [RawBatteryField]
  {
    fields.filter { field in
      if let row = extra(field) {
        // A contradictory raw charging flag must remain inspectable.
        return row.key == "IsCharging" && charging != nil
          && row.value != (charging! ? "true" : "false")
      }
      return primary(field) == nil
    }
  }
}

/// セッション限定の診断キャッシュ（CompanionState やログストレージへは永続化しない）
struct LiveBatterySnapshot: Codable, Equatable {
  private static let isoLock = NSLock()
  private static let isoFormatter = ISO8601DateFormatter()

  static func parseISO8601(_ value: String) -> Date? {
    isoLock.lock()
    defer { isoLock.unlock() }
    return isoFormatter.date(from: value)
  }

  static func formatISO8601(_ date: Date) -> String {
    isoLock.lock()
    defer { isoLock.unlock() }
    return isoFormatter.string(from: date)
  }

  let version: Int
  let values: [String: Int]
  let revision: String
  let acquiredAt: String
  let charging: Bool?
  var detailsJSON: String? = nil {
    didSet {
      if oldValue != detailsJSON { refreshDecodedFields() }
    }
  }
  var detailsRevision: String? = nil {
    didSet {
      if oldValue != detailsRevision { refreshDecodedFields() }
    }
  }
  /// 毎描画での SHA-256 計算・JSON デコードを避けるための検証済みキャッシュ
  private var decodedFields: [RawBatteryField] = []
  var fields: [RawBatteryField] { decodedFields }
  let parsedAcquiredDate: Date?

  private enum CodingKeys: String, CodingKey {
    case version, values, revision, acquiredAt, charging, detailsJSON, detailsRevision
  }

  init(
    version: Int,
    values: [String: Int],
    revision: String,
    acquiredAt: String,
    charging: Bool?,
    detailsJSON: String? = nil,
    detailsRevision: String? = nil,
    predecodedFields: [RawBatteryField]? = nil
  ) {
    self.version = version
    self.values = values
    self.revision = revision
    self.acquiredAt = acquiredAt
    self.charging = charging
    self.detailsJSON = detailsJSON
    self.detailsRevision = detailsRevision
    self.parsedAcquiredDate = Self.parseISO8601(acquiredAt)
    if let predecodedFields {
      self.decodedFields = predecodedFields
    } else if let detailsJSON, let detailsRevision {
      self.decodedFields = (try? RawBatteryField.decode(detailsJSON, revision: detailsRevision)) ?? []
    } else {
      self.decodedFields = []
    }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let version = try container.decode(Int.self, forKey: .version)
    let values = try container.decode([String: Int].self, forKey: .values)
    let revision = try container.decode(String.self, forKey: .revision)
    let acquiredAt = try container.decode(String.self, forKey: .acquiredAt)
    let charging = try container.decodeIfPresent(Bool.self, forKey: .charging)
    let detailsJSON = try container.decodeIfPresent(String.self, forKey: .detailsJSON)
    let detailsRevision = try container.decodeIfPresent(String.self, forKey: .detailsRevision)
    self.init(
      version: version, values: values, revision: revision, acquiredAt: acquiredAt,
      charging: charging, detailsJSON: detailsJSON, detailsRevision: detailsRevision)
  }

  static func == (lhs: LiveBatterySnapshot, rhs: LiveBatterySnapshot) -> Bool {
    lhs.version == rhs.version && lhs.values == rhs.values && lhs.revision == rhs.revision
      && lhs.acquiredAt == rhs.acquiredAt && lhs.charging == rhs.charging
      && lhs.detailsJSON == rhs.detailsJSON && lhs.detailsRevision == rhs.detailsRevision
  }

  private mutating func refreshDecodedFields() {
    if let detailsJSON, let detailsRevision {
      decodedFields = (try? RawBatteryField.decode(detailsJSON, revision: detailsRevision)) ?? []
    } else {
      decodedFields = []
    }
  }

  static func decode(_ data: Data) throws -> LiveBatterySnapshot {
    if data.starts(with: Data("<?xml".utf8)) { return try fromRegistry(data) }
    guard data.count <= 1048576,
      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      object["version"] as? Int == 1,
      let raw = object["values"] as? [String: Any],
      let revision = object["revision"] as? String,
      RawBatteryField.isHex64(revision),
      let acquired = object["acquiredAt"] as? String,
      parseISO8601(acquired) != nil
    else {
      throw CollectorError.failed("battery_unavailable")
    }
    let limits = [
      "CycleCount": 0...100000, "DesignCapacity": 1...200000,
      "FullChargeCapacity": 1...200000, "NominalChargeCapacity": 1...200000,
      "AppleRawMaxCapacity": 1...200000, "CurrentCapacity": 0...100,
    ]
    var values: [String: Int] = [:]
    for (key, range) in limits {
      if let number = raw[key] as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID(),
        number.doubleValue.isFinite, number.doubleValue == Double(number.intValue),
        range.contains(number.intValue)
      {
        values[key] = number.intValue
      }
    }
    let details = object["detailsJSON"] as? String
    let detailsRevision = object["detailsRevision"] as? String
    let predecoded: [RawBatteryField]
    if let details, let detailsRevision {
      predecoded = try RawBatteryField.decode(details, revision: detailsRevision)
    } else if details != nil || detailsRevision != nil {
      throw CollectorError.failed("battery_unavailable")
    } else {
      predecoded = []
    }
    guard !values.filter({ $0.key != "CurrentCapacity" }).isEmpty || details != nil else {
      throw CollectorError.failed("battery_unavailable")
    }
    let charging = (raw["IsCharging"] as? NSNumber).flatMap {
      CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
    }
    return LiveBatterySnapshot(
      version: 1, values: values, revision: revision,
      acquiredAt: acquired, charging: charging, detailsJSON: details,
      detailsRevision: detailsRevision, predecodedFields: predecoded)
  }

  /// Native interpretation of the helper's lossless plist. Legacy JSON remains supported.
  static func fromRegistry(_ data: Data) throws -> LiveBatterySnapshot {
    guard data.count <= 1048576,
      let registry = try PropertyListSerialization.propertyList(
        from: data, options: [], format: nil) as? [String: Any],
      !registry.isEmpty
    else { throw RawBatteryField.Failure.invalid }
    var fields: [RawBatteryField] = []
    func visit(_ value: Any, path: [String]) throws {
      guard path.count <= 32, fields.count < 10000 else { throw RawBatteryField.Failure.invalid }
      if let dictionary = value as? [String: Any], !dictionary.isEmpty {
        for key in dictionary.keys.sorted() {
          guard key.count <= 512 else { throw RawBatteryField.Failure.invalid }
          try visit(dictionary[key]!, path: path + [key])
        }
        return
      }
      if let array = value as? [Any], !array.isEmpty {
        for (index, entry) in array.enumerated() { try visit(entry, path: path + ["[\(index)]"]) }
        return
      }
      let kind: String
      let text: String
      switch value {
      case let number as NSNumber:
        let boolean = CFGetTypeID(number) == CFBooleanGetTypeID()
        kind = boolean ? "boolean" : "number"
        text = boolean ? (number.boolValue ? "true" : "false") : number.stringValue
      case let string as String: kind = "string"; text = string
      case let blob as Data: kind = "data"; text = blob.base64EncodedString()
      case let date as Date: kind = "date"; text = Self.formatISO8601(date)
      case is [String: Any]: kind = "dictionary"; text = "{}"
      case is [Any]: kind = "array"; text = "[]"
      default: throw RawBatteryField.Failure.invalid
      }
      guard text.count <= 131072 else { throw RawBatteryField.Failure.invalid }
      fields.append(RawBatteryField(path: path, kind: kind, value: text))
    }
    try visit(registry, path: [])
    let battery = registry["BatteryData"] as? [String: Any] ?? [:]
    let limits = [
      "CycleCount": 0...100000, "DesignCapacity": 1...200000,
      "FullChargeCapacity": 1...200000, "NominalChargeCapacity": 1...200000,
      "AppleRawMaxCapacity": 1...200000, "CurrentCapacity": 0...100,
    ]
    var values: [String: Int] = [:]
    for (key, range) in limits {
      let raw =
        ["CycleCount", "CurrentCapacity"].contains(key)
        ? registry[key] : (battery[key] ?? registry[key])
      if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        number.doubleValue.isFinite, number.doubleValue == Double(number.intValue),
        range.contains(number.intValue)
      {
        values[key] = number.intValue
      }
    }
    let charging = (registry["IsCharging"] as? NSNumber).flatMap {
      CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
    }
    var core: [String: Any] = values
    if let charging { core["IsCharging"] = charging }
    let coreData = try JSONSerialization.data(
      withJSONObject: core, options: [.sortedKeys, .withoutEscapingSlashes])
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let details = try encoder.encode(fields)
    guard details.count <= 262144 else { throw RawBatteryField.Failure.invalid }
    return LiveBatterySnapshot(
      version: 1, values: values, revision: RawBatteryField.sha256Hex(coreData),
      acquiredAt: Self.formatISO8601(Date()), charging: charging,
      detailsJSON: String(decoding: details, as: UTF8.self),
      detailsRevision: RawBatteryField.sha256Hex(details),
      predecodedFields: fields)
  }
}

final class LiveBatteryCache: @unchecked Sendable {
  private let lock = NSLock()
  private var snapshots: [UUID: LiveBatterySnapshot] = [:]
  private var failures: Set<UUID> = []
  func set(_ snapshot: LiveBatterySnapshot?, for id: UUID) {
    lock.lock(); defer { lock.unlock() }
    if let snapshot { snapshots[id] = snapshot; failures.remove(id) } else { failures.insert(id) }
  }
  func remove(_ id: UUID) {
    lock.lock(); defer { lock.unlock() }
    snapshots.removeValue(forKey: id); failures.remove(id)
  }
  func responseObject(
    for id: UUID, revision: String?, includesDetails: Bool = false, detailsRevision: String? = nil
  ) -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    var object: [String: Any] = [
      "type": "live-battery", "version": 1,
      "state": failures.contains(id) ? "unavailable" : "waiting",
    ]
    if let snapshot = snapshots[id] {
      object["state"] = failures.contains(id) ? "stale" : "current"
      object["acquiredAt"] = snapshot.acquiredAt
      object["revision"] = snapshot.revision
      if includesDetails, let detailText = snapshot.detailsJSON,
        let detailDigest = snapshot.detailsRevision
      {
        object["detailsVersion"] = 1
        object["detailsRevision"] = detailDigest
        if detailsRevision != detailDigest { object["detailsJSON"] = detailText }
      }
      if revision != snapshot.revision {
        object["values"] = snapshot.values
        if let charging = snapshot.charging { object["charging"] = charging }
      }
    }
    return object
  }

  func response(
    for id: UUID, revision: String?, includesDetails: Bool = false, detailsRevision: String? = nil
  ) -> Data? {
    try? JSONSerialization.data(
      withJSONObject: responseObject(
        for: id, revision: revision, includesDetails: includesDetails,
        detailsRevision: detailsRevision))
  }
}

extension Collector {
  /// Private pipes only: current values never touch run()'s output/error files.
  static func currentBattery(_ device: PairedDevice, peerAddress: String? = nil) throws
    -> LiveBatterySnapshot
  {
    guard
      let tool = Bundle.main.url(
        forResource: "mochilog-collector", withExtension: nil,
        subdirectory: "Collector")
    else { throw CollectorError.helperMissing }
    // 手動指定IPを最優先し、次に直近の認証済み Tailscale peerAddress（外出先対応）、
    // 最後にキャッシュ済み診断ルート候補をフォールバックとして渡す
    let arguments =
      ["battery-snapshot", "--udid", device.udid]
      + (device.manualAddress.map { ["--host", $0] }
        ?? (peerAddress ?? DiagnosticRoutes.candidates(for: device).first?.address)
        .map { ["--fallback-host", $0] } ?? [])
    let result: GuardedProcess.Result
    do {
      result = try GuardedProcess.run(
        tool, arguments: arguments,
        environment: [
          "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "NO_COLOR": "1",
        ],
        timeout: 45, outputLimit: 1_048_576, errorLimit: 65_536)
    } catch GuardedProcess.Failure.timeout { throw CollectorError.timeout }
    // Values stay in private bounded memory; neither stdout nor stderr is logged.
    guard result.exitCode == 0 else { throw CollectorError.failed("battery_unavailable") }
    return try LiveBatterySnapshot.decode(result.output)
  }
}
