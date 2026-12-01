import Foundation

/// One app's tap as the planner wants it: which processes, played where, at what gain.
public struct TapPlan: Sendable, Hashable {
    /// The `AppGroup.ruleKey` the rule is stored under.
    public var key: String
    public var name: String
    /// HAL process object IDs mixed into the tap, sorted, so plans from successive snapshots
    /// compare equal when nothing about the app changed.
    public var processObjectIDs: [UInt32]
    public var destination: DeviceID
    /// Stored for the aggregate's main sub-device, which the HAL names by UID.
    public var destinationUID: String
    public var destinationName: String
    /// The device the app itself plays to, or the default output while it is idle, since that
    /// is where it will start.
    public var appDevice: DeviceID?
    /// The rule's gain. What the session plays at is `playedGain`.
    public var gain: Float
    /// The rule names a device that isn't connected, so the app stays on its own device.
    public var requestedDeviceMissing: Bool
    /// Whether the tap mutes the app at its own device (and Patchbay plays it instead), or only
    /// listens. A tap mutes even when macOS won't let Patchbay hear it (it then hands over only
    /// zeros), so a rule that has to play the app's audio waits until a tap has heard something.
    /// A mute rule doesn't, since silence is what it asks for either way.
    public var mutesApp: Bool

    /// A listening tap plays nothing: the app is still heard on its own device.
    public var playedGain: Float { mutesApp ? gain : 0 }

    /// The tap runs on the clock of the device the app plays to. When the destination is another
    /// device, the aggregate has to resample the tap to follow the destination's clock.
    public var followsClock: Bool { appDevice != destination }

    /// What a running session is built from. A change here means a rebuild; a gain change
    /// alone is applied to the running session.
    /// Muting is part of it: a tap's mute behaviour is set when it's made, so switching from
    /// listening to muting is a rebuild, which crossfades like any other.
    public struct Identity: Sendable, Hashable {
        public var processObjectIDs: [UInt32]
        public var destinationUID: String
        public var followsClock: Bool
        public var mutesApp: Bool
    }

    public var identity: Identity {
        Identity(processObjectIDs: processObjectIDs, destinationUID: destinationUID, followsClock: followsClock,
                 mutesApp: mutesApp)
    }
}

/// Why an app with a rule gets no tap. Each has a one-line explanation for the UI.
public enum TapSkipReason: Sendable, Hashable {
    /// Patchbay's own output. Tapping it would feed it back into itself.
    case ownProcess
    /// The app asked for exclusive use of a device. Patchbay stays out of its path.
    case holdsDeviceExclusively(deviceName: String)
    /// The destination is held exclusively by another process, so nothing else can play there.
    case destinationHeld(deviceName: String, ownerPID: Int32)
    /// No device to play the app on: no rule device, no device of its own, no default output.
    case noOutputDevice
}

public struct TapPlanResult: Sendable, Hashable {
    public var taps: [String: TapPlan]
    public var skipped: [String: TapSkipReason]

    public init(taps: [String: TapPlan] = [:], skipped: [String: TapSkipReason] = [:]) {
        self.taps = taps
        self.skipped = skipped
    }
}

/// Decides which apps need a process tap, from the snapshot and the rules. Pure, so the controller
/// can re-plan on every snapshot and act only on what changed.
public enum TapPlanner {
    /// Every aggregate device Patchbay creates for a tap has a UID with this prefix. The process
    /// that creates a private aggregate still sees it in the device list, so each session start
    /// comes back in the next snapshot; the planner and the UI skip these devices.
    public static let aggregateUIDPrefix = "local.patchbay.tap."

