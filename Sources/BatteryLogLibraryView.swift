import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BatteryLogLibraryView: View {
  @EnvironmentObject private var model: CompanionModel
  @State private var rows: [StoredBatteryLog] = []
  @State private var archiveBytes: Int64 = 0
  @State private var rawBytes: Int64 = 0
  @State private var compress = BatteryLogStorage.compressionEnabled
  @State private var optimizing = false
  @State private var pendingBytes: Int64 = 0
  @State private var selected: Set<String> = []
  @State private var search = ""
  @State private var retain = BatteryLogStorage.retainsAfterDelivery
  @State private var limitMB = BatteryLogStorage.limitMB
  @State private var months = BatteryLogStorage.retentionMonths
  @State private var showingDelete = false
  @State private var notice: String?
  @State private var refreshGeneration = 0

  private var visibleRows: [StoredBatteryLog] {
    guard !search.isEmpty else { return rows }
    return rows.filter { item in
      item.deviceName.localizedCaseInsensitiveContains(search)
        || item.kind.localizedCaseInsensitiveContains(search)
        || item.name.localizedCaseInsensitiveContains(search)
        || item.logDay.localizedCaseInsensitiveContains(search)
    }
  }

  private func currentSelectedRows() -> [StoredBatteryLog] {
    guard !selected.isEmpty else { return [] }
    return rows.filter { selected.contains($0.id) }
  }

  private func capacity(_ value: Int) -> String {
    if value == 0 { return MacTransferL10n.text("mt_battery_unlimited") }
    if value == 1000 || value == 5000 { return "\(value / 1000) GB" }
    return "\(value) MB"
  }

  private func duration(_ value: Int) -> String {
    if value == 0 { return MacTransferL10n.text("mt_battery_unlimited") }
    let formatter = DateComponentsFormatter()
    formatter.unitsStyle = .full
    let years = value == 12 || value == 24
    formatter.allowedUnits = years ? .year : .month
    let components = years ? DateComponents(year: value / 12) : DateComponents(month: value)
    return formatter.string(from: components) ?? String(value)
  }

  private var usage: String {
    let stored = ByteCountFormatter.string(fromByteCount: archiveBytes, countStyle: .file)
    let raw = ByteCountFormatter.string(fromByteCount: rawBytes, countStyle: .file)
    let saved = rawBytes > 0 ? max(0, 1 - Double(archiveBytes) / Double(rawBytes)) : 0
    let percent = saved.formatted(.percent.precision(.fractionLength(1)))
    return MacTransferL10n.format("mt_battery_usage", stored, raw, percent, capacity(limitMB))
  }

  var body: some View {
    let selectedRows = currentSelectedRows()
    let pairedIDs = Set(model.state.devices.map(\.physicalDeviceID))
    let canResend = selectedRows.contains { !$0.pending && pairedIDs.contains($0.deviceID) }
    let canDelete = selectedRows.contains { !$0.pending }
    let visible = visibleRows

    VStack(alignment: .leading, spacing: 18) {
      GroupBox(MacTransferL10n.text("mt_battery_storage_policy")) {
        VStack(alignment: .leading, spacing: 12) {
          Toggle(MacTransferL10n.text("mt_battery_keep_after_send"), isOn: $retain)
            .onChange(of: retain) { _, value in BatteryLogStorage.retainsAfterDelivery = value }
          Text(MacTransferL10n.text("mt_battery_keep_hint"))
            .font(.caption).foregroundStyle(.secondary)
          HStack {
            Toggle(MacTransferL10n.text("mt_battery_compression"), isOn: $compress)
              .onChange(of: compress) { _, value in
                BatteryLogStorage.compressionEnabled = value
                if value { optimize() }
              }
            Spacer()
            if optimizing { ProgressView().controlSize(.small) }
            Button(MacTransferL10n.text("mt_battery_optimize")) { optimize() }
              .disabled(!compress || optimizing)
          }
          HStack(spacing: 18) {
            Picker(MacTransferL10n.text("mt_battery_limit"), selection: $limitMB) {
              ForEach(Set([0, 100, 500, 1000, 5000, limitMB]).sorted(), id: \.self) { value in
                Text(capacity(value)).tag(value)
              }
            }
            Picker(MacTransferL10n.text("mt_battery_duration"), selection: $months) {
              ForEach(Set([0, 1, 3, 6, 12, 24, months]).sorted(), id: \.self) { value in
                Text(duration(value)).tag(value)
              }
            }
          }
          .onChange(of: limitMB) { _, value in
            Task.detached(priority: .utility) {
              BatteryLogStorage.limitMB = value
              await MainActor.run { refresh(prune: false) }
            }
          }
          .onChange(of: months) { _, value in
            Task.detached(priority: .utility) {
              BatteryLogStorage.retentionMonths = value
              await MainActor.run { refresh(prune: false) }
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
      }

      HStack {
        Label(usage, systemImage: "externaldrive")
          .monospacedDigit()
        Spacer()
        Text(
          "\(MacTransferL10n.text("mt_battery_pending_usage")): \(ByteCountFormatter.string(fromByteCount: pendingBytes, countStyle: .file))"
        )
        .monospacedDigit()
        .foregroundStyle(.secondary)
      }
      .font(.callout)

      HStack(spacing: 8) {
        HStack(spacing: 6) {
          TextField(MacTransferL10n.text("mt_battery_search"), text: $search)
            .textFieldStyle(.roundedBorder)
          if !search.isEmpty {
            Button {
              search = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
          }
        }
        Button {
          refresh(prune: true)
        } label: {
          Label(MacTransferL10n.text("mt_015"), systemImage: "arrow.clockwise")
        }
      }

      Group {
        if visible.isEmpty {
          VStack(spacing: 8) {
            Image(systemName: "archivebox")
              .font(.title2)
              .foregroundStyle(.tertiary)
            Text(MacTransferL10n.text("mt_047"))
              .font(.callout)
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, minHeight: 260)
          .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
          List(visible, selection: $selected) { item in
            HStack(spacing: 12) {
              Image(systemName: item.pending ? "arrow.up.circle.fill" : "archivebox.fill")
                .foregroundStyle(item.pending ? .orange : .green)
                .accessibilityHidden(true)
              VStack(alignment: .leading, spacing: 3) {
                Text(item.deviceName).fontWeight(.medium)
                Text("\(item.logDay) · \(item.kind == "Watch" ? "Apple Watch" : "iPhone / iPad")")
                  .font(.caption).monospacedDigit().foregroundStyle(.secondary)
              }
              Spacer()
              Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                .monospacedDigit().foregroundStyle(.secondary)
              Text(MacTransferL10n.text(item.pending ? "mt_battery_pending" : "mt_battery_saved"))
                .font(.caption2.weight(.medium))
                .foregroundStyle(item.pending ? .orange : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(
                  (item.pending ? Color.orange : Color.secondary).opacity(0.12),
                  in: Capsule()
                )
            }
            .padding(.vertical, 2)
            .help(item.relativePath)
            .tag(item.id)
          }
          .frame(minHeight: 260)
          .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
      }
      .overlay {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(.separator.opacity(0.45), lineWidth: 1)
      }

      HStack(spacing: 10) {
        Button {
          exportSelection(selectedRows)
        } label: {
          Label(MacTransferL10n.text("mt_battery_export"), systemImage: "square.and.arrow.up")
        }
        .disabled(selectedRows.isEmpty)

        Button {
          exportSelection(selectedRows, zip: true)
        } label: {
          Label(MacTransferL10n.text("mt_battery_zip"), systemImage: "doc.zipper")
        }
        .disabled(selectedRows.isEmpty)

        Button {
          resendSelection(selectedRows)
        } label: {
          Label(MacTransferL10n.text("mt_battery_resend"), systemImage: "paperplane")
        }
        .disabled(!canResend)

        Spacer()

        Button(role: .destructive) {
          showingDelete = true
        } label: {
          Label(MacTransferL10n.text("mt_battery_delete"), systemImage: "trash")
        }
        .disabled(!canDelete)
      }

      Text(MacTransferL10n.text("mt_battery_pending_hint"))
        .font(.caption).foregroundStyle(.secondary)
      if let notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
    }
    .onAppear { refresh(prune: true) }
    .onReceive(NotificationCenter.default.publisher(for: BatteryLogStorage.maintenanceFinished)) {
      _ in
      refresh(prune: false)
    }
    .confirmationDialog(
      MacTransferL10n.text("mt_battery_delete_confirm"),
      isPresented: $showingDelete
    ) {
      Button(MacTransferL10n.text("mt_battery_delete"), role: .destructive) {
        let targets = currentSelectedRows()
        Task.detached(priority: .userInitiated) {
          do {
            try BatteryLogStorage.delete(targets)
            await MainActor.run {
              selected.removeAll()
              refresh(prune: false)
            }
          } catch {
            await MainActor.run { notice = error.localizedDescription }
          }
        }
      }
    }
  }

  private func optimize() {
    guard !optimizing else { return }
    optimizing = true
    Task.detached(priority: .utility) {
      do {
        try BatteryLogStorage.compactArchives()
        await MainActor.run {
          optimizing = false
          refresh(prune: true)
        }
      } catch {
        await MainActor.run {
          optimizing = false
          notice = error.localizedDescription
        }
      }
    }
  }

  private func refresh(prune: Bool) {
    refreshGeneration += 1
    let generation = refreshGeneration
    let devices = model.state.devices
    Task.detached(priority: .userInitiated) {
      var pruneError: String?
      if prune {
        do { try BatteryLogStorage.prune() } catch { pruneError = error.localizedDescription }
      }
      let listed = BatteryLogStorage.list(devices: devices)
      var archived: Int64 = 0
      var original: Int64 = 0
      var pending: Int64 = 0
      for item in listed {
        if item.pending {
          pending += item.size
        } else {
          archived += item.size
          original += item.rawSize
        }
      }
      let finalPruneError = pruneError
      let finalArchived = archived
      let finalOriginal = original
      let finalPending = pending
      let ids = Set(listed.map(\.id))
      await MainActor.run {
        guard refreshGeneration == generation else { return }
        if let finalPruneError { notice = finalPruneError }
        rows = listed
        archiveBytes = finalArchived
        rawBytes = finalOriginal
        pendingBytes = finalPending
        selected.formIntersection(ids)
      }
    }
  }

  private func exportSelection(_ selectedRows: [StoredBatteryLog], zip: Bool = false) {
    let panel: NSSavePanel
    if zip {
      panel = NSSavePanel()
      panel.allowedContentTypes = [.zip]
      panel.nameFieldStringValue = "MochiLog.zip"
    } else {
      let open = NSOpenPanel()
      open.canChooseDirectories = true
      open.canChooseFiles = false
      open.prompt = MacTransferL10n.text("mt_battery_export")
      panel = open
    }
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    Task.detached(priority: .userInitiated) {
      do {
        if zip {
          try BatteryLogStorage.exportZIP(selectedRows, to: destination)
        } else {
          try BatteryLogStorage.export(selectedRows, to: destination)
        }
        await MainActor.run {
          notice = "\(selectedRows.count) \(MacTransferL10n.text("mt_battery_exported"))"
        }
      } catch { await MainActor.run { notice = error.localizedDescription } }
    }
  }

  private func resendSelection(_ selectedRows: [StoredBatteryLog]) {
    let devices = model.state.devices
    Task.detached(priority: .userInitiated) {
      do {
        let count = try BatteryLogStorage.requeue(selectedRows, devices: devices)
        await MainActor.run {
          model.sendQueuedNow()
          notice = "\(count) \(MacTransferL10n.text("mt_battery_requeued"))"
          refresh(prune: false)
        }
      } catch { await MainActor.run { notice = error.localizedDescription } }
    }
  }
}
