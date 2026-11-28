import RoutingKit
import SwiftUI

/// Every audio client, gathered into apps.
struct AppsView: View {
    @Environment(RoutingStore.self) private var store
    @State private var showSystem = false

    var body: some View {
        let groups = store.groups
        List {
            Section("Active") {
                if store.activeGroups.isEmpty {
                    Text("Nothing is playing or recording.").foregroundStyle(.secondary)
                }
                ForEach(store.activeGroups) { AppGroupRow(group: $0) }
            }
            Section("Connected, idle") {
                ForEach(groups.filter { !$0.isActive && ($0.kind == .app || $0.kind == .sharedService) }) {
                    AppGroupRow(group: $0)
                }
            }
            let quiet = groups.filter { !$0.isActive && ($0.kind == .systemService || $0.kind == .commandLine) }
            Section {
                if showSystem {
                    ForEach(quiet) { AppGroupRow(group: $0) }
                }
            } header: {
                HStack {
                    Text("System services and tools")
                    Spacer()
                    Button(showSystem ? "Hide \(quiet.count)" : "Show \(quiet.count)") { showSystem.toggle() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
        }
        .navigationTitle("Apps")
        .navigationSubtitle("\(groups.count) apps from \(store.snapshot.processes.count) processes")
    }
}

private struct AppGroupRow: View {
    let group: AppGroup

    var body: some View {
        DisclosureGroup {
            ForEach(group.processes) { p in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(verbatim: "pid \(p.pid)").font(.system(.callout, design: .monospaced))
                        Text(p.bundleID ?? "no bundle ID").foregroundStyle(.secondary)
                        Spacer()
                        if p.isRunningOutput { Pill(text: "output", tint: .blue) }
                        if p.isRunningInput { Pill(text: "input", tint: .orange) }
                    }
                    if let path = p.executablePath {
                        Text(path).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 2)
            }
        } label: {
            HStack(spacing: 10) {
                AppIcon(group: group, size: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(group.name)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                ActivitySummary(group: group)
            }
        }
    }

    private var subtitle: String {
        let count = group.processes.count == 1 ? "1 process" : "\(group.processes.count) processes"
        switch group.kind {
        case .app: return count
        case .sharedService: return "\(count) · plays for several apps; which one is a guess"
        case .systemService: return "\(count) · part of macOS"
        case .commandLine: return "\(count) · no app bundle"
        }
    }
}
