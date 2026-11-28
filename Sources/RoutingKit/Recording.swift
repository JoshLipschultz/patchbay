import Foundation

/// The file a recording is written to.
public enum RecordingFormat: String, Codable, CaseIterable, Sendable, Hashable {
    /// 32-bit float WAV: the tap's own samples, unconverted, so nothing is clipped or dithered.
    case wav
    /// AAC in an MPEG-4 container: about a tenth of the size, lossy.
    case m4a

    public var fileExtension: String { rawValue }

    public var label: String {
        switch self {
        case .wav: "WAV, 32-bit float"
        case .m4a: "AAC (.m4a), smaller"
        }
    }

    public init?(fileExtension: String) {
        self.init(rawValue: fileExtension.lowercased())
    }
}

/// File names like "Spotify 2026-11-28 14.03.wav", and reading them back.
public enum RecordingNaming {
    /// Past this the names are cut, so a recording of many apps still has a usable file name.
    static let maxAppsLength = 120

    /// "Spotify + Safari 2026-11-28 14.03". Dots in the time, since a colon is the one character
    /// Finder shows but the file system stores as a slash.
    public static func baseName(apps: [String], date: Date, timeZone: TimeZone = .current) -> String {
        var names = apps.map(sanitize).filter { !$0.isEmpty }
        if names.isEmpty { names = ["Recording"] }
        var joined = names.joined(separator: " + ")
        if joined.count > maxAppsLength {
            joined = String(joined.prefix(maxAppsLength)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return joined + " " + stamp(date, timeZone: timeZone)
    }

    /// The base name plus extension, with " 2", " 3"… added until it's not among `existing`.
    /// Compared without case, as APFS and HFS+ volumes usually are.
    public static func uniqueFileName(base: String, format: RecordingFormat, existing: Set<String>) -> String {
        let taken = Set(existing.map { $0.lowercased() })
        var candidate = base + "." + format.fileExtension
        var n = 2
        while taken.contains(candidate.lowercased()) {
            candidate = "\(base) \(n).\(format.fileExtension)"
            n += 1
        }
        return candidate
    }

    /// An app's name made safe for a file name: no slashes, colons or control characters, no
    /// leading dot (which would hide the file), single spaces.
    public static func sanitize(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                scalars.append(" ")
            } else if scalar == "/" || scalar == ":" || scalar == "\\" {
                scalars.append("-")
            } else {
                scalars.append(scalar)
            }
        }
        var result = String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while result.hasPrefix(".") { result.removeFirst() }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// The apps and date in a file name this app wrote. Nil for any other name.
    public static func parse(fileName: String, timeZone: TimeZone = .current) -> (apps: [String], date: Date)? {
        let stem = (fileName as NSString).deletingPathExtension
        var words = stem.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        // A trailing " 2" from uniqueFileName.
        if words.count >= 3, let last = words.last, Int(last) != nil, last.count < 4 { words.removeLast() }
        guard words.count >= 3 else { return nil }
        let stampText = words[words.count - 2] + " " + words[words.count - 1]
        guard let date = parseStamp(stampText, timeZone: timeZone) else { return nil }
        let apps = words.dropLast(2).joined(separator: " ")
            .components(separatedBy: " + ").filter { !$0.isEmpty }
        return (apps, date)
    }

    static func stamp(_ date: Date, timeZone: TimeZone) -> String {
        let c = calendar(timeZone).dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "%04d-%02d-%02d %02d.%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    static func parseStamp(_ text: String, timeZone: TimeZone) -> Date? {
        let parts = text.split(whereSeparator: { $0 == "-" || $0 == " " || $0 == "." }).compactMap { Int($0) }
        guard parts.count == 5 else { return nil }
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4])
        guard (1...12).contains(parts[1]), (1...31).contains(parts[2]), (0...23).contains(parts[3]), (0...59).contains(parts[4])
        else { return nil }
        return calendar(timeZone).date(from: components)
    }

    private static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

/// What one recording taps: the process objects of its apps, and the device whose clock runs it.
public struct RecordingTarget: Sendable, Hashable {
    /// Display names of the apps, in the order they were chosen.
    public var names: [String]
    /// Sorted, so a change means the app's processes really changed.
    public var processObjectIDs: [UInt32]
    /// The output whose clock runs the recording's aggregate. Fixed for the whole recording, so
    /// every tap it uses delivers the same format.
    public var clockDevice: DeviceID?
    public var clockDeviceUID: String?
    /// Where the recorded apps play right now.
    public var appDevices: [DeviceID]

    /// The apps play on another device than the clock, so the tap needs drift correction.
    public var followsClock: Bool { appDevices.contains { $0 != clockDevice } }
}

