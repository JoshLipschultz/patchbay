import CoreAudio
import Foundation
import os
import RoutingKit
import Synchronization

/// What one recording taps, and the device that clocks it.
public struct RecordingSpec: Sendable, Hashable {
    /// The apps' names, for logs and the aggregate's name.
    public var name: String
    public var processObjectIDs: [AudioObjectID]
    public var clockDeviceID: AudioObjectID
    public var clockDeviceUID: String
    /// The apps play on another device than the clock.
    public var followsClock: Bool

    public init(name: String, processObjectIDs: [AudioObjectID], clockDeviceID: AudioObjectID,
                clockDeviceUID: String, followsClock: Bool) {
        self.name = name
        self.processObjectIDs = processObjectIDs
        self.clockDeviceID = clockDeviceID
        self.clockDeviceUID = clockDeviceUID
        self.followsClock = followsClock
    }
}

public enum RecordingEvent: Sendable, Equatable {
    /// A tap is running into the file: its own format, and the format the IOProc writes.
    case tapping(tap: TapFormat, written: TapFormat)
    /// No tap runs, the file stays open for more.
    case paused
    /// A tap couldn't be set up. The file, if it exists, is kept open; the controller decides.
    case failed(TapFailure)
    /// The recording can't continue, for this reason. The file is finished.
    case ended(String)
    /// The file is closed: frames accepted by the writer, and ExtAudioFileDispose's status.
    case finished(frames: UInt64, status: OSStatus, removedEmpty: Bool)
}

/// Peak and timing from the IO thread. Atomics only, as in `TapMeters`.
public final class RecordingMeters: Sendable {
    private let peak = Atomic<UInt32>(0)
    private let cycles = Atomic<UInt64>(0)
    private let audibleCycles = Atomic<UInt64>(0)
    /// Host times of the first and latest IO cycles, to compare the file's length with real time.
    private let firstHostTime = Atomic<UInt64>(0)
    private let lastHostTime = Atomic<UInt64>(0)

    public init() {}

    public struct Reading: Sendable, Equatable {
        public var peak: Float
        public var cycles: UInt64
        public var audibleCycles: UInt64
        /// Seconds between the first and latest IO cycle.
        public var ioSeconds: Double
    }

    public var cycleCount: UInt64 { cycles.load(ordering: .relaxed) }

    /// Takes the peak since the last read.
    public func read() -> Reading {
        let first = firstHostTime.load(ordering: .relaxed), last = lastHostTime.load(ordering: .relaxed)
        let seconds = first > 0 && last > first ? Double(AudioConvertHostTimeToNanos(last - first)) / 1e9 : 0
        return Reading(peak: Float(bitPattern: peak.exchange(0, ordering: .relaxed)), cycles: cycles.load(ordering: .relaxed),
                       audibleCycles: audibleCycles.load(ordering: .relaxed), ioSeconds: seconds)
    }

    @inline(__always)
    func cycle(hostTime: UInt64, peak value: Float) {
        cycles.wrappingAdd(1, ordering: .relaxed)
        if hostTime > 0 {
            _ = firstHostTime.compareExchange(expected: 0, desired: hostTime, ordering: .relaxed)
            lastHostTime.store(hostTime, ordering: .relaxed)
        }
        if value > 0 { audibleCycles.wrappingAdd(1, ordering: .relaxed) }
        guard value.isFinite else { return }
        let bits = value.bitPattern
        var current = peak.load(ordering: .relaxed)
        while bits > current {
            let (exchanged, original) = peak.compareExchange(expected: current, desired: bits, ordering: .relaxed)
            if exchanged { return }
            current = original
        }
    }
}

/// One recording: an unmuted process tap of the chosen apps, mixed down to stereo, in a private
/// aggregate clocked by an output device, and an IOProc that hands the tap's buffers to a
/// `RecordingFile`. The apps play as usual; the recording only reads.
///
/// When the apps' processes change, the tap is rebuilt and the new one appends to the same file:
/// the old chain is stopped before the new one starts, on this session's serial queue, so only one
/// IO thread ever writes the file. That leaves a splice of the setup time (tens of milliseconds)
/// rather than an overlap; ExtAudioFileWriteAsync can't take two writers at once, and processes
/// change rarely (a helper starting or quitting, usually as playback starts or stops). The clock
/// device stays the same for the whole recording, so every tap delivers the same format; if a
/// rebuilt tap's format differs anyway, the recording ends rather than mixing formats in one file.
public final class RecordingSession: @unchecked Sendable {
    public let url: URL
    public let format: RecordingFormat
    public let meters = RecordingMeters()
    public let counters = RecordingCounters()

    private let queue: DispatchQueue
    private let log = TapLog.recording
    private let onEvent: @Sendable (RecordingEvent) -> Void
    private let aggregateUIDPrefix: String

