import RoutingKit
import SwiftUI

/// Every audio client, gathered into apps, with volume, mute and output for the apps a person
/// recognises.
struct AppsView: View {
    @Environment(RoutingStore.self) private var store
    @Environment(AppAudioController.self) private var appAudio
    @State private var showSystem = false
    @State private var confirmingReset = false

    var body: some View {
        let groups = store.groups
        List {
            if appAudio.permission == .denied {
                Section { CapturePermissionBanner() }
            }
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
        .toolbar {
            ToolbarItem {
                Button("Reset All", systemImage: "arrow.counterclockwise") { confirmingReset = true }
                    .disabled(appAudio.rules.isEmpty)
                    .help(appAudio.rules.isEmpty ? "No app has a volume, mute or output change"
                          : "Put every app Patchbay changes back to normal")
            }
        }
        .confirmationDialog(resetTitle, isPresented: $confirmingReset) {
            Button("Reset All", role: .destructive) { appAudio.resetAllRules() }
        } message: {
            Text("Volume, mute and output go back to normal for every app Patchbay changes, including apps that aren't running, and Patchbay stops tapping them.")
        }
    }

    private var resetTitle: String {
        let count = appAudio.rules.count
        return count == 1 ? "Put 1 app back to normal?" : "Put all \(count) apps back to normal?"
    }
}

private struct AppGroupRow: View {
    @Environment(RoutingStore.self) private var store
    @Environment(AppAudioController.self) private var appAudio
    let group: AppGroup

    /// Volume and output make sense for apps and the shared WebKit service; macOS's own services
    /// and command-line tools are listed but left alone, and so is Patchbay, which shows up here
    /// while it plays tapped apps.
    private var offersControls: Bool {
        (group.kind == .app || group.kind == .sharedService) && !group.pids.contains(store.snapshot.ownPID)
    }

    var body: some View {
        DisclosureGroup {
            if offersControls, let key = group.ruleKey, appAudio.isTapped(key), let plan = appAudio.tapPlan(for: key), plan.mutesApp {
                SignalPath(group: group, plan: plan)
                    .padding(.vertical, 6)
            }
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
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    AppIcon(group: group, size: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(group.name)
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    ActivitySummary(group: group)
                    if offersControls, let key = group.ruleKey { RecordButton(key: key, name: group.name) }
                }
                if offersControls {
                    AppAudioControls(state: appAudio.rowState(for: group, snapshot: store.snapshot), name: group.name)
                        .padding(.leading, 32)
                }
            }
        }
        .disclosureGroupStyle(AppRowDisclosureStyle())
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

/// A disclosure whose label keeps its controls apart. The List's own disclosure reads the whole
/// label as one element, which merged an app's name and every control into a single "slider":
/// VoiceOver couldn't reach mute, output, record or reset, and a click through accessibility
/// landed on the volume.
private struct AppRowDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 4) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { configuration.isExpanded.toggle() }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .frame(width: 14, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(configuration.isExpanded ? "Hide processes" : "Show processes")
                configuration.label
            }
            if configuration.isExpanded {
                configuration.content.padding(.leading, 18)
            }
        }
    }
}

/// Mute, volume, level and output for one app, with the reason when they're off.
private struct AppAudioControls: View {
    @Environment(RoutingStore.self) private var store
    @Environment(AppAudioController.self) private var appAudio
    let state: AppAudioRowState
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                if let key = state.key {
                    HStack(spacing: 8) {
                        MuteButton(key: key)
                        VolumeSlider(key: key).frame(minWidth: 110, maxWidth: 200)
                        LevelMeter(key: key).frame(width: 70)
                        OutputPicker(key: key).frame(maxWidth: 220)
                    }
                    .disabled(!state.isEnabled)
                    ResetRuleButton(key: key, name: name)
                }
            }
            if let reason = state.disabledReason ?? state.note {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(state.noteIsError && state.disabledReason == nil ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .help(reason)
            }
        }
    }
}

