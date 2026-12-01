import Foundation

/// How a fact on the signal path is known. Showing where audio is changed is only useful if it's
/// clear which parts are reported and which are guesses, so every stage carries one of these.
public enum Provenance: String, Sendable, Hashable, CaseIterable {
    /// A HAL property states it.
    case hal
    /// Read from the header of an audio file the app has open.
    case file
    /// Patchbay's own process tap applies or measures it.
    case tap
    /// A reasoned guess from the device's transport or name, or from what the app is doing.
    case inferred
    /// Happens inside the app or the hardware, where nothing outside can see.
    case unknown

    public var label: String {
        switch self {
        case .hal: "HAL"
        case .file: "File"
        case .tap: "Tap"
        case .inferred: "Inferred"
        case .unknown: "Unknown"
        }
    }

    /// One sentence on what the tag means, for the stage inspector.
    public var meaning: String {
        switch self {
        case .hal: "Reported by the HAL, the part of macOS that runs audio devices."
        case .file: "Read from the header of an audio file the app has open."
        case .tap: "Applied or measured by Patchbay's own tap on the app's audio."
        case .inferred: "Inferred: a reasoned guess, not something macOS reports."
        case .unknown: "Unknown: it happens inside the app or the hardware, out of sight."
        }
    }
}

/// What a stage does to the samples passing through it.
public enum StageEffect: String, Sendable, Hashable, CaseIterable {
    /// Mixing, resampling, gain, a lossy codec, rounding to fewer bits.
    case changesSamples
    /// The stage exists but leaves the samples alone right now, like a mixer with one app.
    case bypassed
    /// It may change the samples, and there's no way to tell from outside.
    case unknown
    /// A point on the path rather than a process: the app, a format, the speaker.
    case passesThrough

    public var label: String {
        switch self {
        case .changesSamples: "Changes samples"
        case .bypassed: "Bypassed"
        case .unknown: "May change samples"
        case .passesThrough: "Passes audio on"
        }
    }
}

/// One step on the way from an app to a speaker, or from a mic to an app.
public struct SignalStage: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable {
        // Output branches
        case app, source, appProcessing, resample, patchbay
        // Output trunk
        case mixer, deviceFormat, volume, transducer, endpoint
        // Input
        case mic, micProcessing, inputGain, voiceProcessing, micMode
    }

    /// Unique within a path: the branch ID and the kind, or "trunk." and the kind.
    public var id: String
    public var kind: Kind
    public var title: String
    /// A few words for the box: "44.1 kHz → 48 kHz", "2 apps", "Unknown".
    public var detail: String
    public var effect: StageEffect
    /// How the stage's effect is known. Where a stage mixes reported and inferred facts (a
    /// volume the HAL reports, applied somewhere it doesn't say), this is the weaker of the two,
    /// and the explanation says which part is which.
    public var provenance: Provenance
    /// One or two sentences: what the stage does and how that's known.
    public var explanation: String

    public init(id: String, kind: Kind, title: String, detail: String, effect: StageEffect,
                provenance: Provenance, explanation: String) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.effect = effect
        self.provenance = provenance
        self.explanation = explanation
    }
}

/// The stages that belong to one app: before the mixer for output, after the device for input.
public struct SignalBranch: Sendable, Hashable, Identifiable {
    /// The app group's ID.
    public var id: String
    public var appName: String
    public var ruleKey: String?
    public var stages: [SignalStage]
    /// Output: whether the audio gets to this device. False when Patchbay takes the app's output
    /// and plays it on another device, so the branch ends at Patchbay.
    public var joinsTrunk: Bool

    public init(id: String, appName: String, ruleKey: String?, stages: [SignalStage], joinsTrunk: Bool = true) {
        self.id = id
        self.appName = appName
        self.ruleKey = ruleKey
        self.stages = stages
        self.joinsTrunk = joinsTrunk
    }
}

