import RoutingKit
import SwiftUI

struct DeviceDetailView: View {
    @Environment(RoutingStore.self) private var store
    @Environment(AppAudioController.self) private var appAudio
    @Environment(AppSettings.self) private var settings
    let deviceID: DeviceID
    let role: DeviceRole

    @State private var signal = SignalPathModel()
    @State private var selectedStage: String?

    var body: some View {
        Group {
            if let device = store.snapshot.device(deviceID) {
                content(device)
            } else {
                ContentUnavailableView("Device disconnected", systemImage: "cable.connector.slash",
                                       description: Text("It left the device list. Pick another in the sidebar."))
            }
        }
        .task(id: SourceScan(pids: playingPIDs, enabled: role == .output && settings.inspectSourceFiles)) {
            await signal.scanSources(pids: playingPIDs, enabled: role == .output && settings.inspectSourceFiles)
        }
        .task(id: role) {
            if role == .input { await signal.watchTaps() } else { signal.stopWatchingTaps() }
        }
        .onDisappear { signal.stopWatchingTaps() }
        .onChange(of: deviceID) { selectedStage = nil }
    }

    /// What decides the source-file scan; a change restarts it.
    private struct SourceScan: Equatable {
        var pids: Set<Int32>
        var enabled: Bool
    }

    /// Every process of every app playing to this device. A helper may be the one with the file
    /// open, so all of an app's processes are scanned, not only the one running output. Apps
    /// Patchbay moved here count too.
    private var playingPIDs: Set<Int32> {
        let groups = store.groups.filter { group in
            group.processes.contains { $0.isRunningOutput && $0.outputDevices.contains(deviceID) }
                || (group.isPlaying && group.ruleKey.flatMap { store.taps[$0] }.map { $0.mutesApp && $0.destination == deviceID } ?? false)
        }
        return Set(groups.flatMap(\.pids)).subtracting([store.snapshot.ownPID])
    }

    private func signalPath(_ d: AudioDevice) -> SignalPath {
        guard role == .output else { return SignalPath.input(device: d, snapshot: store.snapshot) }
        var rules: [String: AppRule] = [:]
        var levels: [String: Float] = [:]
        for group in store.groups where group.isPlaying {
            guard let key = group.ruleKey else { continue }
            rules[key] = appAudio.rule(for: key)
            levels[key] = appAudio.level(for: key)
        }
        // While inspection is on but the first scan hasn't finished (a few milliseconds), say
        // no file is open rather than that inspection is off.
        let sources = settings.inspectSourceFiles ? (signal.sources ?? [:]) : nil
        return SignalPath.output(device: d, snapshot: store.snapshot, sources: sources, rules: rules,
                                 taps: store.taps, levels: levels, permission: appAudio.permission)
    }

    private func content(_ d: AudioDevice) -> some View {
        let lockedBy = d.hogPID.flatMap { $0 == store.snapshot.ownPID ? nil : $0 }
        let users = store.groups(using: d.id)
        return Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: d.symbol(for: role)).font(.title2).frame(width: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.name).font(.title3).fontWeight(.semibold)
                        Text("\(d.transport.label) · \(d.channelSummary)").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let owner = d.hogPID {
                        Pill(text: "Exclusive · \(store.ownerName(owner))", systemImage: "lock.fill", tint: .orange)
                    } else {
                        Pill(text: d.isRunningSomewhere ? "Shared · in use" : "Shared · idle")
                    }
                }
            }

            Section("Routing") {
                defaultRow(d, role.defaultRole)
                if role == .output { defaultRow(d, .systemOutput) }
                LabeledContent("Exclusive owner") {
                    if let owner = d.hogPID {
                        Text(verbatim: "\(store.ownerName(owner)) · pid \(owner)")
                    } else {
                        Text("None").foregroundStyle(.secondary)
                    }
                }
            }

            let path = signalPath(d)
            Section {
                VStack(spacing: 12) {
                    SignalPathDiagram(path: path, selection: $selectedStage)
                    SignalPathLegend()
                    StageInspectorPanel(stage: selectedStage.flatMap(path.stage(id:)))
                }
                .padding(.vertical, 6)
            } header: {
                Text("Signal path")
            } footer: {
                Text(role == .output
                     ? "From each app to the speaker: where the audio is changed, and how each step is known."
                     : "From the mic to each app recording it: where the audio is changed, and how each step is known.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if role == .input {
                Section("Who's listening") {
                    WhoIsListeningView(device: d, path: path, taps: signal.taps, tapsLoaded: signal.tapsLoaded)
                }
            }

            Section("Format") {
                Picker("Sample rate", selection: Binding(
                    get: { d.nominalRate },
                    set: { store.setRate($0, on: d.id) }
                )) {
                    ForEach(d.availableRates, id: \.self) { Text(formatRate($0)).tag($0) }
                }
                .disabled(lockedBy != nil)
                if let lockedBy {
                    Text("Locked by \(store.ownerName(lockedBy)). While a device is held exclusively, only its owner can change the format.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let format = role == .output ? d.outputFormat : d.inputFormat {
                    LabeledContent("Wire format", value: "\(format.sampleType) · \(format.channels) ch")
                }
                if let frames = d.bufferFrames, let ms = d.bufferMilliseconds {
                    LabeledContent("IO buffer", value: "\(frames) frames · \(String(format: "%.1f", ms)) ms")
                }
                if let volume = role == .output ? d.outputVolume : d.inputVolume {
                    LabeledContent(role == .output ? "Volume" : "Input gain") {
                        HStack {
                            Text("\(Int((volume * 100).rounded()))%")
                            if role == .output, d.outputMuted == true {
                                Pill(text: "muted", systemImage: "speaker.slash")
                                if d.canSetOutputMute {
                                    Button("Unmute") { store.setOutputMuted(false, on: d.id) }.controlSize(.small)
                                }
                            }
                        }
                    }
                }
            }

            Section("Apps on this device") {
                if users.isEmpty {
                    Text(d.isRunningSomewhere ? "Running, but no listed app reports using it." : "No app is using it.")
                        .foregroundStyle(.secondary)
                }
                ForEach(users) { group in
                    HStack(spacing: 8) {
                        AppIcon(group: group)
                        Text(group.name)
                        Spacer()
                        ActivitySummary(group: group)
                    }
                }
            }

            Section("Identity") {
                LabeledContent("UID") { Text(d.uid).textSelection(.enabled).font(.system(.body, design: .monospaced)) }
                if !d.manufacturer.isEmpty { LabeledContent("Manufacturer", value: d.manufacturer) }
                LabeledContent("Object ID", value: "\(d.id) (changes across reboots)")
            }
        }
        .formStyle(.grouped)
        .navigationTitle(d.name)
    }

    @ViewBuilder
    private func defaultRow(_ d: AudioDevice, _ role: DefaultRole) -> some View {
        let isDefault = store.snapshot.defaultDevice(role) == d.id
        let current = store.snapshot.device(store.snapshot.defaultDevice(role))
        LabeledContent(role == .systemOutput ? "Alert sounds" : (role == .input ? "Default input" : "Default output")) {
            if isDefault {
                Label("This device", systemImage: "checkmark").foregroundStyle(.tint)
            } else {
                HStack {
                    Text(current.map { "Now: \($0.name)" } ?? "Now: none").foregroundStyle(.secondary)
                    if let owner = store.otherOwner(of: d) {
                        // Tested: the HAL accepts this request and then ignores it.
                        Text("Unavailable while \(store.ownerName(owner)) has exclusive use")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Use this device") { store.setDefault(role, to: d.id) }
                    }
                }
            }
        }
    }
}
