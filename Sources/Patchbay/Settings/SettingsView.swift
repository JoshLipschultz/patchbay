import AppKit
import RoutingKit
import ServiceManagement
import SwiftUI

/// The Settings window.
struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppAudioController.self) private var appAudio
    @Environment(RoutingStore.self) private var store
    @Environment(ProfileEngine.self) private var profiles
    /// Read when the window appears and after each change: the service has no way to observe it.
    @State private var loginStatus: SMAppService.Status = .notRegistered
    @State private var loginError: String?
    @State private var exportError: String?

    private static let retentionChoices = [0, 1, 7, 30, 90]

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("General") {
                Toggle(isOn: Binding(get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                                     set: setOpenAtLogin)) {
                    Text("Open at login")
                    if let note = loginNote { Text(note) }
                }
                if loginStatus == .requiresApproval {
                    Button("Open Login Items settings") { SMAppService.openSystemSettingsLoginItems() }
                }
                Picker(selection: $settings.historyRetentionDays) {
                    Text("Don't keep").tag(0)
                    Text("1 day").tag(1)
                    ForEach(Self.retentionChoices.dropFirst(2), id: \.self) { Text("\($0) days").tag($0) }
                    if !Self.retentionChoices.contains(settings.historyRetentionDays) {
                        Text("\(settings.historyRetentionDays) days").tag(settings.historyRetentionDays)
                    }
                } label: {
                    Text("Keep history for")
                    Text(settings.historyRetentionDays == 0
                         ? "History lasts until Patchbay quits, and nothing is saved."
                         : "Saved on this Mac, and pruned each time Patchbay starts.")
                }
            }

            Section {
                LabeledContent {
                    permissionPill
                } label: {
                    Text("System audio recording")
                    Text("Unlocks per-app levels, volume and rules.")
                }
                if appAudio.permission != .granted {
                    HStack {
                        Text(appAudio.permission == .denied
                             ? "Turned off for Patchbay. Turn it on in Privacy & Security, under Screen & System Audio Recording."
                             : "macOS asks the first time an app rule applies.")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open settings") { openPrivacySettings() }
                    }
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("Everything else needs no permission: devices, defaults, rates, profiles and history.")
            }

            Section {
                Toggle(isOn: $settings.inspectSourceFiles) {
                    Text("Read the format of files apps are playing")
                    Text("Shows each source's rate and bit depth in the signal path, so a rate mismatch can be spotted. macOS may ask for access to the folders those files are in.")
                }
            } header: {
                Text("Signal path")
            }

            RecordingSettingsSection()

            Section("When Patchbay quits") {
                Toggle(isOn: $settings.restoreDefaultsOnQuit) {
                    Text("Put default devices back as they were at launch")
                    if let summary = profiles.launchDefaults.summary { Text("At launch: \(summary)") }
                }
                Toggle("Remove aggregate devices Patchbay made", isOn: $settings.removeAggregatesOnQuit)
            }

            Section("Advanced") {
                Toggle(isOn: $settings.developerMode) {
                    Text("Developer mode")
                    Text("Shows property codes, the property inspector, and Copy as Swift.")
                }
                LabeledContent {
                    Button("Export…") {
                        exportError = nil
                        let text = Diagnostics.report(store: store, appAudio: appAudio, profiles: profiles)
                        Diagnostics.export(text) { exportError = $0 }
                    }
                } label: {
                    Text("Diagnostics")
                    Text(exportError ?? "Devices, apps, processes and recent events as a text file, for bug reports.")
                        .foregroundStyle(exportError == nil ? Color.secondary : Color.red)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .onAppear { loginStatus = SMAppService.mainApp.status }
    }

    @ViewBuilder private var permissionPill: some View {
        switch appAudio.permission {
        case .granted: Pill(text: "Allowed", systemImage: "checkmark", tint: .green)
        case .denied: Pill(text: "Not allowed", tint: .orange)
        // Patchbay learns the answer only from what a tap hears, so before one runs it can't tell
        // whether macOS has asked.
        case .notDetermined: Pill(text: "Not checked yet")
            .help("Patchbay finds out when an app rule first runs.")
        }
    }

    private var loginNote: String? {
        if let loginError { return loginError }
        // `.notFound` can also mean not registered yet, so it isn't shown as a problem; a real
        // one surfaces when registering throws.
        return loginStatus == .requiresApproval ? "Waiting for approval in System Settings, under Login Items." : nil
    }

    private func setOpenAtLogin(_ on: Bool) {
        loginError = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = error.localizedDescription
        }
        loginStatus = SMAppService.mainApp.status
    }

    private func openPrivacySettings() { appAudio.openPrivacySettings() }
}
