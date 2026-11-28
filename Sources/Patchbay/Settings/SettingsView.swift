import SwiftUI

/// The Settings window.
///
/// STUB from the foundation pass; owned by the profiles workstream.
struct SettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Form {
            Toggle("Developer mode", isOn: $settings.developerMode)
        }
        .formStyle(.grouped)
        .frame(width: 520)
    }
}
