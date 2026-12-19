import CryptoKit
import Darwin
import Foundation
import Network

private struct PullRequest: Decodable {
  let hostID: UUID
  let physicalDeviceID: UUID
  let nonce: UUID
  let ack: String?
  let mac: String
  let version: String?
  let presence: String?
  let presenceMAC: String?
  let clientDiagnosticsBox: String?
  let diagnosticAddressVersion: String?
  let diagnosticAddresses: String?
  let dailyPauseUntil: String?
  let dailyPauseMAC: String?
  let dailyResumeMAC: String?
  let liveBatterySourceID: UUID?
  let liveBatterySharedVersion: String?
  let liveBatteryVersion: String?
  let liveBatteryRevision: String?
  let liveBatteryDetailsVersion: String?
  let liveBatteryDetailsRevision: String?
  let liveBatteryRefresh: String?
  let localDiagnosticsPairing: String?
  let cloudSharingVersion: String?
  let logSourceIdentityVersion: String?
  let reimportRepairVersion: String?
  let dualCellRepairVersion: String?
  let cloudSharingScope: String?
  let cloudSharingOnly: String?
  let offerVersion: String?
  let offerMAC: String?
  let offerToken: String?
  let offerDigest: String?
  let offerDecision: String?
  let offerDecisionMAC: String?
}

private struct SealedPullRequest: Decodable {
  let version: String
  let hostID: UUID
  let physicalDeviceID: UUID
  let nonce: UUID
  let issuedAt: Int64
  let box: String
}

private struct ReplayState: Codable {
  var used: [UUID: Date] = [:]
  var upgraded: Set<UUID> = []
  var acceptIssuedAfter: Int64?
}

private struct PreparedResponse {
  let data: Data
  let deviceID: UUID
  var requestID: UUID? = nil
  var file: String = "control"
}

struct PairingInvitation {
  let sessionID: UUID
  let hostID: UUID
  let udid: String
  let physicalDeviceID: UUID
  let existingPhysicalDeviceID: UUID?
  let model: String
  let publicKey: Data
  let code: String
  let lanAddresses: [String]
  let lanPort: UInt16
  let tailnetAddress: String?
  let tailnetPort: UInt16?
}

private struct PairingRequest: Decodable {
  let type: String
  let sessionID: UUID
  let clientPublicKey: String
  let confirmationMAC: String?
  let version: String?
  let physicalDeviceID: UUID?
}

private struct RevocationRequest: Decodable {
  let type: String
  let version: String
  let hostID: UUID
  let physicalDeviceID: UUID
  let nonce: UUID
  let proof: String
}

private struct PairingSession {
  let invitation: PairingInvitation
  let selected: ConnectedDevice
  let privateKey: Curve25519.KeyAgreement.PrivateKey
  let expiresAt: Date
  var clientPublicKey: Data?
  var key: Data?
  var attempts = 0
  var confirmed = false
  var negotiatedPhysicalDeviceID: UUID?
  var negotiatedVersion: String?
}

/// Local-only, authenticated pull server. The full filename and log are encrypted.
final class TransferServer: @unchecked Sendable {
  #if TRANSFER_TESTING
    static let servicePort: NWEndpoint.Port = .any
  #else
    static let servicePort: NWEndpoint.Port = 54555
  #endif
  static let tailnetPort: UInt16 = 54557
  private let queue = DispatchQueue(label: "net.ryuya-dev.MochiLog.mac-transfer")
  private var listener: NWListener?
  private var pathMonitor: NWPathMonitor?
  private var tailnetReadSource: DispatchSourceRead?
  private var tailnetAddress: String?
  private var activeTailnetClients = 0
  private var listenerRestartAttempts = 0
  private var listenerRestartWorkItem: DispatchWorkItem?
  private var liveBatteryPeerAddresses: [UUID: (address: String, at: Date)] = [:]
  private static let liveBatteryPeerTTL: TimeInterval = 10 * 60
  func liveBatteryPeerAddress(for id: UUID) -> String? {
    queue.sync {
      guard let entry = liveBatteryPeerAddresses[id],
        Date().timeIntervalSince(entry.at) <= Self.liveBatteryPeerTTL
      else { return nil }
      return entry.address
    }
  }
  private var state: CompanionState
  private var replayState: ReplayState?
  private var activeLANConnections: [ObjectIdentifier: NWConnection] = [:]
  private var activeLANWrites: [ObjectIdentifier: TransferWriteLoop] = [:]
  private var announcementRevision = 0
  private var pairingSession: PairingSession?
  private var pairingAuditEvents = 0
  private var pairingSendFailures = 0
  private let cloudSharing = CloudLogSharing()
  let liveBattery = LiveBatteryCache()
  var onLiveBatteryRequested: ((UUID, Bool) -> Void)?
  var onStatus: ((String) -> Void)?
  var onConfirmed: ((UUID) -> Void)?
  var onAuthenticatedRequest: ((UUID, Date) -> Void)?
  var onAppPresence: ((UUID, Bool, Date) -> Void)?
  var onTransferActivity: ((UUID, Bool) -> Void)?
  var onPairingCompleted: (() -> Void)?
  var onPairingRevoked: (() -> Void)?
  var onLegacyClient: ((UUID) -> Void)?
  var onSecureClient: ((UUID) -> Void)?

  init(state: CompanionState) {
    self.state = state
    let url = Collector.root.appendingPathComponent("transfer-replay.json")
    if !FileManager.default.fileExists(atPath: url.path) {
      replayState = ReplayState()
    } else {
      do {
        let data = try Data(contentsOf: url)
        do {
          replayState = try JSONDecoder().decode(ReplayState.self, from: data)
        } catch is DecodingError {
          let backup = url.appendingPathExtension("corrupt-\(UUID().uuidString)")
          try FileManager.default.copyItem(at: url, to: backup)
          // Previously accepted envelopes can be dated up to five minutes ahead.
          let fence = Int64(ceil(Date().timeIntervalSince1970)) + Self.secureReplayWindow
          let recovered = ReplayState(
            upgraded: Set((state.devices + state.revokedDevices).map(\.physicalDeviceID)),
            acceptIssuedAfter: fence)
          if saveReplayState(recovered) {
            SupportDiagnostics.record("Replay state recovered; authenticated transfers resume after the previous request window expires")
          }
        }
      } catch {
        SupportDiagnostics.record("Replay state could not be restored: \(error.localizedDescription)")
      }
    }
  }

