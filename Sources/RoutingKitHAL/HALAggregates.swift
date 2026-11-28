import CoreAudio
import Foundation
import RoutingKit

/// Reads, makes, changes and removes aggregate devices.
///
/// Every key and selector here is from CoreAudio/AudioHardware.h, sections "AudioAggregateDevice
/// Constants", "AudioAggregateDevice Properties", "AudioSubDevice Constants" and "AudioSubDevice
/// Properties", plus clock domain and latency from AudioHardwareBase.h. The headers don't say which
/// properties are settable, so `settability(of:)` asks AudioObjectIsPropertySettable, and callers
/// check every change against a fresh read: like default devices, a change can return noErr and
/// not happen.
public struct HALAggregates: Sendable {
    public init() {}

    // MARK: Reading

    /// The composition of an aggregate, or nil when the device isn't one (or has gone).
    ///
    /// Reads kAudioAggregateDevicePropertyComposition ('acom', a CFDictionary with the
    /// kAudioAggregateDevice*Key keys) for the name, privacy and stacking, and the live properties
    /// for the rest: kAudioAggregateDevicePropertyFullSubDeviceList ('grup', CFArray of UIDs, in
    /// stream order), ActiveSubDeviceList ('agrp', the sub-devices present now), MainSubDevice
    /// ('amst', CFString UID) and ClockDevice ('apcd', CFString UID of an AudioClockDevice). Per
    /// sub-device, drift and extra latency come from its AudioSubDevice object
    /// (kAudioSubDeviceProperty*), and channels, latency and clock domain from the real device,
    /// since the header says AudioSubDevice objects have no IO path or streams.
    ///
    /// Seen on macOS 27.2 (patchbay-dump --aggregate-selftest):
    /// - ActiveSubDeviceList holds the real devices' IDs (class 'adev'), not AudioSubDevice
    ///   objects; those are found through kAudioObjectPropertyOwnedObjects and answer
    ///   kAudioDevicePropertyDeviceUID.
    /// - Each sub-device entry in the composition also carries undocumented "don't pad" and
    ///   "drift algorithm" keys (both 0), and its "channels-in"/"channels-out" can disagree with
    ///   the device: the built-in speakers read channels-in = 6 while the device reports no input
    ///   streams. So channel counts come from the device when it is connected.
    /// - A new sub-device's drift quality reads 127 (kAudioAggregateDriftCompensationMaxQuality).
    public static func composition(of device: DeviceID) -> AggregateComposition? {
        let id = AudioObjectID(device.raw)
        guard isAggregate(id) else { return nil }
        let dict = HAL.cf(id, HAL.address(kAudioAggregateDevicePropertyComposition)) as? [String: Any] ?? [:]
        let listed = (HAL.cf(id, HAL.address(kAudioAggregateDevicePropertyFullSubDeviceList)) as? [String])
        let described = (dict[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]]) ?? []
        let uids = listed ?? described.compactMap { $0[kAudioSubDeviceUIDKey] as? String }
        let objects = subDeviceObjects(id)
        let active = Set(HAL.array(id, HAL.address(kAudioAggregateDevicePropertyActiveSubDeviceList), AudioObjectID.self)
            .compactMap { HAL.string($0, HAL.address(kAudioDevicePropertyDeviceUID)) })

