import Foundation
import Observation
import RoutingKit
import SwiftUI

/// Saved routing setups that switch on by trigger.
///
/// STUB from the foundation pass. The profiles workstream replaces this file and owns this folder
/// (Profiles/), History persistence (History/HistoryStore.swift) and Settings (Settings/).
@MainActor
@Observable
final class ProfileEngine {
    private(set) var activeProfileName: String?

    init(store: RoutingStore, appAudio: AppAudioController, settings: AppSettings) {}
}

/// The active profile, shown in the popover header.
struct ProfileChip: View {
    @Environment(ProfileEngine.self) private var profiles

    var body: some View {
        if let name = profiles.activeProfileName {
            Pill(text: name, tint: .green)
        }
    }
}

struct ProfilesView: View {
    var body: some View {
        ContentUnavailableView("Profiles", systemImage: "slider.horizontal.3",
                               description: Text("Not built yet."))
    }
}