/// What a recording has to do after a snapshot.
public enum RecordingChange: Sendable, Equatable {
    case none
    /// The apps' processes changed: tap the new set and keep appending to the same file.
    case retarget
    /// None of the apps has a process any more (they quit): stop tapping, keep the file open.
    case pause
    /// Its apps are back after a pause.
    case resume
    /// The clock device is gone, so the recording can't go on in the same format.
    case end(reason: String)
}

public enum RecordingPlanner {
    /// The processes of the apps with these rule keys, and the device to clock the recording from.
    ///
    /// The clock is the device the apps play to, so the tap runs on its own clock and needs no
    /// correction; else the default output; never a device another process holds exclusively,
    /// since an aggregate can't use it. Pass `clock` to keep the one a recording started with.
    public static func target(keys: [String], groups: [AppGroup], snapshot: RoutingSnapshot,
                              clock: DeviceID? = nil) -> RecordingTarget {
        var names: [String] = []
        var processes: [AudioProcess] = []
        for key in keys {
            let members = groups.filter { $0.ruleKey == key }
            if let first = members.first { names.append(first.name) }
            processes += members.flatMap(\.processes).filter { $0.pid != snapshot.ownPID }
        }
        let appDevices = Array(Set(processes.filter(\.isRunningOutput).flatMap(\.outputDevices))).sorted()
        func usable(_ id: DeviceID?) -> AudioDevice? {
            guard let device = snapshot.device(id), device.hasOutput, !device.isTapAggregate else { return nil }
            if let owner = device.hogPID, owner != snapshot.ownPID { return nil }
            return device
        }
        let chosen: AudioDevice?
        if let clock {
            chosen = snapshot.device(clock)
        } else {
            chosen = usable(TapPlanner.appDevice(of: processes, in: snapshot))
                ?? usable(snapshot.defaultOutput)
                ?? snapshot.outputDevices.first { usable($0.id) != nil }
        }
        return RecordingTarget(names: names, processObjectIDs: Array(Set(processes.map(\.objectID))).sorted(),
                               clockDevice: chosen?.id, clockDeviceUID: chosen?.uid, appDevices: appDevices)
    }

    /// Compares what a recording taps now with a new target for the same apps and clock.
    ///
    /// Also rebuilds when the apps start playing on another device than the clock while the tap
    /// runs without drift correction. Not the other way round: the apps stopping (and so playing
    /// nowhere) mustn't rebuild the tap at every pause.
    public static func change(from current: RecordingTarget, to next: RecordingTarget, isPaused: Bool) -> RecordingChange {
        if next.clockDevice == nil || next.clockDevice != current.clockDevice {
            return .end(reason: "The device it was recording on went away.")
        }
        if next.processObjectIDs.isEmpty { return isPaused ? .none : .pause }
        if isPaused { return .resume }
        if next.processObjectIDs != current.processObjectIDs { return .retarget }
        return next.followsClock && !current.followsClock ? .retarget : .none
    }
}

/// Whether a running recording is hearing anything.
public enum RecordingHealth: Sendable, Equatable {
    /// No IO yet: tap auto start waits for the apps to play.
    case waiting
    case recording
    /// IO runs and the apps say they're playing, but every sample so far is zero.
    case hearingNothing
}

/// Decides `RecordingHealth` from the counters the IO thread keeps. Pure, so it's tested.
public struct RecordingMonitor: Sendable {
    /// Long enough to ride out an app starting with a moment of digital silence.
    public var threshold: TimeInterval
    private var silentSince: Date?

    public init(threshold: TimeInterval = 6) { self.threshold = threshold }

    public mutating func update(cycles: UInt64, audibleCycles: UInt64, appsPlaying: Bool, now: Date) -> RecordingHealth {
        guard cycles > 0 else {
            silentSince = nil
            return .waiting
        }
        guard audibleCycles == 0, appsPlaying else {
            silentSince = nil
            return .recording
        }
        let since = silentSince ?? now
        silentSince = since
        return now.timeIntervalSince(since) >= threshold ? .hearingNothing : .recording
    }
}

/// Durations and sizes for recordings.
public enum RecordingText {
    /// "0:05", "12:34", "1:02:03".
    public static func elapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.isFinite ? seconds : 0))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "512 bytes", "88 KB", "1.5 MB", "2.3 GB", in Finder's decimal units.
    public static func size(_ bytes: Int64) -> String {
        let b = Double(max(0, bytes))
        if b < 1_000 { return "\(Int(b)) bytes" }
        if b < 1_000_000 { return "\(Int((b / 1_000).rounded())) KB" }
        if b < 1_000_000_000 { return String(format: "%.1f MB", b / 1_000_000) }
        return String(format: "%.1f GB", b / 1_000_000_000)
    }
}
