import Foundation

// Aggregate devices: several devices presented to apps as one. The HAL describes an aggregate with
// a composition (its sub-devices, which one keeps time, whether they are stacked); everything
// here is derived from that description plus facts read from each sub-device, so it can be tested
// without hardware. RoutingKitHAL/HALAggregates.swift reads and changes the real thing.

/// How an aggregate lays out its sub-devices' channels.
public enum AggregateMode: String, Sendable, Hashable, CaseIterable {
    /// Every sub-device gets the same channels, like Audio MIDI Setup's multi-output device.
    case mirror
    /// The channels are placed end to end: with a 2-channel and an 8-channel device, channel 3 is
    /// the second device's first channel.
    case combine

    /// The HAL's `kAudioAggregateDeviceIsStackedKey` ("stacked"). This is the one place the
    /// mapping lives, and it is unverified. Patchbay takes stacked to mean mirror, but the header
    /// (AudioHardware.h) says a value of 0 means "the output streams are all fed the same data",
    /// which reads the other way. A Mac with one output can't tell the two apart (one sub-device
    /// has the same channels either way), so the supervised two-output check settles it: combine
    /// sums the sub-devices' channels, mirror doesn't.
    public init(isStacked: Bool) { self = isStacked ? .mirror : .combine }
    public var isStacked: Bool { self == .mirror }

    public var label: String {
        switch self {
        case .mirror: "Mirror"
        case .combine: "Combine"
        }
    }

    public var explanation: String {
        switch self {
        case .mirror: "Every device plays the same channels."
        case .combine: "Each device gets its own channels, one after another."
        }
    }
}

/// A clock that isn't one of the sub-devices: an AudioClockDevice from the HAL's clock device list
/// (word clock and similar). Most Macs have none.
public struct AggregateClockDevice: Sendable, Hashable {
    public var uid: String
    public var name: String
    public var clockDomain: UInt32

    public init(uid: String, name: String, clockDomain: UInt32) {
        self.uid = uid
        self.name = name
        self.clockDomain = clockDomain
    }
}

public struct AggregateSubDevice: Sendable, Hashable, Identifiable {
    /// Drift compensation quality, the trade-off between resampling quality and CPU. The presets
    /// are the header's kAudioAggregateDriftCompensation*Quality values (0, 0x20, 0x40, 0x60,
    /// 0x7F). The property's own doc says the range is 0 to 128, but the top preset is 0x7F.
    public struct DriftQuality: Sendable, Hashable, Comparable {
        public var raw: UInt32
        public init(raw: UInt32) { self.raw = raw }

        public static let minimum = DriftQuality(raw: 0)
        public static let low = DriftQuality(raw: 0x20)
        public static let medium = DriftQuality(raw: 0x40)
        public static let high = DriftQuality(raw: 0x60)
        public static let maximum = DriftQuality(raw: 0x7F)
        public static let presets: [DriftQuality] = [.minimum, .low, .medium, .high, .maximum]

        public static func < (a: DriftQuality, b: DriftQuality) -> Bool { a.raw < b.raw }

        /// The preset closest to this value, for a picker that offers only presets.
        public var nearestPreset: DriftQuality {
            Self.presets.min { abs(Int($0.raw) - Int(raw)) < abs(Int($1.raw) - Int(raw)) }!
        }

        public var label: String {
            switch raw {
            case 0: "Minimum"
            case 0x20: "Low"
            case 0x40: "Medium"
            case 0x60: "High"
            case 0x7F: "Maximum"
            default: "Custom (\(raw))"
            }
        }
    }

    public var uid: String
    public var name: String
    public var outputChannels: Int
    public var inputChannels: Int
    /// Frames at `sampleRate`, as the HAL counts them for aligning the device: device latency plus
    /// the first stream's latency plus the safety offset, in that direction.
    public var outputLatency: Int
    public var inputLatency: Int
    /// Frames the aggregate adds on top, set per sub-device (kAudioSubDevicePropertyExtraLatency).
    public var extraOutputLatency: Double
    public var extraInputLatency: Double
    public var driftCompensation: Bool
    public var driftQuality: DriftQuality
    /// Devices with the same nonzero clock domain are synchronized in hardware. Zero means
    /// unspecified, which the HAL says to treat as a domain of its own, even next to another zero.
    public var clockDomain: UInt32
    public var sampleRate: Double
    /// False when the device is in the aggregate's list but not connected. It then contributes no
    /// channels until it comes back.
    public var isPresent: Bool

