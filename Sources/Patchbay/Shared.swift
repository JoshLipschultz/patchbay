import AppKit
import RoutingKit
import SwiftUI

extension AudioDevice {
    func symbol(for role: DeviceRole) -> String {
        switch transport {
        case .builtIn: role == .input ? "mic" : "laptopcomputer"
        case .usb, .thunderbolt, .pci, .fireWire: "cable.connector"
        case .bluetooth, .bluetoothLE: "headphones"
        case .airPlay: "airplayaudio"
        case .hdmi, .displayPort: "tv"
        case .aggregate: "square.stack.3d.up"
        case .virtual: "waveform"
        case .continuityCapture: "iphone"
        case .avb, .remote, .unknown: "hifispeaker"
        }
    }

    var channelSummary: String {
        switch (outputChannels, inputChannels) {
        case (let o, 0): "\(o) out"
        case (0, let i): "\(i) in"
        case (let o, let i): "\(o) out · \(i) in"
        }
    }
}

enum DeviceRole: Hashable {
    case output, input

    var defaultRole: DefaultRole { self == .output ? .output : .input }
}

extension Confidence {
    var label: String {
        switch self {
        case .certain: "Certain"
        case .high: "High"
        case .likely: "Likely"
        case .unknown: "Unknown"
        }
    }

    var tint: Color {
        switch self {
        case .certain: .green
        case .high: .blue
        case .likely: .orange
        case .unknown: .secondary
        }
    }
}

struct Pill: View {
    let text: String
    var systemImage: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .font(.caption)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundStyle(tint == .secondary ? Color.secondary : tint)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }
}

/// A finding with its one-click fix, used in the popover and the window.
struct FindingBanner: View {
    @Environment(RoutingStore.self) private var store
    let finding: Finding

    private var tint: Color {
        switch finding.severity {
        case .blocking: .red
        case .warning: .orange
        case .info: .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(finding.title).fontWeight(.medium)
            } icon: {
                Image(systemName: finding.severity == .info ? "info.circle" : "exclamationmark.triangle.fill")
                    .foregroundStyle(tint)
            }
            Text(finding.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
            if let fix = finding.fix {
                Button(fix.label) { store.perform(fix) }
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(tint.opacity(finding.severity == .info ? 0.06 : 0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// App icons for groups with a bundle; a symbol for everything else.
struct AppIcon: View {
    let group: AppGroup
    var size: CGFloat = 20

    var body: some View {
        if let path = group.appBundlePath, group.kind == .app || group.kind == .systemService {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                .resizable()
                .frame(width: size, height: size)
        } else {
            Image(systemName: symbol)
                .frame(width: size, height: size)
                .foregroundStyle(.secondary)
        }
    }

    private var symbol: String {
        switch group.kind {
        case .app: "app"
        case .sharedService: "safari"
        case .systemService: "gearshape"
        case .commandLine: "terminal"
        }
    }
}

/// "Playing on Speakers", "Recording from an unlisted device", or "Idle".
struct ActivitySummary: View {
    @Environment(RoutingStore.self) private var store
    let group: AppGroup

    var body: some View {
        HStack(spacing: 6) {
            if group.isPlaying {
                Pill(text: names(group.outputDevices, empty: "playing"), systemImage: "speaker.wave.2.fill", tint: .blue)
            }
            if group.isRecording {
                Pill(text: names(group.inputDevices, empty: "unlisted device"), systemImage: "mic.fill", tint: .orange)
            }
            ForEach(exclusive, id: \.self) { name in
                Pill(text: "exclusive: \(name)", systemImage: "lock.fill")
            }
            if !group.isActive { Text("Idle").font(.caption).foregroundStyle(.tertiary) }
        }
    }

    private func names(_ ids: [DeviceID], empty: String) -> String {
        let names = ids.compactMap { store.snapshot.device($0)?.name }
        return names.isEmpty ? empty : names.joined(separator: ", ")
    }

    private var exclusive: [String] {
        store.snapshot.devices.filter { d in d.hogPID.map(group.pids.contains) ?? false }.map(\.name)
    }
}
