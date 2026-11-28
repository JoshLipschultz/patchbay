import RoutingKit
import RoutingKitHAL
import SwiftUI

/// Everything that can be seen taking audio in: apps recording from this device, apps recording
/// from a device that isn't listed, and the system's public process taps. Says plainly what
/// can't be seen.
struct WhoIsListeningView: View {
    @Environment(RoutingStore.self) private var store
    let device: AudioDevice
    let path: SignalPath
    let taps: [HALTapInfo]
    let tapsLoaded: Bool

    var body: some View {
        let recording = store.groups.filter { group in
            !group.pids.contains(store.snapshot.ownPID)
                && group.processes.contains { $0.isRunningInput && $0.inputDevices.contains(device.id) }
        }
        VStack(alignment: .leading, spacing: 10) {
            heading("Recording from \(device.name)", systemImage: "mic.fill")
            if recording.isEmpty {
                Text("No app is recording from it.").foregroundStyle(.secondary)
            }
            ForEach(recording) { group in
                appRow(group, note: group.isPlaying ? "Also playing, like a call" : nil)
            }

            if !path.unlistedRecorders.isEmpty {
                Divider()
                heading("Recording from a device that isn't listed", systemImage: "questionmark.circle")
                ForEach(path.unlistedRecorders) { group in
                    appRow(group, note: "Its input device list is empty")
                }
            }

            Divider()
            heading("Process taps", systemImage: "waveform.badge.magnifyingglass")
            if !tapsLoaded {
                Text("Reading taps…").foregroundStyle(.secondary)
            } else if taps.isEmpty {
                Text("No public process taps on this Mac.").foregroundStyle(.secondary)
            }
            ForEach(taps) { tap in tapRow(tap) }

            Text("Private taps and private aggregate devices are visible only to the app that made them, so an app can capture audio without showing up here. Taps made with Apple's default settings are private.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func heading(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage).font(.subheadline.weight(.semibold))
    }

    private func appRow(_ group: AppGroup, note: String?) -> some View {
        HStack(spacing: 8) {
            AppIcon(group: group)
            Text(group.name)
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            Text(group.processes.filter(\.isRunningInput).map { "pid \($0.pid)" }.joined(separator: ", "))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }

    private func tapRow(_ tap: HALTapInfo) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(tap.name ?? tap.uid ?? "Tap \(tap.id)").fontWeight(.medium)
                Spacer()
                if let format = tap.format { Text(format).font(.caption).foregroundStyle(.secondary) }
            }
            if tap.hasDescription {
                Text(target(tap)).font(.callout)
                if let mute = tap.muteBehavior {
                    Text("Mute: \(mute)").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Its description can't be read from this app.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    /// "Taps Music and Zoom", "Taps every app except Patchbay", plus the device when it's
    /// limited to one.
    private func target(_ tap: HALTapInfo) -> String {
        let names = tap.processObjectIDs.map { id in
            store.snapshot.processes.first { $0.objectID == id }.map { AppGrouping.identity(of: $0).name } ?? "process \(id)"
        } + tap.bundleIDs
        var text: String
        if tap.isExclusive {
            text = names.isEmpty ? "Taps every app" : "Taps every app except " + Array(Set(names)).sorted().joined(separator: ", ")
        } else {
            text = names.isEmpty ? "Taps no app yet" : "Taps " + Array(Set(names)).sorted().joined(separator: ", ")
        }
        if let uid = tap.deviceUID {
            text += ", on " + (store.device(uid: uid)?.name ?? uid)
        }
        if tap.isMixdown { text += tap.isMono ? ", mixed to mono" : ", mixed to stereo" }
        return text
    }
}