    public var id: String { uid }

    public init(uid: String, name: String, outputChannels: Int = 0, inputChannels: Int = 0,
                outputLatency: Int = 0, inputLatency: Int = 0, extraOutputLatency: Double = 0,
                extraInputLatency: Double = 0, driftCompensation: Bool = false,
                driftQuality: DriftQuality = .maximum, clockDomain: UInt32 = 0, sampleRate: Double = 48_000,
                isPresent: Bool = true) {
        self.uid = uid
        self.name = name
        self.outputChannels = outputChannels
        self.inputChannels = inputChannels
        self.outputLatency = outputLatency
        self.inputLatency = inputLatency
        self.extraOutputLatency = extraOutputLatency
        self.extraInputLatency = extraInputLatency
        self.driftCompensation = driftCompensation
        self.driftQuality = driftQuality
        self.clockDomain = clockDomain
        self.sampleRate = sampleRate
        self.isPresent = isPresent
    }

    public func channels(_ direction: AggregateComposition.Direction) -> Int {
        direction == .output ? outputChannels : inputChannels
    }

    /// Latency including the aggregate's extra latency, in seconds.
    public func totalLatency(_ direction: AggregateComposition.Direction, fallbackRate: Double) -> Double {
        let rate = sampleRate > 0 ? sampleRate : fallbackRate
        guard rate > 0 else { return 0 }
        let frames = direction == .output
            ? Double(outputLatency) + extraOutputLatency
            : Double(inputLatency) + extraInputLatency
        return frames / rate
    }
}

/// What keeps time for an aggregate, and the rule for which sub-devices need drift correction.
public enum AggregateClocking {
    /// A sub-device needs drift correction unless it is the clock, or it shares the clock's
    /// nonzero clock domain (then the hardware keeps them in step). A zero domain never matches,
    /// per kAudioDevicePropertyClockDomain in AudioHardwareBase.h.
    public static func needsDriftCorrection(subDeviceUID: String, clockDomain: UInt32,
                                            clockUID: String?, clockDomainOfClock: UInt32) -> Bool {
        if subDeviceUID == clockUID { return false }
        if clockDomainOfClock != 0, clockDomain == clockDomainOfClock { return false }
        return true
    }
}

/// An aggregate as the HAL describes it, plus what follows from it.
public struct AggregateComposition: Sendable, Hashable, Identifiable {
    public enum Direction: String, Sendable, Hashable, CaseIterable {
        case output, input
    }

    /// Where a sub-device stands with respect to the clock.
    public enum Role: Sendable, Hashable {
        /// Keeps time for the aggregate.
        case clock
        /// In the clock's clock domain, so the hardware keeps it in step.
        case synced
        /// Resampled to follow the clock.
        case driftCorrected
        /// Needs drift correction and doesn't have it: it slowly drifts from the clock, which
        /// ends in clicks or dropouts.
        case uncorrected

        public var label: String {
            switch self {
            case .clock: "Clock"
            case .synced: "Same clock"
            case .driftCorrected: "Drift-corrected"
            case .uncorrected: "Not corrected"
            }
        }
    }

    public struct ChannelPair: Sendable, Hashable {
        public var left: Int
        public var right: Int
        public init(left: Int, right: Int) { self.left = left; self.right = right }
        public static let first = ChannelPair(left: 1, right: 2)
    }

    /// One channel of the aggregate and where it goes.
    public struct Channel: Sendable, Hashable, Identifiable {
        public struct Target: Sendable, Hashable {
            public var subDeviceUID: String
            public var subDeviceName: String
            /// 1-based, on the sub-device.
            public var channel: Int
        }

        public enum Side: Sendable, Hashable { case left, right }

        /// 1-based, on the aggregate.
        public var number: Int
        public var targets: [Target]
        /// Set when this channel is half of the aggregate's default stereo pair.
        public var stereoSide: Side?
        public var id: Int { number }
    }