/// The format of an audio file an app has open, from its header.
public struct SourceFormat: Sendable, Hashable {
    public var path: String
    /// "FLAC", "ALAC", "AAC", "MP3", "PCM", or the format's four-character code.
    public var codec: String
    public var isLossy: Bool
    public var sampleRate: Double
    /// Bits per sample of the source material, when the file says. Nil for lossy codecs, which
    /// have no bit depth of their own.
    public var bitDepth: Int?
    public var isFloat: Bool
    public var channels: Int
    /// Bits per second, for lossy codecs.
    public var bitRate: Int?

    public init(path: String, codec: String, isLossy: Bool, sampleRate: Double, bitDepth: Int?,
                isFloat: Bool = false, channels: Int, bitRate: Int? = nil) {
        self.path = path
        self.codec = codec
        self.isLossy = isLossy
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.isFloat = isFloat
        self.channels = channels
        self.bitRate = bitRate
    }

    public var fileName: String { URL(fileURLWithPath: path).lastPathComponent }

    /// "FLAC · 24-bit · 96 kHz · 2 ch", or "AAC · 256 kbps · 44.1 kHz · 2 ch".
    public var summary: String {
        var parts = [codec]
        if let bitDepth { parts.append(isFloat ? "\(bitDepth)-bit float" : "\(bitDepth)-bit") }
        if bitDepth == nil, let bitRate, bitRate > 0 { parts.append("\(bitRate / 1000) kbps") }
        parts.append(formatRate(sampleRate))
        parts.append("\(channels) ch")
        return parts.joined(separator: " · ")
    }
}

/// Where audio is changed on its way from apps to an output device, or from an input device to
/// the apps recording from it. Derived from a snapshot, plus what Patchbay itself knows: file
/// headers and its own rules.
public struct SignalPath: Sendable, Hashable {
    public enum Direction: Sendable, Hashable { case output, input }

    public var direction: Direction
    public var deviceID: DeviceID
    public var deviceName: String
    /// Output: one per app playing, merging into the trunk. Input: one per app recording, split
    /// from the trunk.
    public var branches: [SignalBranch]
    /// Output: mixer to speaker, after the branches. Input: mic to format, before the branches.
    public var trunk: [SignalStage]
    /// Input only: apps recording from no listed device (CoreSpeech does this on a real Mac), so
    /// they can't be placed on any device's path.
    public var unlistedRecorders: [AppGroup]

    public init(direction: Direction, deviceID: DeviceID, deviceName: String, branches: [SignalBranch],
                trunk: [SignalStage], unlistedRecorders: [AppGroup] = []) {
        self.direction = direction
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.branches = branches
        self.trunk = trunk
        self.unlistedRecorders = unlistedRecorders
    }

    public var allStages: [SignalStage] { branches.flatMap(\.stages) + trunk }

    public func stage(id: String) -> SignalStage? { allStages.first { $0.id == id } }

    // MARK: Output

