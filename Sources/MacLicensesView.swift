import SwiftUI

private enum LicenseDocument: String, CaseIterable, Identifiable {
  case mochiLog, collector, sparkle, zipFoundation, pythonRuntime, python, notices

  var id: String { rawValue }

  var titleKey: String {
    switch self {
    case .mochiLog: "mt_l_01"
    case .collector: "mt_l_02"
    case .sparkle: "mt_l_03"
    case .zipFoundation: "mt_l_05"
    case .pythonRuntime: "mt_l_04"
    case .python: "mt_l_04"
    case .notices: "mt_l_05"
    }
  }

  var title: String {
    switch self {
    case .zipFoundation: "ZIPFoundation"
    case .pythonRuntime: "Python 3.13"
    default: MacTransferL10n.text(titleKey)
    }
  }

  var resource: (String, String) {
    switch self {
    case .mochiLog: ("LICENSE-MochiLog", "txt")
    case .collector: ("LICENSE-pymobiledevice3", "txt")
    case .sparkle: ("LICENSE-Sparkle", "txt")
    case .zipFoundation: ("LICENSE-ZIPFoundation", "txt")
    case .pythonRuntime: ("LICENSE-Python-Runtime", "txt")
    case .python: ("LICENSE-Python-Dependencies", "txt")
    case .notices: ("THIRD_PARTY", "md")
    }
  }

  var contents: String {
    let (name, ext) = resource
    guard let url = Bundle.main.url(forResource: name, withExtension: ext),
      let text = try? String(contentsOf: url, encoding: .utf8)
    else {
      return MacTransferL10n.text("mt_l_06")
    }
    return text
  }
}

struct MacLicensesView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var selection = LicenseDocument.mochiLog.rawValue
  @State private var pythonLicenses: [URL] = []
  @State private var selectedContents = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Label(MacTransferL10n.text("mt_l_00"), systemImage: "doc.text")
          .font(.title2.bold())
        Spacer()
        Button(MacTransferL10n.text("mt_037")) { dismiss() }
          .keyboardShortcut(.cancelAction)
      }
      HStack(alignment: .top, spacing: 16) {
        List(selection: $selection) {
          ForEach(LicenseDocument.allCases) { document in
            Text(document.title).tag(document.rawValue)
          }
          Section(MacTransferL10n.text("mt_l_04")) {
            ForEach(pythonLicenses, id: \.path) { url in
              Text(url.deletingPathExtension().lastPathComponent).tag(url.path)
            }
          }
        }
        .listStyle(.sidebar)
        .frame(width: 220)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(.separator.opacity(0.45), lineWidth: 1)
        }

        ScrollView {
          Text(selectedContents)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(16)
        }
        .background(
          Color(nsColor: .controlBackgroundColor),
          in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(.separator.opacity(0.45), lineWidth: 1)
        }
      }
      .frame(maxHeight: .infinity)
    }
    .padding(24)
    .frame(minWidth: 850, minHeight: 540)
    .task {
      let loaded = await Task.detached(priority: .utility) { () -> [URL] in
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("PythonLicenses"),
          let urls = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)
        else { return [] }
        return urls.filter { $0.pathExtension == "txt" }
          .sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent)
              == .orderedAscending
          }
      }.value
      guard !Task.isCancelled else { return }
      pythonLicenses = loaded
    }
    .task(id: selection) {
      let current = selection
      let availablePython = pythonLicenses
      let text = await Task.detached(priority: .userInitiated) {
        if let document = LicenseDocument(rawValue: current) { return document.contents }
        guard let url = availablePython.first(where: { $0.path == current }),
          let content = try? String(contentsOf: url, encoding: .utf8)
        else {
          return MacTransferL10n.text("mt_l_06")
        }
        return content
      }.value
      guard !Task.isCancelled else { return }
      selectedContents = text
    }
  }
}
