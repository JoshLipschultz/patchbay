import AppKit
import SwiftUI

@main
struct PatchbayApp: App {
    @State private var store: RoutingStore
    @State private var settings: AppSettings
    @State private var appAudio: AppAudioController
    @State private var profiles: ProfileEngine
    @State private var aggregates: AggregateController
    // Not observed by views; kept alive here.
    @State private var history: HistoryStore

    init() {
        let settings = AppSettings()
        let store = RoutingStore()
        let appAudio = AppAudioController(store: store, settings: settings)
        _settings = State(initialValue: settings)
        _store = State(initialValue: store)
        _appAudio = State(initialValue: appAudio)
        _profiles = State(initialValue: ProfileEngine(store: store, appAudio: appAudio, settings: settings))
        _aggregates = State(initialValue: AggregateController(store: store, settings: settings))
        _history = State(initialValue: HistoryStore(store: store, settings: settings))
    }

    var body: some Scene {
        Window("Patchbay", id: MainWindow.id) {
            inject(MainWindow())
                .frame(minWidth: 820, minHeight: 520)
        }
        .defaultSize(width: 980, height: 640)

        MenuBarExtra {
            inject(MenuBarView())
        } label: {
            Image(systemName: store.blockingFindings.isEmpty ? "speaker.wave.2" : "speaker.badge.exclamationmark")
                .accessibilityLabel(store.blockingFindings.isEmpty ? "Patchbay" : "Patchbay: needs attention")
        }
        .menuBarExtraStyle(.window)

        Settings {
            inject(SettingsView())
        }
    }

    /// Every view gets the same objects from the environment.
    private func inject<V: View>(_ view: V) -> some View {
        view
            .environment(store)
            .environment(settings)
            .environment(appAudio)
            .environment(profiles)
            .environment(aggregates)
    }
}
