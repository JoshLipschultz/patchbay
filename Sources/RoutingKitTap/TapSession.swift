import CoreAudio
import Foundation
import os

/// What one session taps and where it plays.
public struct TapSessionSpec: Sendable, Hashable {
    /// The app's rule key, for logs.
    public var key: String
    public var name: String
    /// HAL process object IDs (kAudioHardwarePropertyProcessObjectList), not pids.
    public var processObjectIDs: [AudioObjectID]
    public var destinationID: AudioObjectID
    public var destinationUID: String
    /// Resample the tap to the destination's clock. Off when the destination is the device the app
    /// plays to: same clock, nothing to correct, and at gain 1 the samples pass unchanged.
    public var followsClock: Bool

    public init(key: String, name: String, processObjectIDs: [AudioObjectID], destinationID: AudioObjectID,
                destinationUID: String, followsClock: Bool) {
        self.key = key
        self.name = name
        self.processObjectIDs = processObjectIDs
        self.destinationID = destinationID
        self.destinationUID = destinationUID
        self.followsClock = followsClock
    }
}

public enum TapSessionState: Sendable, Equatable {
    case starting
    /// IO is started. With tap auto start the IOProc only runs once a tapped process plays, so
    /// whether audio arrives is in `TapMeters`, not here.
    case running(tap: TapFormat, layout: TapIOLayout)
    case failed(step: String, status: OSStatus)
    case stopped
}

/// One app's audio through Patchbay: a process tap, a private aggregate device around the
/// destination output and the tap, and an IOProc that copies the tap to the output with gain.
///
/// Setup and teardown run on the session's own serial queue, never the main thread: HAL calls can
/// take tens of milliseconds, and AudioHardware.h says AudioDeviceStart on a tap auto start
/// aggregate "will wait until a tapped process begins receiving its first audio", which may mean
/// the call itself waits. A queue per session keeps one waiting start from holding up the others.
public final class TapSession: @unchecked Sendable {
    public let spec: TapSessionSpec
    public let meters: TapMeters
    public let aggregateUID: String

    private let queue: DispatchQueue
    private let onState: @Sendable (TapSessionState) -> Void
    private let log = TapLog.logger

    // Touched only on `queue`. That serial queue is why this class is @unchecked Sendable.
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var isStarted = false

    /// `hold` starts the session silent: it reads the tap (which mutes the app at its own device)
    /// but plays nothing until `meters.setHold(false)`. Used to replace a session without a gap.
    public init(spec: TapSessionSpec, gain: Float, hold: Bool, aggregateUIDPrefix: String,
                onState: @escaping @Sendable (TapSessionState) -> Void) {
        self.spec = spec
        self.meters = TapMeters(gain: gain, hold: hold)
        self.aggregateUID = aggregateUIDPrefix + UUID().uuidString
        self.onState = onState
        self.queue = DispatchQueue(label: "local.patchbay.tap.\(spec.key)", qos: .userInitiated)
    }

    public func start() {
        queue.async { self.setUp() }
    }

    /// Tears down on the session queue, after any start still in progress. Pass a group to wait
    /// for several sessions at once when quitting.
    public func stop(group: DispatchGroup? = nil) {
        group?.enter()
        queue.async {
            self.tearDown()
            group?.leave()
        }
    }

    // MARK: Setup, on `queue`