/// Follow the app, or a fixed output stored by UID.
private struct OutputPicker: View {
    @Environment(RoutingStore.self) private var store
    @Environment(AppAudioController.self) private var appAudio
    let key: String

    var body: some View {
        let rule = appAudio.rule(for: key)
        let outputs = store.snapshot.outputDevices.filter { !$0.isTapAggregate }
        Picker("Output", selection: Binding<String?>(
            get: { rule.outputDeviceUID },
            set: { uid in
                var next = appAudio.rule(for: key)
                next.outputDeviceUID = uid
                appAudio.setRule(next, for: key)
            })) {
            Text("Follow the app").tag(String?.none)
            Divider()
            ForEach(outputs) { device in
                Text(device.name).tag(Optional(device.uid))
            }
            if let uid = rule.outputDeviceUID, !outputs.contains(where: { $0.uid == uid }) {
                Text("Chosen device, not connected").tag(Optional(uid))
            }
        }
        .labelsHidden()
        .controlSize(.small)
        .help("Where this app plays. Follow the app keeps the device it chose.")
    }
}

/// The detail for a tapped app: each step its sound takes, and what that costs.
private struct SignalPath: View {
    @Environment(RoutingStore.self) private var store
    @Environment(AppAudioController.self) private var appAudio
    @Environment(AppSettings.self) private var settings
    let group: AppGroup
    let plan: TapPlan

    private var destination: AudioDevice? { store.snapshot.device(plan.destination) }
    private var appDevice: AudioDevice? { store.snapshot.device(plan.appDevice) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(plan.followsClock ? "Rerouted to \(plan.destinationName)" : "Played by Patchbay on \(plan.destinationName)")
                .font(.subheadline.weight(.medium))
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 6) { steps(arrow: "arrow.right") }
                VStack(alignment: .leading, spacing: 6) { steps(arrow: "arrow.down") }
            }
            VStack(alignment: .leading, spacing: 4) {
                Label(latency, systemImage: "clock")
                Label(fidelity, systemImage: "waveform")
                Label("If Patchbay quits, \(group.name) plays on its own device again.", systemImage: "arrow.uturn.backward")
                if settings.developerMode, let format = appAudio.formats[plan.key] {
                    Label("Tap format: \(format.description)", systemImage: "info.circle")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private func steps(arrow: String) -> some View {
        Step(symbol: "app", title: group.name, detail: appDevice.map { "plays to \($0.name)" } ?? "plays as usual")
        Image(systemName: arrow).foregroundStyle(.tertiary)
        Step(symbol: "waveform.badge.magnifyingglass", title: "Process tap", detail: "the app is muted while tapped")
        Image(systemName: arrow).foregroundStyle(.tertiary)
        Step(symbol: "slider.horizontal.3", title: "Patchbay gain", detail: gainText)
        if plan.followsClock {
            Image(systemName: arrow).foregroundStyle(.tertiary)
            Step(symbol: "metronome", title: "Clock follow", detail: "to \(plan.destinationName)'s clock")
        }
        Image(systemName: arrow).foregroundStyle(.tertiary)
        Step(symbol: destination?.symbol(for: .output) ?? "hifispeaker", title: plan.destinationName,
             detail: destination.map { formatRate($0.nominalRate) } ?? "")
    }

    private var gainText: String {
        if plan.gain <= 0 { return "muted" }
        if plan.gain >= 1 { return "unchanged" }
        return String(format: "%.1f dB", 20 * log10(Double(plan.gain)))
    }

    private var latency: String {
        if let ms = destination?.bufferMilliseconds {
            return String(format: "About one extra IO buffer of latency, %.0f ms on %@.", ms, plan.destinationName)
        }
        return "About one extra IO buffer of latency."
    }

    /// Resampled when the tap follows another device's clock, or once the running tap shows a
    /// rate other than the destination's.
    private var isResampled: Bool {
        if plan.followsClock { return true }
        guard let tapRate = appAudio.formats[plan.key]?.sampleRate, let rate = destination?.nominalRate else { return false }
        return abs(tapRate - rate) > 0.5
    }

    private var fidelity: String {
        switch (plan.gain < 1, isResampled) {
        case (true, true): "Not bit-identical: the gain changes every sample, and the tap is resampled for \(plan.destinationName)."
        case (true, false): "Not bit-identical: the gain changes every sample."
        case (false, true): "Not bit-identical: the tap is resampled for \(plan.destinationName)."
        case (false, false): "Samples pass unchanged at this setting."
        }
    }
}

private struct Step: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol).frame(width: 16).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .fixedSize()
    }
}