    public var deviceID: DeviceID
    public var uid: String
    public var name: String
    public var isPrivate: Bool
    public var mode: AggregateMode
    /// In the order of the full sub-device list, which is the order of the aggregate's streams.
    public var subDevices: [AggregateSubDevice]
    /// The sub-device that is the time base (kAudioAggregateDevicePropertyMainSubDevice).
    public var mainSubDeviceUID: String?
    /// A separate clock device (kAudioAggregateDevicePropertyClockDevice). When set it controls
    /// the time base instead of the main sub-device.
    public var clockDevice: AggregateClockDevice?
    /// The aggregate's own channel counts as the HAL reports them.
    public var outputChannels: Int
    public var inputChannels: Int
    /// kAudioDevicePropertyPreferredChannelsForStereo on the aggregate; nil when not reported.
    public var outputStereoPair: ChannelPair?
    public var inputStereoPair: ChannelPair?
    public var sampleRate: Double
    /// Process taps in it (kAudioAggregateDeviceTapListKey). An aggregate with taps is plumbing
    /// for capturing app audio, made and changed by whoever owns the taps, not a device to edit.
    public var tapCount: Int

    public var id: DeviceID { deviceID }

    public init(deviceID: DeviceID, uid: String, name: String, isPrivate: Bool = false, mode: AggregateMode,
                subDevices: [AggregateSubDevice], mainSubDeviceUID: String?, clockDevice: AggregateClockDevice? = nil,
                outputChannels: Int? = nil, inputChannels: Int? = nil, outputStereoPair: ChannelPair? = nil,
                inputStereoPair: ChannelPair? = nil, sampleRate: Double = 48_000, tapCount: Int = 0) {
        self.deviceID = deviceID
        self.uid = uid
        self.name = name
        self.isPrivate = isPrivate
        self.mode = mode
        self.subDevices = subDevices
        self.mainSubDeviceUID = mainSubDeviceUID
        self.clockDevice = clockDevice
        self.outputStereoPair = outputStereoPair
        self.inputStereoPair = inputStereoPair
        self.sampleRate = sampleRate
        self.tapCount = tapCount
        self.outputChannels = 0
        self.inputChannels = 0
        self.outputChannels = outputChannels ?? expectedChannels(.output)
        self.inputChannels = inputChannels ?? expectedChannels(.input)
    }

    public func subDevice(_ uid: String?) -> AggregateSubDevice? {
        guard let uid else { return nil }
        return subDevices.first { $0.uid == uid }
    }

    public func channels(_ direction: Direction) -> Int { direction == .output ? outputChannels : inputChannels }

    // MARK: Clock and drift

    /// The UID of whatever keeps time: the clock device when there is one, else the main
    /// sub-device. The header: "If the aggregate device includes both a main audio device and a
    /// clock device, the clock device will control the time base."
    public var clockUID: String? { clockDevice?.uid ?? mainSubDeviceUID }

    public var clockName: String? { clockDevice?.name ?? subDevice(mainSubDeviceUID)?.name }

    public var clockDomain: UInt32 { clockDevice?.clockDomain ?? subDevice(mainSubDeviceUID)?.clockDomain ?? 0 }

    public func needsDriftCorrection(_ sub: AggregateSubDevice) -> Bool {
        AggregateClocking.needsDriftCorrection(subDeviceUID: sub.uid, clockDomain: sub.clockDomain,
                                               clockUID: clockUID, clockDomainOfClock: clockDomain)
    }

    /// The sub-devices that should be drift-corrected: every one that isn't the clock and isn't in
    /// the clock's nonzero clock domain.
    public var driftCorrectionNeeded: [AggregateSubDevice] { subDevices.filter(needsDriftCorrection) }

    public func role(of sub: AggregateSubDevice) -> Role {
        if sub.uid == clockUID { return .clock }
        if !needsDriftCorrection(sub) { return .synced }
        return sub.driftCompensation ? .driftCorrected : .uncorrected
    }

    /// Sub-devices that need drift correction and don't have it.
    public var uncorrected: [AggregateSubDevice] { subDevices.filter { role(of: $0) == .uncorrected } }

    // MARK: Latency

