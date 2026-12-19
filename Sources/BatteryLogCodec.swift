import Compression
import Foundation

/// Mac では MLOGPK01 の識別子に相対パスを使い、月全体をメモリに展開せず一件ずつ処理する。
enum BatteryLogCodec {
  static let suffix = ".mlog.lzma"
  private static let magic = Data("MLOGPK01".utf8)
  private static let algorithm = Algorithm.lzma  // Apple の COMPRESSION_LZMA に対応する。
  private static let chunkSize = 64 * 1024

  static func temporary(beside destination: URL) throws -> URL {
    let directory = destination.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return directory.appendingPathComponent(".mlog-\(UUID().uuidString).tmp")
  }

  static func replace(_ destination: URL, with temporary: URL) throws {
    guard rename(temporary.path, destination.path) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }

  static func write(_ data: Data, to destination: URL, overwrite: Bool = true) throws {
    let temporary = try temporary(beside: destination)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try writeFile(temporary) { try $0.write(contentsOf: data) }
    if overwrite {
      try replace(destination, with: temporary)
    } else {
      try FileManager.default.moveItem(at: temporary, to: destination)
    }
  }

  private static func writeFile(_ url: URL, body: (FileHandle) throws -> Void) throws {
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
      try body(handle)
      try handle.close()
    } catch {
      try? handle.close()
      throw error
    }
  }

  private static func compress(to url: URL, body: (OutputFilter) throws -> Void) throws {
    try writeFile(url) { handle in
      let encoder = try OutputFilter(.compress, using: algorithm) { bytes in
        if let bytes { try handle.write(contentsOf: bytes) }
      }
      try body(encoder)
      try encoder.finalize()
    }
  }

  static func writeSingle(_ data: Data, to destination: URL) throws {
    let temporary = try temporary(beside: destination)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try compress(to: temporary) { try $0.write(data) }
    try replace(destination, with: temporary)
  }

  private static func decoder(_ url: URL) throws -> InputFilter<Data> {
    let handle = try FileHandle(forReadingFrom: url)
    return try InputFilter(.decompress, using: algorithm) { try handle.read(upToCount: $0) }
  }

  static func readSingle(_ url: URL, maximum: Int64 = Int64(UInt32.max)) throws -> Data {
    let stream = try decoder(url)
    var result = Data()
    while let chunk = try stream.readData(ofLength: chunkSize), !chunk.isEmpty {
      guard result.count + chunk.count <= maximum else { throw CocoaError(.fileReadTooLarge) }
      result.append(chunk)
    }
    return result
  }

  private static func littleEndian<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
  }

  static func writePack(
    to url: URL, count: Int,
    entries: (_ append: (String, Data) throws -> Void) throws -> Void
  ) throws {
    guard let total = UInt32(exactly: count) else { throw CocoaError(.fileWriteOutOfSpace) }
    try compress(to: url) { encoder in
      try encoder.write(magic + littleEndian(total))
      try entries { path, bytes in
        let name = Data(path.utf8)
        guard let length = UInt16(exactly: name.count), let size = UInt32(exactly: bytes.count)
        else { throw CocoaError(.fileReadTooLarge) }
        try encoder.write(littleEndian(length) + name + littleEndian(size))
        if !bytes.isEmpty { try encoder.write(bytes) }
      }
    }
  }

  static func readPack(_ url: URL, visit: (String, Data) throws -> Void) throws {
    let stream = try decoder(url)
    func read(_ count: Int) throws -> Data {
      var result = Data()
      while result.count < count {
        guard let chunk = try stream.readData(ofLength: min(chunkSize, count - result.count)),
          !chunk.isEmpty
        else { throw CocoaError(.fileReadCorruptFile) }
        result.append(chunk)
      }
      return result
    }
    func length<T: FixedWidthInteger>(_ type: T.Type) throws -> Int {
      let bytes = try read(MemoryLayout<T>.size)
      return bytes.withUnsafeBytes { Int(T(littleEndian: $0.loadUnaligned(as: T.self))) }
    }
    guard try read(magic.count) == magic else { throw CocoaError(.fileReadCorruptFile) }
    var seen = Set<String>()
    for _ in 0..<(try length(UInt32.self)) {
      guard let path = String(data: try read(length(UInt16.self)), encoding: .utf8),
        BatteryLogPath(path) != nil, seen.insert(path).inserted
      else { throw CocoaError(.fileReadCorruptFile) }
      try Task.checkCancellation()
      try visit(path, read(length(UInt32.self)))
    }
    if let extra = try stream.readData(ofLength: 1), !extra.isEmpty {
      throw CocoaError(.fileReadCorruptFile)
    }
  }
}

/// 旧キューの直下や種別直下も含め、展開前にパスの全要素を検査する。
struct BatteryLogPath {
  let relative: String
  let kind: String
  let source: String?
  let name: String
  var day: String { String(name.dropFirst("Analytics-".count).prefix(10)) }

  init?(_ relative: String) {
    let parts = relative.components(separatedBy: "/")
    guard
      parts.count == 1 || ((2...3).contains(parts.count) && ["Host", "Watch"].contains(parts[0])),
      parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }),
      !relative.utf8.contains(0), let name = parts.last,
      name.hasPrefix("Analytics-"), name.hasSuffix(".ips.ca.synced")
    else { return nil }
    self.relative = relative
    self.name = name
    kind = parts.count == 1 ? "Host" : parts[0]
    source = parts.count == 3 ? parts[1] : nil
  }

  var packName: String {
    let month = String(day.prefix(7))
    let bucket =
      month.range(of: #"^[0-9]{4}-[0-9]{2}$"#, options: .regularExpression) != nil
      ? month : "unknown"
    var prefix = kind
    if kind == "Watch", let source {
      let safe = source.replacingOccurrences(
        of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
      prefix +=
        "_"
        + (safe == source && safe.count <= 180
          ? safe : RawBatteryField.sha256Hex(Data(source.utf8)))
    }
    return "\(prefix)_\(bucket).mlogpack"
  }
}
