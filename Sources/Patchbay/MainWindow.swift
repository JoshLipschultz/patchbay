import RoutingKit
import SwiftUI

enum SidebarItem: Hashable {
    case device(DeviceID, DeviceRole)
    case aggregate(DeviceID)
    case newAggregate
    case apps
    case profiles
    case history
    case recordings
    case inspector
}

struct MainWindow: View {
    static let id = "main"

    @Environment(RoutingStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(RecordingController.self) private var recordings
    @State private var selection: SidebarItem?

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Outputs") {
                    ForEach(store.snapshot.outputDevices.filter { $0.transport != .aggregate }) { device in
                        DeviceSidebarRow(device: device, role: .output).tag(SidebarItem.device(device.id, .output))
                    }
                }
                Section("Inputs") {
                    ForEach(store.snapshot.inputDevices.filter { $0.transport != .aggregate }) { device in
                        DeviceSidebarRow(device: device, role: .input).tag(SidebarItem.device(device.id, .input))
                    }
                }
                Section("Aggregates") {
                    ForEach(store.snapshot.devices.filter { $0.transport == .aggregate && !$0.isHidden }) { device in
                        DeviceSidebarRow(device: device, role: device.hasOutput ? .output : .input)
                            .tag(SidebarItem.aggregate(device.id))
                    }
                    Label("New aggregate", systemImage: "plus").foregroundStyle(.secondary).tag(SidebarItem.newAggregate)
                }
                Section("System") {
                    // .badge before .tag: with the tag inside the badge, selecting the row through
                    // accessibility (VoiceOver, Voice Control) reported success and changed nothing.
                    Label("Apps", systemImage: "square.grid.2x2")
                        .badge(store.activeGroups.count).tag(SidebarItem.apps)
                    Label("Profiles", systemImage: "slider.horizontal.3").tag(SidebarItem.profiles)
                    Label("History", systemImage: "clock.arrow.circlepath").tag(SidebarItem.history)
                    Label("Recordings", systemImage: "record.circle")
                        .badge(recordings.active.count).tag(SidebarItem.recordings)
                    if settings.developerMode {
                        Label("Property inspector", systemImage: "list.bullet.rectangle").tag(SidebarItem.inspector)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            detail
                .safeAreaInset(edge: .top, spacing: 0) {
                    let banners = store.findings.filter { $0.severity != .info }
                    if !banners.isEmpty || store.lastError != nil {
                        VStack(spacing: 8) {
                            if let error = store.lastError {
                                HStack(alignment: .firstTextBaseline) {
                                    Label(error, systemImage: "xmark.octagon").foregroundStyle(.red)
                                    Spacer()
                                    Button("Dismiss") { store.lastError = nil }.buttonStyle(.borderless)
                                }
                            }
                            ForEach(banners) { FindingBanner(finding: $0) }
                        }
                            .padding([.horizontal, .top], 16)
                            .padding(.bottom, 4)
                            .background(.background)
                    }
                }
        }
        .onChange(of: store.hasSnapshot, initial: true) {
            guard selection == nil, store.hasSnapshot else { return }
            // `-initialView apps` or `-initialView history` on the command line, for scripted screenshots.
            switch UserDefaults.standard.string(forKey: "initialView") {
            case "apps": selection = .apps; return
            case "history": selection = .history; return
            case "recordings": selection = .recordings; return
            case "profiles": selection = .profiles; return
            case "inspector": selection = .inspector; return
            case "newAggregate": selection = .newAggregate; return
            case "input":
                if let input = store.snapshot.device(store.snapshot.defaultInput) {
                    selection = .device(input.id, .input); return
                }
            default: break
            }
            if let first = store.snapshot.device(store.snapshot.defaultOutput) ?? store.snapshot.outputDevices.first {
                selection = .device(first.id, .output)
            } else {
                selection = .apps
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .device(let id, let role): DeviceDetailView(deviceID: id, role: role)
        case .aggregate(let id): AggregateDetailView(deviceID: id)
        case .newAggregate: NewAggregateView(onCreated: { selection = .aggregate($0) })
        case .apps: AppsView()
        case .profiles: ProfilesView()
        case .history: HistoryView()
        case .recordings: RecordingsView()
        case .inspector: InspectorView()
        case nil: ContentUnavailableView("Reading audio devices…", systemImage: "hifispeaker")
        }
    }
}

private struct DeviceSidebarRow: View {
    @Environment(RoutingStore.self) private var store
    let device: AudioDevice
    let role: DeviceRole

    var body: some View {
        Label {
            HStack {
                Text(device.name).lineLimit(1)
                Spacer()
                if device.hogPID != nil { Image(systemName: "lock.fill").foregroundStyle(.secondary).help("Exclusive use") }
                if store.snapshot.defaultDevice(role.defaultRole) == device.id {
                    Image(systemName: "checkmark").foregroundStyle(.tint).help("The \(role.defaultRole.label)")
                }
            }
        } icon: {
            Image(systemName: device.symbol(for: role))
        }
    }
}
