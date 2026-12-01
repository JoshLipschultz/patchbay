import RoutingKit
import SwiftUI

/// The signal path drawn top to bottom. For output, each app's branch runs down side by side and
/// merges into the centered trunk; for input, the trunk comes first and splits into the apps
/// recording. Boxes are styled by what they do to the samples, and each carries a tag for how
/// that's known.
///
/// Takes a `SignalPath` value and nothing from the environment, so it can be rendered on its
/// own, for example off-screen with ImageRenderer.
struct SignalPathDiagram: View {
    let path: SignalPath
    @Binding var selection: String?

    static let boxWidth: CGFloat = 158
    static let columnSpacing: CGFloat = 14
    static let stageSpacing: CGFloat = 16

    var body: some View {
        // Centered when it fits; scrolls sideways when many apps play at once.
        ViewThatFits(in: .horizontal) {
            diagram
            ScrollView(.horizontal) { diagram.padding(.bottom, 8) }
        }
        .frame(maxWidth: .infinity)
    }

    private var diagram: some View {
        VStack(spacing: 34) {
            if path.direction == .output {
                branches
                column(path.trunk)
            } else {
                column(path.trunk)
                branches
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 2)
        .backgroundPreferenceValue(StageBoundsKey.self) { bounds in
            GeometryReader { proxy in
                connectors(bounds.mapValues { proxy[$0] })
            }
        }
    }

    @ViewBuilder private var branches: some View {
        if path.branches.isEmpty {
            Text(path.direction == .output ? "Nothing is playing to this device." : "No app is recording from this device.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        } else {
            // Apps line up where the audio starts (output) or ends (input).
            HStack(alignment: path.direction == .output ? .top : .bottom, spacing: Self.columnSpacing) {
                ForEach(path.branches) { branch in column(branch.stages) }
            }
        }
    }

    private func column(_ stages: [SignalStage]) -> some View {
        VStack(spacing: Self.stageSpacing) {
            ForEach(stages) { stage in
                Button {
                    selection = selection == stage.id ? nil : stage.id
                } label: {
                    StageBox(stage: stage, isSelected: selection == stage.id)
                }
                .buttonStyle(.plain)
                .anchorPreference(key: StageBoundsKey.self, value: .bounds) { [stage.id: $0] }
                .accessibilityLabel("\(stage.title), \(stage.detail). \(stage.effect.label). \(stage.provenance.label).")
                .accessibilityAddTraits(selection == stage.id ? .isSelected : [])
            }
        }
    }

    // MARK: Connectors

    /// Lines from each box to the next, and where the branches meet the trunk. Branches of
    /// different lengths run straight to a common line before curving into the trunk, so no
    /// curve crosses another branch's boxes. Arrowheads show which way the audio flows.
    private func connectors(_ frames: [String: CGRect]) -> some View {
        var segments: [(CGPoint, CGPoint)] = []
        var heads = Set<CGPointKey>()
        func leave(_ box: CGRect) -> CGPoint { CGPoint(x: box.midX, y: box.maxY) }
        func arrive(_ box: CGRect) -> CGPoint {
            heads.insert(CGPointKey(box.midX, box.minY))
            return CGPoint(x: box.midX, y: box.minY - 5)
        }
        func chain(_ stages: [SignalStage]) {
            for (a, b) in zip(stages, stages.dropFirst()) {
                if let from = frames[a.id], let to = frames[b.id] { segments.append((leave(from), arrive(to))) }
            }
        }
        chain(path.trunk)
        path.branches.forEach { chain($0.stages) }

        if path.direction == .output, let mixer = path.trunk.first.flatMap({ frames[$0.id] }) {
            // A branch that stops at Patchbay still counts for the common line, so no curve
            // crosses it, but gets no line of its own.
            let ends = path.branches.compactMap { b in b.stages.last.flatMap { frames[$0.id] }.map { (b.joinsTrunk, $0) } }
            let mergeY = ends.map(\.1.maxY).max() ?? mixer.minY
            for (joins, end) in ends where joins {
                let bend = CGPoint(x: end.midX, y: mergeY)
                if end.maxY < mergeY - 0.5 { segments.append((leave(end), bend)) }
                segments.append((bend, arrive(mixer)))
            }
        } else if path.direction == .input, let source = path.trunk.last.flatMap({ frames[$0.id] }) {
            let starts = path.branches.compactMap { $0.stages.first.flatMap { frames[$0.id] } }
            let splitY = (starts.map(\.minY).min() ?? source.maxY) - 5
            for start in starts {
                if start.minY - 5 > splitY + 0.5 {
                    let bend = CGPoint(x: start.midX, y: splitY)
                    segments.append((leave(source), bend))
                    segments.append((bend, arrive(start)))
                } else {
                    segments.append((leave(source), arrive(start)))
                }
            }
        }

        return ZStack {
            Path { p in
                for (start, end) in segments {
                    p.move(to: start)
                    if abs(start.x - end.x) < 0.5 {
                        p.addLine(to: end)
                    } else {
                        let mid = (start.y + end.y) / 2
                        p.addCurve(to: end, control1: CGPoint(x: start.x, y: mid), control2: CGPoint(x: end.x, y: mid))
                    }
                }
            }
            .stroke(Color.secondary.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            Path { p in
                for head in heads {
                    p.move(to: CGPoint(x: head.x, y: head.y))
                    p.addLine(to: CGPoint(x: head.x - 4, y: head.y - 6))
                    p.addLine(to: CGPoint(x: head.x + 4, y: head.y - 6))
                    p.closeSubpath()
                }
            }
            .fill(Color.secondary.opacity(0.75))
        }
        .allowsHitTesting(false)
    }
}

/// CGPoint isn't Hashable; arrowheads are deduplicated by position.
private struct CGPointKey: Hashable {
    let x: CGFloat
    let y: CGFloat
    init(_ x: CGFloat, _ y: CGFloat) { self.x = x; self.y = y }
}

private struct StageBoundsKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

// MARK: - Boxes and tags

/// One stage. Warm when it changes samples, dashed when bypassed, muted when unknown, plain when
/// it only carries the audio.
struct StageBox: View {
    let stage: SignalStage
    var isSelected = false

    var body: some View {
        let style = StageStyle(stage.effect)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                if let symbol = style.symbol {
                    Image(systemName: symbol).font(.caption2).foregroundStyle(style.accent)
                }
                Text(stage.title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(style.titleStyle)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(stage.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            ProvenanceTag(provenance: stage.provenance)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(width: SignalPathDiagram.boxWidth, alignment: .leading)
        .background(style.fill, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(style.border, style: StrokeStyle(lineWidth: 1, dash: style.dash))
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: 2)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .help(stage.explanation)
    }
}

/// The look for each effect, shared by the boxes and the legend.
struct StageStyle {
    let fill: AnyShapeStyle
    let border: Color
    let dash: [CGFloat]
    let accent: Color
    let symbol: String?
    let titleStyle: HierarchicalShapeStyle

    init(_ effect: StageEffect) {
        switch effect {
        case .changesSamples:
            fill = AnyShapeStyle(Color.orange.opacity(0.16))
            border = Color.orange.opacity(0.6)
            dash = []
            accent = .orange
            symbol = "waveform.path"
            titleStyle = .primary
        case .bypassed:
            fill = AnyShapeStyle(Color.clear)
            border = Color.secondary.opacity(0.6)
            dash = [4, 3]
            accent = .secondary
            symbol = "arrow.down"
            titleStyle = .secondary
        case .unknown:
            fill = AnyShapeStyle(Color.secondary.opacity(0.1))
            border = Color.secondary.opacity(0.18)
            dash = []
            accent = .secondary
            symbol = "questionmark.circle"
            titleStyle = .secondary
        case .passesThrough:
            // A plain surface: it carries the audio and does nothing to it.
            fill = AnyShapeStyle(.background)
            border = Color.secondary.opacity(0.4)
            dash = []
            accent = .secondary
            symbol = nil
            titleStyle = .primary
        }
    }
}

/// How a stage is known: HAL, File, Tap, Inferred or Unknown.
struct ProvenanceTag: View {
    let provenance: Provenance

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
            Text(provenance.label)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(tint.opacity(0.13), in: Capsule())
        .accessibilityElement(children: .combine)
    }

    var symbol: String {
        switch provenance {
        case .hal: "checkmark.seal"
        case .file: "doc"
        case .tap: "waveform"
        case .inferred: "lightbulb"
        case .unknown: "eye.slash"
        }
    }

    var tint: Color {
        switch provenance {
        case .hal: .blue
        case .file: .teal
        case .tap: .purple
        case .inferred: .brown
        case .unknown: .secondary
        }
    }
}

/// What the box styles mean.
struct SignalPathLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            ForEach([StageEffect.changesSamples, .bypassed, .unknown, .passesThrough], id: \.self) { effect in
                let style = StageStyle(effect)
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(style.fill)
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(style.border, style: StrokeStyle(lineWidth: 1, dash: style.dash)))
                        .frame(width: 18, height: 12)
                    Text(effect.label)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
    }
}

/// The selected stage in a sentence or two, and how that's known.
struct StageInspectorPanel: View {
    let stage: SignalStage?

    var body: some View {
        Group {
            if let stage {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(stage.title).font(.headline)
                        Text(stage.detail).foregroundStyle(.secondary)
                        Spacer()
                        Text(stage.effect.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(StageStyle(stage.effect).accent)
                    }
                    Text(stage.explanation)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        ProvenanceTag(provenance: stage.provenance)
                        Text(stage.provenance.meaning)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Text("Select a stage to see what it does to the audio and how that's known.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}
