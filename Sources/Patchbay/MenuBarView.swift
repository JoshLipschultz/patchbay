import AppKit
import RoutingKit
import SwiftUI

/// The popover: problems first, then outputs, inputs and the apps using audio.
struct MenuBarView: View {
    @Environment(RoutingStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sound").font(.headline)
                Spacer()
                ProfileChip()
            }
            ForEach(store.findings.filter { $0.severity != .info }) { FindingBanner(finding: $0) }
            if let error = store.lastError {
                Label(error, systemImage: "xmark.octagon").font(.callout).foregroundStyle(.red)
            }

            section("Output") {
                ForEach(store.snapshot.outputDevices) { device in
                    DeviceChoice(device: device, role: .output)
                }
            }
            section("Input") {
                ForEach(store.snapshot.inputDevices) { device in
                    DeviceChoice(device: device, role: .input)
                }
            }
            section("Apps using audio") {
                if store.activeGroups.isEmpty {
                    Text("Nothing is playing or recording.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(store.activeGroups) { group in
                    HStack(spacing: 8) {
                        AppIcon(group: group, size: 16)
                        Text(group.name).lineLimit(1)
                        Spacer(minLength: 8)
                        ActivitySummary(group: group)
                    }
                }
            }

            Divider()
            HStack {
                Button("Open Patchbay") {
                    openWindow(id: MainWindow.id)
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(12)
        .frame(width: 360)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content()
        }
    }
}

/// A device row that makes the device the default when clicked.
private struct DeviceChoice: View {
    @Environment(RoutingStore.self) private var store
    let device: AudioDevice
    let role: DeviceRole

    private var isDefault: Bool { store.snapshot.defaultDevice(role.defaultRole) == device.id }

    var body: some View {
        Button {
            store.setDefault(role.defaultRole, to: device.id)
            if role == .output { store.setDefault(.systemOutput, to: device.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").opacity(isDefault ? 1 : 0).foregroundStyle(.tint)
                Image(systemName: device.symbol(for: role)).frame(width: 18)
                Text(device.name).lineLimit(1)
                Spacer(minLength: 8)
                Text(formatRate(device.nominalRate)).font(.caption).foregroundStyle(.secondary)
                if let owner = device.hogPID {
                    Pill(text: store.ownerName(owner), systemImage: "lock.fill")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Tested: the HAL accepts making a device held by another app the default, then ignores it.
        .disabled(store.otherOwner(of: device) != nil && !isDefault)
        .help(helpText)
    }

    private var helpText: String {
        if isDefault { return "The \(role.defaultRole.label)" }
        if let owner = store.otherOwner(of: device) {
            return "Can't be the \(role.defaultRole.label) while \(store.ownerName(owner)) has exclusive use"
        }
        return "Make this the \(role.defaultRole.label)"
    }
}