        let subDevices = uids.map { uid -> AggregateSubDevice in
            let entry = described.first { ($0[kAudioSubDeviceUIDKey] as? String) == uid } ?? [:]
            let object = objects[uid]
            let real = deviceID(forUID: uid).map { AudioObjectID($0.raw) }
            let output = kAudioObjectPropertyScopeOutput, input = kAudioObjectPropertyScopeInput

            func entryNumber(_ key: String) -> NSNumber? { entry[key] as? NSNumber }
            func objectValue<T>(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ type: T.Type) -> T? {
                object.flatMap { HAL.value($0, HAL.address(selector, scope), type) }
            }
            let drift = objectValue(kAudioSubDevicePropertyDriftCompensation, kAudioObjectPropertyScopeGlobal, UInt32.self)
                ?? entryNumber(kAudioSubDeviceDriftCompensationKey)?.uint32Value ?? 0
            let quality = objectValue(kAudioSubDevicePropertyDriftCompensationQuality, kAudioObjectPropertyScopeGlobal, UInt32.self)
                ?? entryNumber(kAudioSubDeviceDriftCompensationQualityKey)?.uint32Value
                ?? AggregateSubDevice.DriftQuality.maximum.raw

            return AggregateSubDevice(
                uid: uid,
                name: real.flatMap { HAL.string($0, HAL.address(kAudioObjectPropertyName)) }
                    ?? (entry[kAudioSubDeviceNameKey] as? String) ?? uid,
                outputChannels: real.map { HAL.channelCount($0, output) }
                    ?? entryNumber(kAudioSubDeviceOutputChannelsKey)?.intValue ?? 0,
                inputChannels: real.map { HAL.channelCount($0, input) }
                    ?? entryNumber(kAudioSubDeviceInputChannelsKey)?.intValue ?? 0,
                outputLatency: real.map { latency($0, output) } ?? 0,
                inputLatency: real.map { latency($0, input) } ?? 0,
                extraOutputLatency: objectValue(kAudioSubDevicePropertyExtraLatency, output, Float64.self)
                    ?? entryNumber(kAudioSubDeviceExtraOutputLatencyKey)?.doubleValue ?? 0,
                extraInputLatency: objectValue(kAudioSubDevicePropertyExtraLatency, input, Float64.self)
                    ?? entryNumber(kAudioSubDeviceExtraInputLatencyKey)?.doubleValue ?? 0,
                driftCompensation: drift != 0,
                driftQuality: .init(raw: quality),
                clockDomain: real.map(clockDomain) ?? 0,
                sampleRate: real.flatMap { HAL.value($0, HAL.address(kAudioDevicePropertyNominalSampleRate), Float64.self) } ?? 0,
                isPresent: active.isEmpty ? real != nil : active.contains(uid))
        }