    // Touched only on `queue`, which is why this class is @unchecked Sendable.
    private var chain: TapChain?
    private var file: RecordingFile?
    /// For a tap delivered as two mono buffers: a two-buffer list made at setup, filled in by the IO
    /// block. Freed after the chain is stopped.
    private var splitList: UnsafeMutableAudioBufferListPointer?
    private var isFinished = false

    public init(url: URL, format: RecordingFormat, aggregateUIDPrefix: String,
                onEvent: @escaping @Sendable (RecordingEvent) -> Void) {
        self.url = url
        self.format = format
        self.aggregateUIDPrefix = aggregateUIDPrefix
        self.onEvent = onEvent
        queue = DispatchQueue(label: "local.patchbay.recording.\(url.lastPathComponent)", qos: .userInitiated)
    }

    /// Taps the spec's processes into the file, replacing any tap that runs now.
    public func tap(_ spec: RecordingSpec) {
        queue.async { self.startChain(spec) }
    }

    /// Stops tapping and keeps the file open, while none of the apps runs.
    public func pause() {
        queue.async {
            guard !self.isFinished else { return }
            self.stopChain()
            self.onEvent(.paused)
        }
    }

    /// Stops tapping and finishes the file. Pass a group to wait for several when quitting.
    public func stop(group: DispatchGroup? = nil) {
        group?.enter()
        queue.async {
            self.finish(reason: nil)
            group?.leave()
        }
    }

    // MARK: On `queue`

    private func startChain(_ spec: RecordingSpec) {
        guard !isFinished else { return }
        stopChain()
        let chain = TapChain(config: .init(
            name: spec.name, processObjectIDs: spec.processObjectIDs, muteBehavior: .unmuted,
            clockDeviceID: spec.clockDeviceID, clockDeviceUID: spec.clockDeviceUID, followsClock: spec.followsClock,
            aggregateUID: aggregateUIDPrefix + UUID().uuidString, aggregateName: "Patchbay recording of \(spec.name)"),
            log: log)
        do throws(TapFailure) {
            try chain.build()
            let streams = chain.readStreams()
            guard let tap = TapChain.tapChannels(streams) else {
                throw chain.fail("find the tap stream", kAudioHardwareUnspecifiedError)
            }
            // What the IOProc is handed for the tap, which is what the file is written from. Its rate
            // is the aggregate's: every buffer in one IO cycle covers the same stretch of time, so the
            // tap arrives at the aggregate's nominal rate, converted by the sub-tap's drift
            // compensation. Seen on a real Mac: a 48 kHz tap in an aggregate clocked by 88.2 kHz
            // speakers delivered 88,352 frames a second while the tap stream's own format still
            // said 48 kHz, so trusting the stream format wrote a file that played 1.84x too slowly.
            let streamASBD = tap.left.buffer < streams.inputASBDs.count ? streams.inputASBDs[tap.left.buffer] : nil
            let rate = streams.rate > 0 ? streams.rate : (streamASBD?.mSampleRate ?? chain.tapFormat.sampleRate)
            let split = tap.left.buffer != tap.right.buffer
            let channels = split ? 2 : UInt32(max(1, streams.inputs[tap.left.buffer]))
            let client = RecordingFile.float32(rate: rate, channels: channels, interleaved: !split)
            if let streamASBD, !TapFormat(streamASBD).isFloat32 {
                throw chain.fail("check the tap format", kAudioDeviceUnsupportedFormatError)
            }
            log.notice("\(spec.name, privacy: .public): tap format \(chain.tapFormat.description, privacy: .public), written as \(TapFormat(client).description, privacy: .public), tap buffers \(tap.buffers.sorted(), privacy: .public)")

            let file: RecordingFile
            if let existing = self.file {
                guard Self.same(existing.clientFormat, client) else {
                    chain.tearDown()
                    finish(reason: "The apps' audio changed format, so the recording was ended. What came before is saved.")
                    return
                }
                file = existing
                log.notice("\(spec.name, privacy: .public): appending to \(self.url.path, privacy: .public)")
            } else {
                do {
                    file = try RecordingFile(url: url, format: format, clientFormat: client, counters: counters, log: log)
                } catch {
                    chain.tearDown()
                    onEvent(.failed(error))
                    return
                }
                self.file = file
                log.notice("\(spec.name, privacy: .public): recording to \(self.url.path, privacy: .public)")
            }

            if split {
                let list = AudioBufferList.allocate(maximumBuffers: 2)
                list.count = 2
                splitList = list
            }
            let block = Self.ioBlock(file: file, meters: meters, left: tap.left, right: tap.right, split: splitList)
            // Only the tap's input streams on: the clock device's mic stays closed. Its outputs stay
            // on and get the zeroed buffers the HAL hands every IOProc, which plays nothing.
            let inputsOn = streams.deviceInputs.isEmpty ? nil : streams.inputs.indices.map { tap.buffers.contains($0) }
            let meters = self.meters
            try chain.start(block: block, inputsOn: inputsOn, outputsOn: nil, cycles: { meters.cycleCount })
            self.chain = chain
            onEvent(.tapping(tap: chain.tapFormat, written: TapFormat(client)))
        } catch {
            freeSplitList()
            onEvent(.failed(error))
        }
    }

