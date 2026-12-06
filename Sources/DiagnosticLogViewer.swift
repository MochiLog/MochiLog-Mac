import Foundation

/// ローカルおよび受信済みアーカイブを読み取り専用で分類・ページ分割するビューアヘルパー
enum DiagnosticLogViewer {
  /// 1 パスでカテゴリ一覧と指定カテゴリの抽出テキストを同時に生成する
  static func inspect(_ text: String, category: String?) -> (categories: [String], filtered: String)
  {
    let activeCategory = category.flatMap { DiagnosticLogArchive.categorySet.contains($0) ? $0 : nil }
    var found = Set<String>()
    var lines: [String] = []
    var lastHeader: String?
    visit(text) { actual, header, line in
      found.insert(actual)
      guard let activeCategory, actual == activeCategory else { return }
      if lastHeader != header { lines.append(header); lastHeader = header }
      lines.append(line)
    }
    let orderedCategories = DiagnosticLogArchive.categories.filter { found.contains($0) }
    let filtered = activeCategory == nil ? text : lines.joined(separator: "\n")
    return (orderedCategories, filtered)
  }

  static func categories(in text: String) -> [String] {
    var result = Set<String>()
    visit(text) { category, _, _ in result.insert(category) }
    return DiagnosticLogArchive.categories.filter { result.contains($0) }
  }

  static func text(_ text: String, category: String?) -> String {
    guard let category, DiagnosticLogArchive.categorySet.contains(category) else { return text }
    var result: [String] = []
    var lastHeader: String?
    visit(text) { actual, header, line in
      guard actual == category else { return }
      if lastHeader != header { result.append(header); lastHeader = header }
      result.append(line)
    }
    return result.joined(separator: "\n")
  }

  /// 行数とバイト上限の両方を抑えて UTF-8 境界上でページ分割する（バックグラウンド専用）
  static func pages(_ text: String, maxLines: Int = 120, maxBytes: Int = 48 * 1024) -> [String] {
    precondition(maxLines > 0 && maxBytes >= 4)
    guard !text.isEmpty else { return [] }

    func splitPages(_ buffer: UnsafeBufferPointer<UInt8>) -> [String] {
      let count = buffer.count
      var result: [String] = []
      var pageStart = 0
      var pageEnd = 0
      var lines = 0

      func flushPage() {
        if pageEnd > pageStart {
          let slice = UnsafeBufferPointer(rebasing: buffer[pageStart..<pageEnd])
          result.append(String(decoding: slice, as: UTF8.self))
        }
        pageStart = pageEnd
        lines = 0
      }

      var start = 0
      var end = 0
      while end < count {
        let byte = buffer[end]
        let width = byte < 0x80 ? 1 : byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
        if end - start + width > maxBytes {
          if end > start {
            if (pageEnd - pageStart) + (end - start) > maxBytes || lines >= maxLines {
              flushPage()
            }
            pageEnd = end
          }
          start = end
        }
        end = min(count, end + width)
        if byte == 10 || end == count {
          let size = end - start
          if (pageEnd - pageStart) + size > maxBytes || lines >= maxLines {
            flushPage()
          }
          pageEnd = end
          if byte == 10 { lines += 1 }
          start = end
        }
      }
      flushPage()
      return result
    }

    if let pages = text.utf8.withContiguousStorageIfAvailable(splitPages) {
      return pages
    }
    let utf8 = Array(text.utf8)
    return utf8.withUnsafeBufferPointer(splitPages)
  }

  private static func visit(_ text: String, consume: (String, String, String) -> Void) {
    var header =
      "# {\"type\":\"mochilog-diagnostic-log\",\"formatVersion\":1,\"appVersion\":\"unknown\",\"build\":\"unknown\"}"
    var fixedCategory: String?
    var supported = true
    withoutActuallyEscaping(consume) { escapingConsume in
      text.enumerateLines { line, _ in
        guard !line.isEmpty else { return }
        if line.hasPrefix("# "),
          let metadata = try? JSONSerialization.jsonObject(with: Data(line.utf8.dropFirst(2)))
            as? [String: Any],
          metadata["type"] as? String == "mochilog-diagnostic-log",
          let version = metadata["formatVersion"] as? Int
        {
          header = line
          supported = version == 1 || version == 2
          let category = metadata["category"] as? String
          fixedCategory = category.flatMap { DiagnosticLogArchive.categorySet.contains($0) ? $0 : nil }
          return
        }
        let category =
          supported ? (fixedCategory ?? DiagnosticLogArchive.category(for: line)) : "general"
        escapingConsume(category, header, line)
      }
    }
  }
}