        let main = HAL.string(id, HAL.address(kAudioAggregateDevicePropertyMainSubDevice))
            ?? dict[kAudioAggregateDeviceMainSubDeviceKey] as? String
        let clockUID = HAL.string(id, HAL.address(kAudioAggregateDevicePropertyClockDevice))
            ?? dict[kAudioAggregateDeviceClockDeviceKey] as? String
        func number(_ key: String) -> NSNumber? { dict[key] as? NSNumber }
        func pair(_ scope: AudioObjectPropertyScope) -> AggregateComposition.ChannelPair? {
            let channels = HAL.array(id, HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, scope), UInt32.self)
            guard channels.count == 2 else { return nil }
            return .init(left: Int(channels[0]), right: Int(channels[1]))
        }

        let taps = (dict[kAudioAggregateDeviceTapListKey] as? [Any])?.count ?? 0
        return AggregateComposition(
            deviceID: device,
            uid: HAL.string(id, HAL.address(kAudioDevicePropertyDeviceUID)) ?? dict[kAudioAggregateDeviceUIDKey] as? String ?? "",
            name: HAL.string(id, HAL.address(kAudioObjectPropertyName)) ?? dict[kAudioAggregateDeviceNameKey] as? String ?? "",
            // The header: a missing private key means the aggregate is public.
            isPrivate: number(kAudioAggregateDeviceIsPrivateKey)?.boolValue ?? false,
            mode: AggregateMode(isStacked: number(kAudioAggregateDeviceIsStackedKey)?.boolValue ?? false),
            subDevices: subDevices,
            mainSubDeviceUID: main.flatMap { $0.isEmpty ? nil : $0 },
            clockDevice: clockUID.flatMap { $0.isEmpty ? nil : clockDevice(uid: $0, subDevices: subDevices) },
            outputChannels: HAL.channelCount(id, kAudioObjectPropertyScopeOutput),
            inputChannels: HAL.channelCount(id, kAudioObjectPropertyScopeInput),
            outputStereoPair: pair(kAudioObjectPropertyScopeOutput),
            inputStereoPair: pair(kAudioObjectPropertyScopeInput),
            sampleRate: HAL.value(id, HAL.address(kAudioDevicePropertyNominalSampleRate), Float64.self) ?? 0,
            tapCount: taps)
    }

    public static func compositions(of devices: [DeviceID]) -> [AggregateComposition] {
        devices.compactMap(composition)
    }

    /// The raw composition dictionary, for the self-test and bug reports.
    public static func rawComposition(of device: DeviceID) -> [String: Any]? {
        HAL.cf(AudioObjectID(device.raw), HAL.address(kAudioAggregateDevicePropertyComposition)) as? [String: Any]
    }

    /// kAudioHardwarePropertyTranslateUIDToDevice ('uidd'). The header: it returns
    /// kAudioObjectUnknown rather than an error for an unknown UID.
    public static func deviceID(forUID uid: String) -> DeviceID? {
        translate(uid, kAudioHardwarePropertyTranslateUIDToDevice).map(DeviceID.init)
    }

    /// kAudioDevicePropertyClockDomain ('clkd'): 0 means unspecified, a domain of its own.
    public static func clockDomain(ofDeviceUID uid: String) -> UInt32 {
        deviceID(forUID: uid).map { clockDomain(AudioObjectID($0.raw)) } ?? 0
    }

    /// The AudioClockDevices on the system (kAudioHardwarePropertyClockDeviceList, 'clk#'). These
    /// are separate clocks, not audio devices; most Macs have none.
    public static func clockDevices() -> [AggregateClockDevice] {
        HAL.array(HAL.system, HAL.address(kAudioHardwarePropertyClockDeviceList), AudioObjectID.self).compactMap { id in
            guard let uid = HAL.string(id, HAL.address(kAudioClockDevicePropertyDeviceUID)) else { return nil }
            return AggregateClockDevice(
                uid: uid, name: HAL.string(id, HAL.address(kAudioObjectPropertyName)) ?? uid,
                clockDomain: HAL.value(id, HAL.address(kAudioClockDevicePropertyClockDomain), UInt32.self) ?? 0)
        }
    }

    // MARK: Changes

    /// Makes an aggregate with AudioHardwareCreateAggregateDevice. `isPrivate` has no default on
    /// purpose: the header says that without kAudioAggregateDeviceIsPrivateKey the aggregate is
    /// published to the entire system. A private one is visible only to this process and goes when
    /// it exits.
    ///
    /// Drift correction starts on for the sub-devices that need it (see
    /// `AggregateDraft.driftCorrected`), unless `driftCorrected` names them.
    public func create(_ draft: AggregateDraft, isPrivate: Bool,
                       driftCorrected: Set<String>? = nil) -> Result<DeviceID, ControlError> {
        if let problem = draft.problem { return .failure(ControlError(code: "drft", message: problem)) }
        let domains = Dictionary(uniqueKeysWithValues: draft.subDeviceUIDs.map { ($0, Self.clockDomain(ofDeviceUID: $0)) })
        let drift = driftCorrected ?? draft.driftCorrected(clockDomains: domains)
        let description = Self.description(of: draft, isPrivate: isPrivate, driftCorrected: drift)
        var id = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &id)
        if let error = check(status) { return .failure(error) }
        guard id != AudioObjectID(kAudioObjectUnknown) else {
            return .failure(ControlError(code: "!obj", message: "macOS didn't make the aggregate."))
        }
        return .success(DeviceID(id))
    }

    /// The dictionary passed to AudioHardwareCreateAggregateDevice. Public so the self-test can
    /// print exactly what was asked for.
    public static func description(of draft: AggregateDraft, isPrivate: Bool, driftCorrected: Set<String>) -> [String: Any] {
        let subDevices: [[String: Any]] = draft.subDeviceUIDs.map {
            [kAudioSubDeviceUIDKey: $0, kAudioSubDeviceDriftCompensationKey: driftCorrected.contains($0) ? 1 : 0]
        }
        var description: [String: Any] = [
            kAudioAggregateDeviceUIDKey: draft.uid,
            kAudioAggregateDeviceNameKey: draft.trimmedName,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
            kAudioAggregateDeviceIsPrivateKey: isPrivate ? 1 : 0,
            kAudioAggregateDeviceIsStackedKey: draft.mode.isStacked ? 1 : 0,
        ]
        if let clock = draft.effectiveClockUID { description[kAudioAggregateDeviceMainSubDeviceKey] = clock }
        return description
    }

    /// Sets kAudioAggregateDevicePropertyFullSubDeviceList, which decides the sub-devices and the
    /// order of their channels, then applies `drift` to each sub-device. Setting the list resets
    /// every sub-device to drift correction off and maximum quality (the self-test shows it on
    /// macOS 27.2, even for an unchanged list), so callers pass what each one should be, usually
    /// from `AggregateComposition.driftSettings(afterSettingSubDevices:clockDomains:)`.
    ///
    /// The AudioSubDevice objects that carry drift are rebuilt by the change; this waits up to
    /// 250 ms for each connected device's object, and skips a device that has none (one that
    /// isn't connected has nothing to set). Returns the list's error, else the first drift error.
    public func setSubDevices(_ uids: [String], of aggregate: DeviceID,
                              drift: [String: AggregateComposition.DriftSetting] = [:]) -> ControlError? {
        let id = AudioObjectID(aggregate.raw)
        guard Self.isAggregate(id) else { return Self.notAggregate }
        if let error = check(HAL.setCF(id, HAL.address(kAudioAggregateDevicePropertyFullSubDeviceList), uids as CFArray)) {
            return error
        }
        let wanted = uids.filter { drift[$0] != nil && Self.deviceID(forUID: $0) != nil }
        let deadline = Date().addingTimeInterval(0.25)
        var objects = Self.subDeviceObjects(id)
        while wanted.contains(where: { objects[$0] == nil }), Date() < deadline {
            usleep(5_000)
            objects = Self.subDeviceObjects(id)
        }
        var firstError: ControlError?
        for uid in wanted {
            guard let setting = drift[uid], let object = objects[uid] else { continue }
            let error = check(HAL.set(object, HAL.address(kAudioSubDevicePropertyDriftCompensation), UInt32(setting.on ? 1 : 0)))
                ?? check(HAL.set(object, HAL.address(kAudioSubDevicePropertyDriftCompensationQuality), setting.quality.raw))
            firstError = firstError ?? error
        }
        return firstError
    }

    /// Writes the composition back with "stacked" changed. The header doesn't say the composition
    /// can be set, but AudioObjectIsPropertySettable says yes, and on macOS 27.2 the new value
    /// reads back at once, on the same object, with drift settings kept (they are in the
    /// dictionary). Whether IO follows, so that combine really sums the channels and mirror
    /// doesn't, needs two output devices and is unverified.
    public func setMode(_ mode: AggregateMode, of aggregate: DeviceID) -> ControlError? {
        let id = AudioObjectID(aggregate.raw)
        guard Self.isAggregate(id), var dict = Self.rawComposition(of: aggregate) else { return Self.notAggregate }
        dict[kAudioAggregateDeviceIsStackedKey] = mode.isStacked ? 1 : 0
        return check(HAL.setCF(id, HAL.address(kAudioAggregateDevicePropertyComposition), dict as CFDictionary))
    }

    /// Sets kAudioAggregateDevicePropertyMainSubDevice, the sub-device that is the time base.
    public func setMainSubDevice(_ uid: String, of aggregate: DeviceID) -> ControlError? {
        guard Self.isAggregate(AudioObjectID(aggregate.raw)) else { return Self.notAggregate }
        return check(HAL.setCF(AudioObjectID(aggregate.raw), HAL.address(kAudioAggregateDevicePropertyMainSubDevice),
                               uid as CFString))
    }

    /// Sets kAudioAggregateDevicePropertyClockDevice. The header says it takes the UID of an
    /// AudioClockDevice and that setting it "will enable drift correction for all subdevices".
    /// On macOS 27.2 it also accepted a plain audio device's UID (the built-in speakers) and read
    /// it back, and every sub-device's kAudioSubDevicePropertyDriftCompensation stayed 0, so the
    /// drift the header promises, if it happens, doesn't show in the property. Nil clears it with
    /// an empty UID, which reads back as none.
    public func setClockDevice(_ uid: String?, of aggregate: DeviceID) -> ControlError? {
        guard Self.isAggregate(AudioObjectID(aggregate.raw)) else { return Self.notAggregate }
        return check(HAL.setCF(AudioObjectID(aggregate.raw), HAL.address(kAudioAggregateDevicePropertyClockDevice),
                               (uid ?? "") as CFString))
    }

    /// Sets kAudioSubDevicePropertyDriftCompensation ('drft', UInt32 0 or 1) on the sub-device's
    /// AudioSubDevice object.
    public func setDriftCompensation(_ on: Bool, subDevice uid: String, of aggregate: DeviceID) -> ControlError? {
        guard let object = Self.subDeviceObjects(AudioObjectID(aggregate.raw))[uid] else { return Self.noSubDevice }
        return check(HAL.set(object, HAL.address(kAudioSubDevicePropertyDriftCompensation), UInt32(on ? 1 : 0)))
    }

    /// Sets kAudioSubDevicePropertyDriftCompensationQuality ('drfq', UInt32).
    public func setDriftQuality(_ quality: AggregateSubDevice.DriftQuality, subDevice uid: String,
                                of aggregate: DeviceID) -> ControlError? {
        guard let object = Self.subDeviceObjects(AudioObjectID(aggregate.raw))[uid] else { return Self.noSubDevice }
        return check(HAL.set(object, HAL.address(kAudioSubDevicePropertyDriftCompensationQuality), quality.raw))
    }

    /// AudioHardwareDestroyAggregateDevice. The header: "The actual destruction of the device is
    /// asynchronous and may take place after the call to this routine has returned." Refuses
    /// anything that isn't an aggregate, so a stale ID can't reach a real device.
    public func destroy(_ aggregate: DeviceID) -> ControlError? {
        let id = AudioObjectID(aggregate.raw)
        guard Self.isAggregate(id) else { return Self.notAggregate }
        return check(AudioHardwareDestroyAggregateDevice(id))
    }

    // MARK: Inspection

    public struct PropertyReport: Sendable, Hashable {
        public var name: String
        public var code: String
        public var exists: Bool
        /// Nil when the property doesn't exist or the HAL wouldn't say.
        public var settable: Bool?
    }

    /// What AudioObjectIsPropertySettable says about each aggregate and sub-device property.
    public static func settability(of aggregate: DeviceID) -> [PropertyReport] {
        let id = AudioObjectID(aggregate.raw)
        var reports: [PropertyReport] = []
        func add(_ name: String, _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
            let address = HAL.address(selector, scope)
            reports.append(PropertyReport(name: name, code: fourCC(selector), exists: HAL.has(object, address),
                                          settable: HAL.isSettable(object, address)))
        }
        add("Composition", id, kAudioAggregateDevicePropertyComposition)
        add("FullSubDeviceList", id, kAudioAggregateDevicePropertyFullSubDeviceList)
        add("ActiveSubDeviceList", id, kAudioAggregateDevicePropertyActiveSubDeviceList)
        add("MainSubDevice", id, kAudioAggregateDevicePropertyMainSubDevice)
        add("ClockDevice", id, kAudioAggregateDevicePropertyClockDevice)
        add("Name", id, kAudioObjectPropertyName)
        add("NominalSampleRate", id, kAudioDevicePropertyNominalSampleRate)
        for (uid, object) in subDeviceObjects(id).sorted(by: { $0.key < $1.key }) {
            add("SubDevice \(uid) DriftCompensation", object, kAudioSubDevicePropertyDriftCompensation)
            add("SubDevice \(uid) DriftCompensationQuality", object, kAudioSubDevicePropertyDriftCompensationQuality)
            add("SubDevice \(uid) ExtraLatency (output)", object, kAudioSubDevicePropertyExtraLatency, kAudioObjectPropertyScopeOutput)
        }
        return reports
    }

    /// The object IDs in kAudioAggregateDevicePropertyActiveSubDeviceList with each one's class,
    /// and the AudioSubDevice objects the aggregate owns, for the self-test.
    public static func objectReport(of aggregate: DeviceID) -> (active: [(id: UInt32, classCode: String, uid: String?)],
                                                                owned: [(id: UInt32, uid: String)]) {
        let id = AudioObjectID(aggregate.raw)
        let active = HAL.array(id, HAL.address(kAudioAggregateDevicePropertyActiveSubDeviceList), AudioObjectID.self).map {
            (id: UInt32($0), classCode: fourCC(HAL.value($0, HAL.address(kAudioObjectPropertyClass), AudioClassID.self) ?? 0),
             uid: HAL.string($0, HAL.address(kAudioDevicePropertyDeviceUID)))
        }
        let owned = subDeviceObjects(id).map { (id: UInt32($0.value), uid: $0.key) }.sorted { $0.id < $1.id }
        return (active, owned)
    }

    // MARK: Helpers

    private static let notAggregate = ControlError(code: "!agg", message: "That device isn't an aggregate.")
    private static let noSubDevice = ControlError(code: "!sub", message: "That device isn't part of the aggregate now.")

    /// By class ('aagg', kAudioAggregateDeviceClassID) rather than transport, which a driver
    /// could misreport.
    static func isAggregate(_ id: AudioObjectID) -> Bool {
        HAL.value(id, HAL.address(kAudioObjectPropertyClass), AudioClassID.self) == kAudioAggregateDeviceClassID
    }

    /// The aggregate's AudioSubDevice objects ('asub') by UID: kAudioObjectPropertyOwnedObjects
    /// with kAudioSubDeviceClassID as the qualifier. These carry the drift and extra latency
    /// properties; the real device doesn't.
    static func subDeviceObjects(_ aggregate: AudioObjectID) -> [String: AudioObjectID] {
        var a = HAL.address(kAudioObjectPropertyOwnedObjects)
        var qualifier = kAudioSubDeviceClassID
        let qualifierSize = UInt32(MemoryLayout<AudioClassID>.size)
        var size: UInt32 = 0
        guard AudioObjectHasProperty(aggregate, &a),
              AudioObjectGetPropertyDataSize(aggregate, &a, qualifierSize, &qualifier, &size) == noErr, size > 0
        else { return [:] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(aggregate, &a, qualifierSize, &qualifier, &size, &ids) == noErr else { return [:] }
        var byUID: [String: AudioObjectID] = [:]
        for object in ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) {
            if let uid = HAL.string(object, HAL.address(kAudioDevicePropertyDeviceUID)) { byUID[uid] = object }
        }
        return byUID
    }

    /// Frames of latency in one direction: kAudioDevicePropertyLatency plus the first stream's
    /// kAudioStreamPropertyLatency (the header: "the total latency for the stream is the device
    /// latency summed with the stream latency"), plus kAudioDevicePropertySafetyOffset.
    static func latency(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        guard HAL.channelCount(device, scope) > 0 else { return 0 }
        let deviceLatency = HAL.value(device, HAL.address(kAudioDevicePropertyLatency, scope), UInt32.self) ?? 0
        let safety = HAL.value(device, HAL.address(kAudioDevicePropertySafetyOffset, scope), UInt32.self) ?? 0
        let stream = HAL.array(device, HAL.address(kAudioDevicePropertyStreams, scope), AudioStreamID.self).first
            .flatMap { HAL.value($0, HAL.address(kAudioStreamPropertyLatency), UInt32.self) } ?? 0
        return Int(deviceLatency) + Int(stream) + Int(safety)
    }

    static func clockDomain(_ device: AudioObjectID) -> UInt32 {
        HAL.value(device, HAL.address(kAudioDevicePropertyClockDomain), UInt32.self) ?? 0
    }

    /// The clock device named by a UID: an AudioClockDevice when there is one, otherwise whatever
    /// sub-device has that UID (the property may hold one, and it is shown as it is).
    private static func clockDevice(uid: String, subDevices: [AggregateSubDevice]) -> AggregateClockDevice {
        if let id = translate(uid, kAudioHardwarePropertyTranslateUIDToClockDevice) {
            return AggregateClockDevice(
                uid: uid, name: HAL.string(id, HAL.address(kAudioObjectPropertyName)) ?? uid,
                clockDomain: HAL.value(id, HAL.address(kAudioClockDevicePropertyClockDomain), UInt32.self) ?? 0)
        }
        let sub = subDevices.first { $0.uid == uid }
        return AggregateClockDevice(uid: uid, name: sub?.name ?? uid,
                                    clockDomain: sub?.clockDomain ?? clockDomain(ofDeviceUID: uid))
    }

    /// A system UID translation property; the UID goes in as a CFString qualifier.
    private static func translate(_ uid: String, _ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        var a = HAL.address(selector)
        var result = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: uid as CFString) { qualifier in
            AudioObjectGetPropertyData(HAL.system, &a, UInt32(MemoryLayout<CFString>.size), qualifier, &size, &result)
        }
        guard status == noErr, result != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return result
    }

    private func check(_ status: OSStatus) -> ControlError? {
        status == noErr ? nil : ControlError(statusFourCC: fourCC(UInt32(bitPattern: status)))
    }
}

