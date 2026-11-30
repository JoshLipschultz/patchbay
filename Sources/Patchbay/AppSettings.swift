import Foundation
import Observation

/// Preferences, stored in UserDefaults. Every feature reads these; the Settings window edits them.
@MainActor
@Observable
final class AppSettings {
    private let defaults: UserDefaults

    /// Shows property codes, the property inspector, and Copy as Swift.
    var developerMode: Bool { didSet { defaults.set(developerMode, forKey: "developerMode") } }
    /// Days of saved history to keep. 0 keeps none.
    var historyRetentionDays: Int { didSet { defaults.set(historyRetentionDays, forKey: "historyRetentionDays") } }
    /// Put the default devices back to how they were at launch when quitting.
    var restoreDefaultsOnQuit: Bool { didSet { defaults.set(restoreDefaultsOnQuit, forKey: "restoreDefaultsOnQuit") } }
    /// Remove aggregate devices this app created when quitting.
    var removeAggregatesOnQuit: Bool { didSet { defaults.set(removeAggregatesOnQuit, forKey: "removeAggregatesOnQuit") } }
    /// Read the headers of audio files that playing apps have open, to learn the source format.
    /// Off by default: it can trigger macOS folder-access prompts.
    var inspectSourceFiles: Bool { didSet { defaults.set(inspectSourceFiles, forKey: "inspectSourceFiles") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        developerMode = defaults.bool(forKey: "developerMode")
        historyRetentionDays = defaults.object(forKey: "historyRetentionDays") as? Int ?? 7
        restoreDefaultsOnQuit = defaults.bool(forKey: "restoreDefaultsOnQuit")
        removeAggregatesOnQuit = defaults.bool(forKey: "removeAggregatesOnQuit")
        inspectSourceFiles = defaults.bool(forKey: "inspectSourceFiles")
    }

    /// A supervised test run (`-tapTestBundleID` or `-recordTestBundleID`). It leaves what's saved
    /// alone: the test app's events don't go into history, and a run that starts without the saved
    /// rules doesn't conclude that the rules a profile applied are gone.
    static let isTestRun = ["tapTestBundleID", "recordTestBundleID"].contains {
        UserDefaults.standard.string(forKey: $0)?.isEmpty == false
    }

    /// Where saved history, profiles and other files live.
    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Patchbay", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