    /// The delay each sub-device needs, in frames at the aggregate's rate, so all of them line up
    /// with the slowest. Compared in time, since each device counts frames at its own rate. Only
    /// sub-devices that are present and have channels in that direction take part. This is
    /// Patchbay's estimate: the HAL applies its own alignment and doesn't publish it.
    public func latencyPads(_ direction: Direction) -> [String: Int] {
        let members = subDevices.filter { $0.isPresent && $0.channels(direction) > 0 }
        let totals = members.map { ($0.uid, $0.totalLatency(direction, fallbackRate: sampleRate)) }
        guard let slowest = totals.map(\.1).max() else { return [:] }
        var pads: [String: Int] = [:]
        for (uid, total) in totals { pads[uid] = Int(((slowest - total) * sampleRate).rounded()) }
        return pads
    }

    /// The aggregate's latency in that direction: the slowest sub-device's, in frames at the
    /// aggregate's rate.
    public func alignedLatency(_ direction: Direction) -> Int {
        let members = subDevices.filter { $0.isPresent && $0.channels(direction) > 0 }
        let slowest = members.map { $0.totalLatency(direction, fallbackRate: sampleRate) }.max() ?? 0
        return Int((slowest * sampleRate).rounded())
    }

    // MARK: Channels

    /// The channel count the composition implies: the sum in combine mode, the widest present
    /// sub-device in mirror mode.
    public func expectedChannels(_ direction: Direction) -> Int {
        let counts = subDevices.filter(\.isPresent).map { $0.channels(direction) }
        switch mode {
        case .combine: return counts.reduce(0, +)
        case .mirror: return counts.max() ?? 0
        }
    }

    /// False when the HAL reports a different channel count than the composition implies, so a
    /// derived channel map would be wrong and shouldn't be shown as fact.
    public func channelMapMatchesDevice(_ direction: Direction) -> Bool {
        expectedChannels(direction) == channels(direction)
    }

    /// The pair most apps play to (or record from). Apps that don't choose channels use only these
    /// two: everything else on the aggregate is silent for them.
    public func stereoPair(_ direction: Direction) -> ChannelPair? {
        let reported = direction == .output ? outputStereoPair : inputStereoPair
        if let reported { return reported }
        return channels(direction) >= 2 ? .first : nil
    }

    /// Aggregate channel n and the sub-device channel(s) it reaches. Combine places present
    /// sub-devices end to end in list order; mirror sends channel n to channel n of each sub-device
    /// that has one.
    public func channelMap(_ direction: Direction) -> [Channel] {
        let present = subDevices.filter { $0.isPresent && $0.channels(direction) > 0 }
        var channels: [Channel] = []
        switch mode {
        case .combine:
            for sub in present {
                for c in 1...sub.channels(direction) {
                    channels.append(Channel(number: channels.count + 1,
                                            targets: [.init(subDeviceUID: sub.uid, subDeviceName: sub.name, channel: c)]))
                }
            }
        case .mirror:
            let width = present.map { $0.channels(direction) }.max() ?? 0
            for n in stride(from: 1, through: width, by: 1) {
                let targets = present.filter { $0.channels(direction) >= n }
                    .map { Channel.Target(subDeviceUID: $0.uid, subDeviceName: $0.name, channel: n) }
                channels.append(Channel(number: n, targets: targets))
            }
        }
        if let pair = stereoPair(direction) {
            for i in channels.indices {
                if channels[i].number == pair.left { channels[i].stereoSide = .left }
                if channels[i].number == pair.right { channels[i].stereoSide = .right }
            }
        }
        return channels
    }

    /// The aggregate channels a sub-device receives, for the signal path. Nil when it has no
    /// channels in that direction or isn't present.
    public func channelRange(of sub: AggregateSubDevice, _ direction: Direction) -> ClosedRange<Int>? {
        let numbers = channelMap(direction).filter { $0.targets.contains { $0.subDeviceUID == sub.uid } }.map(\.number)
        guard let first = numbers.min(), let last = numbers.max() else { return nil }
        return first...last
    }