    private func stopChain() {
        if let chain, chain.hasObjects {
            chain.tearDown()
            log.notice("\(chain.config.name, privacy: .public): tap stopped")
        }
        chain = nil
        freeSplitList()
    }

    private func freeSplitList() {
        if let list = splitList {
            free(list.unsafeMutablePointer)
            splitList = nil
        }
    }

    private func finish(reason: String?) {
        guard !isFinished else { return }
        isFinished = true
        stopChain()
        guard let file else {
            if let reason { onEvent(.ended(reason)) }
            onEvent(.finished(frames: 0, status: noErr, removedEmpty: false))
            return
        }
        let status = file.close()
        self.file = nil
        let frames = counters.snapshot().framesWritten
        // A recording that never got a sample isn't one: remove the empty file this session made,
        // rather than leave a zero-length file in the folder.
        var removed = false
        if frames == 0, (try? FileManager.default.removeItem(at: url)) != nil { removed = true }
        let (contents, readStatus) = RecordingFile.readBack(url)
        if let contents {
            log.notice("\(self.url.lastPathComponent, privacy: .public): read back \(contents.frames, privacy: .public) frames, \(contents.duration, format: .fixed(precision: 3), privacy: .public) s, \(contents.format.description, privacy: .public)")
        } else if !removed {
            log.error("\(self.url.lastPathComponent, privacy: .public): reading back failed: \(TapLog.status(readStatus), privacy: .public)")
        }
        if let reason { onEvent(.ended(reason)) }
        onEvent(.finished(frames: frames, status: status, removedEmpty: removed))
    }

    private static func same(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate && a.mChannelsPerFrame == b.mChannelsPerFrame && a.mFormatFlags == b.mFormatFlags
            && a.mBitsPerChannel == b.mBitsPerChannel
    }

    /// Hands the tap's buffers, and only those, to the writer, and measures the peak. Real-time
    /// safe: a stack AudioBufferList for an interleaved tap, or the list made at setup for a split
    /// one; atomics; and ExtAudioFileWriteAsync, lock-free once primed. Built nonisolated and
    /// @Sendable so it carries no actor isolation check.
    private static func ioBlock(file: RecordingFile, meters: RecordingMeters, left: TapChannel, right: TapChannel,
                                split: UnsafeMutableAudioBufferListPointer?) -> AudioDeviceIOBlock {
        let splitList = SendableBufferList(list: split)
        let block: @Sendable (UnsafePointer<AudioTimeStamp>, UnsafePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>,
                              UnsafeMutablePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>) -> Void = {
            now, input, _, _, _ in
            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard left.buffer < inList.count, right.buffer < inList.count else {
                meters.cycle(hostTime: now.pointee.mHostTime, peak: 0)
                return
            }
            let l = inList[left.buffer]
            let channels = Int(l.mNumberChannels)
            guard let data = l.mData, channels > 0 else {
                meters.cycle(hostTime: now.pointee.mHostTime, peak: 0)
                return
            }
            let frames = Int(l.mDataByteSize) / (MemoryLayout<Float32>.size * channels)
            let samples = data.assumingMemoryBound(to: Float32.self)
            var peak: Float = 0
            for i in 0..<(frames * channels) { peak = max(peak, abs(samples[i])) }

            if let list = splitList.list {
                let r = inList[right.buffer]
                guard let rightData = r.mData else {
                    meters.cycle(hostTime: now.pointee.mHostTime, peak: peak)
                    return
                }
                let rightSamples = rightData.assumingMemoryBound(to: Float32.self)
                for i in 0..<frames { peak = max(peak, abs(rightSamples[i])) }
                list[0] = l
                list[1] = r
                file.write(frames: UInt32(frames), buffers: list.unsafePointer)
            } else {
                var one = AudioBufferList(mNumberBuffers: 1, mBuffers: l)
                file.write(frames: UInt32(frames), buffers: &one)
            }
            meters.cycle(hostTime: now.pointee.mHostTime, peak: peak)
        }
        return block
    }
}

/// The preallocated list, captured by the IO block. Only that block writes it, and only while the
/// chain runs; the session frees it after stopping the chain.
private struct SendableBufferList: @unchecked Sendable {
    let list: UnsafeMutableAudioBufferListPointer?
}
