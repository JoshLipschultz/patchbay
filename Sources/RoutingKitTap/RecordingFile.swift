import AudioToolbox
import CoreAudio
import Foundation
import os
import RoutingKit
import Synchronization

/// Writes a recording from the IO thread, with ExtAudioFileWriteAsync.
///
/// Why that rather than a ring buffer of our own: ExtendedAudioFile.h documents it for exactly
/// this. It "Writes the provided buffer list to an internal ring buffer and notifies an internal
/// thread to perform the write at a later time", and once initialised by a call "with 0 frames
/// and null buffer in a non-time-critical context ... subsequent calls are very efficient and do
/// not take locks; thus this may be used to write to a file from a realtime thread". The AAC
/// encoding and the disk writes then happen on its thread, not the IO thread. What it gives up is
/// precise accounting: a full ring comes back as kExtAudioFileError_AsyncWriteBufferOverflow ("an
/// async write could not be completed in time"), and "Errors may occur after this call has
/// returned", so a count of failed writes is the best available measure of dropped audio.
///
/// One thread writes at a time. `close()` is called off the IO thread, after the IOProc is stopped,
/// and still waits for any write in flight before ExtAudioFileDispose.
public final class RecordingFile: @unchecked Sendable {
    public let url: URL
    public let format: RecordingFormat
    /// The format the writes are in: the tap's samples as the IOProc is handed them.
    public let clientFormat: AudioStreamBasicDescription
    /// The format on disk.
    public let fileFormat: AudioStreamBasicDescription
    public let counters: RecordingCounters

    private let file: ExtAudioFileRef
    private let log: Logger
    // `@unchecked Sendable`: `file` is used by the one writing thread while `writing` is set and
    // disposed only once `close()` has seen no write in flight.
    private let writing = Atomic<Bool>(true)
    private let inFlight = Atomic<Bool>(false)
    private let closed = Atomic<Bool>(false)

    /// Creates the file, refusing to replace one that exists, and primes the async writer.
    public init(url: URL, format: RecordingFormat, clientFormat: AudioStreamBasicDescription,
                counters: RecordingCounters = RecordingCounters(), log: Logger = TapLog.recording) throws(TapFailure) {
        self.url = url
        self.format = format
        self.clientFormat = clientFormat
        self.counters = counters
        self.log = log
        let name = url.lastPathComponent

        var onDisk = Self.fileFormat(for: format, client: clientFormat)
        fileFormat = onDisk
        let type: AudioFileTypeID = format == .wav ? kAudioFileWAVEType : kAudioFileM4AType
        var ref: ExtAudioFileRef?
        // Flags 0, not kAudioFileFlags_EraseFile: "If not set, then the CreateURL call will fail if
        // the file already exists" (AudioFile.h). The unique name is the check; this is the backstop.
        var status = ExtAudioFileCreateWithURL(url as CFURL, type, &onDisk, nil, 0, &ref)
        log.notice("\(name, privacy: .public): ExtAudioFileCreateWithURL \(format.rawValue, privacy: .public) \(TapFormat(onDisk).description, privacy: .public) -> \(TapLog.status(status), privacy: .public)")
        guard status == noErr, let ref else { throw TapFailure(step: "create the file", status: status) }
        file = ref

        // kExtAudioFileProperty_ClientDataFormat: "The format must be linear PCM", and setting it
        // on an AAC file is what creates the encoder.
        var client = clientFormat
        status = ExtAudioFileSetProperty(ref, kExtAudioFileProperty_ClientDataFormat,
                                         UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client)
        log.notice("\(name, privacy: .public): kExtAudioFileProperty_ClientDataFormat \(TapFormat(client).description, privacy: .public) -> \(TapLog.status(status), privacy: .public)")
        guard status == noErr else {
            discard()
            throw TapFailure(step: "set the recording format", status: status)
        }

        // The priming call: "You can call this with 0 frames and null buffer in a non-time-critical
        // context to initialize the asynchronous mechanism."
        status = ExtAudioFileWriteAsync(ref, 0, nil)
        log.notice("\(name, privacy: .public): ExtAudioFileWriteAsync 0 frames (priming) -> \(TapLog.status(status), privacy: .public)")
        guard status == noErr else {
            discard()
            throw TapFailure(step: "prepare the writer", status: status)
        }
    }

    /// For a failed init: every property is set by then, so `deinit` runs after the throw and must
    /// not dispose the file a second time.
    private func discard() {
        closed.store(true, ordering: .sequentiallyConsistent)
        ExtAudioFileDispose(file)
        try? FileManager.default.removeItem(at: url)
    }

    deinit {
        if !closed.load(ordering: .sequentiallyConsistent) { ExtAudioFileDispose(file) }
    }

