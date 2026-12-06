import SwiftUI

struct LiveBatteryCard: View {
  let snapshot: LiveBatterySnapshot?
  let failed: Bool
  let busy: Bool
  let receive: () -> Void
  let send: () -> Void

  var body: some View {
    let fields = snapshot?.fields ?? []
    let summaryRows = BatteryPresentation.summary(
      values: snapshot?.values ?? [:], charging: snapshot?.charging, fields: fields)
    let headerTint: Color = failed ? .orange : (snapshot != nil ? .green : .secondary)

    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Image(systemName: "battery.100percent")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(headerTint)
          .accessibilityHidden(true)
        Text(MacTransferL10n.text("live_title"))
          .font(.headline)
        Spacer()
        if busy { ProgressView().controlSize(.small) }
      }
      Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
        GridRow {
          Text(MacTransferL10n.text("live_field"))
          Text(MacTransferL10n.text("live_value"))
        }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        ForEach(summaryRows) { row in
          Divider().gridCellColumns(2)
          GridRow(alignment: .top) {
            Text(MacTransferL10n.text("live_" + row.key))
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, alignment: .leading)
            Text(row.display(text: MacTransferL10n.text))
              .fontWeight(.medium)
              .monospacedDigit()
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }.font(.callout)
      if let date = snapshot?.parsedAcquiredDate {
        HStack(spacing: 6) {
          Text(MacTransferL10n.text("live_last"))
          Text(date, format: .dateTime.year().month().day().hour().minute().second())
            .monospacedDigit()
        }.font(.caption).foregroundStyle(.secondary)
      }
      if let snapshot {
        DisclosureGroup {
          if fields.isEmpty {
            Text(MacTransferL10n.text("live_details_missing")).font(.caption)
          } else {
            RawBatteryFieldsView(
              fields: BatteryPresentation.details(
                values: snapshot.values,
                charging: snapshot.charging, fields: fields),
              text: MacTransferL10n.text)
          }
        } label: {
          Label(MacTransferL10n.text("live_details"), systemImage: "list.bullet.rectangle")
        }
      }
      if failed {
        Label(MacTransferL10n.text("live_unavailable"), systemImage: "exclamationmark.triangle")
          .font(.caption.weight(.medium)).foregroundStyle(.orange)
      }
      HStack(spacing: 10) {
        Button(action: receive) {
          Label(MacTransferL10n.text("live_receive"), systemImage: "arrow.down.circle")
        }
        .buttonStyle(.borderedProminent)
        Button(action: send) {
          Label(MacTransferL10n.text("live_send"), systemImage: "paperplane")
        }
      }.disabled(busy)
      VStack(alignment: .leading, spacing: 4) {
        Text(MacTransferL10n.text("live_network_note")).font(.caption).foregroundStyle(.secondary)
        Text(MacTransferL10n.text("live_note")).font(.caption).foregroundStyle(.secondary)
      }
    }
    .padding(16)
    .background(
      Color(nsColor: .controlBackgroundColor),
      in: RoundedRectangle(cornerRadius: 14, style: .continuous)
    )
    .overlay {
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(.separator.opacity(0.45), lineWidth: 1)
    }
  }
}

private struct RawBatteryFieldsView: View {
  let fields: [RawBatteryField]
  let text: (String) -> String

  var body: some View {
    let grouped = Dictionary(grouping: fields, by: \.group)
    let sortedGroups = grouped.keys.sorted()

    VStack(alignment: .leading, spacing: 14) {
      Text(text("live_details_note")).font(.caption).foregroundStyle(.secondary)
      if fields.isEmpty { Text(text("live_details_empty")).font(.caption) }
      ForEach(sortedGroups, id: \.self) { group in
        let groupFields = grouped[group] ?? []
        DisclosureGroup {
          VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(groupFields.enumerated()), id: \.offset) { index, field in
              VStack(alignment: .leading, spacing: 4) {
                Text(field.label).font(.subheadline.weight(.medium)).textSelection(.enabled)
                Text(
                  field.kind == "boolean"
                    ? text(field.value == "true" ? "live_true" : "live_false")
                    : (field.kind == "data" ? "Base64 · " : "") + field.value
                )
                .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if index < groupFields.count - 1 {
                  Divider()
                }
              }
            }
          }.padding(.top, 8)
        } label: {
          HStack {
            Text(group.isEmpty ? text("live_details_general") : group)
            Spacer()
            Text(String(groupFields.count))
              .font(.caption2.weight(.semibold))
              .monospacedDigit()
              .foregroundStyle(.secondary)
              .padding(.horizontal, 7)
              .padding(.vertical, 2)
              .background(.quaternary.opacity(0.5), in: Capsule())
          }
        }
      }
    }
  }
}
