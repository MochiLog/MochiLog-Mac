import CryptoKit
import Foundation
import Network
import ZIPFoundation

private enum TestFailure: Error {
  case failed(String)
}

private func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
  if try !condition() { throw TestFailure.failed(message) }
}

private func crashPath(_ args: [String]) throws -> String {
  try check(!args.contains("--remote-file"), "Obsolete crash CLI option was used")
  if args[1] == "ls", let depth = args.firstIndex(of: "--depth"), depth > 2 {
    return args[depth - 1]
  }
  try check(args[1] == "pull" && args.count > 3, "Missing positional crash path")
  return args[3]
}

private func discover(_ name: String) throws -> NWEndpoint {
  let browser = NWBrowser(for: .bonjour(type: "_mochilog._tcp", domain: nil), using: .tcp)
  let queue = DispatchQueue(label: "mochilog.transfer.test.browser")
  let ready = DispatchSemaphore(value: 0)
  var endpoint: NWEndpoint?
  browser.browseResultsChangedHandler = { results, _ in
    for result in results {
      if case .service(let candidate, _, _, _) = result.endpoint, candidate == name {
        endpoint = result.endpoint
        ready.signal()
        break
      }
    }
  }
  browser.start(queue: queue)
  defer { browser.cancel() }
  guard ready.wait(timeout: .now() + 10) == .success, let endpoint else {
    throw TestFailure.failed("Bonjour service was not discovered")
  }
  return endpoint
}

private func request(
  _ endpoint: NWEndpoint, hostID: UUID, device: PairedDevice,
  nonce: UUID = UUID(), ack: String = "", validMAC: Bool = true,
  diagnostics: Data? = nil, presence: String? = nil, version2: Bool = true,
  expectNoResponse: Bool = false, delayedChunks: Bool = false,
  halfClose: Bool = false,
  overridePayload: [String: String]? = nil, offerEnabled: Bool = false,
  offer: (token: String, digest: String, decision: String)? = nil,
  sealed: Bool = false, issuedAt: Int64? = nil, extra: [String: String] = [:],
  prepare: ((Data) -> Data?)? = nil
) throws -> Data {
  let message =
    presence == "background"
    ? "v2|background|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(nonce.uuidString)"
    : "\(version2 ? "v2|" : "")\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(nonce.uuidString)|\(ack)"
  let mac = HMAC<SHA256>.authenticationCode(
    for: Data(message.utf8),
    using: SymmetricKey(data: device.secret)
  )
  .map { String(format: "%02x", $0) }.joined()
  var payload: [String: String] = [
    "hostID": hostID.uuidString,
    "physicalDeviceID": device.physicalDeviceID.uuidString,
    "nonce": nonce.uuidString,
    "ack": ack,
    "mac": validMAC ? mac : String(repeating: "0", count: 64),
  ]
  if version2 { payload["version"] = "2" }
  if offerEnabled {
    func signed(_ text: String) -> String {
      HMAC<SHA256>.authenticationCode(
        for: Data(text.utf8),
        using: SymmetricKey(data: device.secret)
      )
      .map { String(format: "%02x", $0) }.joined()
    }
    payload["offerVersion"] = "1"
    payload["offerMAC"] = signed(
      "file-offer|v1|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(nonce.uuidString)"
    )
    if let offer {
      payload["offerToken"] = offer.token
      payload["offerDigest"] = offer.digest
      payload["offerDecision"] = offer.decision
      payload["offerDecisionMAC"] = signed(
        "file-decision|v1|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(nonce.uuidString)|\(offer.token)|\(offer.digest)|\(offer.decision)"
      )
    }
  }
  if let presence {
    payload["presence"] = presence
    payload["presenceMAC"] = HMAC<SHA256>.authenticationCode(
      for: Data("presence|\(nonce.uuidString)|\(presence)".utf8),
      using: SymmetricKey(data: device.secret)
    )
    .map { String(format: "%02x", $0) }.joined()
  }
  if let diagnostics {
    if version2 {
      let context = Data(
        "v2|diagnostics|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(nonce.uuidString)"
          .utf8)
      payload["clientDiagnosticsBox"] = try AES.GCM.seal(
        diagnostics,
        using: SymmetricKey(data: device.secret), authenticating: context
      )
      .combined!.base64EncodedString()
    } else {
      payload["clientDiagnostics"] = diagnostics.base64EncodedString()
      payload["clientDiagnosticsMAC"] = HMAC<SHA256>.authenticationCode(
        for: Data("diagnostics|\(nonce.uuidString)|".utf8) + diagnostics,
        using: SymmetricKey(data: device.secret)
      )
      .map { String(format: "%02x", $0) }.joined()
    }
  }
  for (key, value) in extra { payload[key] = value }
  var wirePayload: [String: Any] = overridePayload ?? payload
  if sealed {
    let timestamp = issuedAt ?? Int64(Date().timeIntervalSince1970)
    let context = Data(
      "v3|request|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(nonce.uuidString)|\(timestamp)"
        .utf8)
    let plain = try JSONSerialization.data(withJSONObject: wirePayload)
    let box = try AES.GCM.seal(
      plain, using: SymmetricKey(data: device.secret),
      authenticating: context
    ).combined!
    wirePayload = [
      "version": "3", "hostID": hostID.uuidString,
      "physicalDeviceID": device.physicalDeviceID.uuidString,
      "nonce": nonce.uuidString, "issuedAt": timestamp,
      "box": box.base64EncodedString(),
    ]
  }
  let payloadData = try JSONSerialization.data(withJSONObject: wirePayload)
  if let prepare { return prepare(payloadData) ?? Data() }
  let data = payloadData + Data([10])
  let connection = NWConnection(to: endpoint, using: .tcp)
  let queue = DispatchQueue(label: "mochilog.transfer.test.connection")
  let finished = DispatchSemaphore(value: 0)
  var received = Data()
  var connectionError: Error?
  func receive() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
      chunk, _, complete, error in
      if let chunk { received.append(chunk) }
      if let error { connectionError = error }
      if complete || error != nil {
        finished.signal()
      } else {
        receive()
      }
    }
  }
  connection.stateUpdateHandler = { state in
    switch state {
    case .ready:
      if delayedChunks {
        queue.asyncAfter(deadline: .now() + 0.25) {
          connection.send(
            content: Data(data.prefix(100)),
            completion: .contentProcessed { error in
              if let error {
                connectionError = error
                finished.signal()
                return
              }
              queue.asyncAfter(deadline: .now() + 0.25) {
                connection.send(
                  content: Data(data.dropFirst(100)),
                  completion: .contentProcessed { error in
                    if let error {
                      connectionError = error
                      finished.signal()
                    } else {
                      receive()
                    }
                  })
              }
            })
        }
      } else {
        connection.send(
          content: data,
          contentContext: halfClose ? .finalMessage : .defaultMessage,
          completion: .contentProcessed { error in
            if let error {
              connectionError = error
              finished.signal()
            } else {
              receive()
            }
          })
      }
    case .failed(let error):
      connectionError = error
      finished.signal()
    default: break
    }
  }
  connection.start(queue: queue)
  defer { connection.cancel() }
  guard finished.wait(timeout: .now() + (expectNoResponse ? 3 : 10)) == .success else {
    if expectNoResponse { return Data() }
    throw TestFailure.failed(
      "Transfer request timed out (state: \(connection.state), receivedBytes: \(received.count))")
  }
  if let connectionError, validMAC { throw connectionError }
  return received
}

private func opened(
  _ response: Data, secret: Data,
  context: (UUID, UUID, UUID)? = nil
) throws -> (String, Data) {
  try check(response.count >= 4, "Missing response length")
  let length = response.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
  try check(Int(length) == response.count - 4, "Incorrect response length")
  let box = try AES.GCM.SealedBox(combined: response.dropFirst(4))
  let plain: Data
  if let (hostID, deviceID, nonce) = context {
    plain = try AES.GCM.open(
      box, using: SymmetricKey(data: secret),
      authenticating: Data(
        "v2|response|\(hostID.uuidString)|\(deviceID.uuidString)|\(nonce.uuidString)".utf8))
  } else {
    plain = try AES.GCM.open(box, using: SymmetricKey(data: secret))
  }
  try check(plain.count >= 2, "Missing filename length")
  let nameLength = Int(plain[0]) * 256 + Int(plain[1])
  try check(plain.count >= nameLength + 2, "Incomplete filename")
  let name = String(decoding: plain[2..<(nameLength + 2)], as: UTF8.self)
  return (name, Data(plain.dropFirst(nameLength + 2)))
}

