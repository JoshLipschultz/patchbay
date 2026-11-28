import RoutingKit
import SwiftUI

/// Making a new aggregate: a name, its devices, the mode and the clock.
struct NewAggregateView: View {
    @Environment(RoutingStore.self) private var store
    @Environment(AggregateController.self) private var aggregates

    @State private var name = ""
    @State private var mode: AggregateMode = .mirror
    @State private var selection: [String] = []
    @State private var clockUID: String?
    /// The last one asked for, to say whether it has appeared yet.
    @State private var made: AggregateDraft?
    /// Called once the new aggregate appears in the device list, so the window can select it.
    var onCreated: (DeviceID) -> Void = { _ in }

    private var selectedDevices: [AudioDevice] { selection.compactMap(store.device(uid:)) }

    /// "MacBook Pro Speakers + AirPods Pro", used when the name is left empty.
    private var suggestedName: String {
        let names = selectedDevices.map(\.name)
        return names.isEmpty ? "Aggregate" : names.joined(separator: " + ")
    }

    private var draft: AggregateDraft {
        AggregateDraft(name: name.isEmpty ? suggestedName : name, mode: mode, subDeviceUIDs: selection, clockUID: clockUID)
    }

    var body: some View {
        let draft = draft
        Form {
            Section {
                TextField("Name", text: $name, prompt: Text(suggestedName))
            } footer: {
                Text("An aggregate shows several devices to apps as one device. Every app can use it.")
            }

            AggregateDevicePicker(selection: $selection)

            Section {
                Picker("Mode", selection: $mode) {
                    ForEach(AggregateMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(modeDetail).font(.callout).foregroundStyle(.secondary)
            } header: {
                Text("Mode")
            }

            Section {
                Picker("Clock source", selection: Binding(get: { draft.effectiveClockUID }, set: { clockUID = $0 })) {
                    if selectedDevices.isEmpty { Text("Pick devices first").tag(String?.none) }
                    ForEach(selectedDevices) { Text($0.name).tag(Optional($0.uid)) }
                }
                .disabled(selectedDevices.isEmpty)
                Text("The clock keeps time for the whole aggregate. Patchbay turns on drift correction for devices on another clock, so they follow it without clicks.")
                    .font(.callout).foregroundStyle(.secondary)
                if let note = rateNote(draft) {
                    Label(note, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                Text("Clock")
            }

            Section {
                HStack {
                    status(draft)
                    Spacer()
                    Button("Create") { create(draft) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.problem != nil)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("New aggregate")
    }

    private var modeDetail: String {
        let names = selectedDevices.map(\.name)
        switch mode {
        case .mirror:
            return AggregateMode.mirror.explanation + " Use it to play the same sound on several outputs at once."
        case .combine:
            var text = AggregateMode.combine.explanation
            if names.count > 1 {
                text += " Channels follow the order you picked: \(names.joined(separator: ", then ")). "
                    + "Most apps play only to channels 1 and 2, which will be \(names[0])."
            }
            return text
        }
    }

    /// Aggregates run every device at one rate, so devices at another rate may be switched.
    /// Unverified on hardware: the self-test can't add a second device without changing a rate.
    private func rateNote(_ draft: AggregateDraft) -> String? {
        guard let clock = draft.effectiveClockUID.flatMap(store.device(uid:)) else { return nil }
        let others = selectedDevices.filter { $0.uid != clock.uid && $0.nominalRate != clock.nominalRate }
        guard !others.isEmpty else { return nil }
        let names = others.map { "\($0.name) (\(formatRate($0.nominalRate)))" }
        return "An aggregate runs all its devices at one rate. \(AggregateText.list(names)) may switch to "
            + "\(formatRate(clock.nominalRate)) to match the clock."
    }

    @ViewBuilder
    private func status(_ draft: AggregateDraft) -> some View {
        if let made, let device = store.device(uid: made.uid) {
            Label("Made \(made.trimmedName). It's in the sidebar under Aggregates.", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
                .onAppear { onCreated(device.id) }
        } else if let made, aggregates.isPending(made.uid) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Making \(made.trimmedName)…").foregroundStyle(.secondary)
            }
        } else if let problem = draft.problem {
            Text(problem).foregroundStyle(.secondary)
        }
    }

    private func create(_ draft: AggregateDraft) {
        aggregates.create(draft)
        made = draft
        name = ""
        selection = []
        clockUID = nil
    }
}