    /// The sub-devices that the default stereo pair reaches. In combine mode that is usually just
    /// the first device: the rest get sound only from apps that address their channels directly.
    public func stereoPairTargets(_ direction: Direction) -> [String] {
        var uids: [String] = []
        for channel in channelMap(direction) where channel.stereoSide != nil {
            for t in channel.targets where !uids.contains(t.subDeviceUID) { uids.append(t.subDeviceUID) }
        }
        return uids
    }

    /// The sub-devices with channels in that direction that the default pair doesn't reach.
    public func outsideStereoPair(_ direction: Direction) -> [AggregateSubDevice] {
        let reached = Set(stereoPairTargets(direction))
        return subDevices.filter { $0.isPresent && $0.channels(direction) > 0 && !reached.contains($0.uid) }
    }
}

extension AggregateComposition {
    public struct DriftSetting: Sendable, Hashable {
        public var on: Bool
        public var quality: AggregateSubDevice.DriftQuality
        public init(on: Bool, quality: AggregateSubDevice.DriftQuality) { self.on = on; self.quality = quality }
    }

    /// The clock after the sub-device list becomes `uids`: the clock device if there is one, the
    /// main sub-device if it stays, else the first in the new list.
    public func clockUID(afterSettingSubDevices uids: [String]) -> String? {
        if let clockDevice { return clockDevice.uid }
        if let main = mainSubDeviceUID, uids.contains(main) { return main }
        return uids.first
    }

    /// Drift correction for each sub-device once the list becomes `uids`. Setting the full
    /// sub-device list resets every sub-device to drift off and maximum quality (seen on macOS
    /// 27.2 by the self-test, even when the list is unchanged), so these are applied straight
    /// after: devices that stay keep what they had, devices that join get correction when they
    /// need it.
    public func driftSettings(afterSettingSubDevices uids: [String], clockDomains: [String: UInt32]) -> [String: DriftSetting] {
        let clock = clockUID(afterSettingSubDevices: uids)
        let clockDomainOfClock = clockDevice?.clockDomain ?? clock.flatMap { clockDomains[$0] ?? subDevice($0)?.clockDomain } ?? 0
        var settings: [String: DriftSetting] = [:]
        for uid in uids {
            if let existing = subDevice(uid) {
                settings[uid] = DriftSetting(on: existing.driftCompensation, quality: existing.driftQuality)
            } else {
                let needs = AggregateClocking.needsDriftCorrection(subDeviceUID: uid, clockDomain: clockDomains[uid] ?? 0,
                                                                   clockUID: clock, clockDomainOfClock: clockDomainOfClock)
                settings[uid] = DriftSetting(on: needs, quality: .maximum)
            }
        }
        return settings
    }
}

/// What a new aggregate should be, before it exists.
public struct AggregateDraft: Sendable, Hashable {
    public var name: String
    public var uid: String
    public var mode: AggregateMode
    /// In channel order.
    public var subDeviceUIDs: [String]
    /// The sub-device that keeps time. Defaults to the first one.
    public var clockUID: String?

    public init(name: String, uid: String = AggregateDraft.newUID(), mode: AggregateMode,
                subDeviceUIDs: [String], clockUID: String? = nil) {
        self.name = name
        self.uid = uid
        self.mode = mode
        self.subDeviceUIDs = subDeviceUIDs
        self.clockUID = clockUID
    }

    /// Prefixed so Patchbay's aggregates are recognisable in any list of UIDs.
    public static let uidPrefix = "local.patchbay.aggregate."
    public static func newUID() -> String { uidPrefix + UUID().uuidString }

    /// The clock that will be used: the chosen one if it is in the list, else the first device.
    public var effectiveClockUID: String? {
        if let clockUID, subDeviceUIDs.contains(clockUID) { return clockUID }
        return subDeviceUIDs.first
    }

    public var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Why it can't be made yet, or nil when it can.
    public var problem: String? {
        if trimmedName.isEmpty { return "Give it a name." }
        if subDeviceUIDs.isEmpty { return "Pick at least one device." }
        if Set(subDeviceUIDs).count != subDeviceUIDs.count { return "Each device can be in it once." }
        return nil
    }

