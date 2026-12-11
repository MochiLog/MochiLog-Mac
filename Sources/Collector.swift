import CryptoKit
import Foundation

struct ConnectedDevice: Codable, Identifiable, Hashable {
  let udid: String
  let name: String
  let model: String
  var id: String { udid }
}

struct PairedDevice: Codable, Identifiable {
  let udid: String
  let name: String
  let model: String
  let physicalDeviceID: UUID
  let secret: Data
  var confirmedAt: Date? = nil
  var manualAddress: String? = nil
  var automaticPauseUntil: Date? = nil
  var id: String { udid }

  private enum CodingKeys: String, CodingKey {
    case udid, name, model, physicalDeviceID, secret, confirmedAt, manualAddress,
      automaticPauseUntil
  }

  init(
    udid: String, name: String, model: String, physicalDeviceID: UUID,
    secret: Data, confirmedAt: Date? = nil, manualAddress: String? = nil,
    automaticPauseUntil: Date? = nil
  ) {
    self.udid = udid
    self.name = name
    self.model = model
    self.physicalDeviceID = physicalDeviceID
    self.secret = secret
    self.confirmedAt = confirmedAt
    self.manualAddress = manualAddress
    self.automaticPauseUntil = automaticPauseUntil
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    udid = try values.decode(String.self, forKey: .udid)
    name = try values.decode(String.self, forKey: .name)
    model = try values.decode(String.self, forKey: .model)
    physicalDeviceID = try values.decode(UUID.self, forKey: .physicalDeviceID)
    // Read the first beta's plaintext key only for the one-time Keychain migration.
    secret = try values.decodeIfPresent(Data.self, forKey: .secret) ?? Data()
    confirmedAt = try values.decodeIfPresent(Date.self, forKey: .confirmedAt)
    manualAddress = try values.decodeIfPresent(String.self, forKey: .manualAddress)
    automaticPauseUntil = try values.decodeIfPresent(Date.self, forKey: .automaticPauseUntil)
  }

  func encode(to encoder: Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(udid, forKey: .udid)
    try values.encode(name, forKey: .name)
    try values.encode(model, forKey: .model)
    try values.encode(physicalDeviceID, forKey: .physicalDeviceID)
    try values.encodeIfPresent(confirmedAt, forKey: .confirmedAt)
    try values.encodeIfPresent(manualAddress, forKey: .manualAddress)
    try values.encodeIfPresent(automaticPauseUntil, forKey: .automaticPauseUntil)
  }
}

struct CompanionState: Codable {
  var hostID: UUID = UUID()
  var devices: [PairedDevice] = []
  // Retain the old key only to authenticate an offline device's eventual
  // revocation request. Revoked devices are never collected or sent logs.
  var revokedDevices: [PairedDevice] = []

  private enum CodingKeys: String, CodingKey { case hostID, devices, revokedDevices }

  init(
    hostID: UUID = UUID(), devices: [PairedDevice] = [],
    revokedDevices: [PairedDevice] = []
  ) {
    self.hostID = hostID
    self.devices = devices
    self.revokedDevices = revokedDevices
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    hostID = try values.decode(UUID.self, forKey: .hostID)
    devices = try values.decodeIfPresent([PairedDevice].self, forKey: .devices) ?? []
    revokedDevices = try values.decodeIfPresent([PairedDevice].self, forKey: .revokedDevices) ?? []
  }
}

enum CollectorError: LocalizedError {
  case helperMissing, timeout, discoveryTimeout, signal(Int32, String), exitCode(Int32, String),
    failed(String)
  var errorDescription: String? {
    switch self {
    case .helperMissing: MacTransferL10n.text("mt_c_00")
    case .timeout: MacTransferL10n.text("mt_c_01")
    case .discoveryTimeout: MacTransferL10n.text("mt_discovery_timeout")
    case .signal(let code, let detail): MacTransferL10n.format("mt_c_02", code, detail)
    case .exitCode(let code, let detail): MacTransferL10n.format("mt_c_03", code, detail)
    case .failed(let message): message
    }
  }
}

struct CollectionReport {
  let saved: Int
  let skipped: Int
  let failed: Int
  let deferred: Int
  let lastError: String?
  let newestHostAnalyticsAt: Date?
  var retryHeld: Int = 0
  var listingFailures: Int = 0
  var acquisitionComplete: Bool {
    failed == 0 && retryHeld == 0 && deferred == 0 && listingFailures == 0
  }
}

enum LogKind: String {
  case host = "Host"
  case watch = "Watch"
}

struct RemoteLog {
  let path: String
  let source: String?  // ProxiedDevice directory on the paired iPhone.
  var name: String { URL(fileURLWithPath: path).lastPathComponent }
  var token: String {
    if let source { return "Watch::\(source)::\(name)" }
    return "Host::\(name)"
  }
}

struct UnclassifiedObservation: Codable {
  let fingerprint: String
  let confirmations: Int
  var lastConfirmedAt: Date? = nil
}

enum Collector {
  static let root: URL = {
    #if TRANSFER_TESTING
      if let path = ProcessInfo.processInfo.environment["MOCHILOG_TRANSFER_TEST_ROOT"] {
        let base = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
      }
    #endif
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("MochiLog Mac", isDirectory: true)
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
  }()

  static var stateURL: URL { root.appendingPathComponent("paired-devices.json") }