    /// `captureConfirmed`: a tap has delivered a non-zero sample since Patchbay started, so
    /// System Audio Recording is on. Until then, only mute rules mute their app.
    public static func plan(snapshot: RoutingSnapshot, rules: [String: AppRule], groups: [AppGroup],
                            captureConfirmed: Bool) -> TapPlanResult {
        var result = TapPlanResult()
        // Two copies of an app at different paths are two groups with one rule key.
        var byKey: [String: [AppGroup]] = [:]
        for group in groups {
            if let key = group.ruleKey { byKey[key, default: []].append(group) }
        }
        for (key, rule) in rules where !rule.isNeutral {
            guard let members = byKey[key] else { continue }
            let processes = members.flatMap(\.processes).filter { $0.pid != snapshot.ownPID }
            guard !processes.isEmpty else {
                result.skipped[key] = .ownProcess
                continue
            }
            let pids = Set(processes.map(\.pid))
            if let held = snapshot.devices.first(where: { $0.hogPID.map(pids.contains) ?? false }) {
                result.skipped[key] = .holdsDeviceExclusively(deviceName: held.name)
                continue
            }

            let appDevice = appDevice(of: processes, in: snapshot)
            let requested = rule.outputDeviceUID.flatMap { uid in
                snapshot.devices.first { $0.uid == uid && isUsableOutput($0) }
            }
            guard let destination = requested ?? snapshot.device(appDevice) else {
                result.skipped[key] = .noOutputDevice
                continue
            }
            if let owner = destination.hogPID, owner != snapshot.ownPID {
                result.skipped[key] = .destinationHeld(deviceName: destination.name, ownerPID: owner)
                continue
            }

            result.taps[key] = TapPlan(
                key: key,
                name: members[0].name,
                processObjectIDs: Array(Set(processes.map(\.objectID))).sorted(),
                destination: destination.id,
                destinationUID: destination.uid,
                destinationName: destination.name,
                appDevice: appDevice,
                gain: rule.effectiveGain,
                requestedDeviceMissing: rule.outputDeviceUID != nil && requested == nil,
                mutesApp: mutesApp(gain: rule.effectiveGain, captureConfirmed: captureConfirmed))
        }
        return result
    }

    /// Muting an app whose audio Patchbay can't hear would silence it, which only a mute rule
    /// wants. Seen on a real Mac: with System Audio Recording off, a volume rule at 0.25 left
    /// Chrome silent, and every call returned noErr.
    public static func mutesApp(gain: Float, captureConfirmed: Bool) -> Bool {
        gain <= 0 || captureConfirmed
    }

    /// Where an app plays: the devices of its processes that are running output, else of any of
    /// its processes, else the default output. The default output wins a tie, since that's the
    /// device a person expects; otherwise the lowest ID, so the answer is stable.
    public static func appDevice(of processes: [AudioProcess], in snapshot: RoutingSnapshot) -> DeviceID? {
        let playing = processes.filter(\.isRunningOutput).flatMap(\.outputDevices)
        let candidates = playing.isEmpty ? processes.flatMap(\.outputDevices) : playing
        let usable = Set(candidates.filter { id in snapshot.device(id).map(isUsableOutput) ?? false })
        if let preferred = snapshot.defaultOutput, usable.contains(preferred) { return preferred }
        if let first = usable.min() { return first }
        return snapshot.device(snapshot.defaultOutput).flatMap { isUsableOutput($0) ? $0.id : nil }
    }

    /// The device of this app's group that's held exclusively by one of its processes, if any.
    public static func exclusiveDevice(of group: AppGroup, in snapshot: RoutingSnapshot) -> AudioDevice? {
        let pids = group.pids
        return snapshot.devices.first { $0.hogPID.map(pids.contains) ?? false }
    }

    static func isUsableOutput(_ device: AudioDevice) -> Bool {
        device.hasOutput && !device.isTapAggregate
    }
}

extension AudioDevice {
    /// An aggregate Patchbay made for one of its own taps.
    public var isTapAggregate: Bool { uid.hasPrefix(TapPlanner.aggregateUIDPrefix) }

    /// Whether the device belongs in a snapshot. A device destroyed while it's being read answers
    /// nothing, not even its UID, so one of Patchbay's own tap aggregates would get past the
    /// prefix check: history once showed "Device 142" connecting and disconnecting that way.
    public var isListable: Bool { !uid.isEmpty && !isTapAggregate }
}
