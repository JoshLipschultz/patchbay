import AppKit
import Observation
import RoutingKit

/// Remembers the default devices as they were when Patchbay started, and puts them back on quit
/// when Settings asks for it.
///
/// Captured from the first snapshot rather than at init: the store starts empty and reads the
/// HAL asynchronously. Registered before the profile engine's handler, and the engine applies
/// profiles a main-actor hop later, so this sees the defaults before any profile moves them.
@MainActor
@Observable
final class LaunchDefaults {
    /// Device UIDs by role, which survive the device reconnecting; object IDs don't.
    private(set) var uids: [DefaultRole: String] = [:]
    private(set) var names: [DefaultRole: String] = [:]
    private(set) var captured = false

    @ObservationIgnored private let store: RoutingStore
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private var observer: NSObjectProtocol?

    init(store: RoutingStore, settings: AppSettings) {
        self.store = store
        self.settings = settings
        store.snapshotHandlers.append { [weak self] snapshot in self?.capture(snapshot) }
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Synchronous on purpose: a Task wouldn't run before the process exits.
            MainActor.assumeIsolated { self?.restoreIfAsked() }
        }
    }

    private func capture(_ snapshot: RoutingSnapshot) {
        guard !captured else { return }
        captured = true
        for role in DefaultRole.allCases {
            guard let device = snapshot.device(snapshot.defaultDevice(role)) else { continue }
            uids[role] = device.uid
            names[role] = device.name
        }
    }

    /// "MacBook Pro Speakers · MacBook Pro Microphone", for Settings.
    var summary: String? {
        let parts = [DefaultRole.output, .input].compactMap { names[$0] }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    func restoreIfAsked() {
        guard settings.restoreDefaultsOnQuit, captured else { return }
        let snapshot = store.snapshot
        for role in [DefaultRole.output, .systemOutput, .input] {
            // Skip devices that left, that are already the default, or that another app holds:
            // the HAL accepts a held device as the default and then ignores it.
            guard let uid = uids[role], let device = store.device(uid: uid),
                  snapshot.defaultDevice(role) != device.id, store.otherOwner(of: device) == nil else { continue }
            store.setDefault(role, to: device.id)
        }
    }
}