    /// AAC runs at the common rates; a tap at 88.2 or 176.4 kHz is written at 44.1, one at 96 or
    /// 192 kHz at 48, and ExtAudioFile converts. WAV keeps the tap's rate and samples as they are.
    static func fileFormat(for format: RecordingFormat, client: AudioStreamBasicDescription) -> AudioStreamBasicDescription {
        let channels = max(1, client.mChannelsPerFrame)
        switch format {
        case .wav:
            return AudioStreamBasicDescription(
                mSampleRate: client.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4 * channels, mFramesPerPacket: 1, mBytesPerFrame: 4 * channels,
                mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
        case .m4a:
            let rate = client.mSampleRate
            let aacRate: Double = [16_000, 22_050, 24_000, 32_000, 44_100, 48_000].contains(rate) ? rate
                : (rate.truncatingRemainder(dividingBy: 44_100) == 0 ? 44_100 : 48_000)
            return AudioStreamBasicDescription(
                mSampleRate: aacRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
                mFramesPerPacket: 0, mBytesPerFrame: 0, mChannelsPerFrame: min(channels, 2), mBitsPerChannel: 0, mReserved: 0)
        }
    }

    /// Float32 interleaved PCM, as a tap stream reaches the IOProc. For tests and as a fallback.
    public static func float32(rate: Double, channels: UInt32, interleaved: Bool = true) -> AudioStreamBasicDescription {
        let perFrame: UInt32 = interleaved ? 4 * channels : 4
        return AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | (interleaved ? 0 : kAudioFormatFlagIsNonInterleaved),
            mBytesPerPacket: perFrame, mFramesPerPacket: 1, mBytesPerFrame: perFrame, mChannelsPerFrame: channels,
            mBitsPerChannel: 32, mReserved: 0)
    }

    // MARK: IO thread

    /// Hands one IO cycle of tap audio to the async writer. No allocation, no locks: atomics and
    /// one call that the header documents as lock-free once primed.
    @inline(__always)
    public func write(frames: UInt32, buffers: UnsafePointer<AudioBufferList>) {
        guard frames > 0 else { return }
        // Dekker-style with `close()`: either close sees this write in flight and waits, or this
        // sees `writing` already off and doesn't touch the file.
        inFlight.store(true, ordering: .sequentiallyConsistent)
        defer { inFlight.store(false, ordering: .sequentiallyConsistent) }
        guard writing.load(ordering: .sequentiallyConsistent) else { return }
        let status = ExtAudioFileWriteAsync(file, frames, buffers)
        counters.recordWrite(frames: frames, status: status)
    }

    // MARK: Off the IO thread

    /// Stops accepting writes, waits for one in flight, and disposes the file, which flushes the
    /// pending writes and finishes the header ("Pending writes are not guaranteed to be flushed to
    /// disk until ExtAudioFileDispose is called"). Returns the dispose status.
    @discardableResult
    public func close() -> OSStatus {
        guard !closed.exchange(true, ordering: .sequentiallyConsistent) else { return noErr }
        writing.store(false, ordering: .sequentiallyConsistent)
        // No cap on the wait: the IOProc is stopped before this is called, so a write in flight
        // is one call finishing. Disposing under it would free the file while it's in use.
        var waited = 0
        while inFlight.load(ordering: .sequentiallyConsistent) {
            Thread.sleep(forTimeInterval: 0.001)
            waited += 1
            if waited == 1_000 { log.error("\(self.url.lastPathComponent, privacy: .public): a write has been in flight for 1 s; still waiting before closing") }
        }
        let status = ExtAudioFileDispose(file)
        let c = counters.snapshot()
        log.notice("\(self.url.lastPathComponent, privacy: .public): ExtAudioFileDispose -> \(TapLog.status(status), privacy: .public), \(c.framesWritten, privacy: .public) frames written, \(c.failedWrites, privacy: .public) failed writes (\(c.droppedFrames, privacy: .public) frames), last error \(TapLog.status(c.lastError), privacy: .public)")
        return status
    }

    /// What a finished file holds, read back from disk.
    public struct Contents: Sendable, Equatable {
        public var frames: Int64
        public var format: TapFormat
        public var formatID: AudioFormatID
        public var duration: Double { format.sampleRate > 0 ? Double(frames) / format.sampleRate : 0 }
    }

    /// Opens a file and reads its length and format (kExtAudioFileProperty_FileLengthFrames, which
    /// for AAC accounts for the encoder's priming and remainder frames).
    public static func readBack(_ url: URL) -> (Contents?, OSStatus) {
        var ref: ExtAudioFileRef?
        var status = ExtAudioFileOpenURL(url as CFURL, &ref)
        guard status == noErr, let ref else { return (nil, status) }
        defer { ExtAudioFileDispose(ref) }
        var frames: Int64 = 0
        var size = UInt32(MemoryLayout<Int64>.size)
        status = ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileLengthFrames, &size, &frames)
        guard status == noErr else { return (nil, status) }
        var asbd = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileDataFormat, &size, &asbd)
        guard status == noErr else { return (nil, status) }
        return (Contents(frames: frames, format: TapFormat(asbd), formatID: asbd.mFormatID), noErr)
    }
}

/// Counters the IO thread keeps while writing. Atomics only.
public final class RecordingCounters: Sendable {
    public init() {}

    private let frames = Atomic<UInt64>(0)
    private let failed = Atomic<UInt64>(0)
    private let dropped = Atomic<UInt64>(0)
    private let lastError = Atomic<Int32>(0)

    public struct Snapshot: Sendable, Equatable {
        public var framesWritten: UInt64
        public var failedWrites: UInt64
        public var droppedFrames: UInt64
        public var lastError: OSStatus
    }

    @inline(__always)
    func recordWrite(frames count: UInt32, status: OSStatus) {
        if status == noErr {
            frames.wrappingAdd(UInt64(count), ordering: .relaxed)
        } else {
            failed.wrappingAdd(1, ordering: .relaxed)
            dropped.wrappingAdd(UInt64(count), ordering: .relaxed)
            lastError.store(status, ordering: .relaxed)
        }
    }

    public func snapshot() -> Snapshot {
        Snapshot(framesWritten: frames.load(ordering: .relaxed), failedWrites: failed.load(ordering: .relaxed),
                 droppedFrames: dropped.load(ordering: .relaxed), lastError: lastError.load(ordering: .relaxed))
    }
}