    /// The path from every app playing to `device`, or moved to it by Patchbay.
    ///
    /// - Parameters:
    ///   - sources: Audio files each process has open, by pid. Nil means file inspection is off,
    ///     which the source stage says, rather than claiming the app has no file open.
    ///   - rules: Patchbay's rules by `AppGroup.ruleKey`. Neutral rules add no stage.
    ///   - taps: The taps running now, by `AppGroup.ruleKey`. What a rule does is read from its
    ///     tap: a rule can be waiting, refused, or on another device than the one it names.
    ///   - levels: Recent peak levels from Patchbay's taps, 0...1, by `AppGroup.ruleKey`.
    ///   - permission: Whether Patchbay may tap apps, to say why a rule isn't applied.
    public static func output(device: AudioDevice, snapshot: RoutingSnapshot,
                              sources: [Int32: [SourceFormat]]?, rules: [String: AppRule],
                              taps: [String: TapPlan], levels: [String: Float] = [:],
                              permission: CapturePermission = .granted) -> SignalPath {
        let groups = AppGrouping.groups(in: snapshot)
        let playing = groups.filter { group in
            group.processes.contains { $0.isRunningOutput && $0.outputDevices.contains(device.id) }
        }
        // Patchbay plays apps it taps; that's shown as a stage on their branch, not as an app.
        let own = playing.filter { $0.pids.contains(snapshot.ownPID) }
        let apps = playing.filter { !$0.pids.contains(snapshot.ownPID) }
        // Apps playing to other devices that Patchbay plays here instead. One it mutes isn't
        // heard anywhere, so it stays with its own device.
        let movedHere = groups.filter { group in
            guard group.isPlaying, !group.pids.contains(snapshot.ownPID), !apps.contains(group),
                  let tap = movingTap(of: group, in: taps) else { return false }
            return tap.destination == device.id && tap.gain > 0
        }

        let branches = (apps + movedHere).map { group in
            SignalBranch(id: group.id, appName: group.name, ruleKey: group.ruleKey,
                         stages: outputBranch(group, device: device, snapshot: snapshot, sources: sources,
                                              rules: rules, taps: taps, levels: levels, permission: permission),
                         joinsTrunk: movingTap(of: group, in: taps).map { $0.destination == device.id } ?? true)
        }
        let trunk = [
            mixer(device, apps: zip(apps + movedHere, branches).filter(\.1.joinsTrunk).map(\.0), own: own,
                  movedAway: branches.filter { !$0.joinsTrunk }.count, snapshot: snapshot),
            deviceFormat(device, format: device.outputFormat, direction: .output),
            volume(device),
            transducer(device),
            endpoint(device),
        ]
        return SignalPath(direction: .output, deviceID: device.id, deviceName: device.name,
                          branches: branches, trunk: trunk)
    }

    /// The tap that takes an app's output and plays it itself, as opposed to one that only listens.
    private static func movingTap(of group: AppGroup, in taps: [String: TapPlan]) -> TapPlan? {
        group.ruleKey.flatMap { taps[$0] }.flatMap { $0.mutesApp ? $0 : nil }
    }

    static func outputBranch(_ group: AppGroup, device: AudioDevice, snapshot: RoutingSnapshot,
                             sources: [Int32: [SourceFormat]]?, rules: [String: AppRule], taps: [String: TapPlan],
                             levels: [String: Float], permission: CapturePermission) -> [SignalStage] {
        let id = group.id
        let playing = group.processes.filter(\.isRunningOutput)
        // Moved here by Patchbay: up to Patchbay, the path is the one to the app's own device.
        let movedFrom = playing.contains { $0.outputDevices.contains(device.id) }
            ? nil : movingTap(of: group, in: taps).flatMap { snapshot.device($0.appDevice) }
        let appDevice = movedFrom ?? device
        let listed = playing.filter { $0.outputDevices.contains(appDevice.id) }.map(\.pid)
        var stages = [appStage(group, pids: listed.isEmpty ? playing.map(\.pid) : listed, id: id, direction: .output,
                               deviceName: listed.isEmpty ? nil : appDevice.name)]

        // Files any of the app's processes have open, without repeats.
        var files: [SourceFormat]?
        if let sources {
            var seen = Set<String>()
            files = group.processes.flatMap { sources[$0.pid] ?? [] }.filter { seen.insert($0.path).inserted }
        }
        stages.append(sourceStage(files, id: id))
        stages.append(SignalStage(
            id: id + ".appProcessing", kind: .appProcessing, title: "App processing", detail: "Unknown",
            effect: .unknown, provenance: .unknown,
            explanation: "Volume, EQ and effects inside the app can't be seen from outside it."))
        stages.append(resampleStage(files, deviceRate: appDevice.nominalRate, deviceName: movedFrom?.name, id: id))

        if let key = group.ruleKey {
            let tap = taps[key]
            if tap != nil || !(rules[key] ?? .neutral).isNeutral {
                stages.append(patchbayStage(tap, device: device, movedFrom: movedFrom, snapshot: snapshot,
                                            level: levels[key], permission: permission, id: id))
            }
        }
        return stages
    }

