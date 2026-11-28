import Foundation

public enum AppKind: Int, Sendable, Hashable, Comparable {
    /// A user-facing app, including its helper processes.
    case app
    /// A process that plays on behalf of several apps, such as WebKit's GPU process.
    case sharedService
    /// A macOS daemon, agent or extension.
    case systemService
    /// A process with no app bundle, such as a command-line tool.
    case commandLine

    public static func < (a: AppKind, b: AppKind) -> Bool { a.rawValue < b.rawValue }
}

/// Audio client processes gathered into the app a person would recognise.
public struct AppGroup: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var kind: AppKind
    public var appBundlePath: String?
    public var processes: [AudioProcess]

    /// The key app rules and profiles store this app under: the app bundle's identifier, shared by
    /// its helpers, or the process bundle ID for anything else. Nil for processes with neither.
    public var ruleKey: String? {
        processes.lazy.compactMap { $0.appBundleID ?? $0.bundleID }.first
    }

    public var isPlaying: Bool { processes.contains { $0.isRunningOutput } }
    public var isRecording: Bool { processes.contains { $0.isRunningInput } }
    public var isActive: Bool { isPlaying || isRecording }
    public var pids: Set<Int32> { Set(processes.map(\.pid)) }

    /// Devices any of its processes uses for output, in a stable order.
    public var outputDevices: [DeviceID] { Array(Set(processes.flatMap(\.outputDevices))).sorted() }
    public var inputDevices: [DeviceID] { Array(Set(processes.flatMap(\.inputDevices))).sorted() }

    /// Recording, but on no device in the public device list.
    public var isRecordingFromUnlistedDevice: Bool {
        processes.contains { $0.isRunningInput && $0.inputDevices.isEmpty }
    }
}

public enum AppGrouping {
    public struct Identity: Sendable, Hashable {
        public var key: String
        public var name: String
        public var kind: AppKind
    }

    /// The outermost `.app` bundle in a path. A Chrome helper deep inside
    /// `/Applications/Google Chrome.app/Contents/Frameworks/…/Helper.app/…` resolves to
    /// `/Applications/Google Chrome.app`.
    ///
    /// Also matches `.app.bundle/`: Chrome runs its main process from a code-signing clone such as
    /// `/private/var/folders/…/code_sign_clone.X/Google Chrome.app.bundle/Contents/MacOS/Google Chrome`
    /// while its helpers still run from /Applications (seen on a real Mac).
    public static func outermostAppBundle(of path: String) -> String? {
        let candidates = [".app/", ".app.bundle/"].compactMap { marker in
            path.range(of: marker).map { (range: $0, marker: marker) }
        }
        if let first = candidates.min(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            return String(path[..<first.range.upperBound].dropLast())
        }
        return path.hasSuffix(".app") ? path : nil
    }

    private static let sharedServices: [String: String] = [
        "com.apple.WebKit.GPU": "WebKit, shared by Safari and other apps",
        "com.apple.WebKit.WebContent": "WebKit, shared by Safari and other apps",
    ]

    public static func identity(of process: AudioProcess) -> Identity {
        let path = process.executablePath ?? ""

        if let bundleID = process.bundleID, let name = sharedServices[bundleID] {
            return Identity(key: "shared:webkit", name: name, kind: .sharedService)
        }

        if let app = process.appBundlePath {
            let name = process.appName ?? URL(fileURLWithPath: app).deletingPathExtension().lastPathComponent
            // Apps inside /System/Library (Siri, Control Center) are part of macOS rather than
            // apps a person opens. /System/Applications holds the ones they do open.
            let kind: AppKind = app.hasPrefix("/System/Library/") ? .systemService : .app
            // Keyed by the app's bundle ID where there is one, so a clone of the app (Chrome's) and
            // the original's helpers land in one group.
            return Identity(key: "app:" + (process.appBundleID ?? app), name: name, kind: kind)
        }

        let isSystem = path.hasPrefix("/System/") || path.hasPrefix("/usr/")
            || path.hasPrefix("/Library/Apple/") || (process.bundleID?.hasPrefix("com.apple.") ?? false)
        if isSystem {
            let name = process.bundleID.map(systemServiceName) ?? lastComponent(path) ?? "pid \(process.pid)"
            return Identity(key: "system:" + (process.bundleID ?? path), name: name, kind: .systemService)
        }

        let name = lastComponent(path) ?? process.bundleID ?? "pid \(process.pid)"
        return Identity(key: "pid:\(process.pid)", name: name, kind: .commandLine)
    }

    /// "com.apple.CoreSpeech" becomes "CoreSpeech".
    static func systemServiceName(_ bundleID: String) -> String {
        bundleID.hasPrefix("com.apple.") ? String(bundleID.dropFirst("com.apple.".count)) : bundleID
    }

    private static func lastComponent(_ path: String) -> String? {
        path.isEmpty ? nil : URL(fileURLWithPath: path).lastPathComponent
    }

    /// Groups sorted with active ones first, then by kind, then by name.
    public static func groups(in snapshot: RoutingSnapshot) -> [AppGroup] {
        var byKey: [String: AppGroup] = [:]
        for process in snapshot.processes {
            let id = identity(of: process)
            if byKey[id.key] == nil {
                byKey[id.key] = AppGroup(id: id.key, name: id.name, kind: id.kind,
                                         appBundlePath: process.appBundlePath, processes: [])
            }
            byKey[id.key]!.processes.append(process)
        }
        return byKey.values
            .map { group in
                var g = group
                g.processes.sort { $0.pid < $1.pid }
                return g
            }
            .sorted { a, b in
                if a.isActive != b.isActive { return a.isActive }
                if a.kind != b.kind { return a.kind < b.kind }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
    }

    /// The name of the app a pid belongs to, for messages like "rox took exclusive use".
    public static func name(ofPID pid: Int32, in snapshot: RoutingSnapshot) -> String? {
        snapshot.process(pid: pid).map { identity(of: $0).name }
    }
}