    private func setUp() {
        onState(.starting)
        let name = spec.name
        log.notice("\(name, privacy: .public): start, processes \(self.spec.processObjectIDs, privacy: .public), destination \(self.spec.destinationUID, privacy: .public) (\(self.spec.destinationID, privacy: .public)), follow clock \(self.spec.followsClock, privacy: .public)")

        // CATapDescription.h: a stereo mixdown of the given process objects ("Mono sources will be
        // duplicated in both right and left channels"). mutedWhenTapped: "captured by the tap and
        // also sent to the audio hardware until the tap is read by another audio client", so if
        // Patchbay stops reading or quits, the app is heard on its own device again.
        // privateTap: "only visible to the client process that created the tap".
        let description = CATapDescription(stereoMixdownOfProcesses: spec.processObjectIDs)
        description.name = "Patchbay: \(name)"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped

        // AudioHardwareTapping.h, macOS 14.2.
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        log.notice("\(name, privacy: .public): AudioHardwareCreateProcessTap -> \(TapLog.status(status), privacy: .public), tap \(tap, privacy: .public)")
        guard status == noErr, tap != kAudioObjectUnknown else { return fail("create tap", status) }
        tapID = tap

        // kAudioTapPropertyUID and kAudioTapPropertyFormat (AudioHardware.h, Tap Object Properties).
        // The format is "the format of that data that will be accessible in any aggregate device
        // that contains the tap".
        let (uid, uidStatus) = TapHAL.string(tap, TapHAL.address(kAudioTapPropertyUID))
        let tapUID = uid ?? description.uuid.uuidString
        log.notice("\(name, privacy: .public): kAudioTapPropertyUID -> \(TapLog.status(uidStatus), privacy: .public), \(tapUID, privacy: .public)")
        let (asbd, formatStatus) = TapHAL.value(tap, TapHAL.address(kAudioTapPropertyFormat), initial: AudioStreamBasicDescription())
        let tapFormat = TapFormat(asbd)
        log.notice("\(name, privacy: .public): kAudioTapPropertyFormat -> \(TapLog.status(formatStatus), privacy: .public), \(tapFormat.description, privacy: .public)")
        // Correct drift when the tap runs on another device's clock, and also when its rate differs
        // from the destination's: then the samples have to be converted whatever the clocks do.
        let (destinationRate, rateStatus) = TapHAL.value(spec.destinationID, TapHAL.address(kAudioDevicePropertyNominalSampleRate),
                                                         initial: Float64(0))
        let rateDiffers = formatStatus == noErr && rateStatus == noErr && abs(tapFormat.sampleRate - destinationRate) > 0.5
        let drift = spec.followsClock || rateDiffers
        log.notice("\(name, privacy: .public): destination rate \(destinationRate, privacy: .public) (\(TapLog.status(rateStatus), privacy: .public)), tap rate \(tapFormat.sampleRate, privacy: .public), drift compensation \(drift, privacy: .public)")

        // The aggregate (AudioHardware.h, AudioAggregateDevice Constants). The destination is the
        // main sub-device, so its clock runs the aggregate. The tap goes in the tap list; drift
        // compensation on the sub-tap resamples it when it runs on another device's clock.
        // Private: "private to the process that created it", and the tap auto start key requires it.
        // The header specifies CFNumbers for the flags, so they're Ints, not Bools (CFBoolean).
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Patchbay tap for \(name)",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: spec.destinationUID,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceTapAutoStartKey: 1,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: spec.destinationUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: drift ? 1 : 0,
            ]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate)
        log.notice("\(name, privacy: .public): AudioHardwareCreateAggregateDevice -> \(TapLog.status(status), privacy: .public), device \(aggregate, privacy: .public), uid \(self.aggregateUID, privacy: .public)")
        guard status == noErr, aggregate != kAudioObjectUnknown else { return fail("create aggregate", status) }
        aggregateID = aggregate

        guard let (layout, usage) = makeLayout(aggregate: aggregate) else { return }

        let meters = self.meters
        let block = Self.ioBlock(meters: meters, layout: layout)
        var procID: AudioDeviceIOProcID?
        // A nil queue: "the IOBlock will be directly invoked" on the HAL's IO thread.
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, nil, block)
        log.notice("\(name, privacy: .public): AudioDeviceCreateIOProcIDWithBlock -> \(TapLog.status(status), privacy: .public)")
        guard status == noErr, let procID else { return fail("create IOProc", status) }
        ioProcID = procID

        if let usage { setInputUsage(usage, aggregate: aggregate, procID: procID) }

        // Timed, to settle whether tap auto start makes this call wait for the app's first audio.
        let before = DispatchTime.now()
        status = AudioDeviceStart(aggregate, procID)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - before.uptimeNanoseconds) / 1_000_000
        log.notice("\(name, privacy: .public): AudioDeviceStart -> \(TapLog.status(status), privacy: .public) after \(ms, format: .fixed(precision: 1), privacy: .public) ms, \(self.meters.cycleCount, privacy: .public) IO cycles so far")
        guard status == noErr else { return fail("start", status) }
        isStarted = true
        onState(.running(tap: tapFormat, layout: layout))
    }

    /// Works out where the tap and the output channels are in the IOProc's buffer lists, and
    /// which input streams to turn off.
    ///
    /// The aggregate's input list holds the destination's own input streams as well as the tap's
    /// (AirPods have a mic). The headers don't say in which order. The aggregate's stream order
    /// follows its sub-device list, taps aren't sub-devices, so this assumes they come after: the
    /// tap is the last stream(s). The supervised test checks it on a device with inputs.
    private func makeLayout(aggregate: AudioObjectID) -> (TapIOLayout, [Bool]?)? {
        let name = spec.name
        // The headers don't say whether a new aggregate's streams exist the moment the create call
        // returns, so give it up to 200 ms. This is the session queue, never the IO thread.
        var (inputs, inStatus) = TapHAL.bufferChannels(aggregate, kAudioObjectPropertyScopeInput)
        var (outputs, outStatus) = TapHAL.bufferChannels(aggregate, kAudioObjectPropertyScopeOutput)
        var attempts = 1
        while (inputs.isEmpty || outputs.isEmpty) && attempts < 10 {
            Thread.sleep(forTimeInterval: 0.02)
            (inputs, inStatus) = TapHAL.bufferChannels(aggregate, kAudioObjectPropertyScopeInput)
            (outputs, outStatus) = TapHAL.bufferChannels(aggregate, kAudioObjectPropertyScopeOutput)
            attempts += 1
        }
        if attempts > 1 { log.notice("\(name, privacy: .public): aggregate streams read after \(attempts, privacy: .public) attempts") }
        let (deviceInputs, devStatus) = TapHAL.bufferChannels(spec.destinationID, kAudioObjectPropertyScopeInput)
        let (stereo, stereoStatus) = TapHAL.array(spec.destinationID,
                                                  TapHAL.address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput),
                                                  UInt32.self)
        let inFormats = TapHAL.streamFormats(aggregate, kAudioObjectPropertyScopeInput)
        let outFormats = TapHAL.streamFormats(aggregate, kAudioObjectPropertyScopeOutput)
        let (rate, rateStatus) = TapHAL.value(aggregate, TapHAL.address(kAudioDevicePropertyNominalSampleRate), initial: Float64(0))
        let (frames, framesStatus) = TapHAL.value(aggregate, TapHAL.address(kAudioDevicePropertyBufferFrameSize), initial: UInt32(0))
        log.notice("\(name, privacy: .public): aggregate input buffers \(inputs, privacy: .public) (\(TapLog.status(inStatus), privacy: .public)), output buffers \(outputs, privacy: .public) (\(TapLog.status(outStatus), privacy: .public)), destination input buffers \(deviceInputs, privacy: .public) (\(TapLog.status(devStatus), privacy: .public)), preferred stereo \(stereo, privacy: .public) (\(TapLog.status(stereoStatus), privacy: .public))")
        log.notice("\(name, privacy: .public): aggregate input formats \(inFormats.map(\.description), privacy: .public), output formats \(outFormats.map(\.description), privacy: .public), rate \(rate, privacy: .public) (\(TapLog.status(rateStatus), privacy: .public)), buffer \(frames, privacy: .public) frames (\(TapLog.status(framesStatus), privacy: .public))")

        guard !inputs.isEmpty else { fail("find the tap stream", kAudioHardwareUnspecifiedError); return nil }
        guard !outputs.isEmpty, outputs.contains(where: { $0 > 0 }) else {
            fail("find the output stream", kAudioHardwareUnspecifiedError); return nil
        }
        // The IO block reads and writes Float32 only. The IOProc side of a mixable stream is
        // Float32 on macOS; anything else (a non-mixable stream) would need conversion.
        if inFormats.contains(where: { !$0.isFloat32 }) || outFormats.contains(where: { !$0.isFloat32 }) {
            fail("check the formats", kAudioDeviceUnsupportedFormatError); return nil
        }

        let first = deviceInputs.count < inputs.count ? deviceInputs.count : inputs.count - 1
        let tapLeft = TapChannel(buffer: first, channel: 0)
        let tapRight: TapChannel
        if inputs[first] >= 2 {
            tapRight = TapChannel(buffer: first, channel: 1)
        } else if first + 1 < inputs.count, inputs[first + 1] == 1 {
            tapRight = TapChannel(buffer: first + 1, channel: 0)
        } else {
            tapRight = tapLeft
        }

        // Output: the destination's preferred stereo pair (1-based channel numbers across all its
        // output streams), else its first two channels.
        func position(ofChannel number: Int) -> TapChannel? {
            var remaining = number - 1
            for (index, count) in outputs.enumerated() {
                if remaining < count { return TapChannel(buffer: index, channel: remaining) }
                remaining -= count
            }
            return nil
        }
        let total = outputs.reduce(0, +)
        let pair = stereo.count == 2 ? stereo.map(Int.init) : [1, 2]
        let outLeft = position(ofChannel: pair[0]) ?? position(ofChannel: 1)!
        let outRight = total < 2 ? outLeft : (position(ofChannel: pair[1]) ?? position(ofChannel: 2) ?? outLeft)
        let layout = TapIOLayout(tapLeft: tapLeft, tapRight: tapRight, outLeft: outLeft, outRight: outRight)
        log.notice("\(name, privacy: .public): layout \(layout.description, privacy: .public)")

        // Turn off every input stream that isn't the tap's, so a headset's mic isn't opened (which
        // would also move Bluetooth headphones to their low-quality two-way mode).
        guard !deviceInputs.isEmpty else { return (layout, nil) }
        let tapBuffers: Set<Int> = [tapLeft.buffer, tapRight.buffer]
        return (layout, inputs.indices.map { tapBuffers.contains($0) })
    }

    /// kAudioDevicePropertyIOProcStreamUsage (AudioHardware.h): "the number of streams detailed ...
    /// must include all the streams of that direction", and a stream marked off reaches the IOProc
    /// with a NULL buffer pointer.
    private func setInputUsage(_ on: [Bool], aggregate: AudioObjectID, procID: @escaping AudioDeviceIOProcID) {
        let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) ?? 12
        let size = max(MemoryLayout<AudioHardwareIOProcStreamUsage>.size, offset + on.count * MemoryLayout<UInt32>.size)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(procID, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(on.count)
        for (index, isOn) in on.enumerated() {
            raw.storeBytes(of: UInt32(isOn ? 1 : 0), toByteOffset: offset + index * MemoryLayout<UInt32>.size, as: UInt32.self)
        }
        var address = TapHAL.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let status = AudioObjectSetPropertyData(aggregate, &address, 0, nil, UInt32(size), raw)
        log.notice("\(self.spec.name, privacy: .public): kAudioDevicePropertyIOProcStreamUsage input \(on, privacy: .public) -> \(TapLog.status(status), privacy: .public)")
    }

    /// Built in a nonisolated static function and marked @Sendable, so it inherits no actor
    /// isolation: a closure isolated to the main actor would assert it is on the main thread when
    /// the IO thread calls it.
    private static func ioBlock(meters: TapMeters, layout: TapIOLayout) -> AudioDeviceIOBlock {
        let block: @Sendable (UnsafePointer<AudioTimeStamp>, UnsafePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>,
                              UnsafeMutablePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>) -> Void = {
            _, input, _, output, _ in
            meters.render(input: input, output: output, layout: layout)
        }
        return block
    }

    private func fail(_ step: String, _ status: OSStatus) {
        log.error("\(self.spec.name, privacy: .public): failed to \(step, privacy: .public): \(TapLog.status(status), privacy: .public)")
        tearDown(reportStopped: false)
        onState(.failed(step: step, status: status))
    }

    // MARK: Teardown, on `queue`, in reverse order of setup

    private func tearDown(reportStopped: Bool = true) {
        let name = spec.name
        let hadAnything = ioProcID != nil || aggregateID != kAudioObjectUnknown || tapID != kAudioObjectUnknown
        if let procID = ioProcID {
            if isStarted {
                let status = AudioDeviceStop(aggregateID, procID)
                log.notice("\(name, privacy: .public): AudioDeviceStop -> \(TapLog.status(status), privacy: .public)")
                isStarted = false
            }
            let status = AudioDeviceDestroyIOProcID(aggregateID, procID)
            log.notice("\(name, privacy: .public): AudioDeviceDestroyIOProcID -> \(TapLog.status(status), privacy: .public)")
            ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyAggregateDevice(aggregateID)
            log.notice("\(name, privacy: .public): AudioHardwareDestroyAggregateDevice -> \(TapLog.status(status), privacy: .public)")
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyProcessTap(tapID)
            log.notice("\(name, privacy: .public): AudioHardwareDestroyProcessTap -> \(TapLog.status(status), privacy: .public)")
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        if reportStopped {
            if hadAnything { log.notice("\(name, privacy: .public): stopped") }
            onState(.stopped)
        }
    }
}
