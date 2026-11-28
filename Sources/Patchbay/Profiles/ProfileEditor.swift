import AppKit
import RoutingKit
import SwiftUI

/// Editing one profile. Every change is saved as it's made; while the profile is on, it also takes
/// effect at once.
struct ProfileEditor: View {
    @Environment(ProfileEngine.self) private var profiles
    @Environment(RoutingStore.self) private var store
    @Environment(AppAudioController.self) private var appAudio
    let id: UUID
    @Binding var selection: UUID?
    @State private var confirmingDelete = false

    private var profile: Profile { profiles.profile(id) ?? .makeDefault() }
    private var binding: Binding<Profile> {
        // A control can commit after its profile was deleted; don't let that write a stand-in.
        Binding(get: { profiles.profile(id) ?? .makeDefault() }, set: { if $0.id == id { profiles.update($0) } })
    }
    private var isActive: Bool { profiles.activeProfileID == id }

    var body: some View {
        let plan = profiles.preview(of: profile)
        Form {
            header
            if !profile.isDefault { triggers }
            devices(plan)
            reserve
            deviceSettings
            appRules
            preview(plan)
            if !profile.isDefault {
                Section {
                    Button("Delete profile", role: .destructive) { confirmingDelete = true }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Delete \(profile.name)?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                selection = nil
                profiles.remove(id)
            }
        } message: {
            Text("Its devices, settings and app rules are removed. Default takes over if it's on.")
        }
    }

    // MARK: Header

    private var header: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "slider.horizontal.3")
                    .font(.title2).frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    if profile.isDefault {
                        Text("Default").font(.title3).fontWeight(.semibold)
                    } else {
                        TextField("Name", text: binding.name, prompt: Text("Profile name"))
                            .textFieldStyle(.plain).font(.title3.weight(.semibold))
                            .labelsHidden()
                    }
                    Text(profile.isDefault ? "Applies when no other profile does. It can't be removed."
                         : "Profiles higher in the list win when several apply.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isActive {
                    Pill(text: profiles.hold == .devices ? "On, paused" : "On", systemImage: "checkmark", tint: .green)
                } else if profiles.suggestionID == id {
                    Pill(text: "Suggested", tint: .blue)
                }
            }
            if isActive, profiles.hold == .devices {
                HStack(alignment: .firstTextBaseline) {
                    Label("A default device was changed by hand, so this profile is leaving things as they are "
                          + "until a trigger fires.", systemImage: "pause.circle")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Take over again") { profiles.resume() }
                }
            }
        }
    }

    // MARK: Triggers

    private var triggers: some View {
        let p = binding
        return Section {
            Picker("Turn on", selection: p.activation) {
                Text("Automatically").tag(ProfileActivation.automatic)
                Text("After asking").tag(ProfileActivation.suggest)
                Text("Only by hand").tag(ProfileActivation.manual)
            }
            if profile.activation != .manual {
                ForEach(Array(profile.triggers.enumerated()), id: \.offset) { index, trigger in
                    HStack(spacing: 8) {
                        Image(systemName: trigger.symbol).frame(width: 18).foregroundStyle(.secondary)
                        Text(trigger.label(name))
                        Spacer()
                        if trigger.isMet(in: store.snapshot, groups: store.groups) {
                            Text("Now").font(.caption).foregroundStyle(.secondary)
                        }
                        RemoveButton(what: trigger.label(name)) { p.wrappedValue.triggers.remove(at: index) }
                    }
                }
                if profile.triggers.isEmpty {
                    Text("No triggers yet, so it only turns on by hand.").foregroundStyle(.secondary)
                }
                addTriggerMenu
            }
        } header: {
            Text("Turns on when")
        } footer: {
            switch profile.activation {
            case .automatic: Text("Any one trigger is enough. A call is one app playing and recording at once.")
            case .suggest: Text("Patchbay offers it in the menu bar when a trigger fires, and turns it on if you accept.")
            case .manual: Text("Turn it on from the menu here or with Turn on now. It stays on until another profile's trigger fires.")
            }
        }
    }

    private var addTriggerMenu: some View {
        let existing = Set(profile.triggers)
        let devices = store.snapshot.devices.filter { !$0.isHidden && !existing.contains(.deviceConnected(uid: $0.uid)) }
        return Menu("Add trigger") {
            Section("A device connects") {
                ForEach(devices) { d in
                    Button(d.name) { addTrigger(.deviceConnected(uid: d.uid), naming: d.uid, d.name) }
                }
            }
            Section("An app is on a call") {
                Button("Any app") { addTrigger(.call(bundleIDs: []), naming: nil, nil) }
                    .disabled(existing.contains(.call(bundleIDs: [])))
                ForEach(callableApps, id: \.id) { g in
                    if let key = g.ruleKey, !existing.contains(.call(bundleIDs: [key])) {
                        Button(g.name) { addTrigger(.call(bundleIDs: [key]), naming: key, g.name) }
                    }
                }
            }
        }
        .fixedSize()
    }

    private func addTrigger(_ trigger: ProfileTrigger, naming key: String?, _ name: String?) {
        var p = profile
        p.triggers.append(trigger)
        if let key, let name { p.names[key] = name }
        profiles.update(p)
    }

    /// Apps a person would recognise, not system services or Patchbay itself.
    private var callableApps: [AppGroup] {
        store.groups.filter { g in
            (g.kind == .app || g.kind == .sharedService) && g.ruleKey != nil && !g.pids.contains(store.snapshot.ownPID)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Devices

    private func devices(_ plan: ProfilePlan) -> some View {
        Section {
            ChainEditor(title: "Output", role: .output, chain: binding.devices.output, names: binding.names,
                        winner: plan.targets.defaults[.output], empty: "Leaves the default output alone")
            ChainEditor(title: "Alert sounds", role: .systemOutput, chain: binding.devices.alert, names: binding.names,
                        winner: profile.devices.alert.isEmpty ? nil : plan.targets.defaults[.systemOutput],
                        empty: profile.devices.output.isEmpty ? "Leaves alert sounds alone" : "Follows the output")
            ChainEditor(title: "Input", role: .input, chain: binding.devices.input, names: binding.names,
                        winner: plan.targets.defaults[.input], empty: "Leaves the default input alone")
        } header: {
            Text("Devices")
        } footer: {
            Text("The first connected device in each list is used. Drag to reorder.")
        }
    }

    private var reserve: some View {
        Section {
            Toggle(isOn: binding.reserve) {
                Text("Reserve")
                Text("When another app takes exclusive use of a device in a list, move the defaults to the next one, "
                     + "so other apps keep playing.")
            }
        }
    }

    // MARK: Device settings

    private var deviceSettings: some View {
        let p = binding
        let uids = Set(profile.rates.keys).union(profile.volumes.keys)
            .sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending }
        let candidates = store.snapshot.devices.filter { !$0.isHidden && !uids.contains($0.uid) }
        return Section {
            ForEach(uids, id: \.self) { uid in
                DeviceSettingRows(uid: uid, profile: p, name: name(uid))
            }
            Menu("Add device") {
                ForEach(candidates) { d in
                    Button(d.name) {
                        var updated = profile
                        updated.rates[d.uid] = d.nominalRate
                        if d.hasOutput, let volume = d.outputVolume { updated.volumes[d.uid] = volume }
                        updated.names[d.uid] = d.name
                        profiles.update(updated)
                    }
                }
            }
            .fixedSize()
            .disabled(candidates.isEmpty)
        } header: {
            Text("Device settings")
        } footer: {
            Text("A rate is skipped while another app has exclusive use of the device, because macOS only lets "
                 + "the owner change the format then. Settings apply when the profile turns on and when the device connects.")
        }
    }

    // MARK: App rules

    private var appRules: some View {
        let p = binding
        let keys = profile.appRules.keys.sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending }
        let candidates = callableApps.filter { $0.ruleKey.map { profile.appRules[$0] == nil } ?? false }
        return Section {
            ForEach(keys, id: \.self) { key in
                AppRuleRows(key: key, profile: p, name: name(key), group: store.groups.first { $0.ruleKey == key })
            }
            Menu("Add app") {
                ForEach(candidates, id: \.id) { g in
                    Button(g.name) {
                        guard let key = g.ruleKey else { return }
                        var updated = profile
                        updated.appRules[key] = AppRule()
                        updated.names[key] = g.name
                        profiles.update(updated)
                    }
                }
            }
            .fixedSize()
            .disabled(candidates.isEmpty)
        } header: {
            Text("App rules")
        } footer: {
            switch appAudio.permission {
            case .granted:
                Text("Rules this profile sets go back to normal when another profile turns on, unless that one sets them too.")
            case .notDetermined:
                Text("App rules need System audio recording. macOS asks the first time one applies.")
            case .denied:
                HStack(spacing: 4) {
                    Text("Volume and output rules need System audio recording, which is turned off for Patchbay. Mute rules still apply.")
                    SettingsLink { Text("Open Settings") }.buttonStyle(.link)
                }
            }
        }
    }

    // MARK: Preview

    private func preview(_ plan: ProfilePlan) -> some View {
        Section {
            if plan.steps.isEmpty {
                Text("It doesn't change anything yet. Add devices, settings or app rules above.")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(plan.steps.enumerated()), id: \.offset) { _, step in
                Label {
                    Text(step.text).foregroundStyle(step.status == .change ? .primary : .secondary)
                } icon: {
                    switch step.status {
                    case .change: Image(systemName: "arrow.right.circle").foregroundStyle(.tint)
                    case .unchanged: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                    case .skipped: Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    }
                }
            }
            HStack {
                Spacer()
                Button(isActive ? "Apply again" : "Turn on now") { profiles.turnOn(id) }
                    .help(isActive ? "Apply everything in this profile now, and keep it on until a trigger fires"
                          : "Turn this profile on now. It stays on until a trigger fires.")
            }
        } header: {
            Text(isActive ? "In effect now" : "When this turns on")
        }
    }

    private func name(_ key: String) -> String {
        profile.displayName(key, in: store.snapshot, groups: store.groups)
    }
}