    /// `deviceName` is nil when the HAL lists the processes as running, but not on which device.
    static func appStage(_ group: AppGroup, pids: [Int32], id: String, direction: Direction,
                         deviceName: String?) -> SignalStage {
        let detail: String
        switch group.kind {
        case .sharedService: detail = "Plays for several apps"
        default: detail = pids.count == 1 ? "pid \(pids[0])" : "\(pids.count) processes"
        }
        let verb = direction == .output ? "running output" : "running input"
        let place = deviceName.map { (direction == .output ? " to " : " from ") + $0 } ?? ""
        var explanation = "The HAL lists \(pids.count == 1 ? "this process" : "these processes") as \(verb)\(place)."
        if group.kind == .sharedService {
            explanation += " WebKit plays audio for Safari and other apps in shared processes, so which app or page it is can't be told."
        }
        return SignalStage(id: id + ".app", kind: .app, title: group.name, detail: detail,
                           effect: .passesThrough, provenance: .hal, explanation: explanation)
    }

    static func sourceStage(_ files: [SourceFormat]?, id: String) -> SignalStage {
        let stageID = id + ".source"
        guard let files else {
            return SignalStage(
                id: stageID, kind: .source, title: "Source", detail: "Not inspected", effect: .unknown,
                provenance: .unknown,
                explanation: "File inspection is off. Turn it on in Settings to read the headers of audio files this app has open.")
        }
        guard let first = files.first else {
            return SignalStage(
                id: stageID, kind: .source, title: "Source", detail: "Unknown", effect: .unknown,
                provenance: .unknown,
                explanation: "The app has no audio file open, so it's streaming or making the audio itself. What it decodes stays inside the app.")
        }
        if files.count == 1 || files.allSatisfy({ sameFormat($0, first) }) {
            let named = files.count == 1 ? first.fileName : "\(files.count) files, all in this format"
            return SignalStage(
                id: stageID, kind: .source, title: "Source file", detail: first.summary, effect: .passesThrough,
                provenance: .file,
                explanation: "Read from the header of \(named), which the app has open. An open file is likely, not certainly, the one playing.")
        }
        return SignalStage(
            id: stageID, kind: .source, title: "Source files", detail: "\(files.count) files open", effect: .unknown,
            provenance: .file,
            explanation: "The app has \(files.count) audio files open in different formats, so which one is playing isn't known.")
    }

    private static func sameFormat(_ a: SourceFormat, _ b: SourceFormat) -> Bool {
        a.codec == b.codec && a.sampleRate == b.sampleRate && a.bitDepth == b.bitDepth && a.channels == b.channels
    }

    /// `deviceName`: the device the app plays to, when it isn't the one the path is about.
    static func resampleStage(_ files: [SourceFormat]?, deviceRate: Double, deviceName: String? = nil, id: String) -> SignalStage {
        let stageID = id + ".resample"
        let device = deviceName ?? "the device"
        let rates = Set((files ?? []).map(\.sampleRate))
        guard rates.count == 1, let sourceRate = rates.first, deviceRate > 0 else {
            let why = rates.count > 1 ? "The open files have different rates" : "The source rate isn't known"
            return SignalStage(
                id: stageID, kind: .resample, title: "Resample", detail: "\(deviceName ?? "Device") at \(formatRate(deviceRate))",
                effect: .unknown, provenance: .unknown,
                explanation: "\(why), so whether the audio is resampled on its way to \(device)'s \(formatRate(deviceRate)) isn't either.")
        }
        if sourceRate == deviceRate {
            return SignalStage(
                id: stageID, kind: .resample, title: "Resample", detail: "\(formatRate(sourceRate)) in and out",
                effect: .bypassed, provenance: .inferred,
                explanation: "The file and \(device) both run at \(formatRate(sourceRate)), so nothing needs resampling, unless the app does it anyway.")
        }
        return SignalStage(
            id: stageID, kind: .resample, title: "Resample",
            detail: "\(formatRate(sourceRate)) → \(formatRate(deviceRate))", effect: .changesSamples, provenance: .inferred,
            explanation: "The file is \(formatRate(sourceRate)) and \(device) runs at \(formatRate(deviceRate)), so the audio is resampled on the way, by the app or by macOS.")
    }

