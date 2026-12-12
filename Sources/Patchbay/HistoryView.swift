import RoutingKit
import SwiftUI

/// Events newest first: this run's, then saved ones from earlier runs, with the moment this run
/// began marked.
struct HistoryView: View {
    @Environment(RoutingStore.self) private var store
    @State private var filter: Filter = .all
    @State private var showConnections = false
    @State private var selection: RoutingEvent.ID?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", devices = "Devices", defaults = "Defaults", exclusive = "Exclusive", rates = "Rates", activity = "Apps", profiles = "Profiles"
        var id: Self { self }

        func matches(_ kind: RoutingEvent.Kind) -> Bool {
            switch self {
            case .all: true
            case .devices: kind == .devices
            case .defaults: kind == .defaults
            case .exclusive: kind == .exclusive
            case .rates: kind == .rates
            case .activity: kind == .activity || kind == .connections
            case .profiles: kind == .profiles
            }
        }
    }

    /// Run starts stay in every filter, so the boundary between runs is always visible.
    private var rows: [RoutingEvent] {
        store.events.filter { e in
            e.isRunStart
                || (filter.matches(e.kind) && (showConnections || e.kind != .connections || filter == .activity))
        }
    }

    /// The newest run start is this run's: restored events always come after this run's.
    private var currentRunStart: RoutingEvent.ID? { store.events.first { $0.isRunStart }?.id }

    var body: some View {
        let rows = rows
        let currentRunStart = currentRunStart
        let showsDates = rows.contains { !Calendar.current.isDateInToday($0.time) }
        VStack(spacing: 0) {
            filterBar
            Divider()
            Table(rows, selection: $selection) {
                TableColumn("Time") { e in
                    Group {
                        if Calendar.current.isDateInToday(e.time) {
                            Text(e.time, format: .dateTime.hour().minute().second())
                        } else {
                            // Minutes are enough in the list for other days; the detail below has
                            // the seconds.
                            Text(e.time, format: .dateTime.month(.abbreviated).day().hour().minute())
                        }
                    }
                    .monospacedDigit()
                }
                .width(min: 70, ideal: showsDates ? 110 : 80, max: showsDates ? 140 : 90)
                TableColumn("Event") { e in
                    if e.id == currentRunStart {
                        HStack(spacing: 6) {
                            Image(systemName: "play.circle.fill").foregroundStyle(.tint)
                            Text(e.summary).fontWeight(.semibold)
                            Pill(text: "This run", tint: .accentColor)
                        }
                        .help("Everything above happened since Patchbay started; below is saved history.")
                    } else if e.isRunStart {
                        Label(e.summary, systemImage: "play.circle").foregroundStyle(.secondary)
                    } else {
                        Text(e.summary)
                    }
                }
                // The ideals add up to what fits beside the sidebar at the window's minimum width
                // (820): the table doesn't shrink columns to fit, it scrolls sideways instead.
                .width(min: 180, ideal: showsDates ? 220 : 250)
                TableColumn("Cause") { e in
                    Text(e.cause ?? "Unknown").foregroundStyle(e.cause == nil ? .secondary : .primary)
                }
                .width(min: 70, ideal: 100)
                TableColumn("Confidence") { e in
                    Pill(text: e.confidence.label, tint: e.confidence.tint)
                }
                .width(min: 76, ideal: 84, max: 100)
            }
            if let event = rows.first(where: { $0.id == selection }) {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text(event.summary).fontWeight(.medium)
                    Text(event.time, format: .dateTime.weekday(.wide).month(.wide).day().hour().minute().second())
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    // Not fixedSize: with it, selecting a row in a 640-point window laid the content
                    // out 1,845 points tall.
                    Text(event.reason).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        }
        .navigationTitle("History")
    }

    /// In the page rather than the toolbar: the macOS 26 toolbar spaces segments wider, and below
    /// about 900 points it moved the whole filter into its overflow menu, even at the small size.
    private var filterBar: some View {
        HStack(spacing: 16) {
            // Seven segments are about 560 points at the regular size in the macOS 26 style, more
            // than the page has beside the sidebar at the minimum width (820). Small fits there;
            // the menu is for anything narrower.
            ViewThatFits(in: .horizontal) {
                filterPicker.pickerStyle(.segmented).controlSize(Self.segmentSize)
                filterPicker.pickerStyle(.menu)
            }
            Toggle("Connections", isOn: $showConnections)
                .help("Include apps connecting to and leaving the audio system")
                .fixedSize()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var filterPicker: some View {
        Picker("Show", selection: $filter) {
            ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
    }

    private static var segmentSize: ControlSize {
        if #available(macOS 26, *) { .small } else { .regular }
    }
}

private extension RoutingEvent {
    /// The event that opens each run, as `RoutingEvent.started` makes it. Profile events share its
    /// kind, so the summary decides.
    @MainActor var isRunStart: Bool { kind == .watcher && summary == "\(RoutingStore.appName) started watching" }
}
