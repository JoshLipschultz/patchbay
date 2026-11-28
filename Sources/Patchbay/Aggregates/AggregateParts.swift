import RoutingKit
import SwiftUI

// Pieces shared by the aggregate detail and the new aggregate view.

/// Picks the devices in an aggregate. The order of `selection` is the order they were picked,
/// which in combine mode is the channel order.
struct AggregateDevicePicker: View {
    @Environment(RoutingStore.self) private var store
    @Binding var selection: [String]

    var body: some View {
        // Aggregates can't contain aggregates, and hidden devices can't be picked by name.
        let outputs = store.snapshot.outputDevices.filter { $0.transport != .aggregate }
        let inputs = store.snapshot.inputDevices.filter { $0.transport != .aggregate && !$0.hasOutput }
        Section {
            ForEach(outputs) { row($0, .output) }
        } header: {
            Text("Outputs")
        }
        Section {
            ForEach(inputs) { row($0, .input) }
            if inputs.isEmpty { Text("No input-only devices.").foregroundStyle(.secondary) }
        } header: {
            Text("Inputs")
        } footer: {
            if outputs.contains(where: \.hasInput) {
                Text("Devices with both inputs and outputs are listed under outputs.")
            }
        }
    }

    private func row(_ d: AudioDevice, _ role: DeviceRole) -> some View {
        Toggle(isOn: Binding(
            get: { selection.contains(d.uid) },
            set: { on in
                if on, !selection.contains(d.uid) { selection.append(d.uid) }
                if !on { selection.removeAll { $0 == d.uid } }
            }
        )) {
            Label {
                HStack {
                    Text(d.name)
                    Spacer()
                    Text("\(d.channelSummary) · \(formatRate(d.nominalRate))").foregroundStyle(.secondary)
                    if let n = selection.firstIndex(of: d.uid), selection.count > 1 {
                        Text("\(n + 1)").monospacedDigit().foregroundStyle(.tint).help("Order in the aggregate")
                    }
                }
            } icon: {
                Image(systemName: d.symbol(for: role))
            }
        }
    }
}

/// One trunk per sub-device: the aggregate's signal fans out to each device (or, for input, the
/// devices fan in). A drift-correction stage appears where the device is resampled to follow the
/// clock, and a pad stage where its timing is delayed to line up with the slowest device.
struct AggregateSignalPath: View {
    let composition: AggregateComposition
    let direction: AggregateComposition.Direction

    private static let rowHeight: CGFloat = 40

    var body: some View {
        let subs = composition.subDevices.filter { $0.isPresent && $0.channels(direction) > 0 }
        let pads = composition.latencyPads(direction)
        let height = Self.rowHeight * CGFloat(max(subs.count, 1))
        HStack(spacing: 0) {
            if direction == .output {
                endpoint
                FanLines(count: subs.count, fansOutToTrailing: true)
                    .stroke(Color.secondary.opacity(0.6), lineWidth: 1.5)
                    .frame(width: 36, height: height)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(subs) { trunk($0, pad: pads[$0.uid] ?? 0) }
                }
            } else {
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(subs) { trunk($0, pad: pads[$0.uid] ?? 0) }
                }
                FanLines(count: subs.count, fansOutToTrailing: false)
                    .stroke(Color.secondary.opacity(0.6), lineWidth: 1.5)
                    .frame(width: 36, height: height)
                endpoint
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
    }

    private var endpoint: some View {
        VStack(spacing: 2) {
            Image(systemName: "square.stack.3d.up")
            Text(direction == .output ? "From apps" : "To apps").font(.caption)
            Text("\(composition.channels(direction)) ch").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func trunk(_ sub: AggregateSubDevice, pad: Int) -> some View {
        let role = composition.role(of: sub)
        let stages = stageViews(sub, role: role, pad: pad)
        HStack(spacing: 0) {
            if direction == .output {
                channelTag(sub)
                connector
                ForEach(stages.indices, id: \.self) { i in stages[i]; connector }
                deviceNode(sub, role: role)
            } else {
                deviceNode(sub, role: role)
                ForEach(stages.indices, id: \.self) { i in connector; stages[i] }
                connector
                channelTag(sub)
            }
        }
        .frame(height: Self.rowHeight)
    }

    private func stageViews(_ sub: AggregateSubDevice, role: AggregateComposition.Role, pad: Int) -> [Stage] {
        var stages: [Stage] = []
        switch role {
        case .driftCorrected:
            stages.append(Stage(title: "Drift correction", detail: "resamples", systemImage: "waveform.path", tint: .blue))
        case .uncorrected:
            stages.append(Stage(title: "No drift correction", detail: "drifts from the clock",
                                systemImage: "exclamationmark.triangle", tint: .orange))
        case .clock, .synced:
            break
        }
        if pad > 0 {
            stages.append(Stage(title: "Pad \(AggregateText.milliseconds(pad, composition.sampleRate))", detail: "timing only",
                                systemImage: "timer", tint: .secondary, dashed: true))
        }
        return stages
    }

    private func channelTag(_ sub: AggregateSubDevice) -> some View {
        let range = composition.channelRange(of: sub, direction)
        let text = range.map { $0.count == 1 ? "Ch \($0.lowerBound)" : "Ch \($0.lowerBound)–\($0.upperBound)" } ?? "No ch"
        return Text(text).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
    }

    private func deviceNode(_ sub: AggregateSubDevice, role: AggregateComposition.Role) -> some View {
        HStack(spacing: 4) {
            Image(systemName: direction == .output ? "hifispeaker" : "mic")
            Text(sub.name).lineLimit(1)
            if role == .clock { Pill(text: "Clock", systemImage: "metronome") }
        }
        .font(.callout)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
    }

    private var connector: some View {
        Rectangle().fill(Color.secondary.opacity(0.6)).frame(width: 14, height: 1.5)
    }
}

/// A step on a trunk. Dashed for a stage that changes timing only.
private struct Stage: View {
    let title: String
    let detail: String
    let systemImage: String
    let tint: Color
    var dashed = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage).foregroundStyle(tint == .secondary ? Color.secondary : tint)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.caption).fontWeight(.medium)
                Text(detail).font(.caption2).foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5)
            .strokeBorder(tint.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: dashed ? [3, 2] : [])))
    }
}