    /// What the app's tap is doing. `movedFrom`: the app's own device, when Patchbay moved it here.
    static func patchbayStage(_ tap: TapPlan?, device: AudioDevice, movedFrom: AudioDevice?, snapshot: RoutingSnapshot,
                              level: Float?, permission: CapturePermission, id: String) -> SignalStage {
        let stageID = id + ".patchbay"
        guard let tap, tap.mutesApp else {
            let why = if tap == nil {
                "isn't tapping it now, so the app plays as it would without Patchbay."
            } else if permission == .denied {
                "can't hear it because System Audio Recording looks off, so the app plays as it would without Patchbay."
            } else {
                "only listens until it hears the app play. Until then the app plays as it would without Patchbay."
            }
            return SignalStage(
                id: stageID, kind: .patchbay, title: "Patchbay", detail: "Not applied", effect: .bypassed,
                provenance: .tap, explanation: "Patchbay has a rule for this app, but " + why)
        }
        let percent = "\(Int((tap.gain * 100).rounded()))%"
        let target = snapshot.device(tap.destination)?.name ?? tap.destinationName
        var detail: String
        var effect = StageEffect.changesSamples
        let explanation: String
        if tap.gain <= 0 {
            detail = "Muted"
            explanation = "Patchbay taps this app's output and silences it."
        } else if tap.destination != device.id {
            detail = "Moved to " + target
            explanation = "Patchbay taps this app's output, silences it here and plays it on \(target)\(tap.gain < 1 ? " at \(percent)" : "")."
        } else if let movedFrom {
            detail = "Moved from \(movedFrom.name)" + (tap.gain < 1 ? " at \(percent)" : "")
            explanation = "Patchbay taps this app's output on \(movedFrom.name), silences it there and plays it here"
                + (tap.gain < 1 ? " at \(percent)" : "") + ", resampled to follow this device's clock."
        } else if tap.gain < 1 {
            detail = "Level " + percent
            explanation = "Patchbay taps this app's output and plays it at \(percent)."
        } else {
            detail = "Unchanged"
            effect = .bypassed
            explanation = "Patchbay taps this app's output and plays it unchanged."
        }
        if let level { detail += " · peak \(decibels(level))" }
        return SignalStage(id: stageID, kind: .patchbay, title: "Patchbay", detail: detail, effect: effect,
                           provenance: .tap, explanation: explanation)
    }

    /// "−12 dB", or "silent" for zero.
    static func decibels(_ linear: Float) -> String {
        guard linear > 0 else { return "silent" }
        let db = Int((20 * log10(Double(linear))).rounded())
        return db >= 0 ? "0 dB" : "−\(-db) dB"
    }

    /// `apps`: those whose audio gets here. `movedAway`: how many Patchbay plays elsewhere instead.
    static func mixer(_ device: AudioDevice, apps: [AppGroup], own: [AppGroup], movedAway: Int = 0,
                      snapshot: RoutingSnapshot) -> SignalStage {
        let id = "trunk.mixer"
        if let owner = device.hogPID {
            let name = owner == snapshot.ownPID ? "Patchbay" : (AppGrouping.name(ofPID: owner, in: snapshot) ?? "pid \(owner)")
            return SignalStage(
                id: id, kind: .mixer, title: "Mixer", detail: "Exclusive · \(name)", effect: .bypassed, provenance: .hal,
                explanation: "\(name) has exclusive use of the device, so no other app's audio is mixed in.")
        }
        let clients = apps.count + own.count
        let ownNote = own.isEmpty ? "" : " One of them is Patchbay, playing the apps it taps."
        switch clients {
        case 0:
            return SignalStage(
                id: id, kind: .mixer, title: "Mixer", detail: "Nothing playing", effect: .bypassed, provenance: .hal,
                explanation: movedAway > 0
                    ? "Patchbay plays what this device would on another one, so there's nothing to mix."
                    : device.isRunningSomewhere
                    ? "The device is running, but no listed app reports playing to it, so there's nothing to mix."
                    : "No app is playing to this device, so there's nothing to mix.")
        case 1:
            let name = (apps.first ?? own.first)?.name ?? "One app"
            return SignalStage(
                id: id, kind: .mixer, title: "Mixer", detail: "1 app", effect: .bypassed, provenance: .hal,
                explanation: "Only \(name) plays here, so its audio passes the mixer unchanged.")
        default:
            return SignalStage(
                id: id, kind: .mixer, title: "Mixer", detail: "\(clients) apps", effect: .changesSamples, provenance: .hal,
                explanation: "macOS adds the audio of \(clients) apps together into one stream for the device." + ownNote)
        }
    }

