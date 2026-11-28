import RoutingKit
import SwiftUI

struct DeviceDetailView: View {
    @Environment(RoutingStore.self) private var store
    let deviceID: DeviceID
    let role: DeviceRole

    var body: some View {
        if let device = store.snapshot.device(deviceID) {
            content(device)
        } else {
            ContentUnavailableView("Device disconnected", systemImage: "cable.connector.slash",
                                   description: Text("It left the device list. Pick another in the sidebar."))
        }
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
                            if role == .output, d.outputMuted == true { Pill(text: "muted", systemImage: "speaker.slash") }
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