extension HAL {
    /// A CF object property (CFString, CFArray, CFDictionary). The caller owns the returned
    /// reference, per the header, so it is taken retained.
    static func cf(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> CFTypeRef? {
        guard has(object, address) else { return nil }
        var a = address
        var size = UInt32(MemoryLayout<Unmanaged<CFTypeRef>?>.size)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<Unmanaged<CFTypeRef>?>.alignment)
        defer { raw.deallocate() }
        raw.storeBytes(of: nil, as: Unmanaged<CFTypeRef>?.self)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, raw) == noErr,
              let value = raw.load(as: Unmanaged<CFTypeRef>?.self) else { return nil }
        return value.takeRetainedValue()
    }

    static func setCF(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: CFTypeRef) -> OSStatus {
        var a = address
        return withUnsafePointer(to: value) { pointer in
            AudioObjectSetPropertyData(object, &a, 0, nil, UInt32(MemoryLayout<CFTypeRef>.size), pointer)
        }
    }

    static func isSettable(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool? {
        guard has(object, address) else { return nil }
        var a = address
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(object, &a, &settable) == noErr else { return nil }
        return settable.boolValue
    }
}

/// Watches aggregate compositions, which the routing snapshot doesn't carry: a change of clock or
/// drift correction changes no property HALMonitor listens to. Listens on each aggregate and its
/// sub-device objects, coalesces bursts like HALMonitor, and reads on its own serial queue so the
/// main thread never waits on the HAL.
public final class HALAggregateMonitor: @unchecked Sendable {
    private struct Registration {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private let queue = DispatchQueue(label: "local.patchbay.hal.aggregates", qos: .userInitiated)
    private let onCompositions: @Sendable (_ tracked: [DeviceID], _ compositions: [AggregateComposition]) -> Void
    // Touched only on `queue`.
    private var tracked: [AudioObjectID] = []
    private var watchedObjects: Set<AudioObjectID> = []
    private var registrations: [Registration] = []
    private var refreshPending = false

