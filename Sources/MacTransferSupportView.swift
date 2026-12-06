import AppKit
import SwiftUI

struct MacTransferSupportView: View {
  @Environment(\.dismiss) private var dismiss
  let device: PairedDevice?
  @State private var nickname = ""
  @State private var email = ""
  @State private var message = ""
  @State private var incidentDate = Date()
  @State private var errorMessage: String?
  @State private var isPreparing = false
  @State private var hasCrashReport = false
  @State private var hasPhoneReport = true
  private var valid: Bool {
    [nickname, email, message].allSatisfy {
      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(MacTransferL10n.text("mt_022"))
        .font(.title2.bold())
      Text(MacTransferL10n.text("mt_031"))
        .foregroundStyle(.secondary)
      TextField(MacTransferL10n.text("mt_032"), text: $nickname)
        .textFieldStyle(.roundedBorder)
      TextField(MacTransferL10n.text("mt_033"), text: $email)
        .textFieldStyle(.roundedBorder)
        .textContentType(.emailAddress)
      Text(MacTransferL10n.text("mt_034"))
        .font(.subheadline.weight(.medium))
      TextEditor(text: $message)
        .frame(height: 130)
        .padding(4)
        .background(
          Color(nsColor: .textBackgroundColor),
          in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
      DatePicker(
        MacTransferL10n.text("mt_log_incident"), selection: $incidentDate,
        displayedComponents: [.date, .hourAndMinute])
      Text(MacTransferL10n.text("mt_log_support_days"))
        .font(.caption).foregroundStyle(.secondary)
      Label(
        MacTransferL10n.text("mt_035"),
        systemImage: "doc.text"
      )
      .font(.callout).foregroundStyle(.secondary)
      if hasCrashReport {
        Label(
          MacTransferL10n.text("mt_crash_attachment"),
          systemImage: "waveform.path.ecg"
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      if !hasPhoneReport {
        Text(MacTransferL10n.text("mt_036"))
          .font(.caption).foregroundStyle(.orange)
      }
      if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
      HStack(spacing: 10) {
        if isPreparing { ProgressView().controlSize(.small) }
        Spacer()
        Button(MacTransferL10n.text("mt_037")) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(MacTransferL10n.text("mt_038")) { compose() }
          .buttonStyle(.borderedProminent)
          .disabled(!valid || isPreparing)
      }
    }
    .padding(24)
    .frame(width: 560)
    .task(id: device?.physicalDeviceID) {
      let targetDevice = device
      let status = await Task.detached(priority: .utility) {
        (
          CrashDiagnostics.latest() != nil,
          targetDevice.flatMap { SupportDiagnostics.phoneReport(for: $0) } != nil
        )
      }.value
      guard !Task.isCancelled else { return }
      hasCrashReport = status.0
      hasPhoneReport = status.1
    }
  }

  private func compose() {
    guard let service = NSSharingService(named: .composeEmail) else {
      errorMessage = MacTransferL10n.text("mt_039")
      return
    }
    isPreparing = true
    let device = self.device
    let incidentDate = self.incidentDate
    Task { @MainActor in
      defer { isPreparing = false }
      do {
        let attachments = try await Task.detached(priority: .utility) {
          try SupportDiagnostics.mailAttachments(for: device, incidentDate: incidentDate)
        }.value
        service.recipients = ["support@mochilog.ryuya-dev.net"]
        service.subject = "[MochiLog Mac] \(MacTransferL10n.text("mt_040"))"
        let body = """
          \(MacTransferL10n.text("mt_032")): \(nickname)
          \(MacTransferL10n.text("mt_033")): \(email)
          \(MacTransferL10n.text("mt_041")): \(device?.model ?? "-")
          \(MacTransferL10n.text("mt_log_incident")): \(incidentDate.formatted(date: .abbreviated, time: .shortened))

          \(MacTransferL10n.text("mt_034")):
          \(message)
          """
        service.perform(withItems: [body] + attachments)
      } catch { errorMessage = error.localizedDescription }
    }
  }
}