// MARK: Fallback chains

/// A fallback chain as ordered chips: drag to reorder, × to remove, + to add.
private struct ChainEditor: View {
    @Environment(RoutingStore.self) private var store
    let title: String
    let role: DefaultRole
    @Binding var chain: [String]
    @Binding var names: [String: String]
    /// The device the chain resolves to now.
    let winner: String?
    let empty: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            FlowLayout(spacing: 6) {
                ForEach(Array(chain.enumerated()), id: \.element) { index, uid in
                    chip(index, uid)
                }
                addMenu
            }
            if chain.isEmpty {
                Text(empty).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func chip(_ index: Int, _ uid: String) -> some View {
        let device = store.device(uid: uid)
        let owner = device.flatMap(store.otherOwner)
        let help = device == nil ? "Not connected" : owner.map { "\(store.ownerName($0)) has exclusive use" }
            ?? (uid == winner ? "In use now" : "Connected")
        return DeviceChip(position: index + 1, name: device?.name ?? names[uid] ?? uid,
                          isWinner: uid == winner, isAbsent: device == nil, isHeld: owner != nil) {
            chain.removeAll { $0 == uid }
        }
        .help(help)
        .draggable(uid)
        .dropDestination(for: String.self) { items, _ in
            guard let moved = items.first, moved != uid, let from = chain.firstIndex(of: moved) else { return false }
            chain.remove(at: from)
            chain.insert(moved, at: chain.firstIndex(of: uid).map { from <= index ? $0 + 1 : $0 } ?? chain.count)
            return true
        }
        .contextMenu {
            Button("Move earlier") { move(uid, by: -1) }.disabled(index == 0)
            Button("Move later") { move(uid, by: 1) }.disabled(index == chain.count - 1)
            Button("Remove") { chain.removeAll { $0 == uid } }
        }
    }

    private func move(_ uid: String, by offset: Int) {
        guard let i = chain.firstIndex(of: uid), chain.indices.contains(i + offset) else { return }
        chain.swapAt(i, i + offset)
    }

    private var addMenu: some View {
        let candidates = store.snapshot.devices.filter {
            !$0.isHidden && ProfilePlanner.canFill(role, with: $0) && !chain.contains($0.uid)
        }
        return Menu {
            ForEach(candidates) { d in
                Button(d.name) {
                    names[d.uid] = d.name
                    chain.append(d.uid)
                }
            }
        } label: {
            Image(systemName: "plus")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(candidates.isEmpty)
        .help(candidates.isEmpty ? "Every connected device that fits is already here" : "Add a device")
        .accessibilityLabel("Add a device to \(title.lowercased())")
    }
}

private struct DeviceChip: View {
    let position: Int
    let name: String
    let isWinner: Bool
    let isAbsent: Bool
    let isHeld: Bool
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text("\(position)").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            if isHeld { Image(systemName: "lock.fill").font(.caption2) }
            Text(name).lineLimit(1)
            Button(action: remove) {
                Image(systemName: "xmark").font(.caption2.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Remove \(name)")
        }
        .font(.callout)
        .foregroundStyle(isAbsent ? .secondary : .primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(isWinner ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            if isAbsent {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
        }
    }
}

/// Lays chips out in rows, wrapping when a row is full.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for i in row.indices {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].indices.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row(indices: [i], width: size.width, height: size.height))
            } else {
                rows[rows.count - 1].indices.append(i)
                rows[rows.count - 1].width = needed
                rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
            }
        }
        return rows
    }
}