  private func saveReplayState(_ value: ReplayState) -> Bool {
    let url = Collector.root.appendingPathComponent("transfer-replay.json")
    do {
      try JSONEncoder().encode(value).write(to: url, options: .atomic)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600],
        ofItemAtPath: url.path)
      replayState = value
      return true
    } catch {
      let message = "Replay protection could not be saved: \(error.localizedDescription)"
      SupportDiagnostics.record(message)
      onStatus?(message)
      return false
    }
  }

  func update(state: CompanionState) { queue.async { self.state = state } }

  /// 手動IP設定をサーバー管理下の最新 state に原子的に反映・保存して返す
  func setManualAddress(_ address: String?, forUDID udid: String) throws -> CompanionState {
    try queue.sync {
      guard let index = state.devices.firstIndex(where: { $0.udid == udid }) else {
        return state
      }
      var updated = state
      updated.devices[index].manualAddress = address
      try Collector.saveState(updated)
      state = updated
      return updated
    }
  }

  func revoke(_ physicalDeviceID: UUID) throws {
    try queue.sync {
      guard
        let index = state.devices.firstIndex(where: {
          $0.physicalDeviceID == physicalDeviceID
        })
      else { return }
      var updated = state
      let device = updated.devices.remove(at: index)
      updated.revokedDevices.removeAll { $0.physicalDeviceID == physicalDeviceID }
      // Keychain 鍵が欠損した端末は解除通知を送れないため revokedDevices へ移さず破棄する
      if device.secret.count == 32 {
        updated.revokedDevices.append(device)
      }
      try Collector.saveState(updated)
      state = updated
      onPairingRevoked?()
    }
  }

  /// 表示中のペアリングセッションを即座に無効化する
  func cancelPairing() {
    queue.sync {
      pairingSession = nil
    }
  }

  func beginPairing(for selected: ConnectedDevice, existing: PairedDevice?) -> PairingInvitation? {
    queue.sync {
      guard let listener, case .ready = listener.state, let port = listener.port else {
        SupportDiagnostics.record("PC pairing: QR invitation withheld; listener not ready")
        return nil
      }
      let privateKey = Curve25519.KeyAgreement.PrivateKey()
      let wifiInterfaces = Set(
        pathMonitor?.currentPath.availableInterfaces.filter { $0.type == .wifi }.map(\.name) ?? [])
      let routes = Self.localIPv4Addresses(wifiInterfaces: wifiInterfaces)
      let invitation = PairingInvitation(
        sessionID: UUID(), hostID: state.hostID, udid: selected.udid,
        physicalDeviceID: existing?.physicalDeviceID ?? UUID(),
        existingPhysicalDeviceID: existing?.physicalDeviceID, model: selected.model,
        publicKey: privateKey.publicKey.rawRepresentation,
        code: String(format: "%06d", Int.random(in: 0...999_999)),
        lanAddresses: routes.lan, lanPort: port.rawValue,
        tailnetAddress: tailnetAddress,
        tailnetPort: tailnetAddress == nil ? nil : Self.tailnetPort)
      pairingAuditEvents = 0
      pairingSendFailures = 0
      SupportDiagnostics.record(
        "PC pairing: QR invitation created; session=\(invitation.sessionID.uuidString), lanRoutes=\(routes.lan.count), tailnet=\(tailnetAddress != nil)"
      )
      pairingSession = PairingSession(
        invitation: invitation, selected: selected,
        privateKey: privateKey, expiresAt: Date().addingTimeInterval(180))
      return invitation
    }
  }

  func announceQueuedFiles() {
    queue.async {
      self.announcementRevision &+= 1
      self.publishReachableAddresses()
    }
  }

  var activeTailnetAddress: String? { queue.sync { tailnetAddress } }

  func start() throws {
    try startListenerLocked()
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      NetworkAccessDiagnostics.shared.recordPath(path, component: "pc-path")
      self?.publishReachableAddresses()
    }
    pathMonitor = monitor
    monitor.start(queue: queue)
  }

  /// NWListener を生成・開始する（初回起動・障害自動復旧・スリープ復帰共通）
  private func startListenerLocked() throws {
    listenerRestartWorkItem?.cancel()
    listenerRestartWorkItem = nil
    listener?.stateUpdateHandler = nil
    listener?.newConnectionHandler = nil
    listener?.cancel()

    let newListener = try NWListener(using: .tcp, on: Self.servicePort)
    newListener.service = NWListener.Service(
      name: state.hostID.uuidString,
      type: "_mochilog._tcp")
    newListener.newConnectionHandler = { [weak self] connection in
      self?.handle(connection)
    }
    newListener.stateUpdateHandler = { [weak self, weak newListener] status in
      guard let self, let current = newListener, self.listener === current else { return }
      NetworkAccessDiagnostics.shared.record(
        component: "pc-listener",
        state: String(describing: status).components(separatedBy: "(").first ?? "unknown")
      switch status {
      case .ready:
        self.listenerRestartAttempts = 0
        SupportDiagnostics.record("PC pairing: listener ready")
        self.publishReachableAddresses()
        self.onStatus?(MacTransferL10n.text("mt_m_15"))
      case .failed(let error):
        let problem = error as NSError
        SupportDiagnostics.record(
          "PC pairing: listener failed; domain=\(problem.domain), code=\(problem.code)")
        let failure = PCConnectionFailure.classify(error, phase: "listener")
        SupportDiagnostics.record("PC connection failure: " + failure.diagnosticDescription)
        self.onStatus?(MacTransferL10n.text(failure.messageKey))
        self.scheduleListenerRestartLocked()
      default: break
      }
    }
    self.listener = newListener
    newListener.start(queue: queue)
  }

  /// NWListener が .failed になった際に指数バックオフで自動再起動する
  private func scheduleListenerRestartLocked() {
    listenerRestartWorkItem?.cancel()
    let delay = min(30.0, pow(2.0, Double(min(listenerRestartAttempts, 4))) * 2.0)
    listenerRestartAttempts += 1
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      do {
        SupportDiagnostics.record(
          "PC pairing: restarting listener after failure; attempt=\(self.listenerRestartAttempts)"
        )
        try self.startListenerLocked()
      } catch {
        SupportDiagnostics.record(
          "PC pairing: listener restart failed; error=\(error.localizedDescription)")
        self.scheduleListenerRestartLocked()
      }
    }
    listenerRestartWorkItem = item
    queue.asyncAfter(deadline: .now() + delay, execute: item)
  }

  /// macOS スリープ復帰後にリスナー状態確認と到達可能アドレスの再広告を行う
  func ensureListeningAfterWake() {
    queue.async { [weak self] in
      guard let self else { return }
      if let listener = self.listener, case .ready = listener.state {
        self.announcementRevision &+= 1
        self.publishReachableAddresses(forceTailnet: true)
        return
      }
      self.updateTailnetSocket(address: self.tailnetAddress, force: true)
      self.listenerRestartAttempts = 0
      do {
        SupportDiagnostics.record("PC pairing: rebuilding listener after system wake")
        try self.startListenerLocked()
      } catch {
        SupportDiagnostics.record(
          "PC pairing: wake listener rebuild failed; error=\(error.localizedDescription)")
        self.scheduleListenerRestartLocked()
      }
    }
  }

  private func publishReachableAddresses(forceTailnet: Bool = false) {
    guard let listener, let port = listener.port else { return }
    let wifiInterfaces = Set(
      pathMonitor?.currentPath.availableInterfaces
        .filter { $0.type == .wifi }.map(\.name) ?? [])
    let routes = Self.localIPv4Addresses(wifiInterfaces: wifiInterfaces)
    #if !TRANSFER_TESTING
      updateTailnetSocket(address: routes.tailnet.first, force: forceTailnet)
    #endif
    guard !routes.lan.isEmpty || tailnetAddress != nil else { return }
    var fields = [
      "v": "1",
      "port": String(port.rawValue),
      "ipv4": routes.lan.joined(separator: ","),
      "revision": String(announcementRevision),
    ]
    if let tailnetAddress {
      fields["tailnet"] = tailnetAddress
      fields["tailnetPort"] = String(Self.tailnetPort)
    }
    let record = NWTXTRecord(fields)
    listener.service = NWListener.Service(
      name: state.hostID.uuidString,
      type: "_mochilog._tcp", txtRecord: record)
  }

  #if TRANSFER_TESTING
    var testListeningPort: UInt16? { queue.sync { listener?.port?.rawValue } }
    func testPrepareResponse(_ request: Data) -> Data? {
      queue.sync { makeResponse(to: request)?.data }
    }
    func startTestTailnetReceiver() {
      queue.sync { updateTailnetSocket(address: "127.0.0.1") }
    }
  #endif

  static func tailnetIPv4Address() -> String? {
    localIPv4Addresses(wifiInterfaces: []).tailnet.first
  }

  private var tailnetRebindPending = false

  private func updateTailnetSocket(address: String?, force: Bool = false) {
    guard !tailnetRebindPending, force || address != tailnetAddress else { return }
    if let source = tailnetReadSource {
      tailnetReadSource = nil
      tailnetAddress = nil
      tailnetRebindPending = true
      source.cancel()
      return
    }
    guard let address else { return }
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    var option: Int32 = 1
    _ = withUnsafePointer(to: &option) {
      setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, $0, socklen_t(MemoryLayout<Int32>.size))
    }
    var endpoint = sockaddr_in()
    endpoint.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    endpoint.sin_family = sa_family_t(AF_INET)
    endpoint.sin_port = Self.tailnetPort.bigEndian
    let parsed = address.withCString { inet_pton(AF_INET, $0, &endpoint.sin_addr) }
    let bound = withUnsafePointer(to: &endpoint) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard parsed == 1, bound == 0, Darwin.listen(fd, 8) == 0 else {
      Darwin.close(fd)
      onStatus?("Tailscale listener unavailable: \(String(cString: strerror(errno)))")
      return
    }
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self] in
      while true {
        let client = Darwin.accept(fd, nil, nil)
        if client < 0 { break }
        guard let self else {
          Darwin.close(client)
          continue
        }
        guard self.activeTailnetClients < 4 else {
          Darwin.close(client)
          continue
        }
        self.activeTailnetClients += 1
        DispatchQueue.global(qos: .userInitiated).async {
          self.handleTailnetSocket(client)
        }
      }
    }
    source.setCancelHandler { [weak self] in
      Darwin.close(fd)
      guard let self, self.tailnetRebindPending else { return }
      self.tailnetRebindPending = false
      self.publishReachableAddresses()
    }
    tailnetReadSource = source
    tailnetAddress = address
    source.resume()
  }

  private func handleTailnetSocket(_ client: Int32) {
    defer {
      Darwin.close(client)
      queue.async { self.activeTailnetClients -= 1 }
    }
    // Darwin's accept inherits O_NONBLOCK from the listening socket. This
    // worker must wait for request bytes, including later TCP fragments.
    let flags = fcntl(client, F_GETFL)
    guard flags >= 0, fcntl(client, F_SETFL, flags & ~O_NONBLOCK) == 0 else { return }
    var noPipe: Int32 = 1
    _ = withUnsafePointer(to: &noPipe) {
      setsockopt(
        client, SOL_SOCKET, SO_NOSIGPIPE, $0,
        socklen_t(MemoryLayout<Int32>.size))
    }
    var timeout = timeval(tv_sec: 20, tv_usec: 0)
    withUnsafePointer(to: &timeout) {
      setsockopt(
        client, SOL_SOCKET, SO_RCVTIMEO, $0,
        socklen_t(MemoryLayout<timeval>.size))
      setsockopt(
        client, SOL_SOCKET, SO_SNDTIMEO, $0,
        socklen_t(MemoryLayout<timeval>.size))
    }
    var request = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while request.count <= 32_768 {
      let count = Darwin.recv(client, &buffer, buffer.count, 0)
      guard count > 0 else { return }
      request.append(contentsOf: buffer.prefix(count))
      guard request.count <= 32_768 else { return }
      if let newline = request.firstIndex(of: 10) {
        let body = Data(request[..<newline])
        if let pairingReply = queue.sync(execute: {
          makeRevocationResponse(to: body) ?? makePairingResponse(to: body)
        }) {
          var offset = 0
          while offset < pairingReply.count {
            let written = pairingReply.withUnsafeBytes { bytes in
              Darwin.send(
                client, bytes.baseAddress!.advanced(by: offset),
                pairingReply.count - offset, 0)
            }
            guard written > 0 else {
              let code = errno
              queue.async { self.auditPairingSendFailure(route: "tailnet", code: Int(code)) }
              return
            }
            offset += written
          }
          _ = Darwin.shutdown(client, SHUT_WR)
          _ = Darwin.recv(client, &buffer, 1, 0)
          return
        }
        var peer = sockaddr_in()
        var peerLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let hasPeer = withUnsafeMutablePointer(to: &peer) { pointer in
          pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getpeername(client, $0, &peerLength) == 0
          }
        }
        // 並列ワーカーから安全に呼び出せる inet_ntop を使用する（非スレッドセーフな inet_ntoa を避ける）
        let peerAddress: String? = {
          guard hasPeer else { return nil }
          var addr = peer.sin_addr
          var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
          guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else {
            return nil
          }
          return String(cString: buffer)
        }()
        let preparedAt = ProcessInfo.processInfo.systemUptime
        let response = queue.sync { makeResponse(to: body, peerAddress: peerAddress) }
        guard let response else { return }
        onTransferActivity?(response.deviceID, true)
        defer { onTransferActivity?(response.deviceID, false) }
        let sendingAt = ProcessInfo.processInfo.systemUptime
        var offset = 0
        defer {
          SupportDiagnostics.record(
            "Transfer trace: tailnet write request=\(response.requestID?.uuidString ?? "control"), recipient=\(response.deviceID.uuidString), sent=\(offset)/\(response.data.count), prepareQueueMs=\(Int((sendingAt - preparedAt) * 1000)), writeMs=\(Int((ProcessInfo.processInfo.systemUptime - sendingAt) * 1000)); TCP write only; application processing not confirmed"
          )
        }
        while offset < response.data.count {
          let written = response.data.withUnsafeBytes { bytes in
            Darwin.send(
              client, bytes.baseAddress!.advanced(by: offset),
              response.data.count - offset, 0)
          }
          if written < 0 && errno == EINTR { continue }
          guard written > 0 else { return }
          offset += written
        }
        _ = Darwin.shutdown(client, SHUT_WR)
        // Keep the socket alive until the peer consumes the final frame. Some
        // packet-tunnel paths otherwise expose an early EOF to NWConnection.
        _ = Darwin.recv(client, &buffer, 1, 0)
        return
      }
    }
  }

  private static func localIPv4Addresses(wifiInterfaces: Set<String>)
    -> (lan: [String], tailnet: [String])
  {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return ([], []) }
    defer { freeifaddrs(first) }
    var lan: [(name: String, address: String)] = []
    var tailnet: [String] = []
    var current = first
    while let entry = current?.pointee {
      defer { current = entry.ifa_next }
      guard let address = entry.ifa_addr,
        address.pointee.sa_family == sa_family_t(AF_INET),
        (entry.ifa_flags & UInt32(IFF_UP)) != 0,
        (entry.ifa_flags & UInt32(IFF_LOOPBACK)) == 0
      else { continue }
      let name = String(cString: entry.ifa_name)
      guard name.hasPrefix("en") || name.hasPrefix("utun") else { continue }
      var storage = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      var sockaddr = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        $0.pointee
      }
      let ipv4 = withUnsafePointer(to: &sockaddr.sin_addr) {
        inet_ntop(AF_INET, $0, &storage, socklen_t(INET_ADDRSTRLEN))
      }
      guard ipv4 != nil else { continue }
      let value = String(cString: storage)
      let parts = value.split(separator: ".").compactMap { Int($0) }
      if name.hasPrefix("utun"), parts.count == 4,
        parts[0] == 100 && (64...127).contains(parts[1])
      {
        tailnet.append(value)
      } else if name.hasPrefix("en")
        && (value.hasPrefix("10.") || value.hasPrefix("192.168.")
          || (parts.count == 4 && parts[0] == 172 && (16...31).contains(parts[1])))
      {
        lan.append((name, value))
      }
    }
    let sortedLAN = lan.sorted {
      let firstWiFi = wifiInterfaces.contains($0.name)
      let secondWiFi = wifiInterfaces.contains($1.name)
      return firstWiFi == secondWiFi ? $0.name < $1.name : firstWiFi
    }.prefix(4).map(\.address)
    return (sortedLAN, Array(Set(tailnet)).sorted())
  }

  private func handle(_ connection: NWConnection) {
    guard activeLANConnections.count < 16 else {
      connection.cancel()
      return
    }
    let identifier = ObjectIdentifier(connection)
    activeLANConnections[identifier] = connection
    connection.stateUpdateHandler = { [weak self] status in
      if case .ready = status { self?.receive(on: connection, accumulated: Data()) }
      if case .failed = status { connection.cancel() }
      if case .cancelled = status {
        self?.activeLANConnections.removeValue(forKey: identifier)
        self?.activeLANWrites.removeValue(forKey: identifier)?.cancel()
      }
    }
    connection.start(queue: queue)
    queue.asyncAfter(deadline: .now() + 25) { [weak self, weak connection] in
      guard let self, self.activeLANConnections[identifier] != nil,
        self.activeLANWrites[identifier] == nil
      else { return }
      connection?.cancel()
      self.activeLANConnections.removeValue(forKey: identifier)
    }
  }

  private func receive(on connection: NWConnection, accumulated: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) {
      [weak self] data, _, complete, error in
      guard let self, error == nil else {
        connection.cancel()
        return
      }
      var bytes = accumulated
      if let data { bytes.append(data) }
      guard bytes.count <= 32_768 else {
        connection.cancel()
        return
      }
      if let end = bytes.firstIndex(of: 10) {
        self.respond(to: Data(bytes[..<end]), on: connection)
      } else if complete {
        connection.cancel()
      } else {
        self.receive(on: connection, accumulated: bytes)
      }
    }
  }

  private func respond(to requestData: Data, on connection: NWConnection) {
    if let pairingReply = makeRevocationResponse(to: requestData)
      ?? makePairingResponse(to: requestData)
    {
      connection.send(
        content: pairingReply,
        completion: .contentProcessed { [weak self] error in
          if let error {
            let problem = error as NSError
            self?.auditPairingSendFailure(route: "LAN", code: problem.code)
          }
          connection.cancel()
        })
      return
    }
    // NWEndpoint.Host の構造化型から IPv4 を抽出し、::ffff: や %en0 等の修飾子混入を防ぐ
    let peerAddress: String? = Self.extractIPv4Address(from: connection.endpoint)
    let preparedAt = ProcessInfo.processInfo.systemUptime
    guard let response = makeResponse(to: requestData, peerAddress: peerAddress) else {
      connection.cancel()
      return
    }
    onTransferActivity?(response.deviceID, true)
    let sendingAt = ProcessInfo.processInfo.systemUptime
    let identifier = ObjectIdentifier(connection)
    let writer = TransferWriteLoop(
      packet: response.data, queue: queue,
      sender: { bytes, completion in
        connection.send(content: bytes, completion: .contentProcessed(completion))
      },
      completion: { [weak self] error in
        self?.activeLANWrites.removeValue(forKey: identifier)
        if response.requestID != nil {
          SupportDiagnostics.record(
            "Transfer trace: LAN write request=\(response.requestID!.uuidString), recipient=\(response.deviceID.uuidString), bytes=\(response.data.count), prepareMs=\(Int((sendingAt - preparedAt) * 1000)), writeMs=\(Int((ProcessInfo.processInfo.systemUptime - sendingAt) * 1000)), result=\(error == nil ? "written" : "failed"); TCP write only; application processing not confirmed"
          )
        }
        self?.onTransferActivity?(response.deviceID, false)
        connection.cancel()
      })
    activeLANWrites[identifier] = writer
    writer.start()
  }

  private func auditPairingSendFailure(route: String, code: Int) {
    guard pairingSendFailures < 16 else { return }
    pairingSendFailures += 1
    SupportDiagnostics.record(
      "PC pairing/control: response write failed; route=\(route), code=\(code)")
  }

  private func makePairingResponse(to requestData: Data) -> Data? {
    guard let request = try? JSONDecoder().decode(PairingRequest.self, from: requestData),
      ["pair-init", "pair-confirm"].contains(request.type),
      let active = pairingSession, active.invitation.sessionID == request.sessionID
    else { return nil }
    var outcome = "rejected-session-or-request"
    defer {
      if pairingAuditEvents < 32 {
        pairingAuditEvents += 1
        SupportDiagnostics.record(
          "PC pairing: server session=\(request.sessionID.uuidString), stage=\(request.type), result=\(outcome)"
        )
      }
    }
    var session = active
    outcome = "session-expired"
    guard Date() < session.expiresAt else { return nil }
    outcome = "invalid-client-public-key"
    guard let publicData = Data(base64Encoded: request.clientPublicKey),
      publicData.count == 32,
      let publicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicData)
    else { return nil }
    outcome = "client-public-key-changed"
    guard session.clientPublicKey == nil || session.clientPublicKey == publicData else {
      return nil
    }
    let invitation = session.invitation
    let version = request.version ?? "2"
    outcome = "unsupported-protocol"
    guard ["2", "3"].contains(version) else { return nil }
    outcome = "device-identity-conflict"
    let physicalDeviceID: UUID
    if version == "3" {
      guard let supplied = request.physicalDeviceID,
        invitation.existingPhysicalDeviceID == nil
          || invitation.existingPhysicalDeviceID == supplied,
        session.negotiatedPhysicalDeviceID == nil || session.negotiatedPhysicalDeviceID == supplied,
        // 別の UDID が既に所有している physicalDeviceID の重複登録（Keychain 上書き）を拒否する
        !state.devices.contains(where: {
          $0.physicalDeviceID == supplied && $0.udid != session.selected.udid
        })
      else { return nil }
      physicalDeviceID = supplied
    } else {
      physicalDeviceID = invitation.physicalDeviceID
    }
    outcome = "negotiated-session-changed"
    guard session.negotiatedVersion == nil || session.negotiatedVersion == version,
      session.negotiatedPhysicalDeviceID == nil
        || session.negotiatedPhysicalDeviceID == physicalDeviceID
    else { return nil }
    let key: Data
    if let existing = session.key {
      key = existing
    } else {
      outcome = "key-agreement-failed"
      guard
        let shared = try? session.privateKey.sharedSecretFromKeyAgreement(
          with: publicKey)
      else { return nil }
      let derived = shared.hkdfDerivedSymmetricKey(
        using: SHA256.self,
        salt: Data(request.sessionID.uuidString.utf8),
        sharedInfo: Data(
          "MochiLog pair v\(version)|\(invitation.hostID.uuidString)|\(physicalDeviceID.uuidString)"
            .utf8),
        outputByteCount: 32)
      key = derived.withUnsafeBytes { Data($0) }
      session.clientPublicKey = publicData
      session.key = key
      session.negotiatedPhysicalDeviceID = physicalDeviceID
      session.negotiatedVersion = version
    }
    let secret = SymmetricKey(data: key)
    if request.type == "pair-init" {
      outcome = "challenge-created"
      let proof = HMAC<SHA256>.authenticationCode(
        for: Data("pair-challenge|\(request.sessionID.uuidString)".utf8),
        using: secret
      ).map { String(format: "%02x", $0) }.joined()
      pairingSession = session
      return try? JSONSerialization.data(withJSONObject: [
        "type": "pair-challenge", "sessionID": request.sessionID.uuidString,
        "proof": proof,
      ]) + Data([10])
    }
    outcome = "confirmation-rejected"
    guard session.attempts < 3,
      let supplied = request.confirmationMAC.flatMap(Data.init(hex:))
    else { return nil }
    let confirmationMessage = Data(
      "pair-confirm|\(request.sessionID.uuidString)|\(invitation.code)".utf8)
    guard
      HMAC<SHA256>.isValidAuthenticationCode(
        supplied,
        authenticating: confirmationMessage, using: secret)
    else {
      session.attempts += 1
      pairingSession = session
      return nil
    }
    if !session.confirmed {
      var updated = state
      let newDevice = PairedDevice(
        udid: session.selected.udid, name: session.selected.name,
        model: session.selected.model, physicalDeviceID: physicalDeviceID,
        secret: key,
        manualAddress: state.devices.first(where: {
          $0.udid == session.selected.udid
        })?.manualAddress)
      if let index = updated.devices.firstIndex(where: { $0.udid == session.selected.udid }) {
        updated.devices[index] = newDevice
      } else {
        updated.devices.append(newDevice)
      }
      updated.revokedDevices.removeAll { $0.physicalDeviceID == physicalDeviceID }
      outcome = "save-credentials-failed"
      let saveStarted = ProcessInfo.processInfo.systemUptime
      SupportDiagnostics.record(
        "PC pairing: credential persistence started; session=\(request.sessionID.uuidString), records=\(updated.devices.count + updated.revokedDevices.count)"
      )
      guard (try? Collector.saveState(updated)) != nil else { return nil }
      SupportDiagnostics.record(
        "PC pairing: credential persistence finished; session=\(request.sessionID.uuidString), elapsedMs=\(Int((ProcessInfo.processInfo.systemUptime - saveStarted) * 1000))"
      )
      state = updated
      if var replay = replayState {
        replay.upgraded.remove(physicalDeviceID)
        outcome = "save-replay-state-failed"
        guard saveReplayState(replay) else { return nil }
      }
      session.confirmed = true
      outcome = "confirmed-credentials-saved"
      pairingSession = session
      onPairingCompleted?()
    }
    let proof = HMAC<SHA256>.authenticationCode(
      for: Data("pair-complete|\(request.sessionID.uuidString)".utf8), using: secret
    )
    .map { String(format: "%02x", $0) }.joined()
    return try? JSONSerialization.data(withJSONObject: [
      "type": "pair-complete", "sessionID": request.sessionID.uuidString,
      "proof": proof,
    ]) + Data([10])
  }

  private func makeRevocationResponse(to requestData: Data) -> Data? {
    guard let request = try? JSONDecoder().decode(RevocationRequest.self, from: requestData),
      request.type == "unpair", request.version == "1", request.hostID == state.hostID,
      let device = (state.devices + state.revokedDevices).first(where: {
        $0.physicalDeviceID == request.physicalDeviceID
      }),
      let supplied = Data(hex: request.proof)
    else { return nil }
    let identity =
      "\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
    let secretKey = SymmetricKey(data: device.secret)
    guard
      HMAC<SHA256>.isValidAuthenticationCode(
        supplied,
        authenticating: Data("unpair|v1|\(identity)".utf8),
        using: secretKey)
    else { return nil }
    if let index = state.devices.firstIndex(where: {
      $0.physicalDeviceID == request.physicalDeviceID
    }) {
      var updated = state
      let removed = updated.devices.remove(at: index)
      if removed.secret.count == 32 {
        updated.revokedDevices.append(removed)
      }
      guard (try? Collector.saveState(updated)) != nil else { return nil }
      state = updated
      onPairingRevoked?()
    }
    let proof = HMAC<SHA256>.authenticationCode(
      for: Data("unpair-ack|v1|\(identity)".utf8),
      using: SymmetricKey(data: device.secret)
    )
    .map { String(format: "%02x", $0) }.joined()
    return
      (try? JSONSerialization.data(withJSONObject: [
        "type": "unpair-ack", "nonce": request.nonce.uuidString, "proof": proof,
      ])).map { $0 + Data([10]) }
  }

  private static let secureReplayWindow: Int64 = 300

  private func decodePullRequest(_ data: Data) -> (PullRequest, Bool)? {
    if let envelope = try? JSONDecoder().decode(SealedPullRequest.self, from: data),
      envelope.version == "3"
    {
      let now = Date().timeIntervalSince1970
      guard abs(now - Double(envelope.issuedAt)) <= Double(Self.secureReplayWindow),
        replayState?.acceptIssuedAfter.map({ envelope.issuedAt > $0 }) ?? true,
        let device = (state.devices + state.revokedDevices).first(where: {
          $0.physicalDeviceID == envelope.physicalDeviceID
        }),
        let combined = Data(base64Encoded: envelope.box), combined.count <= 24_576,
        let sealed = try? AES.GCM.SealedBox(combined: combined)
      else { return nil }
      let context = Data(
        "v3|request|\(envelope.hostID.uuidString)|\(envelope.physicalDeviceID.uuidString)|\(envelope.nonce.uuidString)|\(envelope.issuedAt)"
          .utf8)
      guard
        let plain = try? AES.GCM.open(
          sealed,
          using: SymmetricKey(data: device.secret), authenticating: context),
        let request = try? JSONDecoder().decode(PullRequest.self, from: plain),
        request.hostID == envelope.hostID,
        request.physicalDeviceID == envelope.physicalDeviceID,
        request.nonce == envelope.nonce
      else { return nil }
      return (request, true)
    }
    guard let request = try? JSONDecoder().decode(PullRequest.self, from: data)
    else { return nil }
    return (request, false)
  }

  private func readTransferLog(_ file: URL) throws -> Data {
    let limit = 64 * 1024 * 1024
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true else {
      throw CocoaError(.fileReadUnsupportedScheme)
    }
    let reader = try FileHandle(forReadingFrom: file)
    defer { try? reader.close() }
    guard try reader.seekToEnd() <= limit else {
      throw CocoaError(.fileReadTooLarge)
    }
    try reader.seek(toOffset: 0)
    let contents = try reader.read(upToCount: limit + 1) ?? Data()
    guard contents.count <= limit else { throw CocoaError(.fileReadTooLarge) }
    return contents
  }

  private func makeResponse(to requestData: Data, peerAddress: String? = nil) -> PreparedResponse? {
    guard let (request, secure) = decodePullRequest(requestData),
      request.version == "2",
      request.hostID == state.hostID,
      let device = (state.devices + state.revokedDevices).first(where: {
        $0.physicalDeviceID == request.physicalDeviceID
      }),
      var replay = replayState,
      !replay.upgraded.contains(device.physicalDeviceID) || secure,
      replay.used[request.nonce] == nil
    else { return nil }
    let secretKey = SymmetricKey(data: device.secret)
    let message =
      "v2|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)|\(request.ack ?? "")"
    let backgroundMessage =
      "v2|background|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
    guard let received = Data(hex: request.mac) else { return nil }
    let backgroundNotice =
      request.presence == "background" && request.ack == ""
      && HMAC<SHA256>.isValidAuthenticationCode(
        received, authenticating: Data(backgroundMessage.utf8), using: secretKey)
    let standardNotice = HMAC<SHA256>.isValidAuthenticationCode(
      received, authenticating: Data(message.utf8), using: secretKey)
    guard backgroundNotice || standardNotice else { return nil }
    let started = ProcessInfo.processInfo.systemUptime
    defer {
      if request.liveBatteryVersion == nil {
        SupportDiagnostics.record(
          "Transfer trace: prepared request=\(request.nonce.uuidString), recipient=\(device.physicalDeviceID.uuidString), elapsedMs=\(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)), cloudPolicy=\(request.cloudSharingOnly != nil)"
        )
      }
    }
    if secure {
      onSecureClient?(device.physicalDeviceID)
    } else {
      onLegacyClient?(device.physicalDeviceID)
    }
    let now = Date()
    replay.used[request.nonce] = now
    replay.used = replay.used.filter { now.timeIntervalSince($0.value) < 600 }
    if secure { replay.upgraded.insert(device.physicalDeviceID) }
    guard saveReplayState(replay) else { return nil }
    if state.revokedDevices.contains(where: {
      $0.physicalDeviceID == device.physicalDeviceID
    }) {
      guard !backgroundNotice else { return nil }
      let control = try? JSONSerialization.data(withJSONObject: ["type": "unpair"])
      guard let control else { return nil }
      let plain = Data([0, 0]) + control
      let context = Data(
        "v2|response|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
          .utf8)
      guard
        let sealed = try? AES.GCM.seal(
          plain,
          using: SymmetricKey(data: device.secret), authenticating: context
        ).combined
      else { return nil }
      var length = UInt32(sealed.count).bigEndian
      return PreparedResponse(
        data: withUnsafeBytes(of: &length) { Data($0) } + sealed,
        deviceID: device.physicalDeviceID)
    }
    // Learn only the authenticated socket peer; never trust a client-supplied address.
    if secure, let peerAddress, let address = IPv4Address(peerAddress) {
      let bytes = Array(address.rawValue)
      if bytes[0] == 100 && (64...127).contains(bytes[1]) {
        liveBatteryPeerAddresses[device.physicalDeviceID] = (peerAddress, now)
      } else if bytes[0] == 10
        || (bytes[0] == 172 && (16...31).contains(bytes[1]))
        || (bytes[0] == 192 && bytes[1] == 168)
      {
        // 自宅等のプライベート LAN 経由で接続された場合は古い Tailscale 一時経路をクリアする
        liveBatteryPeerAddresses.removeValue(forKey: device.physicalDeviceID)
      }
    }
    DiagnosticRoutes.rememberPeer(peerAddress, for: device.physicalDeviceID, at: now)
    if secure, request.diagnosticAddressVersion == "1", let hints = request.diagnosticAddresses {
      DiagnosticRoutes.receiveHints(hints, for: device.physicalDeviceID, at: now)
    }
    onAuthenticatedRequest?(device.physicalDeviceID, now)
    if backgroundNotice {
      onAppPresence?(device.physicalDeviceID, false, now)
      return nil
    }
    let signedPresence: String? = {
      guard let presence = request.presence, ["foreground", "background"].contains(presence),
        let supplied = request.presenceMAC.flatMap(Data.init(hex:))
      else { return nil }
      return HMAC<SHA256>.isValidAuthenticationCode(
        supplied,
        authenticating: Data("presence|\(request.nonce.uuidString)|\(presence)".utf8),
        using: secretKey) ? presence : nil
    }()
    onAppPresence?(device.physicalDeviceID, signedPresence != "background", now)
    if signedPresence == "background" { return nil }
    if let index = state.devices.firstIndex(where: {
      $0.physicalDeviceID == request.physicalDeviceID
    }), state.devices[index].confirmedAt == nil {
      state.devices[index].confirmedAt = Date()
      do {
        try Collector.saveState(state)
        onConfirmed?(request.physicalDeviceID)
      } catch {
        onStatus?(MacTransferL10n.format("mt_m_17", error.localizedDescription))
      }
    }
    if request.localDiagnosticsPairing == nil
      && (request.liveBatteryVersion == nil || request.liveBatterySharedVersion == "1")
    {
      cloudSharing.update(
        device.physicalDeviceID,
        scope: secure && request.cloudSharingVersion == "1" ? request.cloudSharingScope : nil,
        now: now)
    }
    if request.localDiagnosticsPairing != nil {
      guard secure, request.localDiagnosticsPairing == "1", request.ack == "",
        request.offerToken == nil,
        let control = LocalDiagnosticsPairing.control(for: device)
      else { return nil }
      return try? encryptedLogResponse(control, name: "", request: request, device: device)
    }
    if request.cloudSharingOnly != nil {
      guard secure, request.cloudSharingOnly == "1", request.cloudSharingVersion == "1",
        request.ack == "", request.offerToken == nil
      else { return nil }
      let pending =
        cloudSharing.next(recipient: device.physicalDeviceID, devices: state.devices, now: now)
        != nil
      var policy = [
        "type": "cloud-sharing-policy", "cloudSharingVersion": "1",
        "pending": pending ? "true" : "false",
      ]
      if request.logSourceIdentityVersion == "1",
        let scope = cloudSharing.scope(device.physicalDeviceID, now: now)
      {
        let models = Dictionary(
          uniqueKeysWithValues: state.devices.filter {
            cloudSharing.scope($0.physicalDeviceID, now: now) == scope
          }.prefix(64).map { ($0.physicalDeviceID.uuidString, $0.model) })
        if let data = try? JSONSerialization.data(withJSONObject: models),
          let json = String(data: data, encoding: .utf8)
        {
          policy["sourceModels"] = json
          SupportDiagnostics.record(
            "Import identity policy: recipient=\(device.physicalDeviceID.uuidString), authenticatedModels=\(models.count)"
          )
        }
      }
      let control = try? JSONSerialization.data(withJSONObject: policy)
      guard let control else { return nil }
      return try? encryptedLogResponse(control, name: "", request: request, device: device)
    }
    if request.liveBatteryVersion != nil {
      // Optional fields require whole-request v3 authentication. No log ACK,
      // daily-pause changes, diagnostics persistence, or file queue access here.
      guard secure, request.liveBatteryVersion == "1", request.ack == "" else { return nil }
      let scope = cloudSharing.scope(device.physicalDeviceID, now: now)
      let allowed = state.devices.filter { source in
        source.physicalDeviceID == device.physicalDeviceID
          || (request.liveBatterySharedVersion == "1" && scope != nil
            && cloudSharing.scope(source.physicalDeviceID, now: now) == scope)
      }
      let sourceID = request.liveBatterySourceID ?? device.physicalDeviceID
      guard allowed.contains(where: { $0.physicalDeviceID == sourceID }) else { return nil }
      var object = liveBattery.responseObject(
        for: sourceID,
        revision: request.liveBatteryRevision,
        includesDetails: request.liveBatteryDetailsVersion == "1",
        detailsRevision: request.liveBatteryDetailsRevision)
      if request.liveBatterySharedVersion == "1" {
        object["sharedVersion"] = 1
        object["sourcePhysicalDeviceID"] = sourceID.uuidString
        object["scope"] = scope ?? ""
        object["sources"] = allowed.prefix(64).map {
          ["physicalDeviceID": $0.physicalDeviceID.uuidString, "model": $0.model]
        }
      }
      guard let control = try? JSONSerialization.data(withJSONObject: object) else { return nil }
      onLiveBatteryRequested?(sourceID, request.liveBatteryRefresh == "1")
      return try? encryptedLogResponse(control, name: "", request: request, device: device)
    }

    if let encoded = request.clientDiagnosticsBox,
      let combined = Data(base64Encoded: encoded), combined.count <= 8_256,
      let box = try? AES.GCM.SealedBox(combined: combined),
      let report = try? AES.GCM.open(
        box, using: SymmetricKey(data: device.secret),
        authenticating: Data(
          "v2|diagnostics|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
            .utf8)),
      report.count <= 8_192
    {
      try? SupportDiagnostics.savePhoneReport(report, for: device)
    }
    if let supplied = request.dailyResumeMAC.flatMap(Data.init(hex:)),
      HMAC<SHA256>.isValidAuthenticationCode(
        supplied,
        authenticating: Data(
          "daily-resume|v1|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
            .utf8),
        using: secretKey),
      let index = state.devices.firstIndex(where: {
        $0.physicalDeviceID == request.physicalDeviceID
      })
    {
      do {
        state.devices[index].automaticPauseUntil = nil
        try Collector.saveState(state)
        SupportDiagnostics.record(
          "\(device.name): automatic collection resumed; trigger=authenticated mobile request at \(SupportDiagnostics.localTime(now))"
        )
        onPairingCompleted?()
        let control = try JSONSerialization.data(withJSONObject: [
          "type": "daily-resume-ack", "cloudSharingVersion": "1",
          "reimportRepairVersion": "1", "dualCellRepairVersion": "1",
        ])
        let context = Data(
          "v2|response|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
            .utf8)
        let sealed = try AES.GCM.seal(
          Data([0, 0]) + control,
          using: SymmetricKey(data: device.secret), authenticating: context)
        guard let combined = sealed.combined else { return nil }
        var length = UInt32(combined.count).bigEndian
        return PreparedResponse(
          data: withUnsafeBytes(of: &length) { Data($0) } + combined,
          deviceID: device.physicalDeviceID)
      } catch {
        onStatus?("Automatic collection resume could not be saved: \(error.localizedDescription)")
        return nil
      }
    }
    if secure && request.reimportRepairVersion == "1" {
      if let queued = try? BatteryLogStorage.requeueArchiveForRepairIfNeeded(
        for: device, version: "1"), queued > 0
      {
        SupportDiagnostics.record(
          "\(device.name): queued \(queued) archived log(s) for automatic reimport repair")
      }
    }
    if secure && request.dualCellRepairVersion == "1",
      let queued = try? BatteryLogStorage.requeueArchiveForDualCellRepairIfNeeded(
        for: device, version: "2"), queued > 0
    {
      SupportDiagnostics.record(
        "\(device.name): queued \(queued) archived log(s) for automatic dual-cell repair")
    }
    if let untilText = request.dailyPauseUntil,
      ((try? Collector.pending(for: device).isEmpty) ?? true),
      let untilSeconds = TimeInterval(untilText),
      untilSeconds > now.timeIntervalSince1970,
      untilSeconds <= now.addingTimeInterval(26 * 60 * 60).timeIntervalSince1970,
      let supplied = request.dailyPauseMAC.flatMap(Data.init(hex:)),
      HMAC<SHA256>.isValidAuthenticationCode(
        supplied,
        authenticating: Data(
          "daily-pause|v1|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)|\(untilText)"
            .utf8),
        using: secretKey),
      let index = state.devices.firstIndex(where: {
        $0.physicalDeviceID == request.physicalDeviceID
      })
    {
      do {
        state.devices[index].automaticPauseUntil = Date(timeIntervalSince1970: untilSeconds)
        try Collector.saveState(state)
        SupportDiagnostics.record(
          "\(device.name): automatic collection stopped; trigger=confirmed daily receipt; resume=\(SupportDiagnostics.localTime(Date(timeIntervalSince1970: untilSeconds)))"
        )
        onPairingCompleted?()
        let control = try JSONSerialization.data(withJSONObject: [
          "type": "daily-pause-ack", "until": untilText, "cloudSharingVersion": "1",
          "reimportRepairVersion": "1", "dualCellRepairVersion": "1",
        ])
        let context = Data(
          "v2|response|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
            .utf8)
        let sealed = try AES.GCM.seal(
          Data([0, 0]) + control,
          using: SymmetricKey(data: device.secret), authenticating: context)
        guard let combined = sealed.combined else { return nil }
        var length = UInt32(combined.count).bigEndian
        return PreparedResponse(
          data: withUnsafeBytes(of: &length) { Data($0) } + combined,
          deviceID: device.physicalDeviceID)
      } catch {
        onStatus?("Automatic collection pause could not be saved: \(error.localizedDescription)")
        return nil
      }
    }
    do {
      if let ack = request.ack, ack.hasPrefix("Shared::") {
        if let file = cloudSharing.resolve(
          ack, recipient: device.physicalDeviceID, devices: state.devices, now: now)
        {
          try cloudSharing.acknowledge(ack, file: file, recipient: device.physicalDeviceID)
          SupportDiagnostics.record(
            "Cloud sharing: ACK request=\(request.nonce.uuidString), recipient=\(device.physicalDeviceID.uuidString), file=\(CloudSharedLogToken.debugLabel(ack)); source queue protected"
          )
        }
      } else if let ack = request.ack,
        let acknowledged = try Collector.queueFile(for: ack, device: device)
      {
        if FileManager.default.fileExists(atPath: acknowledged.path) {
          try Collector.markDelivered(ack, for: device)
          try BatteryLogStorage.archiveAcknowledged(acknowledged, device: device)
        }
      }
      let offerEnabled: Bool = {
        guard request.offerVersion == "1",
          let suppliedOffer = request.offerMAC.flatMap(Data.init(hex:))
        else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
          suppliedOffer,
          authenticating: Data(
            "file-offer|v1|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
              .utf8),
          using: secretKey)
      }()
      if request.offerVersion == "1" && !offerEnabled {
        SupportDiagnostics.record(
          "\(device.name): preflight rejected; capability authentication failed")
      }
      if offerEnabled, request.offerToken != nil,
        request.offerDigest == nil || request.offerDecision == nil
          || request.offerDecisionMAC == nil
      {
        SupportDiagnostics.record("\(device.name): preflight decision rejected; incomplete fields")
      }
      if offerEnabled, let token = request.offerToken, let digest = request.offerDigest,
        let decision = request.offerDecision, ["have", "send"].contains(decision),
        let supplied = request.offerDecisionMAC.flatMap(Data.init(hex:)),
        HMAC<SHA256>.isValidAuthenticationCode(
          supplied,
          authenticating: Data(
            "file-decision|v1|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)|\(token)|\(digest)|\(decision)"
              .utf8),
          using: secretKey),
        let offered = token.hasPrefix("Shared::")
          ? (secure && request.logSourceIdentityVersion == "1"
            ? cloudSharing.resolve(
              token, recipient: device.physicalDeviceID, devices: state.devices, now: now) : nil)
          : try Collector.queueFile(for: token, device: device),
        let bytes = try? readTransferLog(offered)
      {
        let actual = RawBatteryField.sha256Hex(bytes)
        let forced =
          !token.hasPrefix("Shared::")
          && FileManager.default.fileExists(atPath: offered.path + ".force-resend")
        if actual == digest && decision == "have" && !forced {
          if token.hasPrefix("Shared::") {
            try cloudSharing.acknowledge(token, file: offered, recipient: device.physicalDeviceID)
          } else {
            try Collector.markDelivered(token, for: device)
            try BatteryLogStorage.archiveAcknowledged(offered, device: device)
          }
          SupportDiagnostics.record(
            "\(device.name): preflight decision=have, action=skip \(CloudSharedLogToken.debugLabel(token)); SHA-256 \(digest.prefix(12))"
          )
        } else if actual == digest && decision == "send" {
          SupportDiagnostics.record(
            "\(device.name): preflight decision=send, action=transfer \(CloudSharedLogToken.debugLabel(token)); SHA-256 \(digest.prefix(12)); bytes=\(bytes.count)"
          )
          return try encryptedLogResponse(bytes, name: token, request: request, device: device)
        } else {
          let reason = actual != digest ? "digest changed" : "manual resend overrides skip"
          SupportDiagnostics.record(
            "\(device.name): preflight decision=\(decision) not applied for \(CloudSharedLogToken.debugLabel(token)); \(reason); offering current file"
          )
        }
      } else if offerEnabled, let token = request.offerToken,
        request.offerDigest != nil, request.offerDecision != nil
      {
        SupportDiagnostics.record(
          "\(device.name): preflight decision rejected for \(CloudSharedLogToken.debugLabel(token)); authentication, token, or queue file invalid"
        )
      }
      let ownPending = try Collector.pending(for: device)
      var own: URL?
      var name = ""
      var content = Data()
      for candidate in ownPending {
        do {
          let token = try Collector.queueToken(for: candidate, device: device)
          guard token.utf8.count <= 1024 else {
            throw CollectorError.failed("Invalid queue token length")
          }
          content = try readTransferLog(candidate)
          own = candidate
          name = token
          break
        } catch {
          SupportDiagnostics.record(
            "Transfer: skipped queue entry \(candidate.lastPathComponent); \(error.localizedDescription)")
        }
      }
      let shared =
        own == nil && secure && request.cloudSharingVersion == "1"
          && request.logSourceIdentityVersion == "1" && offerEnabled
        ? cloudSharing.next(recipient: device.physicalDeviceID, devices: state.devices, now: now)
        : nil
      var next = own
      if let shared {
        do {
          content = try readTransferLog(shared.file)
          name = shared.token
          next = shared.file
        } catch {
          SupportDiagnostics.record("Transfer: shared queue entry unavailable; \(error.localizedDescription)")
        }
      }
      if offerEnabled, let next {
        guard content.count <= 64 * 1024 * 1024 else { return nil }
        let digest = RawBatteryField.sha256Hex(content)
        let forced =
          own != nil && FileManager.default.fileExists(atPath: next.path + ".force-resend")
        let isAutoRepair =
          own != nil && FileManager.default.fileExists(atPath: next.path + ".auto-repair")
        let remainingCount = own != nil ? ownPending.count : 1
        SupportDiagnostics.record(
          "\(device.name): preflight offer \(CloudSharedLogToken.debugLabel(name)); SHA-256 \(digest.prefix(12)); bytes=\(content.count); forced=\(forced); remaining=\(remainingCount); repair=\(isAutoRepair)"
        )
        let sourceID = CloudSharedLogToken.parse(name)?.origin ?? device.physicalDeviceID
        let sourceModel = state.devices.first { $0.physicalDeviceID == sourceID }?.model ?? ""
        SupportDiagnostics.record(
          "Import identity offer: source=\(sourceID.uuidString), recipient=\(device.physicalDeviceID.uuidString), model=\(sourceModel)"
        )
        var offerPayload: [String: String] = [
          "type": "file-offer", "token": name, "sha256": digest,
          "sourceModel": sourceModel, "force": forced ? "true" : "false",
          "queueRemaining": String(remainingCount),
        ]
        if isAutoRepair {
          offerPayload["repairMode"] = "true"
        }
        let control = try JSONSerialization.data(withJSONObject: offerPayload)
        return try encryptedLogResponse(control, name: "", request: request, device: device)
      }
      guard content.count <= 64 * 1024 * 1024,
        let nameData = name.data(using: .utf8), nameData.count <= 1024
      else { throw CollectorError.failed(MacTransferL10n.text("mt_c_07")) }
      let trailing =
        name.isEmpty ? Self.cloudCapability(SupportDiagnostics.macReport(for: device)) : Data()
      var plain = Data(capacity: 2 + nameData.count + content.count + trailing.count)
      plain.append(UInt8(nameData.count >> 8))
      plain.append(UInt8(nameData.count & 0xff))
      plain.append(nameData)
      plain.append(content)
      if !trailing.isEmpty {
        plain.append(trailing)
      }
      let responseContext = Data(
        "v2|response|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
          .utf8)
      let sealed = try AES.GCM.seal(
        plain, using: SymmetricKey(data: device.secret),
        authenticating: responseContext)
      guard let combined = sealed.combined else {
        throw CollectorError.failed(MacTransferL10n.text("mt_c_08"))
      }
      var length = UInt32(combined.count).bigEndian
      var frame = Data(capacity: 4 + combined.count)
      withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
      frame.append(combined)
      return PreparedResponse(
        data: frame, deviceID: device.physicalDeviceID, requestID: request.nonce,
        file: CloudSharedLogToken.debugLabel(name))
    } catch {
      let problem = error as NSError
      SupportDiagnostics.record(
        "Transfer preparation failed: request=\(request.nonce.uuidString), domain=\(problem.domain), code=\(problem.code), detail=\(problem.localizedDescription)"
      )
      onStatus?(MacTransferL10n.format("mt_m_18", error.localizedDescription))
      return nil
    }
  }

  private static func cloudCapability(_ content: Data) -> Data {
    guard var json = (try? JSONSerialization.jsonObject(with: content)) as? [String: Any] else {
      return content
    }
    json["cloudSharingVersion"] = "1"
    json["reimportRepairVersion"] = "1"
    json["dualCellRepairVersion"] = "1"
    return (try? JSONSerialization.data(withJSONObject: json)) ?? content
  }

  private func encryptedLogResponse(
    _ content: Data, name: String, request: PullRequest,
    device: PairedDevice
  ) throws -> PreparedResponse {
    if !name.isEmpty {
      SupportDiagnostics.record(
        "Transfer trace: body request=\(request.nonce.uuidString), recipient=\(device.physicalDeviceID.uuidString), file=\(CloudSharedLogToken.debugLabel(name)), bytes=\(content.count)"
      )
    }
    let nameData = Data(name.utf8)
    guard nameData.count <= 1024 else { throw CollectorError.failed("Invalid log token") }
    let payload = name.isEmpty ? Self.cloudCapability(content) : content
    var plain = Data(capacity: 2 + nameData.count + payload.count)
    plain.append(UInt8(nameData.count >> 8))
    plain.append(UInt8(nameData.count & 0xff))
    plain.append(nameData)
    plain.append(payload)
    let context = Data(
      "v2|response|\(request.hostID.uuidString)|\(request.physicalDeviceID.uuidString)|\(request.nonce.uuidString)"
        .utf8)
    let sealed = try AES.GCM.seal(
      plain, using: SymmetricKey(data: device.secret),
      authenticating: context)
    guard let combined = sealed.combined else { throw CollectorError.failed("Unable to seal log") }
    var length = UInt32(combined.count).bigEndian
    var frame = Data(capacity: 4 + combined.count)
    withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
    frame.append(combined)
    return PreparedResponse(
      data: frame,
      deviceID: device.physicalDeviceID, requestID: request.nonce,
      file: CloudSharedLogToken.debugLabel(name))
  }

  /// NWEndpoint から IPv4 アドレス文字列を安全に抽出する（IPv4-mapped IPv6 およびインターフェースサフィックスを除去）
  static func extractIPv4Address(from endpoint: NWEndpoint) -> String? {
    guard case .hostPort(let host, _) = endpoint else { return nil }
    let ipv4: IPv4Address?
    switch host {
    case .ipv4(let address):
      ipv4 = address
    case .ipv6(let address):
      ipv4 = address.asIPv4
    case .name(let text, _):
      let stripped = text.split(separator: "%", maxSplits: 1).first.map(String.init) ?? text
      let normalized = stripped.hasPrefix("::ffff:")
        ? String(stripped.dropFirst("::ffff:".count))
        : stripped
      ipv4 = IPv4Address(normalized)
    @unknown default:
      ipv4 = nil
    }
    guard let ipv4 else { return nil }
    let bytes = Array(ipv4.rawValue)
    guard bytes.count == 4 else { return nil }
    return "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
  }
}

extension Data {
  fileprivate init?(hex: String) {
    let bytes = Array(hex.utf8)
    guard bytes.count == 64 else { return nil }
    @inline(__always)
    func nibble(_ c: UInt8) -> UInt8? {
      switch c {
      case 48...57: return c - 48
      case 97...102: return c - 87
      case 65...70: return c - 55
      default: return nil
      }
    }
    var result = Data(capacity: 32)
    var index = 0
    while index < 64 {
      guard let hi = nibble(bytes[index]), let lo = nibble(bytes[index + 1]) else { return nil }
      result.append((hi << 4) | lo)
      index += 2
    }
    self = result
  }
}
