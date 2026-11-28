import CoreAudio
import Foundation
import os

/// A step of a tap's setup that failed, with the HAL's status.
public struct TapFailure: Error, Sendable, Equatable {
    public var step: String
    public var status: OSStatus
}

/// The HAL objects behind one tap, shared by the volume sessions and recordings: a process tap, a
/// private aggregate device with a clock device as its main sub-device and the tap in its tap
/// list, and an IOProc. Not thread-safe: each owner drives it from one serial queue.
final class TapChain {
    struct Config {
        /// For logs and the aggregate's name.
        var name: String
        var processObjectIDs: [AudioObjectID]
        var muteBehavior: CATapMuteBehavior
        /// The device whose clock runs the aggregate: where a volume tap plays, or the output a
        /// recording is clocked from.
        var clockDeviceID: AudioObjectID
        var clockDeviceUID: String
        /// The tapped apps play on another device than the clock.
        var followsClock: Bool
        var aggregateUID: String
        var aggregateName: String
    }

    /// The aggregate's streams as the IOProc will see them.
    struct Streams {
        /// Channels per buffer, in IOProc order.
        var inputs: [Int]
        var outputs: [Int]
        /// The clock device's own input streams, which come into the aggregate alongside the tap's.
        var deviceInputs: [Int]
        var inputFormats: [TapFormat]
        var outputFormats: [TapFormat]
        var inputASBDs: [AudioStreamBasicDescription]
        var rate: Double
        var bufferFrames: UInt32
    }

    let config: Config
    let log: Logger
    private(set) var tapFormat = TapFormat(AudioStreamBasicDescription())
    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    private(set) var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private(set) var ioProcID: AudioDeviceIOProcID?
    private(set) var isStarted = false

    init(config: Config, log: Logger) {
        self.config = config
        self.log = log
    }

    var hasObjects: Bool { ioProcID != nil || aggregateID != kAudioObjectUnknown || tapID != kAudioObjectUnknown }