// MARK: Rows

/// A device's pinned rate and output volume.
private struct DeviceSettingRows: View {
    @Environment(RoutingStore.self) private var store
    let uid: String
    @Binding var profile: Profile
    let name: String

    var body: some View {
        let device = store.device(uid: uid)
        let rates = device.map(\.availableRates).flatMap { $0.isEmpty ? nil : $0 }
            ?? RateRange.commonRates.filter { $0 >= 44_100 && $0 <= 192_000 }
        let shown = Set(rates).union(profile.rates[uid].map { [$0] } ?? []).sorted()
        LabeledContent {
            HStack {
                Picker("Sample rate", selection: Binding(
                    get: { profile.rates[uid] },
                    set: { profile.rates[uid] = $0 }
                )) {
                    Text("Leave as is").tag(Double?.none)
                    ForEach(shown, id: \.self) { Text(formatRate($0)).tag(Double?.some($0)) }
                }
                .labelsHidden()
                .fixedSize()
                RemoveButton(what: name) {
                    profile.rates[uid] = nil
                    profile.volumes[uid] = nil
                }
            }
        } label: {
            Text(name)
            if device == nil {
                Text("Not connected")
            } else if let owner = device.flatMap(store.otherOwner) {
                Text("\(store.ownerName(owner)) has exclusive use, so the rate waits")
            }
        }
        if device?.hasOutput ?? (profile.volumes[uid] != nil) {
            LabeledContent {
                HStack {
                    Toggle("Set volume", isOn: Binding(
                        get: { profile.volumes[uid] != nil },
                        set: { profile.volumes[uid] = $0 ? (device?.outputVolume ?? 0.5) : nil }
                    ))
                    .labelsHidden()
                    Slider(value: Binding(
                        get: { Double(profile.volumes[uid] ?? device?.outputVolume ?? 0.5) },
                        set: { profile.volumes[uid] = Float($0) }
                    ), in: 0...1)
                    .frame(minWidth: 100, maxWidth: 180)
                    .disabled(profile.volumes[uid] == nil)
                    Text(profile.volumes[uid].map { "\(Int(($0 * 100).rounded()))%" } ?? "As is")
                        .monospacedDigit().foregroundStyle(.secondary).frame(width: 42, alignment: .trailing)
                }
            } label: {
                Text("Volume").padding(.leading, 12)
                if device != nil, device?.outputVolume == nil {
                    Text("No volume control").padding(.leading, 12)
                }
            }
        }
    }
}

