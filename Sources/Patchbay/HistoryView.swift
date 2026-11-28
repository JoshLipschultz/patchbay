import RoutingKit
import SwiftUI

/// Events derived from snapshot changes since launch, newest first.
struct HistoryView: View {
    @Environment(RoutingStore.self) private var store
    @State private var filter: Filter = .all
    @State private var showConnections = false
    @State private var selection: RoutingEvent.ID?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", devices = "Devices", defaults = "Defaults", exclusive = "Exclusive", rates = "Rates", activity = "Apps"
        var id: Self { self }

        func matches(_ kind: RoutingEvent.Kind) -> Bool {
            switch self {
            case .all: true
            case .devices: kind == .devices
            case .defaults: kind == .defaults
            case .exclusive: kind == .exclusive
            case .rates: kind == .rates
            case .activity: kind == .activity || kind == .connections
            }
        }
    }

    private var rows: [RoutingEvent] {
        store.events.filter { filter.matches($0.kind) && (showConnections || $0.kind != .connections || filter == .activity) }
    }

    var body: some View {
        VStack(spacing: 0) {
            Table(rows, selection: $selection) {
                TableColumn("Time") { e in
                    Text(e.time, format: .dateTime.hour().minute().second()).monospacedDigit()
                }
                .width(min: 70, ideal: 80, max: 90)
                TableColumn("Event", value: \.summary)
                TableColumn("Cause") { e in
                    Text(e.cause ?? "Unknown").foregroundStyle(e.cause == nil ? .secondary : .primary)
                }
                .width(min: 80, ideal: 120)
                TableColumn("Confidence") { e in
                    Pill(text: e.confidence.label, tint: e.confidence.tint)
                }
                .width(min: 80, ideal: 90, max: 100)
            }
            if let event = rows.first(where: { $0.id == selection }) {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text(event.summary).fontWeight(.medium)
                    Text(event.reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        }
        .navigationTitle("History")
        .toolbar {
            ToolbarItem {
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            ToolbarItem {
                Toggle("Connections", isOn: $showConnections)
                    .help("Include apps connecting to and leaving the audio system")
            }
        }
    }
}
