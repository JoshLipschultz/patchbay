import AppKit
import RoutingKit
import SwiftUI

/// The popover: problems first, then outputs, inputs and the apps using audio.
struct MenuBarView: View {
    @Environment(RoutingStore.self) private var store
    @Environment(AppAudioController.self) private var appAudio
    @Environment(RecordingController.self) private var recordings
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
            if appAudio.permission == .denied { CapturePermissionBanner() }

            // Patchbay's own tap aggregates are private plumbing, not devices to choose.
            section("Output") {
                ForEach(store.snapshot.outputDevices.filter { !$0.isTapAggregate }) { device in
                    DeviceChoice(device: device, role: .output)
                }
            }
            section("Input") {
                ForEach(store.snapshot.inputDevices.filter { !$0.isTapAggregate }) { device in
                    DeviceChoice(device: device, role: .input)
                }
            }
            if recordings.isRecording {
                section("Recording") {
                    ForEach(recordings.active) { recording in
                        HStack(spacing: 8) {
                            Image(systemName: "record.circle.fill").foregroundStyle(.red)
                            Text(recording.title).lineLimit(1)
                            Spacer(minLength: 8)
                            Elapsed(since: recording.startedAt).font(.caption).foregroundStyle(.secondary)
                            Button("Stop") { recordings.stop(recording.id) }
                                .controlSize(.small)
                                .disabled(recording.status == .stopping)
                        }
                        .help(recording.status.text(permission: appAudio.permission))
                    }
                }
            }
            section("Apps using audio") {
                if store.activeGroups.isEmpty {
                    Text("Nothing is playing or recording.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(store.activeGroups) { group in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            AppIcon(group: group, size: 16)
                            Text(group.name).lineLimit(1)
                            Spacer(minLength: 8)
                            ActivitySummary(group: group)
                            if group.kind == .app || group.kind == .sharedService, let key = group.ruleKey {
                                RecordButton(key: key, name: group.name)
                            }
                        }
                        if showsControls(group) {
                            CompactAppControls(state: appAudio.rowState(for: group, snapshot: store.snapshot), name: group.name)
                                .padding(.leading, 24)
                        }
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

    /// Volume belongs to apps that play, or that already have a rule; a recording-only app has
    /// nothing to turn down.
    private func showsControls(_ group: AppGroup) -> Bool {
        guard group.kind == .app || group.kind == .sharedService, let key = group.ruleKey,
              !group.pids.contains(store.snapshot.ownPID) else { return false }
        return group.isPlaying || !appAudio.rule(for: key).isNeutral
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
                if role == .output, device.outputMuted == true {
                    Image(systemName: "speaker.slash.fill").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("muted")
                }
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

/// Mute and volume for one app in the popover. The reason the controls are off is the tooltip,
/// to keep each app to two lines.
private struct CompactAppControls: View {
    let state: AppAudioRowState
    let name: String

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                if let key = state.key {
                    MuteButton(key: key)
                    VolumeSlider(key: key).controlSize(.mini)
                    LevelMeter(key: key).frame(width: 44)
                }
                if state.noteIsError {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
                }
            }
            .disabled(!state.isEnabled)
            .help(state.disabledReason ?? state.note ?? "")
            if let key = state.key { ResetRuleButton(key: key, name: name) }
        }
    }
}