/// Curves from one point on one side to the middle of each row on the other.
private struct FanLines: Shape {
    let count: Int
    let fansOutToTrailing: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard count > 0 else { return path }
        let hub = CGPoint(x: fansOutToTrailing ? rect.minX : rect.maxX, y: rect.midY)
        for i in 0..<count {
            let y = rect.minY + (CGFloat(i) + 0.5) * rect.height / CGFloat(count)
            let end = CGPoint(x: fansOutToTrailing ? rect.maxX : rect.minX, y: y)
            path.move(to: hub)
            path.addCurve(to: end, control1: CGPoint(x: rect.midX, y: hub.y), control2: CGPoint(x: rect.midX, y: y))
        }
        return path
    }
}

/// Which aggregate channels reach which device, with the default stereo pair marked.
struct AggregateChannelMap: View {
    let composition: AggregateComposition
    let direction: AggregateComposition.Direction

    var body: some View {
        let map = composition.channelMap(direction)
        let subs = composition.subDevices.filter { $0.isPresent && $0.channels(direction) > 0 }
        VStack(alignment: .leading, spacing: 10) {
            ForEach(subs) { sub in
                HStack(alignment: .top, spacing: 12) {
                    Text(sub.name).lineLimit(1).frame(width: 150, alignment: .leading)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 30, maximum: 30), spacing: 4)], alignment: .leading, spacing: 4) {
                        ForEach(map.filter { $0.targets.contains { $0.subDeviceUID == sub.uid } }) { channel in
                            box(channel, deviceChannel: channel.targets.first { $0.subDeviceUID == sub.uid }?.channel ?? 0, sub: sub)
                        }
                    }
                }
            }
            if !composition.channelMapMatchesDevice(direction) {
                Label("macOS reports \(composition.channels(direction)) channels, but the devices add up to "
                      + "\(composition.expectedChannels(direction)), so this map may not match.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            Text(explanation).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func box(_ channel: AggregateComposition.Channel, deviceChannel: Int, sub: AggregateSubDevice) -> some View {
        let side = channel.stereoSide.map { $0 == .left ? "L" : "R" }
        return VStack(spacing: 0) {
            Text("\(channel.number)").font(.callout.monospacedDigit())
            Text(side ?? " ").font(.caption2).fontWeight(.semibold)
        }
        .frame(width: 30, height: 30)
        .background(side != nil ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 4))
        .help("Aggregate channel \(channel.number) is \(sub.name) channel \(deviceChannel)")
    }

    private var explanation: String {
        guard let pair = composition.stereoPair(direction) else {
            return "There's no stereo pair, so apps that play stereo use channel 1."
        }
        let reached = composition.stereoPairTargets(direction).compactMap { composition.subDevice($0)?.name }
        let outside = composition.outsideStereoPair(direction).map(\.name)
        let pairText = "the default stereo pair, channels \(pair.left) and \(pair.right) (L and R)"
        if direction == .output {
            var text = "Most apps play only to \(pairText), so they're heard on \(AggregateText.list(reached)) only."
            if !outside.isEmpty {
                text += " \(AggregateText.list(outside)) \(outside.count == 1 ? "gets" : "get") sound only from apps that let you pick "
                    + "output channels, such as a DAW."
            }
            return text
        }
        var text = "Most apps record only \(pairText), which come from \(AggregateText.list(reached))."
        if !outside.isEmpty {
            text += " To record \(AggregateText.list(outside)), use an app that lets you pick input channels."
        }
        return text
    }
}

/// Wording shared by the aggregate views. A namespace so the helpers don't collide with other
/// features' in the app module.
enum AggregateText {
    /// "A", "A and B", "A, B and C".
    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return "no device"
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names.last!
        }
    }

    /// "8.4 ms" or "17 ms" for a frame count at a rate.
    static func milliseconds(_ frames: Int, _ rate: Double) -> String {
        guard rate > 0 else { return "\(frames) frames" }
        let ms = Double(frames) / rate * 1000
        return ms < 10 ? String(format: "%.1f ms", ms) : String(format: "%.0f ms", ms)
    }

    /// A clock domain as the HAL's four-character code where it is one ("macn"), else a number.
    static func clockDomain(_ domain: UInt32) -> String { domain == 0 ? "Unspecified" : fourCC(domain) }
}

extension AggregateComposition.Role {
    var tint: Color {
        switch self {
        case .clock: .accentColor
        case .synced: .green
        case .driftCorrected: .blue
        case .uncorrected: .orange
        }
    }

    var symbol: String {
        switch self {
        case .clock: "metronome"
        case .synced: "link"
        case .driftCorrected: "waveform.path"
        case .uncorrected: "exclamationmark.triangle"
        }
    }
}