// MARK: Controls shared with the popover

/// Puts the app back to normal, which takes Patchbay out of its path. Shown only while the app
/// has a rule, keeping its space so the row doesn't shift. Callers leave it outside the other
/// controls' disabled state: a rule must stay removable when those are off.
struct ResetRuleButton: View {
    @Environment(AppAudioController.self) private var appAudio
    let key: String
    let name: String

    var body: some View {
        let hasRule = !appAudio.rule(for: key).isNeutral
        Button { appAudio.resetRule(for: key) } label: {
            Image(systemName: "arrow.counterclockwise").frame(width: 16)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("Reset: \(name) plays as usual, without Patchbay")
        .accessibilityLabel("Reset \(name)")
        .opacity(hasRule ? 1 : 0)
        .disabled(!hasRule)
        .accessibilityHidden(!hasRule)
    }
}

/// Toggles the app's mute rule.
struct MuteButton: View {
    @Environment(AppAudioController.self) private var appAudio
    let key: String

    var body: some View {
        let rule = appAudio.rule(for: key)
        Button {
            var next = rule
            next.muted.toggle()
            appAudio.setRule(next, for: key)
        } label: {
            Image(systemName: rule.muted ? "speaker.slash.fill" : "speaker.wave.2")
                .frame(width: 16)
                .foregroundStyle(rule.muted ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.borderless)
        .help(rule.muted ? "Unmute" : "Mute")
        .accessibilityLabel(rule.muted ? "Unmute" : "Mute")
    }
}

/// The app's gain on an audio taper: the slider position squared, so the middle is about −12 dB
/// rather than −6 dB and most of the travel is where loudness changes are audible.
struct VolumeSlider: View {
    @Environment(AppAudioController.self) private var appAudio
    let key: String

    var body: some View {
        let rule = appAudio.rule(for: key)
        Slider(value: Binding(
            get: { Double(rule.volume).squareRoot() },
            set: { position in
                var next = appAudio.rule(for: key)
                // Snap to full near the top so a drag back up returns to no tap at all.
                next.volume = position > 0.995 ? 1 : Float(position * position)
                appAudio.setRule(next, for: key)
            }), in: 0...1)
            .controlSize(.small)
            .help(volumeHelp(rule))
            .accessibilityLabel("Volume")
    }

    private func volumeHelp(_ rule: AppRule) -> String {
        if rule.volume >= 1 { return "Volume: unchanged" }
        if rule.volume <= 0 { return "Volume: silent" }
        return String(format: "Volume: %.1f dB", 20 * log10(Double(rule.volume)))
    }
}

/// The app's recent peak on a 60 dB scale. Reads the level on its own, so only the meter redraws
/// as it moves.
struct LevelMeter: View {
    @Environment(AppAudioController.self) private var appAudio
    let key: String

    var body: some View {
        let level = appAudio.level(for: key)
        PeakMeter(level: level)
            .help(level == nil ? "Level is measured while the app is tapped" : "Level before Patchbay's gain")
    }
}

/// Shown when taps deliver only silence: the sign that System Audio Recording is off.
struct CapturePermissionBanner: View {
    @Environment(AppAudioController.self) private var appAudio

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text("Patchbay can't hear other apps").fontWeight(.medium)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text("Its taps deliver only silence, which is what macOS does when System Audio Recording is off for Patchbay. Mute still works. Volume and output changes wait until it's on, so those apps play as usual.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open settings") { appAudio.openPrivacySettings() }
                Button("Try again") { appAudio.retry() }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}