    static func deviceFormat(_ device: AudioDevice, format: StreamFormat?, direction: Direction) -> SignalStage {
        let id = "trunk.deviceFormat"
        let virtualNote = device.transport == .virtual
            ? " This is a virtual device: its audio goes to software, not to hardware." : ""
        guard let format else {
            return SignalStage(
                id: id, kind: .deviceFormat, title: "Device format", detail: formatRate(device.nominalRate),
                effect: .unknown, provenance: .unknown,
                explanation: "The HAL didn't report a stream format for this device." + virtualNote)
        }
        let detail = "\(format.isFloat ? "Float" : "Int")\(format.bitsPerChannel) · \(format.channels) ch · \(formatRate(format.sampleRate))"
        let reported = "The HAL reports the device's physical format as \(format.sampleType)."
        if format.isNonMixable {
            return SignalStage(
                id: id, kind: .deviceFormat, title: "Device format", detail: detail, effect: .passesThrough,
                provenance: .hal,
                explanation: reported + " A non-mixable format is written by the app holding the device as is, without conversion." + virtualNote)
        }
        if format.isFloat {
            return SignalStage(
                id: id, kind: .deviceFormat, title: "Device format", detail: detail, effect: .passesThrough,
                provenance: .inferred,
                explanation: reported + " macOS mixes in Float32 too, so the audio likely passes without conversion." + virtualNote)
        }
        if direction == .input {
            return SignalStage(
                id: id, kind: .deviceFormat, title: "Device format", detail: detail, effect: .passesThrough,
                provenance: .inferred,
                explanation: reported + " macOS likely converts it to Float32 for apps, which keeps every sample exactly." + virtualNote)
        }
        return SignalStage(
            id: id, kind: .deviceFormat, title: "Device format", detail: detail, effect: .changesSamples,
            provenance: .inferred,
            explanation: reported + " macOS mixes in Float32, so it likely rounds the mix to \(format.bitsPerChannel)-bit integers here." + virtualNote)
    }

    static func volume(_ device: AudioDevice) -> SignalStage {
        let id = "trunk.volume"
        if device.outputMuted == true {
            return SignalStage(
                id: id, kind: .volume, title: "Volume", detail: "Muted", effect: .changesSamples, provenance: .hal,
                explanation: "The HAL reports the device is muted, so nothing is heard.")
        }
        guard let volume = device.outputVolume else {
            return SignalStage(
                id: id, kind: .volume, title: "Volume", detail: "Not reported", effect: .unknown, provenance: .unknown,
                explanation: "The HAL reports no overall volume control. The device may have one per channel, or set its level on the device itself.")
        }
        let percent = Int((volume * 100).rounded())
        if percent >= 100 {
            return SignalStage(
                id: id, kind: .volume, title: "Volume", detail: "100%", effect: .bypassed, provenance: .hal,
                explanation: "The HAL reports full volume, so the level isn't lowered.")
        }
        return SignalStage(
            id: id, kind: .volume, title: "Volume", detail: "\(percent)%", effect: .changesSamples, provenance: .inferred,
            explanation: "The HAL reports \(percent)%. Where it's applied is inferred: \(volumeLocation(device)).")
    }