    /// `onCompositions` gets the aggregates asked about and the compositions that could be read,
    /// on the monitor's queue. An aggregate missing from the second list couldn't be read.
    public init(onCompositions: @escaping @Sendable (_ tracked: [DeviceID], _ compositions: [AggregateComposition]) -> Void) {
        self.onCompositions = onCompositions
    }

    deinit {
        for r in registrations { remove(r) }
    }

    /// The aggregates to watch, from the latest snapshot. Always reads again: a snapshot change
    /// can be a sub-device arriving or leaving, which changes what the composition shows.
    public func track(_ devices: [DeviceID]) {
        queue.async {
            self.tracked = devices.map { AudioObjectID($0.raw) }
            self.scheduleRefresh()
        }
    }

    public func refreshSoon() { queue.async { self.scheduleRefresh() } }

    public func stop() {
        queue.sync {
            for r in registrations { remove(r) }
            registrations = []
            watchedObjects = []
            tracked = []
        }
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        queue.asyncAfter(deadline: .now() + HALMonitor.coalesce) { [weak self] in
            guard let self else { return }
            self.refreshPending = false
            self.refresh()
        }
    }

    private func refresh() {
        let objects = Set(tracked + tracked.flatMap { HALAggregates.subDeviceObjects($0).values })
        if objects != watchedObjects { resubscribe(objects) }
        let ids = tracked.map(DeviceID.init)
        onCompositions(ids, HALAggregates.compositions(of: ids))
    }

