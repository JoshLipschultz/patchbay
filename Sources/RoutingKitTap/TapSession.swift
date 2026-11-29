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
    /// Mute the app at its own device while tapped, so Patchbay's copy is the one heard. Off for a
    /// tap that only listens: it leaves the app alone and should play at gain 0.
    public var mutesApp: Bool
    /// Supervised tests only (`-tapTestFailRebuild`): fail before creating anything, so the
    /// path that keeps the session being replaced can run on demand.
    public var failsForTesting = false

    public init(key: String, name: String, processObjectIDs: [AudioObjectID], destinationID: AudioObjectID,
                destinationUID: String, followsClock: Bool, mutesApp: Bool) {
        self.key = key
        self.name = name
        self.processObjectIDs = processObjectIDs
        self.destinationID = destinationID
        self.destinationUID = destinationUID
        self.followsClock = followsClock
        self.mutesApp = mutesApp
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
    /// Touched only on `queue`. That serial queue is why this class is @unchecked Sendable.
    private var chain: TapChain?

    /// `hold` starts the session silent: it reads the tap (which mutes the app at its own device,
    /// when `spec.mutesApp`) but plays nothing until `meters.setHold(false)`. Used to replace a
    /// session without a gap.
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
        if spec.failsForTesting {
            log.notice("\(self.spec.name, privacy: .public): failing on purpose for the test")
            onState(.failed(step: "test failure", status: kAudioHardwareUnspecifiedError))
            return
        }
        let chain = TapChain(config: .init(
            name: spec.name, processObjectIDs: spec.processObjectIDs, muteBehavior: spec.mutesApp ? .mutedWhenTapped : .unmuted,
            clockDeviceID: spec.destinationID, clockDeviceUID: spec.destinationUID, followsClock: spec.followsClock,
            aggregateUID: aggregateUID, aggregateName: "Patchbay tap for \(spec.name)"), log: log)
        self.chain = chain
        do {
            try chain.build()
            let (layout, usage) = try makeLayout(chain)
            let meters = self.meters
            try chain.start(block: Self.ioBlock(meters: meters, layout: layout), inputsOn: usage, outputsOn: nil,
                            cycles: { meters.cycleCount })
            onState(.running(tap: chain.tapFormat, layout: layout))
        } catch {
            self.chain = nil
            onState(.failed(step: error.step, status: error.status))
        }
    }

    /// Works out where the tap and the output channels are in the IOProc's buffer lists, and
    /// which input streams to turn off.
    private func makeLayout(_ chain: TapChain) throws(TapFailure) -> (TapIOLayout, [Bool]?) {
        let name = spec.name
        let streams = chain.readStreams()
        let (stereo, stereoStatus) = TapHAL.array(spec.destinationID,
                                                  TapHAL.address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput),
                                                  UInt32.self)
        log.notice("\(name, privacy: .public): preferred stereo \(stereo, privacy: .public) (\(TapLog.status(stereoStatus), privacy: .public))")
        let outputs = streams.outputs
        guard let tap = TapChain.tapChannels(streams) else { throw chain.fail("find the tap stream", kAudioHardwareUnspecifiedError) }
        guard !outputs.isEmpty, outputs.contains(where: { $0 > 0 }) else {
            throw chain.fail("find the output stream", kAudioHardwareUnspecifiedError)
        }
        // The IO block reads and writes Float32 only. The IOProc side of a mixable stream is
        // Float32 on macOS; anything else (a non-mixable stream) would need conversion.
        if streams.inputFormats.contains(where: { !$0.isFloat32 }) || streams.outputFormats.contains(where: { !$0.isFloat32 }) {
            throw chain.fail("check the formats", kAudioDeviceUnsupportedFormatError)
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
        let layout = TapIOLayout(tapLeft: tap.left, tapRight: tap.right, outLeft: outLeft, outRight: outRight)
        log.notice("\(name, privacy: .public): layout \(layout.description, privacy: .public)")

        // Turn off every input stream that isn't the tap's, so a headset's mic isn't opened (which
        // would also move Bluetooth headphones to their low-quality two-way mode).
        guard !streams.deviceInputs.isEmpty else { return (layout, nil) }
        return (layout, streams.inputs.indices.map { tap.buffers.contains($0) })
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

    // MARK: Teardown, on `queue`, in reverse order of setup

    private func tearDown() {
        if let chain, chain.hasObjects {
            chain.tearDown()
            log.notice("\(self.spec.name, privacy: .public): stopped")
        }
        chain = nil
        onState(.stopped)
    }
}
