import Foundation

/// How sure the attribution of an event is.
public enum Confidence: String, Sendable, Hashable, Comparable, Codable {
    /// The HAL names the process, or this app made the change itself.
    case certain
    /// Follows from a rule of the HAL, such as only an exclusive owner can change the format.
    case high
    /// Matched by timing with another change.
    case likely
    /// The HAL reports the change but not who made it.
    case unknown

    private var order: Int { [.certain, .high, .likely, .unknown].firstIndex(of: self)! }
    public static func < (a: Confidence, b: Confidence) -> Bool { a.order < b.order }
}

public struct RoutingEvent: Sendable, Hashable, Identifiable, Codable {
    public enum Kind: String, Sendable, Hashable, CaseIterable, Codable {
        case devices, defaults, exclusive, rates, activity, connections, watcher, profiles
    }

    public var id = UUID()
    public var time: Date
    public var kind: Kind
    public var summary: String
    /// Who made the change, when known or inferred.
    public var cause: String?
    public var confidence: Confidence
    /// Why the cause is what it is, in a sentence.
    public var reason: String

    public init(time: Date, kind: Kind, summary: String, cause: String?, confidence: Confidence, reason: String) {
        self.time = time
        self.kind = kind
        self.summary = summary
        self.cause = cause
        self.confidence = confidence
        self.reason = reason
    }

    public static func started(at time: Date, appName: String) -> RoutingEvent {
        RoutingEvent(time: time, kind: .watcher, summary: "\(appName) started watching",
                     cause: appName, confidence: .certain,
                     reason: "History begins here. macOS keeps no log of audio changes of its own.")
    }
}

/// A change this app asked for, so the event it causes can be credited to it.
public struct OwnChange: Sendable, Hashable {
    public enum What: Sendable, Hashable {
        case defaultDevice(DefaultRole, DeviceID)
        case rate(DeviceID, Double)
        /// Output volume on the main element, 0...1.
        case volume(DeviceID, Float)
        /// Output mute on the main element.
        case mute(DeviceID, Bool)
    }

    public var what: What
    public var at: Date
    public init(_ what: What, at: Date) { self.what = what; self.at = at }

    /// Whether the snapshot shows the change in effect. The HAL can report success for a change
    /// it then ignores: on a real Mac, making an exclusively held device the default output
    /// returned noErr and left the default at none. Callers check this shortly afterwards.
    public func isApplied(in snapshot: RoutingSnapshot) -> Bool {
        switch what {
        case .defaultDevice(let role, let device): snapshot.defaultDevice(role) == device
        case .rate(let device, let rate): snapshot.device(device)?.nominalRate == rate
        // Devices quantise volume to their own steps, so close is applied.
        case .volume(let device, let volume): snapshot.device(device)?.outputVolume.map { abs($0 - volume) < 0.02 } ?? false
        case .mute(let device, let muted): snapshot.device(device)?.outputMuted == muted
        }
    }

    /// Why a change didn't take effect, from what the snapshot shows.
    public func whyNotApplied(in snapshot: RoutingSnapshot) -> String {
        switch what {
        case .defaultDevice(let role, let id):
            guard let device = snapshot.device(id) else { return "The device is no longer connected." }
            if let owner = device.hogPID, owner != snapshot.ownPID {
                let name = AppGrouping.name(ofPID: owner, in: snapshot) ?? "pid \(owner)"
                return "macOS accepted the change but didn't make \(device.name) the \(role.label): "
                    + "\(name) has exclusive use of it."
            }
            return "macOS accepted the change but didn't make \(device.name) the \(role.label)."
        case .rate(let id, let rate):
            guard let device = snapshot.device(id) else { return "The device is no longer connected." }
            return "\(device.name) accepted \(formatRate(rate)) but is still at \(formatRate(device.nominalRate))."
        case .volume(let id, let volume):
            guard let device = snapshot.device(id) else { return "The device is no longer connected." }
            guard let now = device.outputVolume else { return "\(device.name) has no volume control other apps can set." }
            return "\(device.name) accepted \(Int((volume * 100).rounded()))% volume but is at \(Int((now * 100).rounded()))%."
        case .mute(let id, let muted):
            guard let device = snapshot.device(id) else { return "The device is no longer connected." }
            return "\(device.name) accepted the change but is still \(muted ? "not muted" : "muted")."
        }
    }
}

public enum EventDeriver {
    /// How long after asking for a change the matching event is still credited to this app.
    public static let ownChangeWindow: TimeInterval = 3