/// An app's level, mute and output while the profile is on.
private struct AppRuleRows: View {
    @Environment(RoutingStore.self) private var store
    let key: String
    @Binding var profile: Profile
    let name: String
    let group: AppGroup?

    private var rule: AppRule { profile.appRules[key] ?? AppRule() }

    private func set(_ change: (inout AppRule) -> Void) {
        var r = rule
        change(&r)
        profile.appRules[key] = r
    }

    var body: some View {
        LabeledContent {
            HStack {
                Button {
                    set { $0.muted.toggle() }
                } label: {
                    Image(systemName: rule.muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .frame(width: 18)
                }
                .buttonStyle(.borderless)
                .help(rule.muted ? "Unmute" : "Mute")
                .accessibilityLabel(rule.muted ? "Unmute \(name)" : "Mute \(name)")
                Slider(value: Binding(get: { Double(rule.volume) }, set: { v in set { $0.volume = Float(v) } }), in: 0...1)
                    .frame(minWidth: 100, maxWidth: 180)
                    .disabled(rule.muted)
                Text(rule.muted ? "Muted" : "\(Int((rule.volume * 100).rounded()))%")
                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 46, alignment: .trailing)
                RemoveButton(what: name) { profile.appRules[key] = nil }
            }
        } label: {
            HStack(spacing: 6) {
                RuleAppIcon(key: key, group: group)
                Text(name)
            }
        }
        Picker(selection: Binding(get: { rule.outputDeviceUID }, set: { uid in set { $0.outputDeviceUID = uid } })) {
            Text("Its own choice").tag(String?.none)
            ForEach(store.snapshot.outputDevices) { d in Text(d.name).tag(String?.some(d.uid)) }
            if let uid = rule.outputDeviceUID, store.device(uid: uid) == nil {
                Text("\(profile.names[uid] ?? uid) (not connected)").tag(String?.some(uid))
            }
        } label: {
            Text("Plays on").padding(.leading, 12)
        }
        .onChange(of: rule.outputDeviceUID) { _, uid in
            if let uid, let d = store.device(uid: uid) { profile.names[uid] = d.name }
        }
    }
}

/// The icon of a running app, or of an installed one found by bundle ID.
private struct RuleAppIcon: View {
    let key: String
    let group: AppGroup?

    var body: some View {
        if let group {
            AppIcon(group: group, size: 18)
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: key) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
        } else {
            Image(systemName: "app").frame(width: 18, height: 18).foregroundStyle(.secondary)
        }
    }
}

private struct RemoveButton: View {
    let what: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "minus.circle")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("Remove")
        .accessibilityLabel("Remove \(what)")
    }
}

private extension ProfileTrigger {
    var symbol: String {
        switch self {
        case .deviceConnected: "cable.connector"
        case .call: "phone"
        }
    }
}