    private static func volumeLocation(_ device: AudioDevice) -> String {
        switch device.transport {
        case .builtIn: "in the Mac's speaker processing or audio hardware"
        case .bluetooth, .bluetoothLE: "on the headphones if they control their own volume, otherwise by macOS before the codec"
        case .usb, .thunderbolt, .pci, .fireWire, .avb: "in the device, as its own volume control, which may be analog and leave the samples alone"
        case .hdmi, .displayPort: "by macOS before the audio leaves the Mac"
        case .airPlay: "on the AirPlay receiver"
        case .virtual: "by the driver, in software"
        case .aggregate: "on the devices the aggregate is made of"
        case .continuityCapture, .remote, .unknown: "somewhere in the device or its driver"
        }
    }

    static func transducer(_ device: AudioDevice) -> SignalStage {
        let id = "trunk.transducer"
        let name = device.name.lowercased()
        func stage(_ title: String, _ detail: String, _ effect: StageEffect, _ explanation: String) -> SignalStage {
            SignalStage(id: id, kind: .transducer, title: title, detail: detail, effect: effect,
                        provenance: .inferred, explanation: explanation)
        }
        switch device.transport {
        case .builtIn where name.contains("speaker"):
            return stage("Speaker processing", "Apple's speaker DSP", .changesSamples,
                         "Mac speakers run Apple's own processing, such as EQ and limiting tuned to the enclosure. It can't be turned off or observed.")
        case .builtIn where name.contains("headphone"):
            return stage("Headphone jack", "Built-in DAC and amp", .unknown,
                         "The Mac converts the audio to analog for the jack. Whether it processes it first isn't reported.")
        case .builtIn:
            return stage("Built-in output", "Mac audio hardware", .unknown,
                         "The Mac's own audio hardware takes it from here. Whether it processes the audio isn't reported.")
        case .bluetooth, .bluetoothLE:
            return stage("Bluetooth codec", "Lossy", .changesSamples,
                         "Bluetooth audio is compressed with a lossy codec, such as AAC or SBC, before it's sent. Which codec is in use isn't reported.")
        case .usb, .thunderbolt, .pci, .fireWire, .avb:
            return stage("DAC", "In the device", .unknown,
                         "The device converts the audio to analog. Any processing inside it, such as EQ or room correction, can't be seen from the Mac.")
        case .airPlay:
            return stage("Network stream", "To the receiver", .unknown,
                         "The audio is sent over the network to the AirPlay receiver, which may compress, resample or process it.")
        case .hdmi, .displayPort:
            return stage("Display", device.transport == .hdmi ? "Over HDMI" : "Over DisplayPort", .unknown,
                         "The display or TV receives the audio digitally and may process it before its speakers or outputs.")
        case .virtual:
            return stage("Software", "Another app or driver", .unknown,
                         "A virtual device hands the audio to software, such as a recording or streaming app, rather than to hardware.")
        case .aggregate:
            return stage("Sub-devices", "Several devices", .unknown,
                         "An aggregate device sends each channel to one of the devices it's made of, each with its own path from here.")
        case .continuityCapture, .remote, .unknown:
            return stage("Hardware", device.transport.label, .unknown,
                         "What happens inside this device isn't known.")
        }
    }

    static func endpoint(_ device: AudioDevice) -> SignalStage {
        let name = device.name.lowercased()
        let title: String
        switch device.transport {
        case .builtIn where name.contains("headphone"): title = "Headphones"
        case .builtIn: title = "Speakers"
        case .airPlay: title = "AirPlay receiver"
        case .virtual: title = "Receiving app"
        case .hdmi, .displayPort: title = "Display speakers or outputs"
        case .bluetooth, .bluetoothLE: title = device.name
        default: title = "Whatever is connected"
        }
        return SignalStage(
            id: "trunk.endpoint", kind: .endpoint, title: title,
            detail: title == device.name ? device.transport.label : device.name, effect: .passesThrough,
            provenance: .inferred,
            explanation: "Where the sound ends up, inferred from the device's name and transport. macOS doesn't report what's plugged in after the device.")
    }

    // MARK: Input