  static func loadState() -> CompanionState {
    guard let data = try? Data(contentsOf: stateURL),
      var state = try? JSONDecoder().decode(CompanionState.self, from: data)
    else { return CompanionState() }
    var needsMigration = false
    for index in (state.devices + state.revokedDevices).indices {
      let device = (state.devices + state.revokedDevices)[index]
      if device.secret.count == 32 {
        // Do not remove the old copy unless every key reaches the Keychain.
        guard (try? PairingKeyStore.save(device.secret, for: device.physicalDeviceID)) != nil
        else { return state }
        needsMigration = true
      } else if let secret = PairingKeyStore.load(for: device.physicalDeviceID) {
        let restored = PairedDevice(
          udid: device.udid, name: device.name,
          model: device.model, physicalDeviceID: device.physicalDeviceID,
          secret: secret, confirmedAt: device.confirmedAt,
          manualAddress: device.manualAddress,
          automaticPauseUntil: device.automaticPauseUntil)
        if index < state.devices.count {
          state.devices[index] = restored
        } else {
          state.revokedDevices[index - state.devices.count] = restored
        }
      }
    }
    // Keychain 鍵が欠損した解除済みレコードが後続の saveState を阻害しないよう起動時に除去する
    let droppedRevoked = state.revokedDevices.filter { $0.secret.count != 32 }
    if !droppedRevoked.isEmpty {
      state.revokedDevices.removeAll { $0.secret.count != 32 }
      SupportDiagnostics.record(
        "Pairing state cleanup: dropped \(droppedRevoked.count) revoked device(s) missing Keychain key"
      )
      needsMigration = true
    }
    if needsMigration { try? saveState(state) }
    return state
  }

