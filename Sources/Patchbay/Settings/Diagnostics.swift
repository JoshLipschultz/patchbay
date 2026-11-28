import AppKit
import RoutingKit
import UniformTypeIdentifiers

/// A plain-text report for bug reports: the same state `patchbay-dump --processes` prints, plus
/// recent events and what the features are doing.
@MainActor
enum Diagnostics {
    static func report(store: RoutingStore, appAudio: AppAudioController, profiles: ProfileEngine) -> String {
        let s = store.snapshot
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String).map { "\($0) (\(info?["CFBundleVersion"] as? String ?? "?"))" }
            ?? "not running from an app bundle"
        var lines = [
            "Patchbay diagnostics",
            "Written: \(Date().formatted(.iso8601))",
            "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Patchbay: \(version)",
            "System audio recording: \(appAudio.permission.rawValue)",
            "Profile: \(profiles.activeProfileName ?? "none")" + (profiles.hold.map { _ in " (held after a manual change or by hand)" } ?? ""),
            "",
            TextReport.render(s),
            "",
            "Processes",
        ]
        for g in AppGrouping.groups(in: s) {
            lines.append("  \(g.name) [\(g.kind)]")
            for p in g.processes {
                var flags: [String] = []
                if p.isRunningOutput { flags.append("out") }
                if p.isRunningInput { flags.append("in") }
                lines.append("    pid \(p.pid) \(p.bundleID ?? "-") \(flags.joined(separator: ","))  \(p.executablePath ?? "?")")
            }
        }
        lines.append("")
        lines.append("Recent events, newest first")
        for e in store.events.prefix(200) {
            lines.append("  \(e.time.formatted(.iso8601))  [\(e.kind.rawValue)] \(e.summary)"
                         + " · cause: \(e.cause ?? "unknown") (\(e.confidence.rawValue))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Asks where to save the report, then writes it. Nil on success or cancel, else why it failed.
    static func export(_ text: String, done: @escaping @MainActor (String?) -> Void) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Patchbay diagnostics \(Date().formatted(.iso8601.year().month().day())).txt"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return done(nil) }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                done(nil)
            } catch {
                done("The report couldn't be saved: \(error.localizedDescription)")
            }
        }
    }
}
