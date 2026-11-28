import AppKit
import SwiftUI

@main
struct PatchbayApp: App {
    @State private var store = RoutingStore()

    var body: some Scene {
        Window("Patchbay", id: MainWindow.id) {
            MainWindow()
                .environment(store)
                .frame(minWidth: 820, minHeight: 520)
        }
        .defaultSize(width: 980, height: 640)

        MenuBarExtra {
            MenuBarView()
                .environment(store)
        } label: {
            Image(systemName: store.blockingFindings.isEmpty ? "speaker.wave.2" : "speaker.badge.exclamationmark")
                .accessibilityLabel(store.blockingFindings.isEmpty ? "Patchbay" : "Patchbay: needs attention")
        }
        .menuBarExtraStyle(.window)
    }
}