  static func saveState(_ state: CompanionState) throws {
    var sanitized = state
    // 鍵が欠損した解除済み端末は通知不要なため自動除去する
    let droppedRevoked = sanitized.revokedDevices.filter { $0.secret.count != 32 }
    if !droppedRevoked.isEmpty {
      sanitized.revokedDevices.removeAll { $0.secret.count != 32 }
      SupportDiagnostics.record(
        "Pairing state save: dropped \(droppedRevoked.count) revoked device(s) missing Keychain key"
      )
    }
    for device in sanitized.devices + sanitized.revokedDevices {
      if device.secret.count != 32 {
        // 1台の Keychain 鍵欠損で他端末の保存・ペアリング・設定変更まで恒久ロックアウトしないようスキップして記録する
        SupportDiagnostics.record(
          "Pairing state save: skipped Keychain write for device missing 32-byte key; id=\(device.physicalDeviceID.uuidString)"
        )
        continue
      }
      try PairingKeyStore.save(device.secret, for: device.physicalDeviceID)
    }
    let data = try JSONEncoder().encode(sanitized)
    try data.write(to: stateURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
  }

  static func run(_ arguments: [String], timeout: TimeInterval = 120) throws -> String {
    #if TRANSFER_TESTING
      let testHelper = ProcessInfo.processInfo.environment["MOCHILOG_TEST_COLLECTOR"]
        .map { URL(fileURLWithPath: $0) }
    #else
      let testHelper: URL? = nil
    #endif
    guard
      let helper = testHelper
        ?? Bundle.main.url(
          forResource: "mochilog-collector",
          withExtension: nil, subdirectory: "Collector")
    else {
      throw CollectorError.helperMissing
    }
    let operation = arguments.prefix(2).filter { !$0.hasPrefix("--") }.joined(separator: " ")
    let traceID = UUID().uuidString
    let started = ProcessInfo.processInfo.systemUptime
    var successful = false
    SupportDiagnostics.record(
      "Collector job started; job=\(traceID), operation=\(operation), timeoutSeconds=\(Int(timeout))"
    )
    defer {
      SupportDiagnostics.record(
        "Collector job finished; job=\(traceID), operation=\(operation), elapsedMs=\(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)), success=\(successful)"
      )
    }
    let result: GuardedProcess.Result
    do {
      result = try GuardedProcess.run(
        helper, arguments: arguments,
        environment: [
          "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
          "TERM": "dumb", "NO_COLOR": "1",
        ], timeout: timeout)
    } catch GuardedProcess.Failure.timeout { throw CollectorError.timeout }
    let text = String(decoding: result.output, as: UTF8.self)
    let stderr = String(decoding: result.error, as: UTF8.self)
    let toolError = toolFailureLine(stdout: text, stderr: stderr)
    guard result.exitCode == 0 && toolError == nil else {
      let errorText = stderr.isEmpty ? text : stderr
      let log = root.appendingPathComponent("last-collector-error.log")
      try? errorText.write(to: log, atomically: true, encoding: .utf8)
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
      let meaningful = errorText.split(separator: "\n").last(where: {
        $0.contains("ERROR") || $0.contains("Error") || $0.contains("Traceback")
      })
      let detail = (toolError ?? meaningful.map(String.init)).map {
        stableDiagnostic(String($0.suffix(300)))
      }
      if let signal = result.signal {
        throw CollectorError.signal(signal, detail ?? "")
      }
      if result.exitCode == 0, let detail {
        throw CollectorError.failed(MacTransferL10n.format("mt_collector_reported_error", detail))
      }
      throw CollectorError.exitCode(result.exitCode, detail ?? "")
    }
    successful = true
    return text
  }

  static func browse(
    runCommand: ([String], TimeInterval) throws -> String = {
      try Collector.run($0, timeout: $1)
    }
  ) throws -> [ConnectedDevice] {
    var devices: [ConnectedDevice] = []
    var nativeError: Error?
    do {
      let text = try runCommand(["remote", "browse", "--native", "--timeout", "4"], 20)
      guard let data = text.data(using: .utf8),
        let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
      else { throw CollectorError.failed(MacTransferL10n.text("mt_c_04")) }
      devices = rows.compactMap { row in
        guard let udid = row["udid"] as? String, let model = row["model"] as? String,
          model.hasPrefix("iPhone") || model.hasPrefix("iPad")
        else { return nil }
        return ConnectedDevice(udid: udid, name: row["name"] as? String ?? model, model: model)
      }
    } catch { nativeError = error }

    // RemotePairing discovery can time out on one unavailable peer. Still try
    // the independent Wi-Fi lockdown discovery used by USB-trusted devices.
    if let text = try? runCommand(["usbmux", "list", "--network", "--simple"], 20),
      let data = text.data(using: .utf8),
      let udids = try? JSONDecoder().decode([String].self, from: data)
    {
      for udid in udids where !devices.contains(where: { $0.udid == udid }) {
        guard let info = try? runCommand(["lockdown", "info", "--mobdev2", "--udid", udid], 20),
          let data = info.data(using: .utf8),
          let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let model = values["ProductType"] as? String,
          model.hasPrefix("iPhone") || model.hasPrefix("iPad")
        else { continue }
        devices.append(
          ConnectedDevice(
            udid: udid,
            name: values["DeviceName"] as? String ?? model, model: model))
      }
    }
    if devices.isEmpty, let nativeError {
      if case CollectorError.timeout = nativeError { throw CollectorError.discoveryTimeout }
      throw nativeError
    }
    return devices
  }

  /// Request RemotePairing over an already trusted USB lockdown connection.
  /// This records the USB setup attempt; wireless access is checked separately
  /// after the cable is removed before the app pairing flow can continue.
  static func prepareUSBPairing() throws -> ConnectedDevice {
    let text = try run(["usbmux", "list", "--usb", "--simple"], timeout: 20)
    guard let data = text.data(using: .utf8),
      let udids = try JSONSerialization.jsonObject(with: data) as? [String]
    else { throw CollectorError.failed(MacTransferL10n.text("mt_c_04")) }
    guard udids.count == 1, let udid = udids.first else {
      throw CollectorError.failed(
        MacTransferL10n.text(
          udids.isEmpty ? "mt_usb_no_device" : "mt_usb_multiple_devices"))
    }
    if (try? run(["lockdown", "info", "--udid", udid], timeout: 20)) == nil {
      _ = try run(["lockdown", "pair", "--udid", udid], timeout: 90)
    }
    let info = try run(["lockdown", "info", "--udid", udid], timeout: 20)
    guard let infoData = info.data(using: .utf8),
      let values = try JSONSerialization.jsonObject(with: infoData) as? [String: Any],
      let model = values["ProductType"] as? String,
      let version = values["ProductVersion"] as? String,
      (Int(version.split(separator: ".").first ?? "0") ?? 0) >= 27,
      model.hasPrefix("iPhone") || model.hasPrefix("iPad")
    else {
      throw CollectorError.failed(MacTransferL10n.text("mt_usb_unsupported"))
    }
    _ = try run(["lockdown", "wifi-connections", "on", "--udid", udid], timeout: 20)
    let state = try run(["lockdown", "wifi-connections", "--udid", udid], timeout: 20)
    guard let stateData = state.data(using: .utf8),
      let settings = try JSONSerialization.jsonObject(with: stateData) as? [String: Any],
      settings["EnableWifiConnections"] as? Bool == true
    else {
      throw CollectorError.failed(MacTransferL10n.text("mt_usb_wifi_failed"))
    }
    // This creates a pymobiledevice3 RemotePairing record. The collector uses
    // Apple's native route, so USB command success alone must not unlock QR.
    _ = try run(["lockdown", "remotepairing", "--pair", "--udid", udid], timeout: 45)
    return ConnectedDevice(
      udid: udid, name: values["DeviceName"] as? String ?? model,
      model: model)
  }

  /// A live read of the diagnostics service, not just a cached pair record.
  /// A trusted USB setup can use Wi-Fi lockdown even when Apple's native
  /// RemotePairing route remains unauthenticated. Both paths are wireless.
  static func verifyOSPairing(udid: String) throws {
    _ = try remoteRootListing(udid: udid)
  }

  private static func usbmuxDeviceIDs(_ connection: String) throws -> [String] {
    let text = try run(["usbmux", "list", connection, "--simple"], timeout: 20)
    guard let data = text.data(using: .utf8),
      let udids = try JSONSerialization.jsonObject(with: data) as? [String]
    else { throw CollectorError.failed(MacTransferL10n.text("mt_c_04")) }
    return udids
  }

  static func isUSBConnected(udid: String) throws -> Bool {
    try usbmuxDeviceIDs("--usb").contains(udid)
  }

  static func remoteRootListing(
    udid: String,
    runCommand: ([String], TimeInterval) throws -> String = {
      try Collector.run($0, timeout: $1)
    }
  ) throws -> (String, [String]) {
    let native = ["--native", "--udid", udid]
    let network = ["--mobdev2", "--udid", udid]
    let root = ["/", "--depth", "1"]
    if let listing = try? runCommand(["crash", "ls"] + native + root, 45),
      !listing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      SupportDiagnostics.record(
        "Diagnostic route selected; device=\(udid), transport=native OS tunnel")
      return (listing, native)
    }
    let networkIDs = try? JSONDecoder().decode(
      [String].self,
      from: Data(try runCommand(["usbmux", "list", "--network", "--simple"], 20).utf8))
    if networkIDs?.contains(udid) == true,
      let listing = try? runCommand(["crash", "ls"] + network + root, 45),
      !listing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      SupportDiagnostics.record(
        "Diagnostic route selected; device=\(udid), transport=Wi-Fi lockdown")
      return (listing, network)
    }
    throw CollectorError.failed(MacTransferL10n.text("mt_empty_diagnostic_listing"))
  }

  static func directory(for device: PairedDevice) throws -> URL {
    let url = root.appendingPathComponent("Queue", isDirectory: true)
      .appendingPathComponent(device.physicalDeviceID.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  static func directory(for device: PairedDevice, kind: LogKind) throws -> URL {
    let url = try directory(for: device).appendingPathComponent(
      kind.rawValue,
      isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  static func directory(for device: PairedDevice, kind: LogKind, source: String?) throws -> URL {
    let base = try directory(for: device, kind: kind)
    guard let source else { return base }
    guard source.hasPrefix("ProxiedDevice-"),
      source.range(
        of: #"^ProxiedDevice-[a-fA-F0-9]+$"#,
        options: .regularExpression) != nil
    else { throw CollectorError.failed(MacTransferL10n.text("mt_c_05")) }
    let url = base.appendingPathComponent(source, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  static func queueFile(for token: String, device: PairedDevice) throws -> URL? {
    let parts = token.components(separatedBy: "::")
    let name: String
    let base: URL
    if parts.count == 1 {
      name = parts[0]
      base = try directory(for: device)  // early beta's flat queue
    } else if parts.count == 2, let kind = LogKind(rawValue: parts[0]) {
      name = parts[1]
      base = try directory(for: device, kind: kind)
    } else if parts.count == 3, let kind = LogKind(rawValue: parts[0]) {
      name = parts[2]
      base = try directory(for: device, kind: kind, source: parts[1])
    } else {
      return nil
    }
    guard name == URL(fileURLWithPath: name).lastPathComponent,
      name.hasPrefix("Analytics-"), name.hasSuffix(".ips.ca.synced")
    else { return nil }
    return base.appendingPathComponent(name)
  }

  static func queueToken(for file: URL, device: PairedDevice) throws -> String {
    let canonical = file.resolvingSymlinksInPath().standardizedFileURL
    let queue = try directory(for: device).resolvingSymlinksInPath().standardizedFileURL
    guard canonical.path.hasPrefix(queue.path + "/") else {
      throw CollectorError.failed(MacTransferL10n.text("mt_c_06"))
    }
    let parent = canonical.deletingLastPathComponent()
    if parent.path == queue.path {
      return file.lastPathComponent
    }
    if let kind = LogKind(rawValue: parent.lastPathComponent) {
      return "\(kind.rawValue)::\(file.lastPathComponent)"
    }
    let source = parent.lastPathComponent
    guard let kind = LogKind(rawValue: parent.deletingLastPathComponent().lastPathComponent),
      parent.path
        == (try directory(
          for: device, kind: kind,
          source: source)).resolvingSymlinksInPath().standardizedFileURL.path
    else {
      throw CollectorError.failed(MacTransferL10n.text("mt_c_06"))
    }
    return "\(kind.rawValue)::\(source)::\(file.lastPathComponent)"
  }

  static func pending(for device: PairedDevice) throws -> [URL] {
    let root = try directory(for: device)
    guard
      let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey])
    else { return [] }
    let files = enumerator.compactMap { $0 as? URL }
    let standardizedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
    let rootPath =
      standardizedRoot.hasSuffix("/")
      ? String(standardizedRoot.dropLast()) : standardizedRoot
    return files.filter { file in
      guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
        file.lastPathComponent.hasPrefix("Analytics-"),
        file.lastPathComponent.hasSuffix(".ips.ca.synced")
      else { return false }
      let path = file.resolvingSymlinksInPath().standardizedFileURL.path
      guard path.hasPrefix(rootPath + "/") else { return false }
      let relative = String(path.dropFirst(rootPath.count + 1))
      let parts = relative.split(separator: "/")
      return parts.count == 1
        || ((parts.count == 2 || parts.count == 3) && ["Host", "Watch"].contains(String(parts[0])))
    }
    .sorted { $0.path < $1.path }
  }

  static func delivered(for device: PairedDevice) -> Set<String> {
    let url = root.appendingPathComponent("delivered-\(device.physicalDeviceID.uuidString).json")
    guard let data = try? Data(contentsOf: url),
      let names = try? JSONDecoder().decode([String].self, from: data)
    else { return [] }
    return Set(names)
  }

  private static func recheckURL(for device: PairedDevice) -> URL {
    root.appendingPathComponent("recheck-\(device.physicalDeviceID.uuidString).json")
  }

  private static func rechecks(for device: PairedDevice) -> [String: Date] {
    guard let data = try? Data(contentsOf: recheckURL(for: device)),
      let values = try? JSONDecoder().decode([String: Date].self, from: data)
    else { return [:] }
    return values
  }

  private static func saveRechecks(_ values: [String: Date], for device: PairedDevice) throws {
    let url = recheckURL(for: device)
    try JSONEncoder().encode(values).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  private static func observationsURL(for device: PairedDevice) -> URL {
    root.appendingPathComponent("unclassified-\(device.physicalDeviceID.uuidString).json")
  }

  private static func observations(for device: PairedDevice) -> [String: UnclassifiedObservation] {
    guard let data = try? Data(contentsOf: observationsURL(for: device)),
      let values = try? JSONDecoder().decode([String: UnclassifiedObservation].self, from: data)
    else { return [:] }
    return values
  }

  private static func saveObservations(
    _ values: [String: UnclassifiedObservation],
    for device: PairedDevice
  ) throws {
    let url = observationsURL(for: device)
    try JSONEncoder().encode(values).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  // Confirm the same complete, small, marker-free payload across separate
  // confirmations at least 30 minutes apart before excluding a plausible daily report.
  // Empty pulls provide no evidence and must never advance the count.
  static func observeUnclassified(
    _ url: URL,
    previous: UnclassifiedObservation?, now: Date = Date()
  ) throws -> UnclassifiedObservation? {
    let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
    guard !bytes.isEmpty else { return nil }
    let fingerprint = RawBatteryField.sha256Hex(bytes)
    if let previous, previous.fingerprint == fingerprint {
      // Early retries may recover a report while it is being generated. They
      // must not turn three pulls in ten minutes into permanent exclusion.
      guard let confirmedAt = previous.lastConfirmedAt else {
        return UnclassifiedObservation(
          fingerprint: fingerprint,
          confirmations: previous.confirmations, lastConfirmedAt: now)
      }
      if now.timeIntervalSince(confirmedAt) < 30 * 60 { return previous }
      return UnclassifiedObservation(
        fingerprint: fingerprint,
        confirmations: min(3, previous.confirmations + 1), lastConfirmedAt: now)
    }
    return UnclassifiedObservation(
      fingerprint: fingerprint,
      confirmations: 1, lastConfirmedAt: now)
  }

  static func unclassifiedRetryAt(name: String, now: Date = Date()) -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
    formatter.dateFormat = "yyyy-MM-dd"
    let currentDay = name.hasPrefix("Analytics-" + formatter.string(from: now) + "-")
    return now.addingTimeInterval(currentDay ? 5 * 60 : 30 * 60)
  }

  // Permission errors hold only this source during the current collection.
  // Failed reads remain pending for the next outer-scheduler attempt.
  static func readPermissionDenied(_ message: String) -> Bool {
    message.range(
      of: #"FILE_OPEN failed with status:\s*10\b|\bPERM_DENIED\b"#,
      options: [.regularExpression, .caseInsensitive]) != nil
  }

  static func prioritizedCandidates(_ files: [RemoteLog], rechecked: Set<String> = [])
    -> [RemoteLog]
  {
    files.sorted {
      // Keep recent days first, but let an untried file in the same day probe
      // the source next time. A permanently unreadable first file cannot starve it.
      let day0 = $0.name.prefix(20), day1 = $1.name.prefix(20)
      if day0 != day1 { return day0 > day1 }
      if rechecked.contains($0.token) != rechecked.contains($1.token) {
        return !rechecked.contains($0.token)
      }
      if $0.name != $1.name { return $0.name > $1.name }
      return ($0.source ?? "") < ($1.source ?? "")
    }
  }

  // Probe an untried file (or the least recently attempted file) per source.
  // Keep the remaining files in daily priority order. One permanently denied
  // report must not hide every other day when no file-level cooldown is used.
  static func readProbeOrder(_ files: [RemoteLog], attempts: [String: Date]) -> [RemoteLog] {
    var sources: [String] = []
    for file in files where !sources.contains(file.source ?? "host") {
      sources.append(file.source ?? "host")
    }
    var probes: [RemoteLog] = []
    for source in sources {
      let candidates = files.filter { ($0.source ?? "host") == source }
      let probe =
        candidates.first { attempts[$0.token] == nil }
        ?? candidates.min {
          (attempts[$0.token] ?? .distantPast) < (attempts[$1.token] ?? .distantPast)
        }
      if let probe { probes.append(probe) }
    }
    let tokens = Set(probes.map(\.token))
    return probes + files.filter { !tokens.contains($0.token) }
  }

  static func recordCandidateListing(_ files: [RemoteLog], deviceName: String) {
    // File generation uses Japanese dates even when the PC uses another zone.
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
    formatter.dateFormat = "yyyy-MM-dd"
    let prefix = "Analytics-" + formatter.string(from: Date()) + "-"
    let current = files.filter { $0.name.hasPrefix(prefix) }
    SupportDiagnostics.record(
      "\(deviceName): current-day candidates observed; count=\(current.count)")
    for file in current {
      SupportDiagnostics.record(
        "\(deviceName): current-day candidate observed; file=\(file.name); source=\(file.source ?? "host"); location=\(file.path.contains("/Retired/") ? "retired" : "current")"
      )
    }
  }

  static func toolFailureLine(stdout: String, stderr: String) -> String? {
    let clean: (String) -> [String] = { value in
      value.replacingOccurrences(
        of: #"\x1B\[[0-9;]*m"#, with: "",
        options: .regularExpression
      ).components(separatedBy: "\n")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    return clean(stderr).last {
      $0.range(
        of: #"\b(?:ERROR|FATAL)\b"#,
        options: [.regularExpression, .caseInsensitive]) != nil
    }
      ?? clean(stdout).last {
        $0.range(
          of: #"^(?:ERROR|FATAL)\b"#,
          options: [.regularExpression, .caseInsensitive]) != nil
      }
  }

  static func stableDiagnostic(_ message: String) -> String {
    // Keep the actual reason, omit the CLI logger's timestamp, hostname and PID.
    message.replacingOccurrences(
      of:
        #"\b\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)? \S+ \S+\[\d+\] (?:ERROR|FATAL) "#,
      with: "", options: .regularExpression)
  }

  // A large Analytics file can be returned incompletely by the diagnostics
  // service while the device changes lock state. Do not permanently discard it.
  static func shouldRecheckUnclassified(_ url: URL) throws -> Bool {
    let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
    if bytes.count >= 1_000_000 { return true }
    let markers = [
      "last_value_CycleCount", "last_value_NominalChargeCapacity",
      "last_value_AppleRawMaxCapacity",
    ]
    return markers.contains { bytes.range(of: Data($0.utf8)) != nil }
  }

  // A short download can be a truncated daily report when the device changes
  // lock state mid-transfer. Keep likely battery reports eligible for retry.
  static func isLikelyDailyReport(_ remote: RemoteLog) -> Bool {
    guard
      remote.name.range(
        of: #"^Analytics-[0-9]{4}-[0-9]{2}-[0-9]{2}-09[0-1][0-9][0-9][0-9]"#,
        options: .regularExpression) != nil
    else { return false }
    return remote.source != nil
      || remote.name.range(
        of: #"\.[0-9]+\.ips\.ca\.synced$"#,
        options: .regularExpression) != nil
  }

  static func markDelivered(_ name: String, for device: PairedDevice) throws {
    let url = root.appendingPathComponent("delivered-\(device.physicalDeviceID.uuidString).json")
    var names = delivered(for: device)
    names.insert(name)
    try JSONEncoder().encode(names.sorted()).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  /// A cheap transport-side filter, not a battery parser. The phone remains
  /// the only place that interprets measurements and creates records.
  static func batteryLogKind(_ url: URL) throws -> LogKind? {
    let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
    var lines = 0
    for byte in bytes where byte == 10 {
      lines += 1
      if lines >= 100 { break }
    }
    guard lines >= 100 else { return nil }
    let required = [
      "last_value_CycleCount", "last_value_NominalChargeCapacity",
      "last_value_AppleRawMaxCapacity",
    ]
    guard required.allSatisfy({ bytes.range(of: Data($0.utf8)) != nil }),
      let firstLineEnd = bytes.firstIndex(of: 10),
      let header = try? JSONSerialization.jsonObject(with: bytes.prefix(upTo: firstLineEnd))
        as? [String: Any],
      let os = header["os_version"] as? String
    else { return nil }
    let lower = os.lowercased()
    if lower.contains("watch") { return .watch }
    if lower.contains("iphone") || lower.contains("ipad") || lower.contains("ios") {
      return .host
    }
    return nil
  }

  private static func directListing(
    device: PairedDevice, candidate: DiagnosticRoutes.Candidate,
    runCommand: ([String], TimeInterval) throws -> String
  ) throws -> (files: [RemoteLog], failures: Int) {
    SupportDiagnostics.record(
      "Diagnostic route requested; device=\(device.udid), transport=RemotePairing, address=\(candidate.address), addressSource=\(candidate.source)"
    )
    let text = try runCommand(
      [
        "direct-rsd", "scan", "--udid", device.udid,
        "--host", candidate.address, "--port", "49152",
      ], 120)
    guard let data = text.data(using: .utf8),
      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let files = object["files"] as? [[String: Any]]
    else {
      throw CollectorError.failed("Invalid direct diagnostic listing")
    }
    let failures: [[String: Any]]
    if let raw = object["listingFailures"] {
      guard let rows = raw as? [[String: Any]], rows.count <= 128 else {
        throw CollectorError.failed("Invalid diagnostic listing failures")
      }
      failures = rows
    } else {
      failures = []
    }  // Older packaged helpers omit the additive field.
    for failure in failures {
      SupportDiagnostics.record(
        "\(device.name): diagnostic directory listing incomplete; directory=\(String((failure["directory"] as? String ?? "unknown").prefix(256))); source=\(String((failure["source"] as? String ?? "host").prefix(128))); error=\(stableDiagnostic(String((failure["error"] as? String ?? "Unknown error").prefix(300)))); retry=next collection"
      )
    }
    DiagnosticRoutes.rememberVerified(candidate.address, for: device.physicalDeviceID)
    let logs = files.compactMap { item -> RemoteLog? in
      guard let path = item["path"] as? String else { return nil }
      return RemoteLog(path: path, source: item["source"] as? String)
    }
    return (logs, failures.count)
  }

  static func collect(
    _ device: PairedDevice,
    runCommand: ([String], TimeInterval) throws -> String = {
      try Collector.run($0, timeout: $1)
    }, progress: ((Int, Int) -> Void)? = nil
  ) throws -> CollectionReport {
    var remoteFiles: [RemoteLog] = []
    var listingFailures = 0
    var connection: [String] = []
    var directAddress = device.manualAddress
    if let address = device.manualAddress {
      let listing = try directListing(
        device: device,
        candidate: .init(address: address, source: "manual"), runCommand: runCommand)
      remoteFiles = listing.files; listingFailures = listing.failures
    } else {
      do {
        let (rootListing, chosenConnection) = try remoteRootListing(
          udid: device.udid,
          runCommand: runCommand)
        connection = chosenConnection
        let proxiedSources = rootListing.split(separator: "\n").map(String.init).filter {
          $0.range(
            of: #"^/ProxiedDevice-[a-fA-F0-9]+$"#,
            options: .regularExpression) != nil
        }
        func addDirectory(_ path: String, source: String?) -> String? {
          do {
            let listing = try runCommand(
              ["crash", "ls"] + connection + [path, "--depth", "1"], 90)
            remoteFiles += listing.split(separator: "\n").map {
              RemoteLog(path: String($0), source: source)
            }
            return listing
          } catch {
            listingFailures += 1
            SupportDiagnostics.record(
              "\(device.name): diagnostic directory listing incomplete; directory=\(path); source=\(source ?? "host"); error=\(stableDiagnostic(error.localizedDescription)); retry=next collection"
            )
            return nil
          }
        }
        remoteFiles = rootListing.split(separator: "\n").map {
          RemoteLog(path: String($0), source: nil)
        }
        if rootListing.split(separator: "\n").contains("/Retired") {
          _ = addDirectory("/Retired", source: nil)
        }
        for sourcePath in proxiedSources {
          let source = String(sourcePath.dropFirst())
          let current = addDirectory(sourcePath, source: source)
          let retired = sourcePath + "/Retired"
          if current == nil || current!.split(separator: "\n").contains(Substring(retired)) {
            _ = addDirectory(retired, source: source)
          }
        }
      } catch {
        var lastFailure = error
        for candidate in DiagnosticRoutes.candidates(for: device) {
          do {
            let listing = try directListing(
              device: device, candidate: candidate, runCommand: runCommand)
            remoteFiles = listing.files; listingFailures = listing.failures
            directAddress = candidate.address
            break
          } catch {
            lastFailure = error
            SupportDiagnostics.record(
              "Diagnostic route rejected; device=\(device.udid), addressSource=\(candidate.source); error=\(stableDiagnostic(error.localizedDescription))"
            )
          }
        }
        guard directAddress != nil else { throw lastFailure }
      }
    }
    remoteFiles = analyticsCandidates(remoteFiles)
    recordCandidateListing(remoteFiles, deviceName: device.name)
    let timestamp = DateFormatter()
    timestamp.locale = Locale(identifier: "en_US_POSIX")
    timestamp.timeZone = .current
    timestamp.dateFormat = "yyyy-MM-dd-HHmmss"
    let newestHostAnalyticsAt = remoteFiles.lazy.filter { $0.source == nil }
      .compactMap { timestamp.date(from: String($0.name.dropFirst(10).prefix(17))) }
      .max()
    let destination = try directory(for: device)
    let delivered = delivered(for: device)
    var rechecks = rechecks(for: device)
    var observations = observations(for: device)
    let now = Date()
    let newFiles = readProbeOrder(
      prioritizedCandidates(
        remoteFiles.filter { remote in
          let name = remote.name
          guard
            name.range(
              of: #"^Analytics-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}.*\.ips\.ca\.synced$"#,
              options: .regularExpression) != nil
          else { return false }
          if delivered.contains(remote.token) { return false }
          if let retryAt = rechecks[remote.token], retryAt > now { return false }
          if let source = remote.source, delivered.contains("Host::\(source)::\(name)") {
            return false
          }
          if remote.source == nil && delivered.contains(name) { return false }
          // 存在チェックではディレクトリを作成せずパスのみ構築する
          var hostBase = destination.appendingPathComponent(LogKind.host.rawValue, isDirectory: true)
          var watchBase = destination.appendingPathComponent(
            LogKind.watch.rawValue, isDirectory: true)
          if let source = remote.source {
            hostBase.appendPathComponent(source, isDirectory: true)
            watchBase.appendPathComponent(source, isDirectory: true)
          }
          let fm = FileManager.default
          return !fm.fileExists(atPath: hostBase.appendingPathComponent(name).path)
            && !fm.fileExists(atPath: watchBase.appendingPathComponent(name).path)
        }, rechecked: Set(rechecks.keys)), attempts: rechecks)
    var retryHeld = remoteFiles.filter { (rechecks[$0.token] ?? .distantPast) > now }.count
    SupportDiagnostics.record(
      "\(device.name): diagnostic listing ready; hostCandidates=\(remoteFiles.filter { $0.source == nil }.count); proxyCandidates=\(remoteFiles.filter { $0.source != nil }.count); downloadDue=\(newFiles.count); retryHeld=\(retryHeld)"
    )
    progress?(0, newFiles.count)
    var directStaging: URL?
    var batchFailures: [Int: String] = [:]
    var batchDownloads: [Int: URL] = [:]
    var blockedIndices: Set<Int> = []
    defer { if let directStaging { try? FileManager.default.removeItem(at: directStaging) } }
    if let address = directAddress, !newFiles.isEmpty {
      let staging = destination.appendingPathComponent(".direct-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
      directStaging = staging
      var part = 0
      func pull(_ indices: [Int]) throws {
        let directory = staging.appendingPathComponent("part-\(part)"); part += 1
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest = directory.appendingPathComponent("manifest.json")
        try JSONSerialization.data(withJSONObject: indices.map { ["path": newFiles[$0].path] })
          .write(to: manifest)
        for index in indices {
          SupportDiagnostics.record(
            "\(device.name): battery candidate download requested; file=\(newFiles[index].name); source=\(newFiles[index].source ?? "host")"
          )
        }
        let result = try runCommand(
          [
            "direct-rsd", "pull-batch", "--udid", device.udid,
            "--host", address, "--port", "49152", "--manifest", manifest.path,
            "--output", directory.path,
          ], TimeInterval(min(1800, max(180, indices.count * 180))))
        guard let data = result.data(using: .utf8),
          let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let results = object["results"] as? [[String: Any]]
        else {
          throw CollectorError.failed("Invalid diagnostic batch result")
        }
        for (local, index) in indices.enumerated() {
          let row = results.first { $0["index"] as? Int == local }
          if row?["ok"] as? Bool != true {
            batchFailures[index] = row?["error"] as? String ?? "Missing diagnostic download result"
          } else {
            batchDownloads[index] = directory.appendingPathComponent(String(local))
              .appendingPathComponent(newFiles[index].name)
          }
        }
      }
      // A listing can work while every file open in that source is denied.
      // Probe once per host/accessory before starting the rest of its batch.
      var sources: [String] = []
      for file in newFiles where !sources.contains(file.source ?? "host") {
        sources.append(file.source ?? "host")
      }
      for source in sources {
        let indices = newFiles.indices.filter { (newFiles[$0].source ?? "host") == source }
        guard let first = indices.first else { continue }
        do {
          try pull([first])
        } catch {
          // 1 ソース（例: Watch）の通信失敗で既に取得済みの他ソース（iPhone）を全破棄しない
          let message = error.localizedDescription
          for idx in indices { batchFailures[idx] = message }
          SupportDiagnostics.record(
            "\(device.name): direct batch probe failed; source=\(source); failed=\(indices.count); error=\(stableDiagnostic(message))"
          )
          continue
        }
        if let failure = batchFailures[first], readPermissionDenied(failure) {
          blockedIndices.formUnion(indices.dropFirst())
          SupportDiagnostics.record(
            "\(device.name): source download suspended; source=\(source); trigger=AFC permission denied; blocked=\(indices.count - 1); retry=next collection; other sources continue"
          )
        } else if indices.count > 1 {
          let rest = Array(indices.dropFirst())
          do {
            try pull(rest)
          } catch {
            let message = error.localizedDescription
            for idx in rest { batchFailures[idx] = message }
            SupportDiagnostics.record(
              "\(device.name): direct batch pull failed; source=\(source); failed=\(rest.count); error=\(stableDiagnostic(message))"
            )
          }
        }
      }
    }
    var saved = 0
    var skipped = 0
    var failed = 0
    var deferred = 0
    var lastError: String?
    var deniedSources: Set<String> = []
    var blocked = 0
    for (index, remote) in newFiles.enumerated() {
      let name = remote.name
      if blockedIndices.contains(index)
        || (directStaging == nil && deniedSources.contains(remote.source ?? "host"))
      {
        blocked += 1; progress?(index + 1, newFiles.count); continue
      }
      if directStaging == nil {
        SupportDiagnostics.record(
          "\(device.name): battery candidate download requested; file=\(name); source=\(remote.source ?? "host")"
        )
      }
      do {
        if let failure = batchFailures[index] { throw CollectorError.failed(failure) }
        let staging = destination.appendingPathComponent(".staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let downloaded = batchDownloads[index] ?? staging.appendingPathComponent(name)
        var pullError: Error?
        for attempt in 0..<(directStaging == nil ? 2 : 0) {
          do {
            _ = try runCommand(
              ["crash", "pull", staging.path, remote.path]
                + connection, 180)
            pullError = nil
            break
          } catch {
            pullError = error
            // An immediate second open cannot recover from PERM_DENIED.
            // Keep the file pending and use the normal persisted retry time.
            if readPermissionDenied(error.localizedDescription) { break }
            if attempt == 0 { try? FileManager.default.removeItem(at: downloaded) }
          }
        }
        if let pullError { throw pullError }
        guard FileManager.default.fileExists(atPath: downloaded.path) else {
          throw CollectorError.failed("\(name) の取得結果が見つかりません")
        }
        if let kind = try batteryLogKind(downloaded) {
          let local = try directory(for: device, kind: kind, source: remote.source)
            .appendingPathComponent(name)
          try FileManager.default.moveItem(at: downloaded, to: local)
          if rechecks.removeValue(forKey: remote.token) != nil {
            try saveRechecks(rechecks, for: device)
          }
          if observations.removeValue(forKey: remote.token) != nil {
            try saveObservations(observations, for: device)
          }
          saved += 1
          SupportDiagnostics.record(
            "\(device.name): battery report stored; file=\(name); kind=\(kind.rawValue); source=\(remote.source ?? "host")"
          )
        } else {
          let uncertain = try shouldRecheckUnclassified(downloaded)
          if uncertain || !remote.path.contains("/Retired/") || isLikelyDailyReport(remote) {
            let size = (try? downloaded.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let observation =
              uncertain
              ? nil
              : try observeUnclassified(
                downloaded,
                previous: observations[remote.token])
            if let observation, observation.confirmations >= 3 {
              try markDelivered(remote.token, for: device)
              rechecks.removeValue(forKey: remote.token)
              observations.removeValue(forKey: remote.token)
              try saveRechecks(rechecks, for: device)
              try saveObservations(observations, for: device)
              skipped += 1
              SupportDiagnostics.record(
                "\(device.name): excluded stable non-battery \(name); bytes=\(size); confirmations=3")
            } else {
              if let observation { observations[remote.token] = observation }
              try saveObservations(observations, for: device)
              let retryAt = unclassifiedRetryAt(name: name)
              rechecks[remote.token] = retryAt
              try saveRechecks(rechecks, for: device)
              deferred += 1
              SupportDiagnostics.record(
                "\(device.name): deferred unclassified \(name); bytes=\(size); confirmations=\(observation?.confirmations ?? 0); retry=\(SupportDiagnostics.localTime(retryAt))"
              )
            }
          } else {
            try markDelivered(remote.token, for: device)
            if rechecks.removeValue(forKey: remote.token) != nil {
              try saveRechecks(rechecks, for: device)
            }
            if observations.removeValue(forKey: remote.token) != nil {
              try saveObservations(observations, for: device)
            }
            skipped += 1
          }
        }
      } catch {
        failed += 1
        lastError = error.localizedDescription
        if readPermissionDenied(error.localizedDescription) {
          deniedSources.insert(remote.source ?? "host")
        }
        // The outer scheduler already limits automatic collection to five
        // minutes. A second failure cooldown can miss the next timer by seconds.
        // Persist the attempt for probe rotation, without delaying the next poll.
        rechecks[remote.token] = Date()
        try saveRechecks(rechecks, for: device)
        SupportDiagnostics.record(
          "\(device.name): battery candidate download failed; file=\(name); source=\(remote.source ?? "host"); retry=next collection; fileCooldown=false; error=\(stableDiagnostic(error.localizedDescription))"
        )
      }
      progress?(index + 1, newFiles.count)
    }
    if blocked > 0 {
      retryHeld += blocked
      SupportDiagnostics.record(
        "\(device.name): source read gate held \(blocked) unattempted file(s); trigger=AFC permission denied; files remain pending; retry=next collection"
      )
    }
    if listingFailures > 0 {
      lastError = [lastError, MacTransferL10n.text("mt_collection_listing_incomplete")]
        .compactMap { $0 }.joined(separator: " ")
    }
    return CollectionReport(
      saved: saved, skipped: skipped, failed: failed, deferred: deferred,
      lastError: lastError, newestHostAnalyticsAt: newestHostAnalyticsAt, retryHeld: retryHeld,
      listingFailures: listingFailures)
  }

  static func analyticsCandidates(_ files: [RemoteLog]) -> [RemoteLog] {
    var seen = Set<String>()
    return files.filter { remote in
      let base = remote.source.map { "/\($0)/" } ?? "/"
      let validLocation =
        remote.path.hasPrefix(base + "Retired/Analytics-")
        || remote.path.hasPrefix(base + "Analytics-")
      return validLocation && !remote.name.hasPrefix("Analytics-Census-")
        && !remote.name.localizedCaseInsensitiveContains("session")
        && remote.name.range(
          of: #"^Analytics-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}[A-Za-z0-9._-]*\.ips\.ca\.synced$"#,
          options: .regularExpression) != nil
        && seen.insert(remote.token).inserted
    }
  }
}