    /// The events between two snapshots, oldest first.
    public static func diff(from old: RoutingSnapshot, to new: RoutingSnapshot,
                            ownChanges: [OwnChange], appName: String = "Patchbay") -> [RoutingEvent] {
        let time = new.takenAt
        var events: [RoutingEvent] = []

        func owned(_ what: OwnChange.What) -> Bool {
            ownChanges.contains { $0.what == what && time.timeIntervalSince($0.at) <= ownChangeWindow }
        }
        func name(_ pid: Int32) -> String {
            AppGrouping.name(ofPID: pid, in: new) ?? AppGrouping.name(ofPID: pid, in: old) ?? "pid \(pid)"
        }
        func deviceName(_ id: DeviceID?) -> String {
            guard let id else { return "none" }
            return new.device(id)?.name ?? old.device(id)?.name ?? "device \(id)"
        }

        // Devices arriving and leaving.
        let oldIDs = Set(old.devices.map(\.id)), newIDs = Set(new.devices.map(\.id))
        let removed = oldIDs.subtracting(newIDs)
        for id in removed.sorted() {
            events.append(RoutingEvent(time: time, kind: .devices, summary: "\(deviceName(id)) disconnected",
                                       cause: nil, confidence: .certain, reason: "The device left the device list."))
        }
        for id in newIDs.subtracting(oldIDs).sorted() {
            events.append(RoutingEvent(time: time, kind: .devices, summary: "\(deviceName(id)) connected",
                                       cause: nil, confidence: .certain, reason: "The device joined the device list."))
        }

        // Exclusive use taken or released in this same step, used to explain default changes.
        var taken: [DeviceID: Int32] = [:], released: [DeviceID: Int32] = [:]
        for device in new.devices {
            guard let before = old.device(device.id) else { continue }
            if before.hogPID == nil, let p = device.hogPID { taken[device.id] = p }
            if let p = before.hogPID, device.hogPID == nil { released[device.id] = p }
        }

        // Default devices.
        for role in DefaultRole.allCases {
            let before = old.defaultDevice(role), after = new.defaultDevice(role)
            guard before != after else { continue }
            let summary = "\(role.label.prefix(1).uppercased() + role.label.dropFirst()): "
                + "\(deviceName(before)) → \(deviceName(after))"
            if let after, owned(.defaultDevice(role, after)) {
                events.append(RoutingEvent(time: time, kind: .defaults, summary: summary, cause: appName,
                                           confidence: .certain, reason: "\(appName) made this change."))
            } else if after == nil, let before, let p = taken[before] {
                events.append(RoutingEvent(time: time, kind: .defaults, summary: summary, cause: name(p),
                                           confidence: .likely,
                                           reason: "It happened as \(name(p)) took exclusive use of \(deviceName(before)). "
                                               + "The HAL doesn't document that exclusive use removes a default, "
                                               + "so this is matched by timing."))
            } else if before == nil, let after, let p = released[after] {
                events.append(RoutingEvent(time: time, kind: .defaults, summary: summary, cause: "macOS",
                                           confidence: .likely,
                                           reason: "It happened as \(name(p)) released \(deviceName(after)), so macOS "
                                               + "most likely restored it. Matched by timing."))
            } else if let before, removed.contains(before) {
                events.append(RoutingEvent(time: time, kind: .defaults, summary: summary, cause: "macOS",
                                           confidence: .likely,
                                           reason: "The previous device disconnected in the same moment, so macOS "
                                               + "most likely picked a replacement. The HAL doesn't say who changed it."))
            } else {
                events.append(RoutingEvent(time: time, kind: .defaults, summary: summary, cause: nil,
                                           confidence: .unknown,
                                           reason: "The HAL reports the change but not who made it. Often it's "
                                               + "a person using Sound settings or Control Center."))
            }
        }

        // Per-device changes: exclusive ownership and the nominal rate.
        for device in new.devices {
            guard let before = old.device(device.id) else { continue }

            if before.hogPID != device.hogPID {
                switch (before.hogPID, device.hogPID) {
                case (nil, let p?):
                    events.append(RoutingEvent(time: time, kind: .exclusive,
                                               summary: "\(name(p)) took exclusive use of \(device.name)",
                                               cause: name(p), confidence: .certain,
                                               reason: "The exclusive owner property names the process directly."))
                case (let p?, nil):
                    // The owner's process leaving the system in the same step means it quit; a
                    // process's exclusive hold always ends with it.
                    let quit = old.process(pid: p) != nil && new.process(pid: p) == nil
                    events.append(RoutingEvent(time: time, kind: .exclusive,
                                               summary: quit
                                                   ? "\(name(p)) quit, which released \(device.name)"
                                                   : "\(name(p)) released \(device.name)",
                                               cause: name(p), confidence: .certain,
                                               reason: quit
                                                   ? "\(name(p))'s process left the audio system in the same moment, "
                                                       + "and an exclusive hold ends when its owner quits."
                                                   : "The exclusive owner went back to none while \(name(p)) kept "
                                                       + "running, so it let go itself. Only the owner can."))
                case (let p?, let q?):
                    events.append(RoutingEvent(time: time, kind: .exclusive,
                                               summary: "Exclusive use of \(device.name) moved from \(name(p)) to \(name(q))",
                                               cause: name(q), confidence: .certain,
                                               reason: "The exclusive owner property names both processes."))
                case (nil, nil):
                    break
                }
            }

            if before.nominalRate != device.nominalRate {
                let summary = "\(device.name) rate \(formatRate(before.nominalRate)) → \(formatRate(device.nominalRate))"
                let owner = device.hogPID ?? before.hogPID
                if owned(.rate(device.id, device.nominalRate)) {
                    events.append(RoutingEvent(time: time, kind: .rates, summary: summary, cause: appName,
                                               confidence: .certain, reason: "\(appName) made this change."))
                } else if let owner, owner != new.ownPID {
                    events.append(RoutingEvent(time: time, kind: .rates, summary: summary, cause: name(owner),
                                               confidence: .high,
                                               reason: "\(name(owner)) had exclusive use, and while a device is held "
                                                   + "exclusively only its owner can change the format."))
                } else {
                    events.append(RoutingEvent(time: time, kind: .rates, summary: summary, cause: nil,
                                               confidence: .unknown,
                                               reason: "Any app can set the rate of a shared device, and the HAL "
                                                   + "doesn't say which one did."))
                }
            }
        }

        // Process activity. Keyed by HAL object ID, which stays fixed for the life of a process.
        let oldProcs = Dictionary(old.processes.map { ($0.objectID, $0) }, uniquingKeysWith: { a, _ in a })
        let newProcs = Dictionary(new.processes.map { ($0.objectID, $0) }, uniquingKeysWith: { a, _ in a })
        for p in new.processes {
            let who = name(p.pid)
            // Patchbay plays and records for its own taps and recordings; those are plumbing, and
            // recordings record their own events.
            let own = p.pid == new.ownPID
            guard let before = oldProcs[p.objectID] else {
                events.append(RoutingEvent(time: time, kind: .connections, summary: "\(who) connected to audio",
                                           cause: who, confidence: .certain,
                                           reason: "A new process object appeared in the system's list."))
                if p.isRunningOutput, !own { events.append(activity(who, p, output: true, started: true, new, time)) }
                if p.isRunningInput, !own { events.append(activity(who, p, output: false, started: true, new, time)) }
                continue
            }
            if own { continue }
            if before.isRunningOutput != p.isRunningOutput {
                events.append(activity(who, p, output: true, started: p.isRunningOutput, new, time))
            }
            if before.isRunningInput != p.isRunningInput {
                events.append(activity(who, p, output: false, started: p.isRunningInput, new, time))
            }
        }
        for p in old.processes where newProcs[p.objectID] == nil {
            let who = name(p.pid)
            events.append(RoutingEvent(time: time, kind: .connections, summary: "\(who) disconnected from audio",
                                       cause: who, confidence: .certain,
                                       reason: "Its process object left the system's list, usually because it quit."))
        }

        return events
    }

    private static func activity(_ who: String, _ p: AudioProcess, output: Bool, started: Bool,
                                 _ snapshot: RoutingSnapshot, _ time: Date) -> RoutingEvent {
        let devices = (output ? p.outputDevices : p.inputDevices).compactMap { snapshot.device($0)?.name }
        let verb = output ? (started ? "started playing" : "stopped playing") : (started ? "started recording" : "stopped recording")
        var summary = "\(who) \(verb)"
        if started {
            summary += devices.isEmpty ? (output ? "" : " from a device that isn't listed")
                : (output ? " on " : " from ") + devices.joined(separator: ", ")
        }
        return RoutingEvent(time: time, kind: .activity, summary: summary, cause: who, confidence: .certain,
                            reason: "The process reports whether its \(output ? "output" : "input") is running.")
    }
}
