import RoutingKit
import SwiftUI

/// Detail for an aggregate device selected in the sidebar.
struct AggregateDetailView: View {
    @Environment(RoutingStore.self) private var store
    @Environment(AggregateController.self) private var aggregates
    @Environment(AppSettings.self) private var settings
    let deviceID: DeviceID

    @State private var confirmingRemove = false
    @State private var editingDevices = false
    @State private var selectedSubDevices = Set<String>()

    var body: some View {
        if let device = store.snapshot.device(deviceID) {
            if let c = aggregates.composition(deviceID) {
                content(c)
            } else if aggregates.unreadable.contains(deviceID) {
                ContentUnavailableView("Can't read \(device.name)", systemImage: "square.stack.3d.up.trianglebadge.exclamationmark",
                                       description: Text("macOS lists it as an aggregate but doesn't describe its devices."))
            } else {
                ProgressView("Reading \(device.name)…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ContentUnavailableView("Aggregate removed", systemImage: "square.stack.3d.up.slash",
                                   description: Text("It left the device list. Pick another in the sidebar."))
        }
    }

    private func content(_ c: AggregateComposition) -> some View {
        let directions = AggregateComposition.Direction.allCases.filter { c.channels($0) > 0 }
        let editable = c.tapCount == 0
        return Form {
            header(c)

            if !editable {
                Section {
                    Label("This aggregate carries \(c.tapCount == 1 ? "a process tap" : "\(c.tapCount) process taps"): "
                          + "Patchbay's app audio feature uses it to change an app's level or where it plays. "
                          + "It changes with those settings, so it can't be edited here.",
                          systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("Mode", selection: Binding(get: { c.mode }, set: { aggregates.setMode($0, of: c) })) {
                    ForEach(AggregateMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(c.mode.explanation).font(.callout).foregroundStyle(.secondary)
            } header: {
                Text("Mode")
            }
            .disabled(!editable)

            clockSection(c).disabled(!editable)
            devicesSection(c).disabled(!editable)

            ForEach(directions, id: \.self) { direction in
                Section {
                    ScrollView(.horizontal) {
                        AggregateSignalPath(composition: c, direction: direction).padding(.vertical, 4)
                    }
                    .scrollIndicators(.automatic)
                } header: {
                    Text(direction == .output ? "Signal path: playback" : "Signal path: recording")
                } footer: {
                    Text(c.mode == .mirror && direction == .output
                         ? "Each device gets its own copy of the same channels. Drift correction resamples, so it changes the samples slightly. A pad only delays the signal; the samples are untouched."
                         : "Drift correction resamples, so it changes the samples slightly. A pad only delays the signal; the samples are untouched.")
                }
            }

            if c.mode == .combine {
                ForEach(directions, id: \.self) { direction in
                    Section(direction == .output ? "Output channels" : "Input channels") {
                        AggregateChannelMap(composition: c, direction: direction)
                    }
                }
            }

            Section("Identity") {
                LabeledContent("UID") { Text(c.uid).textSelection(.enabled).font(.system(.body, design: .monospaced)) }
                LabeledContent("Sample rate", value: formatRate(c.sampleRate))
                LabeledContent("Object ID", value: "\(c.deviceID) (changes across reboots)")
            }

            if editable {
                Section {
                    HStack {
                        Spacer()
                        Button("Remove \(c.name)…", role: .destructive) { confirmingRemove = true }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(c.name)
        .confirmationDialog("Remove \(c.name)?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove \(c.name)", role: .destructive) { aggregates.destroy(c) }
        } message: {
            Text(removalMessage(c))
        }
        .sheet(isPresented: $editingDevices) {
            AggregateDevicesSheet(composition: c)
        }
    }

    // MARK: Sections

    private func header(_ c: AggregateComposition) -> some View {
        let absent = c.subDevices.filter { !$0.isPresent }.count
        var parts = [c.isPrivate ? "Private" : "Public",
                     "\(c.subDevices.count) device\(c.subDevices.count == 1 ? "" : "s")"]
        if absent > 0 { parts.append("\(absent) not connected") }
        parts.append(channelSummary(c))
        let madeHere = aggregates.isMadeByPatchbay(c)
        return Section {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up").font(.title2).frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.name).font(.title3).fontWeight(.semibold)
                    Text(parts.joined(separator: " · ")).foregroundStyle(.secondary)
                }
                Spacer()
                if aggregates.isPending(c.uid) { ProgressView().controlSize(.small).help("Checking the change") }
                Pill(text: madeHere ? "Made by Patchbay" : "Made elsewhere",
                     systemImage: madeHere ? "checkmark.seal" : "questionmark.square.dashed")
            }
            Text(c.isPrivate
                 ? "Only the app that made it can use it, and it goes when that app quits."
                 : "Every app can use it, and it stays until it's removed.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func channelSummary(_ c: AggregateComposition) -> String {
        switch (c.outputChannels, c.inputChannels) {
        case (let o, 0): "\(o) out"
        case (0, let i): "\(i) in"
        case (let o, let i): "\(o) out · \(i) in"
        }
    }

    private func clockSection(_ c: AggregateComposition) -> some View {
        // The current clock is always an option, even when it isn't connected, so the picker
        // shows what is set rather than a blank.
        let options = c.subDevices.filter { $0.isPresent || $0.uid == c.mainSubDeviceUID }
        let others = aggregates.clockDevices.filter { clock in !options.contains { $0.uid == clock.uid } }
        let uncorrected = c.uncorrected.map(\.name)
        return Section {
            Picker("Clock source", selection: Binding(
                get: { c.clockUID ?? "" },
                set: { uid in
                    guard !uid.isEmpty else { return }
                    if c.subDevice(uid) != nil {
                        aggregates.setClock(subDevice: uid, of: c)
                    } else {
                        aggregates.setClock(device: uid, of: c)
                    }
                }
            )) {
                if c.clockUID == nil { Text("None").tag("") }
                ForEach(options) { Text($0.isPresent ? $0.name : "\($0.name) (not connected)").tag($0.uid) }
                if let clock = c.clockDevice, c.subDevice(clock.uid) == nil, !others.contains(where: { $0.uid == clock.uid }) {
                    Text(clock.name).tag(clock.uid)
                }
                if settings.developerMode, !others.isEmpty {
                    Divider()
                    ForEach(others, id: \.uid) { Text($0.name).tag($0.uid) }
                }
            }
            Text("The clock keeps time for the whole aggregate. Devices on another clock are drift-corrected: resampled to follow it.")
                .font(.callout).foregroundStyle(.secondary)
            if !uncorrected.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Label("\(AggregateText.list(uncorrected)) \(uncorrected.count == 1 ? "isn't" : "aren't") drift-corrected, "
                          + "so \(uncorrected.count == 1 ? "it" : "they") will slowly drift from the clock. That ends in clicks or dropouts.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Turn on drift correction") { aggregates.correctDrift(of: c) }
                }
            }
        } header: {
            Text("Clock")
        }
    }

    private func devicesSection(_ c: AggregateComposition) -> some View {
        let pads = c.latencyPads(.output).merging(c.latencyPads(.input)) { max($0, $1) }
        return Section {
            Table(c.subDevices, selection: $selectedSubDevices) {
                TableColumn("Device") { sub in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(sub.name).lineLimit(1)
                        if !sub.isPresent { Text("Not connected").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .width(min: 120, ideal: 170)
                TableColumn("Role") { sub in
                    let role = c.role(of: sub)
                    Label(role.label, systemImage: role.symbol).foregroundStyle(role.tint).lineLimit(1)
                }
                .width(min: 100, ideal: 130)
                TableColumn("Clock domain") { sub in
                    Text(AggregateText.clockDomain(sub.clockDomain))
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(sub.clockDomain == 0 ? .secondary : .primary)
                        .help(sub.clockDomain == 0
                              ? "The device doesn't say which clock it follows, so it counts as its own."
                              : "Devices with the same clock domain are kept in step by their hardware.")
                }
                .width(min: 80, ideal: 100)
                TableColumn("Latency") { sub in
                    Text(latencyText(sub, c)).monospacedDigit()
                }
                .width(min: 60, ideal: 80)
                TableColumn("Pad") { sub in
                    let pad = pads[sub.uid] ?? 0
                    Text(pad > 0 ? "+" + AggregateText.milliseconds(pad, c.sampleRate) : "None")
                        .monospacedDigit()
                        .foregroundStyle(pad > 0 ? .primary : .secondary)
                }
                .width(min: 50, ideal: 70)
                TableColumn("Drift correction") { sub in
                    Toggle("Drift correction", isOn: Binding(
                        get: { sub.driftCompensation },
                        set: { aggregates.setDriftCompensation($0, subDevice: sub.uid, of: c) }
                    ))
                    .labelsHidden()
                    .disabled(c.role(of: sub) == .clock || !sub.isPresent)
                    .help(c.role(of: sub) == .clock ? "The clock isn't corrected: it's what the others follow." : "")
                }
                .width(min: 50, ideal: 70)
                TableColumn("Quality") { sub in
                    Picker("Quality", selection: Binding(
                        get: { sub.driftQuality.nearestPreset },
                        set: { aggregates.setDriftQuality($0, subDevice: sub.uid, of: c) }
                    )) {
                        ForEach(AggregateSubDevice.DriftQuality.presets, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .disabled(!sub.driftCompensation || !sub.isPresent)
                    .help("Higher quality resamples more cleanly and uses more CPU.")
                }
                .width(min: 90, ideal: 110)
            }
            .contextMenu(forSelectionType: String.self) { uids in
                if uids.count == 1, let uid = uids.first, let sub = c.subDevice(uid) {
                    if sub.isPresent, c.role(of: sub) != .clock {
                        Button("Use as clock") { aggregates.setClock(subDevice: uid, of: c) }
                    }
                    if c.mode == .combine, c.subDevices.first?.uid != uid {
                        Button("Move to the front") {
                            aggregates.setSubDevices([uid] + c.subDevices.map(\.uid).filter { $0 != uid }, of: c)
                        }
                    }
                }
                if !uids.isEmpty, uids.count < c.subDevices.count {
                    Button(uids.count == 1 ? "Remove from aggregate" : "Remove \(uids.count) devices from aggregate") {
                        aggregates.setSubDevices(c.subDevices.map(\.uid).filter { !uids.contains($0) }, of: c)
                    }
                }
            }
            .frame(height: 30 + 30 * CGFloat(max(c.subDevices.count, 1)))
            HStack {
                Spacer()
                Button("Edit devices…") { editingDevices = true }
            }
        } header: {
            Text("Devices")
        } footer: {
            Text("Pads delay the faster devices so all of them line up with the slowest. Patchbay works them out from each "
                 + "device's reported latency; macOS applies its own and doesn't publish it."
                 + (c.mode == .combine ? " In combine mode the first device gets channels 1 and 2." : ""))
        }
    }

    private func latencyText(_ sub: AggregateSubDevice, _ c: AggregateComposition) -> String {
        let direction: AggregateComposition.Direction = sub.outputChannels > 0 ? .output : .input
        guard sub.isPresent else { return "–" }
        let seconds = sub.totalLatency(direction, fallbackRate: c.sampleRate)
        return String(format: seconds * 1000 < 10 ? "%.1f ms" : "%.0f ms", seconds * 1000)
    }

    private func removalMessage(_ c: AggregateComposition) -> String {
        var text = "Apps playing through it stop, and if it's a default device, macOS picks another. "
            + "The devices in it aren't changed. To get it back, make it again."
        if !aggregates.isMadeByPatchbay(c) {
            text += " Patchbay didn't make it: another app or Audio MIDI Setup may expect it to be there."
        }
        return text
    }
}

/// Changes which devices an aggregate has. Devices keep their order; new ones go at the end.
struct AggregateDevicesSheet: View {
    @Environment(AggregateController.self) private var aggregates
    @Environment(\.dismiss) private var dismiss
    let composition: AggregateComposition
    @State private var selection: [String]

    init(composition: AggregateComposition) {
        self.composition = composition
        _selection = State(initialValue: composition.subDevices.map(\.uid))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                AggregateDevicePicker(selection: $selection)
                let absent = composition.subDevices.filter { !$0.isPresent }
                if !absent.isEmpty {
                    Section("Not connected") {
                        ForEach(absent) { sub in
                            Toggle(sub.name, isOn: Binding(
                                get: { selection.contains(sub.uid) },
                                set: { on in
                                    if on, !selection.contains(sub.uid) { selection.append(sub.uid) }
                                    if !on { selection.removeAll { $0 == sub.uid } }
                                }
                            ))
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if selection.isEmpty { Text("Pick at least one device.").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    aggregates.setSubDevices(selection, of: composition)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection.isEmpty || selection == composition.subDevices.map(\.uid))
            }
            .padding()
        }
        .frame(width: 480, height: 520)
    }
}