    /// The sub-devices to turn drift correction on for, given each one's clock domain. Audio MIDI
    /// Setup leaves it off and the result drifts; Patchbay starts with it on where it's needed.
    public func driftCorrected(clockDomains: [String: UInt32]) -> Set<String> {
        let clock = effectiveClockUID
        let clockDomain = clock.flatMap { clockDomains[$0] } ?? 0
        return Set(subDeviceUIDs.filter {
            AggregateClocking.needsDriftCorrection(subDeviceUID: $0, clockDomain: clockDomains[$0] ?? 0,
                                                   clockUID: clock, clockDomainOfClock: clockDomain)
        })
    }
}

/// A change Patchbay asked the HAL to make to an aggregate, so it can check afterwards that the
/// change took effect. The HAL can return noErr and leave things as they were (see
/// OwnChange.isApplied); destroying is asynchronous by the header's own account.
public struct AggregateChange: Sendable, Hashable {
    public enum What: Sendable, Hashable {
        case create(AggregateDraft)
        case subDevices([String])
        case mode(AggregateMode)
        case mainSubDevice(String)
        case clockDevice(String?)
        case driftCompensation(subDevice: String, on: Bool)
        case driftQuality(subDevice: String, AggregateSubDevice.DriftQuality)
        case destroy
    }

    public var aggregateUID: String
    public var what: What
    public var at: Date

    public init(_ what: What, aggregateUID: String, at: Date = Date()) {
        self.what = what
        self.aggregateUID = aggregateUID
        self.at = at
    }

    /// Whether the change shows. `listed` says whether a device with the aggregate's UID is in the
    /// device list; `composition` is the latest read of it, if any.
    public func isApplied(listed: Bool, composition: AggregateComposition?) -> Bool {
        switch what {
        case .destroy:
            return !listed
        case .create(let draft):
            guard listed, let composition else { return false }
            return composition.subDevices.map(\.uid) == draft.subDeviceUIDs && composition.mode == draft.mode
        case .subDevices(let uids):
            return composition?.subDevices.map(\.uid) == uids
        case .mode(let mode):
            return composition?.mode == mode
        case .mainSubDevice(let uid):
            return composition?.mainSubDeviceUID == uid
        case .clockDevice(let uid):
            return composition.map { $0.clockDevice?.uid == uid } ?? false
        case .driftCompensation(let sub, let on):
            return composition?.subDevice(sub)?.driftCompensation == on
        case .driftQuality(let sub, let quality):
            return composition?.subDevice(sub)?.driftQuality == quality
        }
    }

    /// Why the change didn't show, in words a person can act on.
    public func whyNotApplied(listed: Bool, composition: AggregateComposition?, name: String) -> String {
        switch what {
        case .destroy:
            return "macOS accepted removing \(name) but it is still listed."
        case .create(let draft):
            guard listed, let composition else { return "macOS accepted \(draft.trimmedName) but it didn't appear." }
            let missing = draft.subDeviceUIDs.filter { composition.subDevice($0) == nil }
            if !missing.isEmpty {
                return "\(draft.trimmedName) appeared without \(missing.count == 1 ? "one of its devices" : "\(missing.count) of its devices")."
            }
            return "\(draft.trimmedName) appeared, but not as asked."
        case .subDevices:
            return "macOS accepted the new device list for \(name) but kept the old one."
        case .mode(let mode):
            return "macOS accepted \(mode.label) for \(name) but kept \(composition?.mode.label ?? "the old mode")."
        case .mainSubDevice(let uid):
            let clock = composition?.subDevice(uid)?.name ?? "that device"
            return "macOS accepted \(clock) as the clock for \(name) but kept \(composition?.clockName ?? "the old one")."
        case .clockDevice:
            return "macOS accepted the clock change for \(name) but didn't make it."
        case .driftCompensation(let sub, let on):
            let device = composition?.subDevice(sub)?.name ?? "the device"
            return "macOS accepted turning drift correction \(on ? "on" : "off") for \(device) but didn't."
        case .driftQuality(let sub, _):
            let device = composition?.subDevice(sub)?.name ?? "the device"
            return "macOS accepted the drift correction quality for \(device) but kept the old one."
        }
    }
}

extension ControlError {
    /// For failures that don't come from an OSStatus, such as a change the HAL ignored.
    public init(code: String, message: String) {
        self.init(statusFourCC: code)
        self.message = message
    }
}