    private func resubscribe(_ objects: Set<AudioObjectID>) {
        for r in registrations { remove(r) }
        registrations = []
        let aggregateAddresses = [
            HAL.address(kAudioAggregateDevicePropertyComposition),
            HAL.address(kAudioAggregateDevicePropertyFullSubDeviceList),
            HAL.address(kAudioAggregateDevicePropertyActiveSubDeviceList),
            HAL.address(kAudioAggregateDevicePropertyMainSubDevice),
            HAL.address(kAudioAggregateDevicePropertyClockDevice),
            HAL.address(kAudioObjectPropertyOwnedObjects),
        ]
        let subDeviceAddresses = [
            HAL.address(kAudioSubDevicePropertyDriftCompensation),
            HAL.address(kAudioSubDevicePropertyDriftCompensationQuality),
            HAL.address(kAudioSubDevicePropertyExtraLatency, kAudioObjectPropertyScopeOutput),
            HAL.address(kAudioSubDevicePropertyExtraLatency, kAudioObjectPropertyScopeInput),
        ]
        let aggregates = Set(tracked)
        for object in objects {
            let addresses = aggregates.contains(object) ? aggregateAddresses : subDeviceAddresses
            registrations += addresses.compactMap { listen(object, $0) }
        }
        watchedObjects = objects
    }

    private func listen(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Registration? {
        guard HAL.has(object, address) else { return nil }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleRefresh() }
        var a = address
        guard AudioObjectAddPropertyListenerBlock(object, &a, queue, block) == noErr else { return nil }
        return Registration(object: object, address: address, block: block)
    }

    private func remove(_ r: Registration) {
        var a = r.address
        _ = AudioObjectRemovePropertyListenerBlock(r.object, &a, queue, r.block)
    }
}