    /// Creates the tap and the aggregate. On failure, whatever was created is torn down.
    func build() throws(TapFailure) {
        let name = config.name
        log.notice("\(name, privacy: .public): start, processes \(self.config.processObjectIDs, privacy: .public), destination \(self.config.clockDeviceUID, privacy: .public) (\(self.config.clockDeviceID, privacy: .public)), follow clock \(self.config.followsClock, privacy: .public), \(self.config.muteBehavior == .unmuted ? "listening" : "muting", privacy: .public)")

        // CATapDescription.h: a stereo mixdown of the given process objects ("Mono sources will be
        // duplicated in both right and left channels"). mutedWhenTapped: "captured by the tap and
        // also sent to the audio hardware until the tap is read by another audio client", so if
        // Patchbay stops reading or quits, the app is heard on its own device again. unmuted:
        // "captured by the tap and also sent to the audio hardware", for recording.
        // privateTap: "only visible to the client process that created the tap".
        let description = CATapDescription(stereoMixdownOfProcesses: config.processObjectIDs)
        description.name = "Patchbay: \(name)"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = config.muteBehavior

        // AudioHardwareTapping.h, macOS 14.2.
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        log.notice("\(name, privacy: .public): AudioHardwareCreateProcessTap -> \(TapLog.status(status), privacy: .public), tap \(tap, privacy: .public)")
        guard status == noErr, tap != kAudioObjectUnknown else { throw fail("create tap", status) }
        tapID = tap

        // kAudioTapPropertyUID and kAudioTapPropertyFormat (AudioHardware.h, Tap Object Properties).
        // The format is "the format of that data that will be accessible in any aggregate device
        // that contains the tap".
        let (uid, uidStatus) = TapHAL.string(tap, TapHAL.address(kAudioTapPropertyUID))
        let tapUID = uid ?? description.uuid.uuidString
        log.notice("\(name, privacy: .public): kAudioTapPropertyUID -> \(TapLog.status(uidStatus), privacy: .public), \(tapUID, privacy: .public)")
        let (asbd, formatStatus) = TapHAL.value(tap, TapHAL.address(kAudioTapPropertyFormat), initial: AudioStreamBasicDescription())
        tapFormat = TapFormat(asbd)
        log.notice("\(name, privacy: .public): kAudioTapPropertyFormat -> \(TapLog.status(formatStatus), privacy: .public), \(self.tapFormat.description, privacy: .public)")
        // Correct drift when the tap runs on another device's clock, and also when its rate differs
        // from the clock device's: then the samples have to be converted whatever the clocks do.
        let (clockRate, rateStatus) = TapHAL.value(config.clockDeviceID, TapHAL.address(kAudioDevicePropertyNominalSampleRate),
                                                   initial: Float64(0))
        let rateDiffers = formatStatus == noErr && rateStatus == noErr && abs(tapFormat.sampleRate - clockRate) > 0.5
        let drift = config.followsClock || rateDiffers
        log.notice("\(name, privacy: .public): destination rate \(clockRate, privacy: .public) (\(TapLog.status(rateStatus), privacy: .public)), tap rate \(self.tapFormat.sampleRate, privacy: .public), drift compensation \(drift, privacy: .public)")

        // The aggregate (AudioHardware.h, AudioAggregateDevice Constants). The clock device is the
        // main sub-device, so its clock runs the aggregate. The tap goes in the tap list; drift
        // compensation on the sub-tap resamples it when it runs on another device's clock.
        // Private: "private to the process that created it", and the tap auto start key requires it.
        // The header specifies CFNumbers for the flags, so they're Ints, not Bools (CFBoolean).
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: config.aggregateName,
            kAudioAggregateDeviceUIDKey: config.aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: config.clockDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceTapAutoStartKey: 1,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: config.clockDeviceUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: drift ? 1 : 0,
            ]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate)
        log.notice("\(name, privacy: .public): AudioHardwareCreateAggregateDevice -> \(TapLog.status(status), privacy: .public), device \(aggregate, privacy: .public), uid \(self.config.aggregateUID, privacy: .public)")
        guard status == noErr, aggregate != kAudioObjectUnknown else { throw fail("create aggregate", status) }
        aggregateID = aggregate
    }

    /// Reads the aggregate's stream layout and formats, and logs them.
    func readStreams() -> Streams {
        let name = config.name
        let aggregate = aggregateID
        // The headers don't say whether a new aggregate's streams exist the moment the create call
        // returns, so give it up to 200 ms. This is the owner's queue, never the IO thread.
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
        let (deviceInputs, devStatus) = TapHAL.bufferChannels(config.clockDeviceID, kAudioObjectPropertyScopeInput)
        let inASBDs = TapHAL.streamASBDs(aggregate, kAudioObjectPropertyScopeInput)
        let inFormats = inASBDs.map(TapFormat.init)
        let outFormats = TapHAL.streamASBDs(aggregate, kAudioObjectPropertyScopeOutput).map(TapFormat.init)
        let (rate, rateStatus) = TapHAL.value(aggregate, TapHAL.address(kAudioDevicePropertyNominalSampleRate), initial: Float64(0))
        let (frames, framesStatus) = TapHAL.value(aggregate, TapHAL.address(kAudioDevicePropertyBufferFrameSize), initial: UInt32(0))
        log.notice("\(name, privacy: .public): aggregate input buffers \(inputs, privacy: .public) (\(TapLog.status(inStatus), privacy: .public)), output buffers \(outputs, privacy: .public) (\(TapLog.status(outStatus), privacy: .public)), destination input buffers \(deviceInputs, privacy: .public) (\(TapLog.status(devStatus), privacy: .public))")
        log.notice("\(name, privacy: .public): aggregate input formats \(inFormats.map(\.description), privacy: .public), output formats \(outFormats.map(\.description), privacy: .public), rate \(rate, privacy: .public) (\(TapLog.status(rateStatus), privacy: .public)), buffer \(frames, privacy: .public) frames (\(TapLog.status(framesStatus), privacy: .public))")
        return Streams(inputs: inputs, outputs: outputs, deviceInputs: deviceInputs, inputFormats: inFormats,
                       outputFormats: outFormats, inputASBDs: inASBDs, rate: rate, bufferFrames: frames)
    }

    /// Where the tap's left and right channels are in the input list, and which input buffers are
    /// the tap's.
    ///
    /// The aggregate's input list holds the clock device's own input streams as well as the tap's
    /// (AirPods have a mic). The headers don't say in which order. The aggregate's stream order
    /// follows its sub-device list, taps aren't sub-devices, so this assumes they come after: the
    /// tap is the last stream(s). The supervised test checks it on a device with inputs.
    static func tapChannels(_ streams: Streams) -> (left: TapChannel, right: TapChannel, buffers: Set<Int>)? {
        let inputs = streams.inputs
        guard !inputs.isEmpty else { return nil }
        let first = streams.deviceInputs.count < inputs.count ? streams.deviceInputs.count : inputs.count - 1
        let left = TapChannel(buffer: first, channel: 0)
        let right: TapChannel
        if inputs[first] >= 2 {
            right = TapChannel(buffer: first, channel: 1)
        } else if first + 1 < inputs.count, inputs[first + 1] == 1 {
            right = TapChannel(buffer: first + 1, channel: 0)
        } else {
            right = left
        }
        return (left, right, [left.buffer, right.buffer])
    }

    /// Creates the IOProc, sets which streams it uses, and starts IO.
    ///
    /// - Parameters:
    ///   - inputsOn: per input stream, or nil to leave them all on.
    ///   - outputsOn: per output stream, or nil to leave them all on.
    func start(block: @escaping AudioDeviceIOBlock, inputsOn: [Bool]?, outputsOn: [Bool]?, cycles: () -> UInt64) throws(TapFailure) {
        let name = config.name
        var procID: AudioDeviceIOProcID?
        // A nil queue: "the IOBlock will be directly invoked" on the HAL's IO thread.
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil, block)
        log.notice("\(name, privacy: .public): AudioDeviceCreateIOProcIDWithBlock -> \(TapLog.status(status), privacy: .public)")
        guard status == noErr, let procID else { throw fail("create IOProc", status) }
        ioProcID = procID

        if let inputsOn { setUsage(inputsOn, scope: kAudioObjectPropertyScopeInput, procID: procID) }
        if let outputsOn { setUsage(outputsOn, scope: kAudioObjectPropertyScopeOutput, procID: procID) }

        // Timed, to settle whether tap auto start makes this call wait for the app's first audio.
        let before = DispatchTime.now()
        status = AudioDeviceStart(aggregateID, procID)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - before.uptimeNanoseconds) / 1_000_000
        let soFar = cycles()
        log.notice("\(name, privacy: .public): AudioDeviceStart -> \(TapLog.status(status), privacy: .public) after \(ms, format: .fixed(precision: 1), privacy: .public) ms, \(soFar, privacy: .public) IO cycles so far")
        guard status == noErr else { throw fail("start", status) }
        isStarted = true
    }

    /// kAudioDevicePropertyIOProcStreamUsage (AudioHardware.h): "the number of streams detailed ...
    /// must include all the streams of that direction", and a stream marked off reaches the IOProc
    /// with a NULL buffer pointer.
    private func setUsage(_ on: [Bool], scope: AudioObjectPropertyScope, procID: @escaping AudioDeviceIOProcID) {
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
        var address = TapHAL.address(kAudioDevicePropertyIOProcStreamUsage, scope)
        let status = AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(size), raw)
        let direction = scope == kAudioObjectPropertyScopeInput ? "input" : "output"
        log.notice("\(self.config.name, privacy: .public): kAudioDevicePropertyIOProcStreamUsage \(direction, privacy: .public) \(on, privacy: .public) -> \(TapLog.status(status), privacy: .public)")
    }

    /// Logs the failure and tears down what was created, returning the error to throw.
    func fail(_ step: String, _ status: OSStatus) -> TapFailure {
        log.error("\(self.config.name, privacy: .public): failed to \(step, privacy: .public): \(TapLog.status(status), privacy: .public)")
        tearDown()
        return TapFailure(step: step, status: status)
    }

    /// In reverse order of setup. AudioDeviceStop comes first, so the IOProc is no longer called
    /// once the objects it reads are gone.
    func tearDown() {
        let name = config.name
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
    }
}