@main
struct TransferProtocolTests {
  static func main() throws {
    if NativeDiagnosticTests.fixture() { return }
    try NativeDiagnosticTests.run()
    try BatteryLogArchiveTests.run()
    let oldCollection = try JSONDecoder().decode(
      NativeDiagnostics.Collection.self,
      from: Data(
        #"{"result":"completed","saved":1,"excluded":0,"deferred":0,"failed":0,"retryHeld":0,"acquisitionComplete":true}"#
          .utf8))
    try check(
      oldCollection.listingFailures == nil && oldCollection.acquisitionComplete,
      "An older native collection snapshot no longer loads")
    try check(
      LocalDiagnosticsPairing.identifier(hostname: "MixedCase-Mac.local")
        == "A4374A9C-4036-30DE-AD77-D8C2176D6D2F",
      "Existing Python UUIDv3 pairing identity must preserve hostname case")
    try check(
      LocalDiagnosticsPairing.identifier(hostname: "MixedCase-Mac.local")
        != LocalDiagnosticsPairing.identifier(hostname: "mixedcase-mac.local"),
      "Hostname normalization must not silently replace a trusted host identity")
    print("Checking device discovery fallback after native timeout")
    let fallback = try Collector.browse { args, _ in
      if args.first == "remote" { throw CollectorError.timeout }
      if args.first == "usbmux" { return #"["offline", "ipad"]"# }
      if args.last == "offline" { throw CollectorError.timeout }
      return #"{"ProductType":"iPad16,6","DeviceName":"Test iPad"}"#
    }
    try check(
      fallback.count == 1 && fallback[0].udid == "ipad",
      "A native timeout or offline peer must not hide a reachable Wi-Fi device")
    let merged = try Collector.browse { args, _ in
      if args.first == "remote" { return #"[{"udid":"ipad","model":"iPad16,6"}]"# }
      if args.first == "usbmux" { return #"["ipad"]"# }
      throw TestFailure.failed("Already discovered device was probed again")
    }
    try check(merged.count == 1, "Discovery paths must not duplicate a device")
    do {
      _ = try Collector.browse { _, _ in throw CollectorError.timeout }
      throw TestFailure.failed("Complete discovery failure was hidden")
    } catch CollectorError.discoveryTimeout {}
    print("Checking the native diagnostic route takes priority over incomplete Wi-Fi listings")
    let rootListing = try Collector.remoteRootListing(udid: "ipad") { args, _ in
      if args.first == "usbmux" { return #"["ipad"]"# }
      if args.contains("--mobdev2") { return "/Retired\n" }
      if args.contains("--native") { return "/Retired\n/DiagnosticLogs\n" }
      throw TestFailure.failed("Unexpected diagnostic command")
    }
    try check(
      rootListing.1.contains("--native") && rootListing.0.contains("/Retired"),
      "An incomplete Wi-Fi lockdown result hid a working native diagnostic route")
    let wifiFallback = try Collector.remoteRootListing(udid: "ipad") { args, _ in
      if args.contains("--native") { throw CollectorError.timeout }
      if args.first == "usbmux" { return #"["ipad"]"# }
      if args.contains("--mobdev2") { return "/Retired\n" }
      throw TestFailure.failed("Unexpected diagnostic command")
    }
    try check(
      wifiFallback.1.contains("--mobdev2"),
      "A native timeout hid the available Wi-Fi diagnostic route")
    let currentLog = "Analytics-2026-10-01-090003.000.ips.ca.synced"
    let watchSource = "ProxiedDevice-abcdef1234"
    let candidates = Collector.analyticsCandidates([
      RemoteLog(path: "/Retired/\(currentLog)", source: nil),
      RemoteLog(path: "/\(currentLog)", source: nil),
      RemoteLog(
        path: "/\(watchSource)/Analytics-2026-10-01-090017.ips.ca.synced",
        source: watchSource),
      RemoteLog(path: "/Analytics-2026-10-01-023246.session.ips.ca.synced", source: nil),
    ])
    try check(
      candidates.count == 2 && candidates[0].path.hasPrefix("/Retired/")
        && candidates[1].source == watchSource,
      "Current diagnostics were hidden or a moved report was counted twice")
    try check(
      Collector.isLikelyDailyReport(candidates[0]) && Collector.isLikelyDailyReport(candidates[1])
        && !Collector.isLikelyDailyReport(
          RemoteLog(
            path: "/Retired/Analytics-2026-10-01-090005.ips.ca.synced", source: nil)),
      "A truncated daily battery report could be permanently excluded")
    do {
      _ = try Collector.remoteRootListing(udid: "ipad") { args, _ in
        args.first == "usbmux" ? #"["ipad"]"# : ""
      }
      throw TestFailure.failed("Empty diagnostic results were reported as a successful collection")
    } catch CollectorError.failed {}

    setbuf(stdout, nil)
    guard ProcessInfo.processInfo.environment["MOCHILOG_TRANSFER_TEST_ROOT"] != nil else {
      throw TestFailure.failed("Set an isolated MOCHILOG_TRANSFER_TEST_ROOT")
    }
    let filename = "Analytics-2026-09-26-120000.ips.ca.synced"
    let source = "ProxiedDevice-abcdef1234"
    let hostToken = "Host::\(filename)"
    let watchToken = "Watch::\(source)::\(filename)"
    let hostContent = Data("synthetic iPhone payload".utf8)
    let watchContent = Data("synthetic Watch payload".utf8)
    let uncertain = FileManager.default.temporaryDirectory
      .appendingPathComponent("mochilog-unclassified-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: uncertain) }
    try Data(repeating: 0x20, count: 1_000_000).write(to: uncertain)
    let shouldRecheckLarge = try Collector.shouldRecheckUnclassified(uncertain)
    try check(
      shouldRecheckLarge,
      "A large unclassified Analytics download must remain eligible for retry")
    try Data("short unrelated diagnostic".utf8).write(to: uncertain)
    let shouldRecheckSmall = try Collector.shouldRecheckUnclassified(uncertain)
    try check(
      !shouldRecheckSmall,
      "A small unrelated diagnostic should be excluded")
    let observationClock = Date(timeIntervalSince1970: 1_791_590_400)  // 2026-10-10 09:00 JST
    let firstObservation = try Collector.observeUnclassified(
      uncertain, previous: nil,
      now: observationClock)
    let earlyObservation = try Collector.observeUnclassified(
      uncertain,
      previous: firstObservation, now: observationClock.addingTimeInterval(5 * 60))
    try check(
      earlyObservation?.confirmations == 1,
      "Five-minute retries must not accelerate permanent exclusion")
    let secondObservation = try Collector.observeUnclassified(
      uncertain,
      previous: earlyObservation, now: observationClock.addingTimeInterval(30 * 60))
    let thirdObservation = try Collector.observeUnclassified(
      uncertain,
      previous: secondObservation, now: observationClock.addingTimeInterval(60 * 60))
    let oldObservation = try JSONDecoder().decode(
      UnclassifiedObservation.self,
      from: Data(#"{"fingerprint":"old","confirmations":2}"#.utf8))
    let migratedObservation = try Collector.observeUnclassified(
      uncertain,
      previous: UnclassifiedObservation(
        fingerprint: firstObservation!.fingerprint,
        confirmations: oldObservation.confirmations), now: observationClock)
    try check(
      migratedObservation?.confirmations == 2 && migratedObservation?.lastConfirmedAt != nil,
      "Old state must not immediately become a third exclusion confirmation")
    let restoredObservation = try JSONDecoder().decode(
      UnclassifiedObservation.self,
      from: JSONEncoder().encode(secondObservation!))
    try check(
      restoredObservation.lastConfirmedAt == secondObservation?.lastConfirmedAt,
      "Restart lost the spaced confirmation time")
    try check(
      Collector.unclassifiedRetryAt(
        name: "Analytics-2026-10-10-090006.ips.ca.synced",
        now: observationClock
      ).timeIntervalSince(observationClock) == 300
        && Collector.unclassifiedRetryAt(
          name: "Analytics-2026-10-09-090006.ips.ca.synced",
          now: observationClock
        ).timeIntervalSince(observationClock) == 1800,
      "Current-day and historical retry schedules were mixed")
    let beforeMidnight = observationClock.addingTimeInterval(-9 * 3600 - 60)
    try check(
      Collector.unclassifiedRetryAt(
        name: "Analytics-2026-10-09-090006.ips.ca.synced",
        now: beforeMidnight
      ).timeIntervalSince(beforeMidnight) == 300,
      "Retry policy did not use the Japanese log day")
    try check(
      Collector.toolFailureLine(
        stdout: #"{"results":[{"ok":false,"error":"FILE_OPEN failed"}]}"#,
        stderr: "") == nil
        && Collector.toolFailureLine(stdout: "", stderr: "ERROR Device is not connected") != nil,
      "A zero-exit CLI error was ignored or a file-level JSON result became a whole-command failure"
    )
    let diagnosticA =
      "Collector exited 0: 2026-10-10 09:03:18 host pymobiledevice3.__main__[9212] ERROR Device is not connected"
    let diagnosticB =
      "Collector exited 0: 2026-10-10 09:08:18 host pymobiledevice3.__main__[22064] ERROR Device is not connected"
    try check(
      Collector.stableDiagnostic(diagnosticA) == Collector.stableDiagnostic(diagnosticB)
        && Collector.stableDiagnostic(diagnosticA).contains("Device is not connected")
        && Collector.stableDiagnostic("TimeoutError")
          != Collector.stableDiagnostic("InvalidHostID"),
      "Collector diagnostics lost their reason or volatile prefixes prevent grouping")
    try check(
      firstObservation?.confirmations == 1 && secondObservation?.confirmations == 2
        && thirdObservation?.confirmations == 3,
      "Stable non-battery downloads should stop after three separate checks")
    try Data().write(to: uncertain)
    let emptyObservation = try Collector.observeUnclassified(
      uncertain,
      previous: thirdObservation)
    try check(
      emptyObservation == nil,
      "An empty diagnostic pull must not confirm a non-battery report")
    try Data("changed diagnostic".utf8).write(to: uncertain)
    let changedObservation = try Collector.observeUnclassified(
      uncertain,
      previous: thirdObservation)
    try check(
      changedObservation?.confirmations == 1,
      "A changed diagnostic report must start a fresh confirmation count")
    let device = PairedDevice(
      udid: "test-iphone", name: "Test iPhone",
      model: "iPhone18,3", physicalDeviceID: UUID(),
      secret: Data((0..<32).map { UInt8($0) }))
    SupportDiagnostics.saveCollection(nil, error: CollectorError.timeout, for: device)
    let failedSupport =
      try JSONSerialization.jsonObject(
        with: Data(
          contentsOf:
            Collector.root.appendingPathComponent(
              "support-\(device.physicalDeviceID.uuidString)-collection.json")))
      as! [String: Any]
    try check(
      failedSupport["failed"] as? Int == 1
        && failedSupport["acquisitionComplete"] as? Bool == false
        && failedSupport["result"] as? String == "timeout",
      "An unsuccessful collection must not report zero failures")
    print("Checking daily priority and recovery without a second failure cooldown")
    let failureDevice = PairedDevice(
      udid: "failed-file-fixture", name: "Retry fixture",
      model: "iPhone18,3", physicalDeviceID: UUID(), secret: device.secret)
    let fileDay = DateFormatter()
    fileDay.locale = Locale(identifier: "en_US_POSIX")
    fileDay.timeZone = TimeZone(identifier: "Asia/Tokyo")
    fileDay.dateFormat = "yyyy-MM-dd"
    let todayName = "Analytics-\(fileDay.string(from: Date()))-090007.000.ips.ca.synced"
    let pastName =
      "Analytics-\(fileDay.string(from: Date().addingTimeInterval(-86400)))-090006.ips.ca.synced"
    let fixtureBody = Data(
      ("{\"os_version\":\"iPhone OS 27.2\"}\n"
        + String(
          repeating:
            "last_value_CycleCount last_value_NominalChargeCapacity last_value_AppleRawMaxCapacity\n",
          count: 120)).utf8)
    var pullNames: [String] = []
    var recover = false
    let mockPull: ([String], TimeInterval) throws -> String = { args, _ in
      if args.prefix(2) == ["crash", "ls"] {
        return args.contains("/Retired")
          ? "/Retired/\(pastName)\n/Retired/\(todayName)" : "/Retired"
      }
      guard args.prefix(2) == ["crash", "pull"], args.count > 3
      else {
        throw TestFailure.failed("Unexpected failed-file fixture command")
      }
      let name = URL(fileURLWithPath: try crashPath(args)).lastPathComponent
      pullNames.append(name)
      if name == pastName && !recover {
        throw CollectorError.failed("FILE_OPEN failed with status: 10")
      }
      try fixtureBody.write(to: URL(fileURLWithPath: args[2]).appendingPathComponent(name))
      return ""
    }
    let firstRetryReport = try Collector.collect(failureDevice, runCommand: mockPull)
    try check(
      firstRetryReport.saved == 1 && firstRetryReport.failed == 1 && pullNames.first == todayName,
      "An inaccessible older file delayed or prevented the current report")
    try check(
      !firstRetryReport.acquisitionComplete && pullNames.filter { $0 == pastName }.count == 1,
      "A permission failure was reported as complete or retried immediately")
    let retryURL = Collector.root.appendingPathComponent(
      "recheck-\(failureDevice.physicalDeviceID.uuidString).json")
    var restoredRetries = try JSONDecoder().decode(
      [String: Date].self, from: Data(contentsOf: retryURL))
    let pastRetryToken = "Host::\(pastName)"
    try check(
      restoredRetries[pastRetryToken]!.timeIntervalSinceNow <= 0
        && !Collector.delivered(for: failureDevice).contains(pastRetryToken),
      "Failed download added another cooldown or was marked delivered")
    recover = true
    let recoveredReport = try Collector.collect(failureDevice, runCommand: mockPull)
    restoredRetries = try JSONDecoder().decode(
      [String: Date].self, from: Data(contentsOf: retryURL))
    try check(
      recoveredReport.saved == 1 && recoveredReport.acquisitionComplete
        && restoredRetries[pastRetryToken] == nil,
      "Recovered source missed the next collection while waiting for a file timer")
    let contentFixture = PairedDevice(
      udid: "content-wait", name: "Content wait", model: "iPad16,6",
      physicalDeviceID: UUID(), secret: device.secret)
    var contentPulls = 0
    let contentMock: ([String], TimeInterval) throws -> String = { args, _ in
      if args.prefix(2) == ["crash", "ls"] {
        return args.contains("/Retired") ? "/Retired/\(todayName)" : "/Retired"
      }
      contentPulls += 1
      try Data(String(repeating: "unrelated diagnostic value\n", count: 1000).utf8)
        .write(to: URL(fileURLWithPath: args[2]).appendingPathComponent(todayName))
      return ""
    }
    let contentFirst = try Collector.collect(contentFixture, runCommand: contentMock)
    let contentHeld = try Collector.collect(contentFixture, runCommand: contentMock)
    try check(
      contentFirst.deferred == 1 && contentHeld.retryHeld == 1 && contentPulls == 1,
      "Failure recovery disabled content recheck protection")
    SupportDiagnostics.saveCollection(contentHeld, error: nil, for: contentFixture)
    let heldSupport =
      try JSONSerialization.jsonObject(
        with: Data(
          contentsOf:
            Collector.root.appendingPathComponent(
              "support-\(contentFixture.physicalDeviceID.uuidString)-collection.json")))
      as! [String: Any]
    try check(
      heldSupport["result"] as? String == "partial_failure"
        && heldSupport["retryHeld"] as? Int == 1,
      "The support report described a held content recheck as completed")
    let probeFiles = Collector.prioritizedCandidates([
      RemoteLog(path: "/Retired/" + todayName, source: nil),
      RemoteLog(path: "/Retired/" + pastName, source: nil),
    ])
    let rotatedProbe = Collector.readProbeOrder(
      probeFiles, attempts: ["Host::" + todayName: Date()])
    try check(
      rotatedProbe.map(\.name) == [pastName, todayName],
      "A permanently denied current file starved an untried previous day")
    print("Checking independent diagnostic routes, address changes and expired hints")
    let routeDevice = PairedDevice(
      udid: "route-fixture", name: "Route fixture", model: "iPad16,6",
      physicalDeviceID: UUID(), secret: device.secret)
    let routeNow = Date()
    DiagnosticRoutes.rememberPeer("192.168.3.31", for: routeDevice.physicalDeviceID, at: routeNow)
    DiagnosticRoutes.rememberVerified(
      "192.168.40.20", for: routeDevice.physicalDeviceID, at: routeNow)
    try check(
      DiagnosticRoutes.receiveHints(
        #"["192.168.40.21","192.168.40.21"]"#,
        for: routeDevice.physicalDeviceID, at: routeNow), "Fresh address hints were not accepted")
    try check(
      DiagnosticRoutes.candidates(for: routeDevice, at: routeNow).map(\.address) == [
        "192.168.40.21", "192.168.40.20", "192.168.3.31",
      ], "A transfer peer hid the mobile LAN endpoint")
    for invalid in [
      #"["203.0.113.2"]"#, #"["127.0.0.1"]"#, #"["100.64.0.2"]"#,
      #"["192.168.40.021"]"#, #"["192.168.40.21",null]"#, String(repeating: "x", count: 513),
    ] {
      try check(
        !DiagnosticRoutes.receiveHints(invalid, for: routeDevice.physicalDeviceID, at: routeNow),
        "An invalid diagnostic hint was accepted")
    }
    try check(
      DiagnosticRoutes.candidates(for: routeDevice, at: routeNow.addingTimeInterval(3601)).map(
        \.address) == ["192.168.40.20", "192.168.40.21", "192.168.3.31"],
      "Recent hint fallback displaced an OS-authenticated endpoint")
    try check(
      DiagnosticRoutes.candidates(for: routeDevice, at: routeNow.addingTimeInterval(86401)).map(
        \.address) == ["192.168.40.20"], "An older-than-one-day hint or transfer peer stayed active"
    )
    try check(
      DiagnosticRoutes.candidates(for: failureDevice, at: routeNow).isEmpty,
      "A route cache leaked across physical devices")
    var directAttempts: [String] = []
    _ = try Collector.collect(
      routeDevice,
      runCommand: { args, _ in
        guard args.prefix(2) == ["direct-rsd", "scan"], let index = args.firstIndex(of: "--host")
        else {
          throw CollectorError.failed("Synthetic native route unavailable")
        }
        directAttempts.append(args[index + 1])
        if args[index + 1] == "192.168.40.21" {
          throw CollectorError.failed("Synthetic stale hint")
        }
        return #"{"files":[]}"#
      })
    try check(
      directAttempts == ["192.168.40.21", "192.168.40.20"],
      "A failed hint prevented the next OS-authenticated candidate")
    let directFixture = PairedDevice(
      udid: failureDevice.udid, name: failureDevice.name,
      model: failureDevice.model, physicalDeviceID: UUID(), secret: device.secret,
      manualAddress: "127.0.0.1")
    let batchReport = try Collector.collect(
      directFixture,
      runCommand: { args, _ in
        if args.prefix(2) == ["direct-rsd", "scan"] {
          return String(
            data: try JSONSerialization.data(withJSONObject: [
              "files": [
                ["path": "/Retired/\(pastName)"], ["path": "/Retired/\(todayName)"],
              ]
            ]), encoding: .utf8)!
        }
        return
          #"{"results":[{"index":0,"ok":false,"error":"FILE_OPEN failed with status: 10"},{"index":1,"ok":false,"error":"FILE_OPEN failed with status: 10"}]}"#
      })
    let batchRetries = try JSONDecoder().decode(
      [String: Date].self,
      from: Data(
        contentsOf:
          Collector.root.appendingPathComponent(
            "recheck-\(directFixture.physicalDeviceID.uuidString).json")))
    try check(
      batchReport.failed == 1 && batchReport.retryHeld == 1 && !batchReport.acquisitionComplete
        && batchReport.lastError?.contains("status: 10") == true
        && batchRetries["Host::\(todayName)"]!.timeIntervalSinceNow <= 0
        && batchRetries[pastRetryToken] == nil && Collector.delivered(for: directFixture).isEmpty,
      "A denied source retried all files, lost its cause or excluded an unattempted file")
    try check(
      Collector.readPermissionDenied("FILE_OPEN failed with status: 10: None")
        && Collector.readPermissionDenied("PERM_DENIED")
        && !Collector.readPermissionDenied("FILE_OPEN failed with status: 100")
        && !Collector.readPermissionDenied("TimeoutError 10 seconds"),
      "Read denial classification is too broad")
    print("Checking independent current/archive listings and partial-list recovery")
    let partialFixture = PairedDevice(
      udid: "partial-list", name: "Partial list", model: "iPhone18,3",
      physicalDeviceID: UUID(), secret: device.secret)
    let partialSource = "ProxiedDevice-ac12"
    var listingRecovered = false
    let partialMock: ([String], TimeInterval) throws -> String = { args, _ in
      let path = try crashPath(args)
      if args.prefix(2) == ["crash", "ls"] {
        if path == "/" { return "/Retired\n/\(todayName)\n/\(partialSource)" }
        if path == "/Retired" { return "" }
        if path == "/\(partialSource)" { return "\(path)/Retired\n\(path)/\(todayName)" }
        if listingRecovered { return "" }
        throw CollectorError.failed("Accessory archive temporarily unavailable")
      }
      let data =
        path.contains(partialSource)
        ? Data(
          ("{\"os_version\":\"watchOS 27.2\"}\n"
            + String(
              repeating:
                "last_value_CycleCount last_value_NominalChargeCapacity last_value_AppleRawMaxCapacity\n",
              count: 120)).utf8) : fixtureBody
      try data.write(
        to: URL(fileURLWithPath: args[2]).appendingPathComponent(
          URL(fileURLWithPath: path).lastPathComponent))
      return ""
    }
    let partialReport = try Collector.collect(partialFixture, runCommand: partialMock)
    try check(
      partialReport.saved == 2 && partialReport.failed == 0 && partialReport.listingFailures == 1
        && !partialReport.acquisitionComplete && partialReport.lastError != nil,
      "An unreadable archive hid the current Watch report or falsely completed acquisition")
    let stillPartial = try Collector.collect(partialFixture, runCommand: partialMock)
    try check(
      stillPartial.saved == 0 && stillPartial.listingFailures == 1
        && !stillPartial.acquisitionComplete,
      "An empty pending queue hid an incomplete listing")
    listingRecovered = true
    let listingRestored = try Collector.collect(partialFixture, runCommand: partialMock)
    try check(
      listingRestored.acquisitionComplete && listingRestored.listingFailures == 0,
      "A transient listing error persisted after recovery")
    let incompleteDirect = PairedDevice(
      udid: "partial-direct", name: "Partial direct", model: "iPhone18,3",
      physicalDeviceID: UUID(), secret: device.secret, manualAddress: "127.0.0.1")
    let directPartial = try Collector.collect(
      incompleteDirect,
      runCommand: { _, _ in
        #"{"files":[],"listingFailures":[{"directory":"/ProxiedDevice-ac12","source":"ProxiedDevice-ac12","error":"TimeoutError"}]}"#
      })
    try check(
      directPartial.listingFailures == 1 && !directPartial.acquisitionComplete,
      "Direct helper listing failures were discarded")
    print("Checking source-scoped permission gate, Watch isolation and probe rotation")
    let sourceFixture = PairedDevice(
      udid: "source-gate", name: "Source gate", model: "iPhone18,3",
      physicalDeviceID: UUID(), secret: device.secret)
    let anotherToday = todayName.replacingOccurrences(of: "090007", with: "090006")
    let gateWatchSource = "ProxiedDevice-ab12"
    var sourcePulls: [String] = []
    let sourceMock: ([String], TimeInterval) throws -> String = { args, _ in
      if args.prefix(2) == ["crash", "ls"] {
        let path = try crashPath(args)
        if path == "/" { return "/Retired\n/\(gateWatchSource)" }
        if path == "/Retired" { return "/Retired/\(todayName)\n/Retired/\(anotherToday)" }
        if path == "/\(gateWatchSource)/Retired" { return path + "/" + todayName }
        if path == "/\(gateWatchSource)" { return path + "/Retired" }
        return ""
      }
      let remote = try crashPath(args)
      sourcePulls.append(remote)
      if remote == "/Retired/" + todayName {
        throw CollectorError.failed("FILE_OPEN failed with status: 10")
      }
      let data =
        remote.contains(gateWatchSource)
        ? Data(
          ("{\"os_version\":\"watchOS 27.2\"}\n"
            + String(
              repeating:
                "last_value_CycleCount last_value_NominalChargeCapacity last_value_AppleRawMaxCapacity\n",
              count: 120)).utf8) : fixtureBody
      try data.write(
        to: URL(fileURLWithPath: args[2]).appendingPathComponent(
          URL(fileURLWithPath: remote).lastPathComponent))
      return ""
    }
    let gated = try Collector.collect(sourceFixture, runCommand: sourceMock)
    try check(
      gated.failed == 1 && gated.retryHeld == 1 && gated.saved == 1 && sourcePulls.count == 2
        && sourcePulls.contains("/\(gateWatchSource)/Retired/\(todayName)"),
      "Host permission denial blocked Watch or tried the same source again")
    sourcePulls.removeAll()
    let nextProbe = try Collector.collect(sourceFixture, runCommand: sourceMock)
    try check(
      nextProbe.saved == 1 && sourcePulls.first == "/Retired/" + anotherToday,
      "A permanently unreadable first file starved other files on subsequent polls")
    let mappedFixture = PairedDevice(
      udid: "batch-map", name: "Batch map", model: "iPad16,6",
      physicalDeviceID: UUID(), secret: device.secret, manualAddress: "127.0.0.1")
    var batchSizes: [Int] = []
    let mappingReport = try Collector.collect(
      mappedFixture,
      runCommand: { args, _ in
        if args.prefix(2) == ["direct-rsd", "scan"] {
          return String(
            data: try JSONSerialization.data(withJSONObject: [
              "files": [todayName, anotherToday, pastName].map {
                ["path": "/Retired/" + $0]
              }
            ]), encoding: .utf8)!
        }
        let manifest = URL(fileURLWithPath: args[args.firstIndex(of: "--manifest")! + 1])
        let items =
          try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as! [[String: String]]
        let output = URL(fileURLWithPath: args[args.firstIndex(of: "--output")! + 1])
        batchSizes.append(items.count)
        for (index, item) in items.enumerated() {
          let folder = output.appendingPathComponent(String(index))
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          try fixtureBody.write(
            to: folder.appendingPathComponent(URL(fileURLWithPath: item["path"]!).lastPathComponent)
          )
        }
        return String(
          data: try JSONSerialization.data(withJSONObject: [
            "results": items.indices.map {
              ["index": $0, "ok": true] as [String: Any]
            }
          ]), encoding: .utf8)!
      })
    try check(
      mappingReport.saved == 3 && mappingReport.acquisitionComplete && batchSizes == [1, 2],
      "Splitting a direct batch lost its local/global result mapping")
    let hostID = UUID()
    let state = CompanionState(hostID: hostID, devices: [device])
    print("Checking plaintext-key migration to Keychain")
    var legacy =
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(state))
      as! [String: Any]
    var legacyDevices = legacy["devices"] as! [[String: Any]]
    legacyDevices[0]["secret"] = device.secret.base64EncodedString()
    legacy["devices"] = legacyDevices
    try JSONSerialization.data(withJSONObject: legacy).write(to: Collector.stateURL)
    let migrated = Collector.loadState()
    try check(
      migrated.devices.first?.secret == device.secret,
      "Legacy pairing key was not recovered")
    let savedState = try String(contentsOf: Collector.stateURL, encoding: .utf8)
    try check(
      !savedState.contains("\"secret\""),
      "Plaintext pairing key remained in the metadata file")
    try hostContent.write(
      to: Collector.directory(for: device, kind: .host)
        .appendingPathComponent(filename))
    try watchContent.write(
      to: Collector.directory(
        for: device, kind: .watch,
        source: source
      ).appendingPathComponent(filename))
    let queueAlias = Collector.root.appendingPathComponent("queue-alias")
    try FileManager.default.createSymbolicLink(
      at: queueAlias, withDestinationURL: Collector.directory(for: device))
    let aliasedWatch = queueAlias.appendingPathComponent("Watch")
      .appendingPathComponent(source).appendingPathComponent(filename)
    try check(
      Collector.queueToken(for: aliasedWatch, device: device) == watchToken,
      "An equivalent queue path lost its Watch source identity")
    let outside = Collector.root.appendingPathComponent("Outside/Host/" + filename)
    try FileManager.default.createDirectory(
      at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
    try hostContent.write(to: outside)
    do {
      _ = try Collector.queueToken(for: outside, device: device)
      throw TestFailure.failed("An outside path was accepted as this device's queue")
    } catch is CollectorError {}
    let unfinished = try Collector.directory(for: device)
      .appendingPathComponent(".staging-test", isDirectory: true)
    try FileManager.default.createDirectory(at: unfinished, withIntermediateDirectories: true)
    try Data("unfinished diagnostic".utf8).write(
      to:
        unfinished
        .appendingPathComponent("Analytics-2026-09-01-000000.ips.ca.synced"))
    let server = TransferServer(state: state)
    var authenticatedRequests = 0
    var presenceEvents: [Bool] = []
    var transferEvents: [Bool] = []
    server.onAuthenticatedRequest = { _, _ in authenticatedRequests += 1 }
    server.onAppPresence = { _, isForeground, _ in presenceEvents.append(isForeground) }
    server.onTransferActivity = { _, active in transferEvents.append(active) }
    try server.start()
    _ = try discover(hostID.uuidString)
    // Keep protocol checks independent from this Mac's VPN/self-LAN routing.
    // Bonjour publication/discovery is asserted separately above and below.
    let endpoint = NWEndpoint.hostPort(
      host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.testListeningPort!)!)

    print("Checking immediate-send announcement")
    let announcement = DispatchSemaphore(value: 0)
    let browserReady = DispatchSemaphore(value: 0)
    let announcementBrowser = NWBrowser(
      for: .bonjourWithTXTRecord(type: "_mochilog._tcp", domain: nil), using: .tcp)
    announcementBrowser.stateUpdateHandler = { state in
      if case .ready = state { browserReady.signal() }
    }
    announcementBrowser.browseResultsChangedHandler = { results, _ in
      if results.contains(where: { result in
        guard case .service(let name, _, _, _) = result.endpoint,
          name == hostID.uuidString,
          case .bonjour(let record) = result.metadata
        else { return false }
        return record["revision"] == "1"
      }) {
        announcement.signal()
      }
    }
    announcementBrowser.start(queue: DispatchQueue(label: "mochilog.transfer.test.announcement"))
    try check(
      browserReady.wait(timeout: .now() + 5) == .success,
      "Announcement browser did not start")
    server.announceQueuedFiles()
    try check(
      announcement.wait(timeout: .now() + 10) == .success,
      "Send-now did not notify the Bonjour browser")
    announcementBrowser.cancel()

    print("Checking legacy protocol rejection and invalid MAC")
    let legacyReply = try request(
      endpoint, hostID: hostID, device: device,
      version2: false, expectNoResponse: true)
    try check(legacyReply.isEmpty, "Legacy request bypassed nonce-bound response protection")
    let rejected = try request(
      endpoint, hostID: hostID, device: device,
      validMAC: false, expectNoResponse: true)
    try check(rejected.isEmpty, "Invalid MAC was accepted")
    try check(authenticatedRequests == 0, "Invalid MAC appeared as a connected app")
    try check(presenceEvents.isEmpty, "Invalid MAC changed app presence")
    let afterInvalidMAC = try Collector.pending(for: device)
    try check(afterInvalidMAC.count == 2, "Invalid MAC changed the queue")

    let oversized = try Collector.directory(for: device).appendingPathComponent(
      "Host/Analytics-2026-09-01-oversized.ips.ca.synced")
    try Data().write(to: oversized)
    let oversizedWriter = try FileHandle(forWritingTo: oversized)
    try oversizedWriter.truncate(atOffset: 64 * 1024 * 1024 + 1)
    try oversizedWriter.close()
    let firstNonce = UUID()
    let phoneReport = Data(#"{"schema":1,"platform":"iOS","recentEvents":["synthetic"]}"#.utf8)
    print("Checking first authenticated transfer")
    let first = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: firstNonce, diagnostics: phoneReport), secret: device.secret,
      context: (hostID, device.physicalDeviceID, firstNonce))
    try check(
      first.0 == hostToken && first.1 == hostContent,
      "A bad queue head prevented sending the next valid payload")
    try FileManager.default.removeItem(at: oversized)
    try check(authenticatedRequests == 1, "Authenticated app contact was not recorded")
    try check(presenceEvents == [true], "Client request did not register as foreground")
    try check(transferEvents == [true, false], "Transfer activity did not close cleanly")
    try check(
      Collector.loadState().devices.first?.confirmedAt != nil,
      "First valid request did not confirm pairing")
    try check(
      SupportDiagnostics.phoneReport(for: device) != nil,
      "Authenticated phone diagnostics were not stored")

    print("Checking replay rejection")
    let replay = try request(
      endpoint, hostID: hostID, device: device,
      nonce: firstNonce, expectNoResponse: true)
    try check(replay.isEmpty, "Replayed nonce was accepted")
    try check(authenticatedRequests == 1, "Replay appeared as a new app contact")
    print("Checking authenticated background notice")
    let backgroundNonce = UUID()
    let backgroundReply = try request(
      endpoint, hostID: hostID, device: device,
      nonce: backgroundNonce, presence: "background", expectNoResponse: true)
    try check(backgroundReply.isEmpty, "Background notice started a log transfer")
    try check(presenceEvents.last == false, "Background notice was not recorded")
    try check(transferEvents == [true, false], "Background notice appeared as a file transfer")
    let afterNoticeCount = presenceEvents.count
    _ = try request(
      endpoint, hostID: hostID, device: device,
      nonce: backgroundNonce, presence: "background", expectNoResponse: true)
    try check(
      presenceEvents.count == afterNoticeCount, "Replayed background notice changed presence")
    let afterBackground = try Collector.pending(for: device)
    try check(
      afterBackground.count == 2,
      "Background notice changed the delivery queue")
    BatteryLogStorage.retainsAfterDelivery = true
    print("Checking host ACK and Watch transfer")
    let secondNonce = UUID()
    let second = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: secondNonce, ack: hostToken), secret: device.secret,
      context: (hostID, device.physicalDeviceID, secondNonce))
    try check(
      second.0 == watchToken && second.1 == watchContent,
      "Watch payload collided with same-named host file")
    let afterHostACK = try Collector.pending(for: device)
    try check(
      afterHostACK.count == 1,
      "Acknowledged host payload was not removed")
    print("Checking Watch ACK and terminal reply")
    let terminalNonce = UUID()
    let terminal = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: terminalNonce, ack: watchToken), secret: device.secret,
      context: (hostID, device.physicalDeviceID, terminalNonce))
    try check(terminal.0.isEmpty, "Final reply was not terminal")
    let report = try JSONSerialization.jsonObject(with: terminal.1) as? [String: Any]
    try check(report?["platform"] as? String == "macOS", "Mac diagnostics missing")
    let afterWatchACK = try Collector.pending(for: device)
    try check(afterWatchACK.isEmpty, "Acknowledged Watch payload remained")
    try check(
      Collector.delivered(for: device) == Set([hostToken, watchToken]),
      "Delivered token ledger is incorrect")
    let repeatNonce = UUID()
    let repeatPull = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: repeatNonce), secret: device.secret,
      context: (hostID, device.physicalDeviceID, repeatNonce))
    try check(repeatPull.0.isEmpty, "Delivered payload appeared again")
    let finalRequestNonce = UUID()
    let finalRequest = try opened(
      request(
        endpoint, hostID: hostID, device: device, nonce: finalRequestNonce, halfClose: true),
      secret: device.secret, context: (hostID, device.physicalDeviceID, finalRequestNonce))
    try check(finalRequest.0.isEmpty, "A complete request followed by EOF lost its response")
    print("Checking archived log manual resend over encrypted transport")
    let archivedHost = BatteryLogStorage.list(devices: [device]).filter {
      !$0.pending && $0.kind == "Host" && $0.name == filename
    }
    let requeuedHost = try BatteryLogStorage.requeue(archivedHost, devices: [device])
    try check(
      archivedHost.count == 1 && requeuedHost == 1,
      "Acknowledged host log was not available for manual resend")
    let resendNonce = UUID()
    let resent = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: resendNonce), secret: device.secret,
      context: (hostID, device.physicalDeviceID, resendNonce))
    try check(
      resent.0 == hostToken && resent.1 == hostContent,
      "Manual resend did not deliver the selected raw log")
    let resendACKNonce = UUID()
    let resendEnd = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: resendACKNonce, ack: resent.0), secret: device.secret,
      context: (hostID, device.physicalDeviceID, resendACKNonce))
    let afterResendACK = try Collector.pending(for: device)
    try check(
      resendEnd.0.isEmpty && afterResendACK.isEmpty,
      "Repeated acknowledgement left the resend pending")
    try BatteryLogStorage.delete(BatteryLogStorage.list(devices: [device]).filter { !$0.pending })
    BatteryLogStorage.retainsAfterDelivery = false
    print("Checking preflight digest inquiry and duplicate skip")
    let duplicateName = "Analytics-2026-09-27-090000.ips.ca.synced"
    let duplicateFile = try Collector.directory(for: device, kind: .host)
      .appendingPathComponent(duplicateName)
    try hostContent.write(to: duplicateFile)
    let offerNonce = UUID()
    let offered = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: offerNonce, offerEnabled: true), secret: device.secret,
      context: (hostID, device.physicalDeviceID, offerNonce))
    let offerJSON = try JSONSerialization.jsonObject(with: offered.1) as? [String: String]
    let digest = SHA256.hash(data: hostContent).map { String(format: "%02x", $0) }.joined()
    try check(
      offered.0.isEmpty && offerJSON?["type"] == "file-offer" && offerJSON?["sha256"] == digest
        && offerJSON?["token"] == "Host::\(duplicateName)",
      "Preflight sent log bytes or incorrect digest")
    let badDecisionNonce = UUID()
    let rejectedDecision = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: badDecisionNonce, offerEnabled: true,
        offer: ("Host::\(duplicateName)", String(repeating: "0", count: 64), "have")),
      secret: device.secret, context: (hostID, device.physicalDeviceID, badDecisionNonce))
    try check(
      rejectedDecision.0.isEmpty && FileManager.default.fileExists(atPath: duplicateFile.path),
      "Mismatched digest removed a queued log")
    let skipNonce = UUID()
    let skipped = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: skipNonce, offerEnabled: true,
        offer: ("Host::\(duplicateName)", digest, "have")),
      secret: device.secret, context: (hostID, device.physicalDeviceID, skipNonce))
    try check(
      skipped.0.isEmpty && !FileManager.default.fileExists(atPath: duplicateFile.path),
      "Matching mobile receipt did not suppress duplicate transfer")
    let preflightLog = SupportDiagnostics.macLogText()
    try check(
      preflightLog.contains("preflight offer Host::\(duplicateName)")
        && preflightLog.contains("preflight decision=have, action=skip Host::\(duplicateName)")
        && preflightLog.contains("digest changed"),
      "Preflight offer, duplicate decision, or rejection was missing from the debug log")
    try hostContent.write(to: duplicateFile)
    try Data().write(to: URL(fileURLWithPath: duplicateFile.path + ".force-resend"))
    let forcedNonce = UUID()
    let forcedOffer = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: forcedNonce, offerEnabled: true), secret: device.secret,
      context: (hostID, device.physicalDeviceID, forcedNonce))
    let forcedJSON = try JSONSerialization.jsonObject(with: forcedOffer.1) as? [String: String]
    try check(forcedJSON?["force"] == "true", "Manual resend was not identified")
    let refusedNonce = UUID()
    _ = try request(
      endpoint, hostID: hostID, device: device,
      nonce: refusedNonce, offerEnabled: true,
      offer: ("Host::\(duplicateName)", digest, "have"))
    try check(
      FileManager.default.fileExists(atPath: duplicateFile.path),
      "A mobile duplicate decision cancelled an explicit manual resend")
    let sendNonce = UUID()
    let forcedContent = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: sendNonce, offerEnabled: true,
        offer: ("Host::\(duplicateName)", digest, "send")),
      secret: device.secret, context: (hostID, device.physicalDeviceID, sendNonce))
    try check(
      forcedContent.0 == "Host::\(duplicateName)" && forcedContent.1 == hostContent,
      "Approved preflight did not deliver a manual resend")
    let forcedAckNonce = UUID()
    _ = try request(
      endpoint, hostID: hostID, device: device,
      nonce: forcedAckNonce, ack: forcedContent.0, offerEnabled: true)
    try check(
      !FileManager.default.fileExists(atPath: duplicateFile.path + ".force-resend"),
      "Manual resend marker remained after acknowledgement")
    print("Checking authenticated automatic-collection pause")
    let pauseUntil = String(Int(Date().addingTimeInterval(3600).timeIntervalSince1970))
    let pauseNonce = UUID()
    let pauseMessage =
      "daily-pause|v1|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(pauseNonce.uuidString)|\(pauseUntil)"
    let pauseMAC = HMAC<SHA256>.authenticationCode(
      for: Data(pauseMessage.utf8),
      using: SymmetricKey(data: device.secret)
    )
    .map { String(format: "%02x", $0) }.joined()
    let baseMAC = HMAC<SHA256>.authenticationCode(
      for: Data(
        "v2|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(pauseNonce.uuidString)|"
          .utf8),
      using: SymmetricKey(data: device.secret)
    )
    .map { String(format: "%02x", $0) }.joined()
    var pausePayload = [
      "version": "2", "hostID": hostID.uuidString,
      "physicalDeviceID": device.physicalDeviceID.uuidString,
      "nonce": pauseNonce.uuidString, "ack": "", "mac": baseMAC,
      "dailyPauseUntil": pauseUntil, "dailyPauseMAC": String(repeating: "0", count: 64),
    ]
    let invalidPause = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: pauseNonce, overridePayload: pausePayload), secret: device.secret,
      context: (hostID, device.physicalDeviceID, pauseNonce))
    try check(
      invalidPause.0.isEmpty && Collector.loadState().devices.first?.automaticPauseUntil == nil,
      "Invalid daily pause proof changed the saved state")
    pausePayload["dailyPauseMAC"] = pauseMAC
    let acceptedNonce = UUID()
    pausePayload["nonce"] = acceptedNonce.uuidString
    pausePayload["mac"] = HMAC<SHA256>.authenticationCode(
      for: Data(
        "v2|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(acceptedNonce.uuidString)|"
          .utf8),
      using: SymmetricKey(data: device.secret)
    )
    .map { String(format: "%02x", $0) }.joined()
    pausePayload["dailyPauseMAC"] = HMAC<SHA256>.authenticationCode(
      for: Data(
        "daily-pause|v1|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(acceptedNonce.uuidString)|\(pauseUntil)"
          .utf8),
      using: SymmetricKey(data: device.secret)
    )
    .map { String(format: "%02x", $0) }.joined()
    let acceptedPause = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: acceptedNonce, overridePayload: pausePayload), secret: device.secret,
      context: (hostID, device.physicalDeviceID, acceptedNonce))
    let pauseAck = try JSONSerialization.jsonObject(with: acceptedPause.1) as? [String: String]
    try check(
      acceptedPause.0.isEmpty && pauseAck?["type"] == "daily-pause-ack"
        && pauseAck?["until"] == pauseUntil
        && pauseAck?["reimportRepairVersion"] == "1" && pauseAck?["dualCellRepairVersion"] == "1"
        && Collector.loadState().devices.first?.automaticPauseUntil != nil,
      "Authenticated pause was not acknowledged and persisted")
    let pauseReplay = try request(
      endpoint, hostID: hostID, device: device,
      nonce: acceptedNonce, expectNoResponse: true)
    try check(
      pauseReplay.isEmpty,
      "A pause nonce was accepted twice")
    let resumeNonce = UUID()
    let resumePayload = [
      "version": "2", "hostID": hostID.uuidString,
      "physicalDeviceID": device.physicalDeviceID.uuidString,
      "nonce": resumeNonce.uuidString, "ack": "",
      "mac": HMAC<SHA256>.authenticationCode(
        for: Data(
          "v2|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(resumeNonce.uuidString)|"
            .utf8),
        using: SymmetricKey(data: device.secret)
      )
      .map { String(format: "%02x", $0) }.joined(),
      "dailyResumeMAC": HMAC<SHA256>.authenticationCode(
        for: Data(
          "daily-resume|v1|\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(resumeNonce.uuidString)"
            .utf8),
        using: SymmetricKey(data: device.secret)
      )
      .map { String(format: "%02x", $0) }.joined(),
    ]
    let resumeReply = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: resumeNonce, overridePayload: resumePayload), secret: device.secret,
      context: (hostID, device.physicalDeviceID, resumeNonce))
    let resumeAck = try JSONSerialization.jsonObject(with: resumeReply.1) as? [String: String]
    try check(
      resumeAck?["type"] == "daily-resume-ack"
        && resumeAck?["reimportRepairVersion"] == "1" && resumeAck?["dualCellRepairVersion"] == "1"
        && Collector.loadState().devices.first?.automaticPauseUntil == nil,
      "Authenticated resume did not clear the saved pause")
    print("Checking v2 encrypted diagnostics and nonce-bound response")
    let v2Name = "Analytics-2026-09-26-130000.ips.ca.synced"
    let v2Content = Data("v2 battery payload".utf8)
    try v2Content.write(
      to: Collector.directory(for: device, kind: .host)
        .appendingPathComponent(v2Name))
    if let oldReport = SupportDiagnostics.phoneReport(for: device) {
      try FileManager.default.removeItem(at: oldReport)
    }
    let v2Nonce = UUID()
    let v2Response = try request(
      endpoint, hostID: hostID, device: device,
      nonce: v2Nonce, diagnostics: phoneReport, version2: true,
      extra: ["diagnosticAddressVersion": "1", "diagnosticAddresses": #"["192.168.40.22"]"#])
    try check(
      DiagnosticRoutes.candidates(for: device).allSatisfy { $0.address != "192.168.40.22" },
      "Unsigned v2 extra fields installed a diagnostic endpoint")
    let v2Opened = try opened(
      v2Response, secret: device.secret,
      context: (hostID, device.physicalDeviceID, v2Nonce))
    try check(
      v2Opened.0 == "Host::\(v2Name)" && v2Opened.1 == v2Content,
      "V2 encrypted response did not contain the expected log")
    try check(
      SupportDiagnostics.phoneReport(for: device) != nil,
      "V2 encrypted diagnostics were not accepted")
    do {
      _ = try opened(
        v2Response, secret: device.secret,
        context: (hostID, device.physicalDeviceID, UUID()))
      throw TestFailure.failed("A captured response was accepted for a new request")
    } catch CryptoKitError.authenticationFailure {}
    let v2Replay = try request(
      endpoint, hostID: hostID, device: device,
      nonce: v2Nonce, version2: true, expectNoResponse: true)
    try check(v2Replay.isEmpty, "A repeated v2 request was accepted")
    let v2FinalNonce = UUID()
    let v2Final = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: v2FinalNonce, ack: "Host::\(v2Name)", version2: true),
      secret: device.secret,
      context: (hostID, device.physicalDeviceID, v2FinalNonce))
    try check(v2Final.0.isEmpty, "V2 acknowledgement did not finish the transfer")
    print("Checking authenticated daily debug archive exchange")
    SupportDiagnostics.record("archive exchange fixture")
    for index in 0..<60 {
      SupportDiagnostics.record("archive fixture \(index) " + String(repeating: "x", count: 160))
    }
    let archiveDay = SupportDiagnostics.dayString(Date())
    let compactDay = archiveDay.replacingOccurrences(of: "-", with: "")
    let phoneLine = Data("phone archive line\n".utf8)
    let archiveReport = try JSONSerialization.data(
      withJSONObject: [
        "schema": 1, "platform": "iOS", "archiveRefresh": true,
        "archiveManifest": [compactDay: phoneLine.count],
        "archiveChunk": [
          "day": compactDay, "offset": 0,
          "data": phoneLine.base64EncodedString(),
        ],
        "archiveRequest": ["day": compactDay, "offset": 0],
      ] as [String: Any])
    let archiveNonce = UUID()
    let archiveReply = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: archiveNonce, diagnostics: archiveReport), secret: device.secret,
      context: (hostID, device.physicalDeviceID, archiveNonce))
    try check(archiveReply.0.isEmpty, "Archive exchange did not return a terminal report")
    try check(
      SupportDiagnostics.phoneLogText(for: device, day: archiveDay)
        == String(data: phoneLine, encoding: .utf8), "Phone archive chunk was not saved")
    let archiveObject =
      try JSONSerialization.jsonObject(with: archiveReply.1)
      as? [String: Any]
    let computerChunk = archiveObject?["archiveChunk"] as? [String: Any]
    let computerBytes = Data(base64Encoded: computerChunk?["data"] as? String ?? "")
    try check(
      computerChunk?["day"] as? String == compactDay && computerBytes?.count == 8_192,
      "Computer archive chunk was not returned")
    // A live archive may grow while a stable manifest is being exchanged.
    // Previous clients omit end and retain their original chunk behavior.
    let boundedReport = try JSONSerialization.data(
      withJSONObject: [
        "schema": 1, "archiveRequest": ["day": compactDay, "offset": 0, "end": 127],
      ] as [String: Any])
    try SupportDiagnostics.savePhoneReport(boundedReport, for: device)
    let boundedReply =
      try JSONSerialization.jsonObject(with: SupportDiagnostics.macReport(for: device))
      as! [String: Any]
    let boundedChunk = boundedReply["archiveChunk"] as! [String: Any]
    try check(
      Data(base64Encoded: boundedChunk["data"] as! String)?.count == 127,
      "A growing archive exceeded the advertised snapshot end")
    let invalidEnd = try JSONSerialization.data(
      withJSONObject: [
        "schema": 1, "archiveRequest": ["day": compactDay, "offset": 127, "end": 127],
      ] as [String: Any])
    try SupportDiagnostics.savePhoneReport(invalidEnd, for: device)
    let invalidReply =
      try JSONSerialization.jsonObject(with: SupportDiagnostics.macReport(for: device))
      as! [String: Any]
    try check(
      invalidReply["archiveChunk"] == nil,
      "An invalid archive end was accepted")
    let duplicateNonce = UUID()
    _ = try request(
      endpoint, hostID: hostID, device: device,
      nonce: duplicateNonce, diagnostics: archiveReport)
    try check(
      SupportDiagnostics.phoneLogText(for: device, day: archiveDay)
        == String(data: phoneLine, encoding: .utf8), "Retried archive chunk was duplicated")
    let conflictingArchive = try JSONSerialization.data(
      withJSONObject: [
        "schema": 1,
        "archiveChunk": [
          "day": compactDay, "offset": 0,
          "data": Data("conflict".utf8).base64EncodedString(),
        ],
      ] as [String: Any])
    try SupportDiagnostics.savePhoneReport(conflictingArchive, for: device)
    try check(
      SupportDiagnostics.phoneLogText(for: device, day: archiveDay)
        == String(data: phoneLine, encoding: .utf8), "Conflicting chunk overwrote diagnostics")
    try check(
      SupportDiagnostics.logText(for: archiveDay).contains("phone chunk stored")
        && SupportDiagnostics.logText(for: archiveDay).contains("phone chunk rejected"),
      "Stored and conflicting diagnostic chunks have no progress audit")
    for offset in 1...4 {
      guard
        let date = Calendar.current.date(
          byAdding: .day, value: -offset,
          to: Date())
      else { continue }
      let day = SupportDiagnostics.dayString(date)
      let compact = day.replacingOccurrences(of: "-", with: "")
      let historical = try JSONSerialization.data(
        withJSONObject: [
          "schema": 1,
          "archiveChunk": [
            "day": compact, "offset": 0,
            "data": phoneLine.base64EncodedString(),
          ],
        ] as [String: Any])
      try SupportDiagnostics.savePhoneReport(historical, for: device)
    }
    try check(
      SupportDiagnostics.phoneArchiveDays(for: device).count >= 5,
      "Five incident dates were not retained for support")
    print("Checking delayed fragmented requests on the VPN receiver")
    server.startTestTailnetReceiver()
    let vpnEndpoint = NWEndpoint.hostPort(
      host: "127.0.0.1",
      port: NWEndpoint.Port(rawValue: TransferServer.tailnetPort)!)
    let vpnNonce = UUID()
    let vpnReply = try opened(
      request(
        vpnEndpoint, hostID: hostID, device: device,
        nonce: vpnNonce, delayedChunks: true), secret: device.secret,
      context: (hostID, device.physicalDeviceID, vpnNonce))
    try check(vpnReply.0.isEmpty, "Delayed VPN request did not receive terminal response")
    print("Checking public-key QR pairing and six-digit keyed confirmation")
    let selected = ConnectedDevice(
      udid: "secure-iphone", name: "Secure iPhone",
      model: "iPhone18,3")
    let offlineServer = TransferServer(state: Collector.loadState())
    try check(
      offlineServer.beginPairing(for: selected, existing: nil) == nil,
      "Offline listener produced a pairing QR")
    let invitation = server.beginPairing(for: selected, existing: nil)!
    try check(
      invitation.lanPort == server.testListeningPort,
      "QR advertised a different port from the live listener")
    try check(
      invitation.publicKey.count == 32 && invitation.code.count == 6,
      "Secure pairing invitation is incomplete")
    let clientPrivate = Curve25519.KeyAgreement.PrivateKey()
    let clientPublic = clientPrivate.publicKey.rawRepresentation
    let macPublic = try Curve25519.KeyAgreement.PublicKey(
      rawRepresentation: invitation.publicKey)
    let shared = try clientPrivate.sharedSecretFromKeyAgreement(with: macPublic)
    let derived = shared.hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: Data(invitation.sessionID.uuidString.utf8),
      sharedInfo: Data(
        "MochiLog pair v2|\(hostID.uuidString)|\(invitation.physicalDeviceID.uuidString)".utf8),
      outputByteCount: 32)
    let pairingKey = derived.withUnsafeBytes { Data($0) }
    let initPayload = [
      "type": "pair-init", "sessionID": invitation.sessionID.uuidString,
      "clientPublicKey": clientPublic.base64EncodedString(),
    ]
    let challenge = try request(
      endpoint, hostID: hostID, device: device,
      overridePayload: initPayload)
    let challengeObject = try JSONSerialization.jsonObject(with: challenge) as! [String: String]
    try check(
      challengeObject["type"] == "pair-challenge",
      "Mac did not answer public-key initiation")
    let expectedChallenge = HMAC<SHA256>.authenticationCode(
      for: Data("pair-challenge|\(invitation.sessionID.uuidString)".utf8),
      using: SymmetricKey(data: pairingKey)
    )
    .map { String(format: "%02x", $0) }.joined()
    try check(
      challengeObject["proof"] == expectedChallenge,
      "Mac did not prove possession of its QR private key")
    let wrongCode = invitation.code == "000000" ? "000001" : "000000"
    let badMAC = HMAC<SHA256>.authenticationCode(
      for: Data("pair-confirm|\(invitation.sessionID.uuidString)|\(wrongCode)".utf8),
      using: SymmetricKey(data: pairingKey)
    )
    .map { String(format: "%02x", $0) }.joined()
    let badConfirmation = try request(
      endpoint, hostID: hostID, device: device,
      expectNoResponse: true,
      overridePayload: [
        "type": "pair-confirm",
        "sessionID": invitation.sessionID.uuidString,
        "clientPublicKey": clientPublic.base64EncodedString(),
        "confirmationMAC": badMAC,
      ])
    try check(
      badConfirmation.isEmpty
        && !Collector.loadState().devices.contains(where: { $0.udid == selected.udid }),
      "Wrong pairing code registered a device")
    let correctMAC = HMAC<SHA256>.authenticationCode(
      for: Data("pair-confirm|\(invitation.sessionID.uuidString)|\(invitation.code)".utf8),
      using: SymmetricKey(data: pairingKey)
    )
    .map { String(format: "%02x", $0) }.joined()
    let completion = try request(
      endpoint, hostID: hostID, device: device,
      overridePayload: [
        "type": "pair-confirm",
        "sessionID": invitation.sessionID.uuidString,
        "clientPublicKey": clientPublic.base64EncodedString(),
        "confirmationMAC": correctMAC,
      ])
    let completionObject = try JSONSerialization.jsonObject(with: completion) as! [String: String]
    let expectedCompletion = HMAC<SHA256>.authenticationCode(
      for: Data("pair-complete|\(invitation.sessionID.uuidString)".utf8),
      using: SymmetricKey(data: pairingKey)
    )
    .map { String(format: "%02x", $0) }.joined()
    try check(
      completionObject["proof"] == expectedCompletion,
      "Pairing completion proof was invalid")
    let newlyPaired = try checkPairedDevice(selected.udid, key: pairingKey)
    let pairedNonce = UUID()
    let pairedReply = try opened(
      request(
        endpoint, hostID: hostID,
        device: newlyPaired, nonce: pairedNonce, version2: true),
      secret: pairingKey,
      context: (hostID, invitation.physicalDeviceID, pairedNonce))
    try check(pairedReply.0.isEmpty, "Newly paired client could not pull securely")
    let pairingAudit = SupportDiagnostics.logText(for: SupportDiagnostics.dayString(Date()))
      .split(separator: "\n").filter { $0.contains("PC pairing:") }.joined(separator: "\n")
    try check(
      pairingAudit.contains("challenge-created") && pairingAudit.contains("confirmation-rejected")
        && pairingAudit.contains("confirmed-credentials-saved"),
      "Pairing server errors/results were not persisted")
    try check(
      !pairingAudit.contains(invitation.code)
        && !pairingAudit.contains(pairingKey.base64EncodedString())
        && !pairingAudit.contains(correctMAC), "Pairing audit leaked authentication material"
    )
    let unpairedExport = try SupportDiagnostics.mailAttachments(for: nil, incidentDate: Date())
    defer {
      if let file = unpairedExport.first {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
      }
    }
    try check(
      unpairedExport.count == 1 && unpairedExport[0].pathExtension == "zip",
      "Unpaired support did not produce exactly one ZIP")
    let supportZip = try Archive(url: unpairedExport[0], accessMode: .read)
    let settingsEntry = supportZip["mochilog-mac-settings.json"]!
    var settingsBytes = Data()
    _ = try supportZip.extract(settingsEntry) { settingsBytes.append($0) }
    let settingsObject = try JSONSerialization.jsonObject(with: settingsBytes) as! [String: Any]
    let permissionMap = settingsObject["permissions"] as! [String: [String: Any]]
    try check(
      permissionMap["localNetwork"]?["status"] as? String == "unknown",
      "A listener was incorrectly treated as permission granted")
    let exportDirectory = unpairedExport[0].deletingLastPathComponent()
    let exportManifest = exportDirectory.appendingPathComponent("mochilog-support-manifest.json")
    try check(
      try String(contentsOf: exportManifest, encoding: .utf8).contains("app pairing not completed"),
      "Unpaired export did not explain unavailable phone data")
    print("Checking v3 pairing preserves the mobile device's existing physical ID")
    let mobilePhysicalID = UUID()
    let secondPhone = ConnectedDevice(
      udid: "v3-iphone", name: "Existing iPhone",
      model: "iPhone18,3")
    let v3Invitation = server.beginPairing(for: secondPhone, existing: nil)!
    let v3Private = Curve25519.KeyAgreement.PrivateKey()
    let v3Public = v3Private.publicKey.rawRepresentation
    let v3MacPublic = try Curve25519.KeyAgreement.PublicKey(
      rawRepresentation: v3Invitation.publicKey)
    let v3Shared = try v3Private.sharedSecretFromKeyAgreement(with: v3MacPublic)
    let v3Key = v3Shared.hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: Data(v3Invitation.sessionID.uuidString.utf8),
      sharedInfo: Data("MochiLog pair v3|\(hostID.uuidString)|\(mobilePhysicalID.uuidString)".utf8),
      outputByteCount: 32
    ).withUnsafeBytes { Data($0) }
    let v3Base = [
      "sessionID": v3Invitation.sessionID.uuidString,
      "version": "3", "physicalDeviceID": mobilePhysicalID.uuidString,
      "clientPublicKey": v3Public.base64EncodedString(),
    ]
    let v3Init = try request(
      endpoint, hostID: hostID, device: device,
      overridePayload: v3Base.merging(["type": "pair-init"]) { _, new in new })
    let v3Challenge = try JSONSerialization.jsonObject(with: v3Init) as! [String: String]
    let v3Proof = HMAC<SHA256>.authenticationCode(
      for: Data("pair-challenge|\(v3Invitation.sessionID.uuidString)".utf8),
      using: SymmetricKey(data: v3Key)
    ).map { String(format: "%02x", $0) }.joined()
    try check(v3Challenge["proof"] == v3Proof, "V3 challenge failed")
    let v3CodeMAC = HMAC<SHA256>.authenticationCode(
      for: Data("pair-confirm|\(v3Invitation.sessionID.uuidString)|\(v3Invitation.code)".utf8),
      using: SymmetricKey(data: v3Key)
    ).map { String(format: "%02x", $0) }.joined()
    let v3Complete = try request(
      endpoint, hostID: hostID, device: device,
      overridePayload: v3Base.merging([
        "type": "pair-confirm",
        "confirmationMAC": v3CodeMAC,
      ]) { _, new in new })
    try check(!v3Complete.isEmpty, "V3 pairing was not confirmed")
    let v3Paired = try checkPairedDevice(secondPhone.udid, key: v3Key)
    try check(
      v3Paired.physicalDeviceID == mobilePhysicalID,
      "V3 pairing replaced the mobile device's physical ID")
    print("Checking sealed transfer and protocol upgrade")
    let secureNonce = UUID()
    _ = try opened(
      request(
        endpoint, hostID: hostID, device: v3Paired,
        nonce: secureNonce, sealed: true,
        extra: ["diagnosticAddressVersion": "1", "diagnosticAddresses": #"["192.168.40.23"]"#]),
      secret: v3Key,
      context: (hostID, mobilePhysicalID, secureNonce))
    try check(
      DiagnosticRoutes.candidates(for: v3Paired).first?.address == "192.168.40.23",
      "Sealed v3 request did not advertise the diagnostic LAN endpoint")
    print("Checking session-only live battery responses, unchanged values and replay")
    let registryData = try Data(
      contentsOf: URL(fileURLWithPath: "Tests/Fixtures/battery-registry.xml"))
    let native = try LiveBatterySnapshot.decode(registryData)
    try check(
      native.values == [
        "CycleCount": 245, "DesignCapacity": 3000,
        "FullChargeCapacity": 3100, "CurrentCapacity": 67,
      ] && native.charging == true,
      "Native plist validation lost precedence, accepted a boolean capacity or guessed unknown values"
    )
    try check(
      native.fields.contains {
        $0.path == ["BatteryData", "Huge"] && $0.value == "18446744073709551615"
      },
      "Native plist lost UInt64 precision")
    try check(
      native.fields.contains { $0.path == ["Binary"] && $0.kind == "data" && $0.value == "AQI=" }
        && native.fields.contains { $0.path == ["Date"] && $0.kind == "date" }
        && native.fields.contains { $0.path == ["EmptyDictionary"] && $0.kind == "dictionary" }
        && native.fields.contains { $0.path == ["EmptyArray"] && $0.kind == "array" },
      "Native plist lost typed leaves")
    let table = BatteryPresentation.summary(
      values: native.values, charging: native.charging, fields: native.fields)
    let optional = BatteryPresentation.details(
      values: native.values, charging: native.charging, fields: native.fields)
    try check(
      table.contains { $0.key == "DesignCapacity" && $0.value == 4000.formatted() }
        && table.contains { $0.key == "Voltage" && $0.value == "4010" && $0.unit == " mV" }
        && table.contains { $0.key == "ExternalConnected" && $0.kind == "boolean" }
        && !table.contains {
          [
            "UnknownCode", "Huge", "NominalChargeCapacity", "AppleRawMaxCapacity",
            "FullChargeCapacity", "CurrentCapacity",
          ].contains($0.key)
        }, "Summary guessed an unknown field")
    try check(
      optional.contains { $0.path == ["BatteryData", "CurrentCapacity"] }
        && optional.contains { $0.path == ["BatteryData", "DesignCapacity"] && $0.value == "3000" }
        && optional.contains { $0.path.first == "IOReportLegend" }
        && !optional.contains { $0.path == ["Voltage"] },
      "Details lost ambiguous fields or repeated verified rows")
    let contradictory = RawBatteryField(path: ["IsCharging"], kind: "boolean", value: "false")
    let invalidVoltage = RawBatteryField(path: ["Voltage"], kind: "string", value: "4010")
    try check(
      BatteryPresentation.details(
        values: [:], charging: true,
        fields: [contradictory, invalidVoltage]
      ).count == 2, "Invalid or contradictory raw values disappeared")
    var changedRegistry =
      try PropertyListSerialization.propertyList(from: registryData, options: [], format: nil)
      as! [String: Any]
    changedRegistry["UnknownCode"] = 8
    let changedNative = try LiveBatterySnapshot.fromRegistry(
      PropertyListSerialization.data(
        fromPropertyList: changedRegistry, format: .xml, options: 0))
    try check(
      native.revision == changedNative.revision
        && native.detailsRevision != changedNative.detailsRevision,
      "Native detail changes altered the core revision")
    do {
      _ = try LiveBatterySnapshot.fromRegistry(Data(repeating: 65, count: 1_048_577))
      fatalError("Oversized plist accepted")
    } catch {}
    changedRegistry["Voltage"] = String(repeating: "a", count: 131073)
    do {
      _ = try LiveBatterySnapshot.fromRegistry(
        PropertyListSerialization.data(
          fromPropertyList: changedRegistry,
          format: .xml, options: 0))
      fatalError("Oversized leaf accepted")
    } catch {}
    let fixture: [String: Any] = [
      "version": 1, "values": ["CycleCount": 245, "DesignCapacity": 4000],
      "revision": String(repeating: "a", count: 64), "acquiredAt": "2026-10-07T12:00:00Z",
    ]
    let details =
      "[{\"path\":[\"BatteryData\",\"Huge\"],\"kind\":\"number\",\"value\":\"18446744073709551615\"}]"
    let detailDigest = SHA256.hash(data: Data(details.utf8)).map { String(format: "%02x", $0) }
      .joined()
    var fullFixture = fixture
    fullFixture["detailsJSON"] = details
    fullFixture["detailsRevision"] = detailDigest
    let live = try LiveBatterySnapshot.decode(JSONSerialization.data(withJSONObject: fullFixture))
    do {
      _ = try LiveBatterySnapshot.decode(Data(#"{"error":"battery_unavailable"}"#.utf8))
      throw TestFailure.failed("An unavailable diagnostic service was accepted as a snapshot")
    } catch CollectorError.failed(let message) {
      try check(message == "battery_unavailable", "Unavailable snapshot lost its stable reason")
    }
    server.liveBattery.set(live, for: mobilePhysicalID)
    func liveRequest(
      _ revision: String = "", nonce: UUID = UUID(), sealed: Bool = true,
      detailsRevision: String? = nil
    ) throws -> [String: Any] {
      var payload = [
        "version": "2", "hostID": hostID.uuidString,
        "physicalDeviceID": mobilePhysicalID.uuidString, "nonce": nonce.uuidString, "ack": "",
        "mac": HMAC<SHA256>.authenticationCode(
          for: Data(
            "v2|\(hostID.uuidString)|\(mobilePhysicalID.uuidString)|\(nonce.uuidString)|".utf8),
          using: SymmetricKey(data: v3Key)
        ).map { String(format: "%02x", $0) }.joined(),
        "liveBatteryVersion": "1", "liveBatteryRevision": revision,
      ]
      if let detailsRevision {
        payload["liveBatteryDetailsVersion"] = "1"
        payload["liveBatteryDetailsRevision"] = detailsRevision
      }
      let wire = try request(
        endpoint, hostID: hostID, device: v3Paired, nonce: nonce,
        expectNoResponse: !sealed, overridePayload: payload, sealed: sealed)
      if !sealed {
        try check(wire.isEmpty, "Live fields accepted without v3")
        return [:]
      }
      let plain = try opened(wire, secret: v3Key, context: (hostID, mobilePhysicalID, nonce))
      try check(plain.0.isEmpty, "Live request returned a log filename")
      return try JSONSerialization.jsonObject(with: plain.1) as! [String: Any]
    }
    let firstLive = try liveRequest()
    try check(
      firstLive["type"] as? String == "live-battery" && firstLive["values"] != nil,
      "First snapshot omitted values")
    try check(firstLive["detailsJSON"] == nil, "Legacy client received opt-in details")
    let fullLive = try liveRequest(live.revision, detailsRevision: "")
    try check(
      fullLive["detailsJSON"] as? String == details && fullLive["values"] == nil,
      "Full details change was coupled to core revision")
    let sameDetails = try liveRequest(live.revision, detailsRevision: detailDigest)
    try check(
      sameDetails["detailsJSON"] == nil
        && sameDetails["detailsRevision"] as? String == detailDigest,
      "Unchanged details were resent")
    try check(live.fields.first?.value == "18446744073709551615", "Large integer lost precision")
    do {
      _ = try RawBatteryField.decode(details + " ", revision: detailDigest)
      fatalError("Tampered details accepted")
    } catch {}
    let unchangedLive = try liveRequest(live.revision)
    try check(
      unchangedLive["values"] == nil && unchangedLive["acquiredAt"] != nil,
      "Unchanged snapshot resent values or lost acquisition time")
    server.liveBattery.set(nil, for: mobilePhysicalID)
    let staleLive = try liveRequest(live.revision)
    try check(
      staleLive["state"] as? String == "stale" && staleLive["values"] == nil,
      "Acquisition failure appeared as a new current value")
    _ = try liveRequest(sealed: false)
    let savedCompanion = try Data(contentsOf: Collector.stateURL)
    try check(
      !String(decoding: savedCompanion, as: UTF8.self)
        .contains("DesignCapacity"), "Live values entered persisted companion state")
    let replayFile = Collector.root.appendingPathComponent("transfer-replay.json")
    let persistedReplay = try Data(contentsOf: replayFile)
    try check(
      String(decoding: persistedReplay, as: UTF8.self).contains(secureNonce.uuidString)
        && String(decoding: persistedReplay, as: UTF8.self).contains(mobilePhysicalID.uuidString),
      "Sealed transfer replay state was not persisted")
    let secureReplay = try request(
      endpoint, hostID: hostID, device: v3Paired,
      nonce: secureNonce, expectNoResponse: true, sealed: true)
    try check(secureReplay.isEmpty, "Sealed request replay was accepted")
    let stale = try request(
      endpoint, hostID: hostID, device: v3Paired,
      expectNoResponse: true, sealed: true,
      issuedAt: Int64(Date().timeIntervalSince1970) - 3600)
    try check(stale.isEmpty, "Expired sealed request was accepted")
    let downgraded = try request(
      endpoint, hostID: hostID, device: v3Paired,
      expectNoResponse: true)
    try check(downgraded.isEmpty, "Upgraded pairing accepted plaintext transfer")
    try server.revoke(device.physicalDeviceID)
    let afterRevocation = Collector.loadState()
    try check(
      afterRevocation.devices.contains(where: { $0.physicalDeviceID == mobilePhysicalID })
        && afterRevocation.revokedDevices.contains(where: {
          $0.physicalDeviceID == device.physicalDeviceID
        }), "Removing one pairing affected another device")
    let revokedNonce = UUID()
    let removal = try opened(
      request(
        endpoint, hostID: hostID, device: device,
        nonce: revokedNonce), secret: device.secret,
      context: (hostID, device.physicalDeviceID, revokedNonce))
    let removalControl = try JSONSerialization.jsonObject(with: removal.1) as! [String: String]
    try check(
      removal.0.isEmpty && removalControl["type"] == "unpair",
      "Revoked phone did not receive an encrypted removal command")
    let replayedRemoval = try request(
      endpoint, hostID: hostID, device: device,
      nonce: revokedNonce, expectNoResponse: true)
    try check(replayedRemoval.isEmpty, "Revocation command accepted a replayed pull nonce")
    let unpairNonce = UUID()
    let identity =
      "\(hostID.uuidString)|\(device.physicalDeviceID.uuidString)|\(unpairNonce.uuidString)"
    let proof = HMAC<SHA256>.authenticationCode(
      for: Data("unpair|v1|\(identity)".utf8),
      using: SymmetricKey(data: device.secret)
    )
    .map { String(format: "%02x", $0) }.joined()
    let acknowledgment = try request(
      endpoint, hostID: hostID, device: device,
      overridePayload: [
        "type": "unpair", "version": "1",
        "hostID": hostID.uuidString,
        "physicalDeviceID": device.physicalDeviceID.uuidString,
        "nonce": unpairNonce.uuidString, "proof": proof,
      ])
    let acknowledgmentObject =
      try JSONSerialization.jsonObject(with: acknowledgment)
      as! [String: String]
    let expectedAck = HMAC<SHA256>.authenticationCode(
      for: Data("unpair-ack|v1|\(identity)".utf8),
      using: SymmetricKey(data: device.secret)
    )
    .map { String(format: "%02x", $0) }.joined()
    try check(
      acknowledgmentObject["proof"] == expectedAck,
      "Idempotent revocation acknowledgement was not authenticated")
    let badRevocation = try request(
      endpoint, hostID: hostID, device: v3Paired,
      expectNoResponse: true,
      overridePayload: [
        "type": "unpair", "version": "1",
        "hostID": hostID.uuidString,
        "physicalDeviceID": mobilePhysicalID.uuidString,
        "nonce": UUID().uuidString, "proof": String(repeating: "0", count: 64),
      ])
    try check(
      badRevocation.isEmpty
        && Collector.loadState().devices.contains(where: {
          $0.physicalDeviceID == mobilePhysicalID
        }), "Invalid removal proof affected another pairing")
    let mobileNonce = UUID()
    let mobileIdentity =
      "\(hostID.uuidString)|\(mobilePhysicalID.uuidString)|\(mobileNonce.uuidString)"
    let mobileProof = HMAC<SHA256>.authenticationCode(
      for: Data("unpair|v1|\(mobileIdentity)".utf8),
      using: SymmetricKey(data: v3Key)
    )
    .map { String(format: "%02x", $0) }.joined()
    let mobileRemoval = try request(
      endpoint, hostID: hostID, device: v3Paired,
      overridePayload: [
        "type": "unpair", "version": "1",
        "hostID": hostID.uuidString,
        "physicalDeviceID": mobilePhysicalID.uuidString,
        "nonce": mobileNonce.uuidString, "proof": mobileProof,
      ])
    let mobileAnswer = try JSONSerialization.jsonObject(with: mobileRemoval) as! [String: String]
    try check(
      mobileAnswer["type"] == "unpair-ack",
      "Phone-initiated removal was not acknowledged")
    try check(
      !Collector.loadState().devices.contains(where: {
        $0.physicalDeviceID == mobilePhysicalID
      })
        && Collector.loadState().revokedDevices.contains(where: {
          $0.physicalDeviceID == mobilePhysicalID
        }),
      "Phone-initiated removal did not persist on the Mac")
    print("Checking battery log retention, export, and manual resend")
    let storageDevice = PairedDevice(
      udid: "storage-test", name: "Storage Test",
      model: "iPhone18,3", physicalDeviceID: UUID(),
      secret: Data(repeating: 1, count: 32))
    let storageFile = try Collector.directory(for: storageDevice, kind: .host)
      .appendingPathComponent("Analytics-2026-09-29-090000.ips.ca.synced")
    try Data("raw diagnostic bytes".utf8).write(to: storageFile)
    BatteryLogStorage.retainsAfterDelivery = false
    try BatteryLogStorage.archiveAcknowledged(storageFile, device: storageDevice)
    try check(
      !FileManager.default.fileExists(atPath: storageFile.path)
        && BatteryLogStorage.list(devices: [storageDevice]).isEmpty,
      "Immediate-delete mode retained an acknowledged log")
    try Data("raw diagnostic bytes".utf8).write(to: storageFile)
    BatteryLogStorage.retainsAfterDelivery = true
    try BatteryLogStorage.archiveAcknowledged(storageFile, device: storageDevice)
    var stored = BatteryLogStorage.list(devices: [storageDevice])
    try check(
      stored.count == 1 && !stored[0].pending,
      "Keep mode did not archive the acknowledged log")
    let exportFolder = Collector.root.appendingPathComponent("test-export")
    try BatteryLogStorage.export(stored, to: exportFolder)
    try check(
      FileManager.default.fileExists(
        atPath:
          exportFolder
          .appendingPathComponent(storageDevice.physicalDeviceID.uuidString)
          .appendingPathComponent("Host").appendingPathComponent(storageFile.lastPathComponent).path
      ),
      "Battery log export did not preserve the raw file")
    let requeued = try BatteryLogStorage.requeue(stored, devices: [storageDevice])
    try check(
      requeued == 1 && FileManager.default.fileExists(atPath: storageFile.path),
      "Manual resend did not restore the pending queue file")
    stored = BatteryLogStorage.list(devices: [storageDevice])
    try check(stored.count == 2, "Pending and archived copies were not both listed")
    try BatteryLogStorage.archiveAcknowledged(storageFile, device: storageDevice)
    try BatteryLogStorage.delete(stored.filter { !$0.pending })
    try check(
      BatteryLogStorage.list(devices: [storageDevice]).isEmpty,
      "Deleting the archived log left a stored copy")
    BatteryLogStorage.retainsAfterDelivery = false
    print("Checking daily collection stops only after required verified logs exist")
    func dailyRow(_ kind: String, _ source: String?, _ day: String) -> StoredBatteryLog {
      let name = "Analytics-\(day)-090000.ips.ca.synced"
      return StoredBatteryLog(
        id: UUID().uuidString,
        url: URL(fileURLWithPath: "/tmp/\(name)"), deviceID: storageDevice.physicalDeviceID,
        deviceName: storageDevice.name, kind: kind, source: source,
        size: 100_000, storedAt: Date(), pending: true)
    }
    let host = dailyRow("Host", nil, "2026-10-03")
    let firstWatch = dailyRow("Watch", "ProxiedDevice-a1", "2026-10-03")
    let secondWatch = dailyRow("Watch", "ProxiedDevice-b2", "2026-10-02")
    try check(
      BatteryLogStorage.hasRequiredDailyLogs(
        model: "iPad16,6",
        rows: [host], on: "2026-10-03"), "iPad host log did not stop collection")
    try check(
      !BatteryLogStorage.hasRequiredDailyLogs(
        model: "iPhone18,3",
        rows: [host], on: "2026-10-03"), "Unknown Watch state stopped iPhone collection")
    try check(
      !BatteryLogStorage.hasRequiredDailyLogs(
        model: "iPhone18,3",
        rows: [host, firstWatch, secondWatch], on: "2026-10-03"),
      "A second known Watch was ignored")
    try check(
      BatteryLogStorage.hasRequiredDailyLogs(
        model: "iPhone18,3",
        rows: [
          host, firstWatch, secondWatch,
          dailyRow("Watch", "ProxiedDevice-b2", "2026-10-03"),
        ], on: "2026-10-03"),
      "Complete iPhone and Watch logs did not stop collection")
    let receipts = [
      VerifiedBatteryReceipt(kind: "Host", source: nil, day: "2026-10-03"),
      VerifiedBatteryReceipt(kind: "Watch", source: "ProxiedDevice-a1", day: "2026-10-03"),
    ]
    try check(
      BatteryLogStorage.hasRequiredDailyLogs(
        model: "iPhone18,3", rows: [],
        on: "2026-10-03", receipts: receipts),
      "Deleting acknowledged raw files restarted daily collection")
    try check(
      !BatteryLogStorage.hasRequiredDailyLogs(
        model: "iPhone18,3", rows: [],
        on: "2026-10-04", receipts: receipts),
      "Yesterday's acknowledged logs stopped today's collection")
    print("Checking cloud-sharing consent, four recipients, protected source ACK and revocation")
    let peers = (0..<4).map { i in
      PairedDevice(
        udid: "cloud-test-\(i)", name: "Cloud peer \(i)",
        model: i == 1 ? "iPad16,6" : "iPhone18,3", physicalDeviceID: UUID(),
        secret: Data(repeating: UInt8(30 + i), count: 32), confirmedAt: Date())
    }
    let cloudHost = UUID()
    let cloudServer = TransferServer(state: CompanionState(hostID: cloudHost, devices: peers))
    try cloudServer.start()
    _ = try discover(cloudHost.uuidString)
    let cloudEndpoint = NWEndpoint.hostPort(
      host: "127.0.0.1", port: NWEndpoint.Port(rawValue: cloudServer.testListeningPort!)!)
    let scope = String(repeating: "a", count: 64)
    let foreignName = "Analytics-2026-10-08-090000.ips.ca.synced"
    let sourceFile = try Collector.directory(for: peers[1]).appendingPathComponent(
      "Host/" + foreignName)
    try FileManager.default.createDirectory(
      at: sourceFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    let foreignBytes = Data("cloud-origin-iPad-only".utf8)
    try foreignBytes.write(to: sourceFile)
    func cloudRequest(
      _ i: Int, scope: String?, policy: Bool = false, ack: String = "",
      offer: (token: String, digest: String, decision: String)? = nil, sourceIdentity: Bool = true
    ) throws -> (String, Data) {
      let nonce = UUID()
      var extra = ["cloudSharingVersion": "1", "cloudSharingScope": scope ?? ""]
      if sourceIdentity { extra["logSourceIdentityVersion"] = "1" }
      if policy { extra["cloudSharingOnly"] = "1" }
      return try opened(
        request(
          cloudEndpoint, hostID: cloudHost, device: peers[i], nonce: nonce,
          ack: ack, offerEnabled: !policy, offer: offer, sealed: true, extra: extra),
        secret: peers[i].secret, context: (cloudHost, peers[i].physicalDeviceID, nonce))
    }
    _ = try cloudRequest(0, scope: scope, policy: true)
    let beforeSource = try cloudRequest(0, scope: scope)
    try check(
      beforeSource.0.isEmpty
        && (try JSONSerialization.jsonObject(with: beforeSource.1) as? [String: String])?["type"]
          != "file-offer",
      "Source without consent was shared")
    _ = try cloudRequest(1, scope: scope, policy: true)
    let identityPolicy = try cloudRequest(0, scope: scope, policy: true)
    let identityControl = try JSONDecoder().decode([String: String].self, from: identityPolicy.1)
    let sourceModels = try JSONDecoder().decode(
      [String: String].self,
      from: Data(identityControl["sourceModels"]!.utf8))
    try check(
      sourceModels[peers[1].physicalDeviceID.uuidString] == peers[1].model,
      "Previously delivered logs cannot discover their authenticated originating model")
    try check(
      sourceModels[peers[2].physicalDeviceID.uuidString] == nil,
      "Unconsented source model leaked in identity policy")
    let legacyRecipient = try cloudRequest(0, scope: scope, sourceIdentity: false)
    try check(
      (try JSONSerialization.jsonObject(with: legacyRecipient.1) as? [String: String])?["type"]
        != "file-offer",
      "Old recipient received foreign logs without source identity support")
    let foreignOffer = try cloudRequest(0, scope: scope)
    let offeredJSON = try JSONSerialization.jsonObject(with: foreignOffer.1) as! [String: String]
    try check(offeredJSON["sourceModel"] == peers[1].model, "Shared offer used the recipient model")
    let foreignToken = offeredJSON["token"]!
    let foreignDigest = offeredJSON["sha256"]!
    try check(
      CloudSharedLogToken.parse(foreignToken)?.origin == peers[1].physicalDeviceID,
      "Foreign offer lost the original device identity")
    let body = try cloudRequest(0, scope: scope, offer: (foreignToken, foreignDigest, "send"))
    try check(body.0 == foreignToken && body.1 == foreignBytes, "Foreign body was not delivered")
    _ = try cloudRequest(0, scope: scope, ack: foreignToken)
    try check(
      FileManager.default.fileExists(atPath: sourceFile.path)
        && !Collector.delivered(for: peers[1]).contains("Host::" + foreignName),
      "Foreign ACK consumed the source queue")
    _ = try cloudRequest(2, scope: scope, policy: true)
    let thirdOffer = try cloudRequest(2, scope: scope)
    try check(
      (try JSONSerialization.jsonObject(with: thirdOffer.1) as? [String: String])?["token"]
        == foreignToken,
      "One recipient ACK suppressed another recipient")
    _ = try cloudRequest(2, scope: scope, offer: (foreignToken, foreignDigest, "have"))
    try check(
      FileManager.default.fileExists(atPath: sourceFile.path),
      "Foreign preflight-have deleted source")
    let fourth = try cloudRequest(3, scope: String(repeating: "b", count: 64))
    try check(
      (try JSONSerialization.jsonObject(with: fourth.1) as? [String: String])?["type"]
        != "file-offer",
      "Different Apple Account received a source log")
    _ = try cloudRequest(1, scope: nil, policy: true)
    let revoked = try cloudRequest(3, scope: scope, offer: (foreignToken, foreignDigest, "send"))
    try check(
      revoked.0.isEmpty && revoked.1 != foreignBytes,
      "Source OFF did not revoke an outstanding offer")
    _ = try cloudRequest(3, scope: scope, ack: foreignToken)
    try check(
      FileManager.default.fileExists(atPath: sourceFile.path), "Revoked ACK removed a source file")
    print("Checking current-value sharing is consent-scoped and independent of raw logs")
    cloudServer.liveBattery.set(live, for: peers[1].physicalDeviceID)
    func sharedLive(_ recipient: Int, _ source: Int, consent: String?, deny: Bool = false) throws
      -> [String: Any]
    {
      let nonce = UUID()
      let extra = [
        "liveBatteryVersion": "1", "liveBatterySharedVersion": "1",
        "liveBatterySourceID": peers[source].physicalDeviceID.uuidString,
        "cloudSharingVersion": "1", "cloudSharingScope": consent ?? "",
      ]
      let wire = try request(
        cloudEndpoint, hostID: cloudHost, device: peers[recipient],
        nonce: nonce, expectNoResponse: deny, sealed: true, extra: extra)
      if deny {
        try check(wire.isEmpty, "Unauthorized current values returned")
        return [:]
      }
      let plain = try opened(
        wire, secret: peers[recipient].secret,
        context: (cloudHost, peers[recipient].physicalDeviceID, nonce))
      try check(plain.0.isEmpty, "Current values were returned as a file")
      return try JSONSerialization.jsonObject(with: plain.1) as! [String: Any]
    }
    _ = try sharedLive(0, 1, consent: scope, deny: true)  // Source currently OFF.
    _ = try cloudRequest(1, scope: scope, policy: true)
    let ownWithManifest = try sharedLive(0, 0, consent: scope)
    let sources = ownWithManifest["sources"] as? [[String: String]] ?? []
    try check(
      sources.contains { $0["physicalDeviceID"] == peers[1].physicalDeviceID.uuidString },
      "Eligible source absent from manifest")
    let sharedCurrent = try sharedLive(0, 1, consent: scope)
    try check(
      sharedCurrent["sourcePhysicalDeviceID"] as? String == peers[1].physicalDeviceID.uuidString
        && sharedCurrent["values"] != nil && sharedCurrent["sharedVersion"] as? Int == 1,
      "Same-account recipient lost source current values")
    _ = try sharedLive(0, 1, consent: nil, deny: true)
    _ = try sharedLive(0, 1, consent: String(repeating: "c", count: 64), deny: true)
    _ = try sharedLive(0, 0, consent: nil)  // Own values still available without iCloud.
    try check(
      FileManager.default.fileExists(atPath: sourceFile.path),
      "Current-value request consumed a raw log")
    let audit = SupportDiagnostics.logText(
      for: String(SupportDiagnostics.localTime(Date()).prefix(10)))
    try check(
      audit.contains("Cloud sharing: source=") && audit.contains("recipient=")
        && audit.contains("decision="), "Sharing decisions cannot be traced")
    try check(
      audit.contains("Transfer trace:") && audit.contains("elapsedMs="), "Transfer timing missing")
    try check(!audit.contains(scope), "Cloud account scope leaked into support logs")
    BatteryLogStorage.retainsAfterDelivery = true
    BatteryLogStorage.compressionEnabled = true
    let archivedBytes = foreignBytes + Data([0, 255])
    try archivedBytes.write(to: sourceFile)
    let archivedDigest = RawBatteryField.sha256Hex(archivedBytes)
    try BatteryLogStorage.archiveAcknowledged(sourceFile, device: peers[1])
    for packed in [false, true] {
      if packed {
        try BatteryLogStorage.compactArchives(devices: [peers[1]])
      }
      let recipient = packed ? 0 : 3
      let row = BatteryLogStorage.list(for: peers[1]).first
      try check(row?.isCompressed == true && (row?.packFileName != nil) == packed,
        "共有元を単体またはパックで保管")
      let offer = try cloudRequest(recipient, scope: scope)
      let json = try JSONDecoder().decode([String: String].self, from: offer.1)
      try check(json["token"] == foreignToken && json["sha256"] == archivedDigest,
        "圧縮保管後も原本のダイジェストで共有")
      let reply = try cloudRequest(recipient, scope: scope, offer: (foreignToken, archivedDigest, "send"))
      try check(reply.0 == foreignToken && reply.1 == archivedBytes, "圧縮保管後の暗号化転送")
      _ = try cloudRequest(recipient, scope: scope, ack: foreignToken)
      let next = try cloudRequest(recipient, scope: scope)
      try check((try JSONSerialization.jsonObject(with: next.1) as? [String: Any])?["token"] == nil
        && BatteryLogStorage.list(for: peers[1]).count == 1, "共有 ACK が原本を消さず再配信を抑止")
    }
    BatteryLogStorage.retainsAfterDelivery = false
    print("PASS: 単体とパックからの暗号化共有と ACK")
    let leases = CloudLogSharing()
    let clock = Date()
    leases.update(peers[0].physicalDeviceID, scope: scope, now: clock)
    leases.update(peers[1].physicalDeviceID, scope: scope, now: clock)
    let parsedToken = CloudSharedLogToken.parse(foreignToken)!
    try check(
      leases.eligible(
        parsedToken, recipient: peers[0].physicalDeviceID, devices: peers, now: clock),
      "Fresh same-account grants failed")
    try check(
      !leases.eligible(
        parsedToken, recipient: peers[0].physicalDeviceID, devices: peers,
        now: clock.addingTimeInterval(900)), "Expired consent survived")
    try check(
      !leases.eligible(
        parsedToken, recipient: peers[0].physicalDeviceID, devices: [peers[0]], now: clock),
      "Unpaired source remained eligible")
    try check(
      CloudSharedLogToken.parse(
        "Shared::" + scope + "::" + peers[1].physicalDeviceID.uuidString
          + "::Host::../Analytics-a.ips.ca.synced") == nil,
      "Shared token accepted path traversal")
    if let udid = ProcessInfo.processInfo.environment["MOCHILOG_DIRECT_DEVICE_ID"],
      let address = ProcessInfo.processInfo.environment["MOCHILOG_DIRECT_DEVICE_IP"]
    {
      let probe = PairedDevice(
        udid: udid, name: "Direct RSD probe", model: "iPad",
        physicalDeviceID: UUID(), secret: Data(repeating: 0, count: 32),
        manualAddress: address)
      let report = try Collector.collect(probe)
      try check(
        report.failed == 0 && report.saved + report.skipped > 0,
        "Direct RSD collection did not finish: \(report.lastError ?? "no files")")
      print(
        "PASS: direct RSD real device collection saved \(report.saved), skipped \(report.skipped)")
    }
    print("Checking automatic one-time archive repair requeue and idempotency")
    let repairDevice = PairedDevice(
      udid: "repair-archive-device",
      name: "Repair Test iPhone",
      model: "iPhone18,3",
      physicalDeviceID: UUID(),
      secret: Data(repeating: 0x42, count: 32)
    )
    let repairArchiveHostDir = BatteryLogStorage.archiveRoot
      .appendingPathComponent(repairDevice.physicalDeviceID.uuidString)
      .appendingPathComponent("Host")
    try FileManager.default.createDirectory(
      at: repairArchiveHostDir, withIntermediateDirectories: true)
    let sampleArchiveFile = repairArchiveHostDir.appendingPathComponent(
      "Analytics-2026-12-03-090003.ips.ca.synced")
    try Data("sample-analytics".utf8).write(to: sampleArchiveFile, options: .atomic)
    let firstRepairCount = try BatteryLogStorage.requeueArchiveForRepairIfNeeded(
      for: repairDevice, version: "1")
    try check(firstRepairCount == 1, "初回はアーカイブ内の1件が自動再送キューへ積まれること")
    let queuedRepairFile = try Collector.directory(for: repairDevice)
      .appendingPathComponent("Host")
      .appendingPathComponent("Analytics-2026-12-03-090003.ips.ca.synced")
    try check(
      FileManager.default.fileExists(atPath: queuedRepairFile.path)
        && FileManager.default.fileExists(atPath: queuedRepairFile.path + ".force-resend")
        && FileManager.default.fileExists(atPath: queuedRepairFile.path + ".auto-repair"),
      "キュー先ファイルと.force-resend/.auto-repairマーカーが作成されていること")
    let secondRepairCount = try BatteryLogStorage.requeueArchiveForRepairIfNeeded(
      for: repairDevice, version: "1")
    try check(secondRepairCount == 0, "2回目以降は完了マーカーにより再投入されないこと")
    try checkDualCellRepair()

    // H12回帰テスト: archiveAcknowledged が Watch/<file>・Host/<source>/<file>・フラット<file> をすべて受理すること
    let repairQueueRoot = try Collector.directory(for: repairDevice)
    let legacyQueuePaths = [
      "Watch/Analytics-2026-12-04-090004.ips.ca.synced",
      "Host/ProxiedDevice-abcdef01/Analytics-2026-12-05-090005.ips.ca.synced",
      "Analytics-2026-12-06-090006.ips.ca.synced",
    ]
    for rel in legacyQueuePaths {
      let target = repairQueueRoot.appendingPathComponent(rel)
      try FileManager.default.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("queued-log".utf8).write(to: target, options: .atomic)
      try BatteryLogStorage.archiveAcknowledged(target, device: repairDevice)
      try check(
        !FileManager.default.fileExists(atPath: target.path),
        "正当なキュー階層 \(rel) が archiveAcknowledged 後にクリーンに処理されること")
    }

    print("Checking corrupt replay recovery and expiry fence")
    let corrupt = Data("incomplete replay ledger".utf8)
    try corrupt.write(to: replayFile, options: .atomic)
    let recoveryState = Collector.loadState()
    let recovered = TransferServer(state: recoveryState)
    let blocked = try request(
      endpoint, hostID: hostID, device: v3Paired, nonce: secureNonce,
      sealed: true, prepare: recovered.testPrepareResponse)
    try check(blocked.isEmpty, "Recovery accepted an envelope from the previous replay window")
    let recoveredLegacy = try request(
      endpoint, hostID: hostID, device: v3Paired, prepare: recovered.testPrepareResponse)
    try check(recoveredLegacy.isEmpty, "Recovery allowed an existing device to downgrade")
    let quarantine = try FileManager.default.contentsOfDirectory(
      at: Collector.root, includingPropertiesForKeys: nil
    ).first { $0.lastPathComponent.hasPrefix("transfer-replay.json.corrupt-") }
    let retainedCorruption = try quarantine.map { try Data(contentsOf: $0) }
    try check(retainedCorruption == corrupt, "Corrupt ledger was not preserved")

    let recoveredData = try Data(contentsOf: replayFile)
    guard var recoveredJSON = try JSONSerialization.jsonObject(with: recoveredData) as? [String: Any],
      let fence = recoveredJSON["acceptIssuedAfter"] as? Int64
    else { throw TestFailure.failed("Recovery did not persist a replay fence") }
    let currentSecond = Int64(Date().timeIntervalSince1970)
    try check(fence >= currentSecond + 290, "Replay fence did not cover the allowed clock skew")
    // Simulate passage of the expiry window without a five-minute test delay.
    recoveredJSON["acceptIssuedAfter"] = currentSecond - 1
    try JSONSerialization.data(withJSONObject: recoveredJSON).write(to: replayFile, options: .atomic)
    let resumed = TransferServer(state: recoveryState)
    let fresh = try request(
      endpoint, hostID: hostID, device: v3Paired, sealed: true,
      prepare: resumed.testPrepareResponse)
    try check(!fresh.isEmpty, "Fresh encrypted transfers did not resume")

    print(
      "PASS: authenticated transfer, replay rejection, host/Watch separation, acknowledgements, diagnostics, and repeat pull"
    )
  }
}

private func checkDualCellRepair() throws {
  let single = #"{"BatteryPackID":0}"#
  let dual = #"{"BatteryPackID":1}"#
  let cases: [(model: String, newestFirst: [String], expected: Int)] = [
    ("iPhone19,4", [single], 1),
    ("iPhone17,1", [single], 0),
    ("iPhone20,1", [single, single, dual, single], 4),
    ("iPad99,1", [#"{"BatteryPackID": 1}"#], 1),
    ("iPhone20,2", [single, single, #"{"BatteryPackID":10}"#, dual], 0),
  ]
  let devices = cases.map {
    PairedDevice(
      udid: "repair-\($0.model)", name: $0.model, model: $0.model, physicalDeviceID: UUID(),
      secret: Data(repeating: 0x43, count: 32), confirmedAt: Date())
  }
  let hostID = UUID()
  let server = TransferServer(state: CompanionState(hostID: hostID, devices: devices))
  try server.start()
  _ = try discover(hostID.uuidString)
  let endpoint = NWEndpoint.hostPort(
    host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.testListeningPort!)!)
  let manager = FileManager.default
  for (device, fixture) in zip(devices, cases) {
    let id = device.physicalDeviceID.uuidString
    let archive = BatteryLogStorage.archiveRoot.appendingPathComponent(id + "/Host")
    try manager.createDirectory(at: archive, withIntermediateDirectories: true)
    let now = Date()
    for (index, log) in fixture.newestFirst.enumerated() {
      let file = archive.appendingPathComponent(
        "Analytics-2026-12-0\(index + 1)-090000.ips.ca.synced")
      try Data(log.utf8).write(to: file)
      try manager.setAttributes(
        [.modificationDate: now.addingTimeInterval(-Double(index))], ofItemAtPath: file.path)
    }
    let marker = Collector.root.appendingPathComponent("archive-repair-v2-\(id).json")
    func pull(sealed: Bool = true) throws -> [String: Any] {
      let nonce = UUID()
      let response = try opened(
        request(
          endpoint, hostID: hostID, device: device, nonce: nonce, offerEnabled: true,
          sealed: sealed, extra: ["dualCellRepairVersion": "1"]),
        secret: device.secret, context: (hostID, device.physicalDeviceID, nonce))
      let control = try JSONSerialization.jsonObject(with: response.1) as? [String: Any]
      try check(
        response.0.isEmpty && control?["dualCellRepairVersion"] as? String == "1"
          && control?["reimportRepairVersion"] as? String == "1",
        "修復の両バージョンを応答に含めること")
      return control ?? [:]
    }

    if device.model == "iPhone19,4" {
      try check(try BatteryLogStorage.requeueArchiveForRepairIfNeeded(for: device) == 1, "v1 の初回投入")
      for file in try Collector.pending(for: device) {
        try BatteryLogStorage.archiveAcknowledged(file, device: device)
      }
      _ = try pull(sealed: false)
      try check(
        try Collector.pending(for: device).isEmpty && !manager.fileExists(atPath: marker.path),
        "要求全体が認証されていない場合は v2 を実行しないこと")
    } else if device.model == "iPhone20,1" {
      // 同名ファイルでキューの作成を妨げ、失敗後の通常応答と次回の再試行を確認する。
      let blocked = try Collector.directory(for: device).appendingPathComponent("Host")
      try Data().write(to: blocked)
      let reply = try pull()
      try check(
        reply["pendingFiles"] as? Int == 0 && !manager.fileExists(atPath: marker.path),
        "再投入に失敗したときは完了扱いにせず、通常の応答を返すこと")
      try manager.removeItem(at: blocked)
    }

    let offer = try pull()
    let queued = try Collector.pending(for: device)
    let result = try JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as? [String: Any]
    let attributes = try manager.attributesOfItem(atPath: marker.path)
    try check(
      result?["version"] as? String == "2" && result?["requeued"] as? Int == fixture.expected
        && attributes[.posixPermissions] as? Int == 0o600 && queued.count == fixture.expected,
      "\(device.model) の v2 完了マーカーと再投入件数が一致すること")
    if fixture.expected > 0 {
      try check(
        offer["type"] as? String == "file-offer" && offer["force"] as? String == "true"
          && offer["repairMode"] as? String == "true",
        "自動修復の強制再送として通知すること")
      for file in queued {
        try check(
          manager.fileExists(atPath: file.path + ".force-resend")
            && manager.fileExists(atPath: file.path + ".auto-repair"),
          "再投入した全件に両方のマーカーが付くこと")
        try BatteryLogStorage.archiveAcknowledged(file, device: device)
      }
    } else {
      try check(offer["type"] as? String != "file-offer", "対象外の端末へ再送しないこと")
      // 完了後に判定材料が変わっても、再走査して再投入しないこと。
      let newLog = archive.appendingPathComponent("Analytics-2026-12-10-090000.ips.ca.synced")
      try Data(dual.utf8).write(to: newLog)
    }
    let repeatPull = try pull()
    try check(
      try repeatPull["type"] as? String != "file-offer" && Collector.pending(for: device).isEmpty
        && BatteryLogStorage.requeueArchiveForDualCellRepairIfNeeded(for: device) == 0,
      "\(device.model) の v2 完了後の再投入は 0 件であること")
  }
  print("PASS: マルチセル修復の対象判定、強制再送、完了後の再接続")
}

private func checkPairedDevice(_ udid: String, key: Data) throws -> PairedDevice {
  let state = Collector.loadState()
  guard let device = state.devices.first(where: { $0.udid == udid }) else {
    throw TestFailure.failed("Confirmed device was not stored")
  }
  try check(device.secret == key, "Keychain did not retain the derived pairing key")
  let metadata = try String(contentsOf: Collector.stateURL, encoding: .utf8)
  try check(!metadata.contains("\"secret\""), "Derived key leaked into JSON metadata")
  return device
}