    /// The path from `device` to every app recording from it.
    public static func input(device: AudioDevice, snapshot: RoutingSnapshot) -> SignalPath {
        let groups = AppGrouping.groups(in: snapshot).filter { !$0.pids.contains(snapshot.ownPID) }
        let recording = groups.filter { group in
            group.processes.contains { $0.isRunningInput && $0.inputDevices.contains(device.id) }
        }
        var trunk = [SignalStage(
            id: "trunk.mic", kind: .mic, title: device.name,
            detail: "\(device.transport.label) · \(device.inputChannels) ch", effect: .passesThrough, provenance: .hal,
            explanation: "The HAL lists this input device with \(device.inputChannels) \(device.inputChannels == 1 ? "channel" : "channels").")]
        if let processing = micProcessing(device) { trunk.append(processing) }
        trunk.append(inputGain(device))
        trunk.append(deviceFormat(device, format: device.inputFormat, direction: .input))

        let branches = recording.map { group -> SignalBranch in
            let id = group.id
            let pids = group.processes.filter { $0.isRunningInput && $0.inputDevices.contains(device.id) }.map(\.pid)
            var stages: [SignalStage] = []
            if group.isPlaying {
                stages.append(SignalStage(
                    id: id + ".voiceProcessing", kind: .voiceProcessing, title: "Voice processing", detail: "Likely on",
                    effect: .changesSamples, provenance: .inferred,
                    explanation: "It plays and records at once, like a call, so it likely uses voice processing: echo cancellation, noise reduction and level control."))
            }
            stages.append(SignalStage(
                id: id + ".micMode", kind: .micMode, title: "Mic mode", detail: "Unknown", effect: .unknown,
                provenance: .unknown,
                explanation: "Standard, Voice Isolation or Wide Spectrum, chosen in Control Center. macOS only lets an app read its own mic mode."))
            stages.append(appStage(group, pids: pids, id: id, direction: .input, deviceName: device.name))
            return SignalBranch(id: id, appName: group.name, ruleKey: group.ruleKey, stages: stages)
        }
        return SignalPath(direction: .input, deviceID: device.id, deviceName: device.name, branches: branches,
                          trunk: trunk, unlistedRecorders: groups.filter(\.isRecordingFromUnlistedDevice))
    }

    static func micProcessing(_ device: AudioDevice) -> SignalStage? {
        let id = "trunk.micProcessing"
        switch device.transport {
        case .builtIn:
            return SignalStage(
                id: id, kind: .micProcessing, title: "Mic array processing", detail: "Beamforming",
                effect: .changesSamples, provenance: .inferred,
                explanation: "Built-in Mac mics combine several capsules into one directional signal before any app gets it.")
        case .bluetooth, .bluetoothLE:
            return SignalStage(
                id: id, kind: .micProcessing, title: "Headset codec", detail: "Lossy, low rate",
                effect: .changesSamples, provenance: .inferred,
                explanation: "A Bluetooth mic sends its audio through a low-rate call codec, which also lowers playback quality while it's in use.")
        case .continuityCapture:
            return SignalStage(
                id: id, kind: .micProcessing, title: "iPhone processing", detail: "On the phone",
                effect: .unknown, provenance: .inferred,
                explanation: "A Continuity mic is processed on the iPhone before it's sent to the Mac, out of sight.")
        default:
            return nil
        }
    }

    static func inputGain(_ device: AudioDevice) -> SignalStage {
        let id = "trunk.inputGain"
        guard let volume = device.inputVolume else {
            return SignalStage(
                id: id, kind: .inputGain, title: "Input gain", detail: "Not reported", effect: .unknown,
                provenance: .unknown,
                explanation: "The HAL reports no overall input gain, so the level is set on the device, if anywhere.")
        }
        let percent = Int((volume * 100).rounded())
        return SignalStage(
            id: id, kind: .inputGain, title: "Input gain", detail: "\(percent)%", effect: .changesSamples,
            provenance: .hal,
            explanation: "The HAL reports input gain at \(percent)%. It sets the recording level before apps get the audio.")
    }
}
