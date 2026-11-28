import AudioToolbox
import RoutingKit
import XCTest
@testable import RoutingKitTap

/// The recording writer on synthetic buffers, through the same `write` the IO block calls. Nothing
/// here touches the HAL or creates a tap.
final class RecordingFileTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A 1 kHz tone, left, and 500 Hz, right, so the channels can't be swapped unnoticed.
    private func tone(frames: Int, rate: Double, offset: Int) -> [Float] {
        (0..<frames).flatMap { i -> [Float] in
            let t = Double(offset + i) / rate
            return [Float(0.5 * sin(2 * .pi * 1_000 * t)), Float(0.25 * sin(2 * .pi * 500 * t))]
        }
    }

    /// Writes `seconds` of the tone in IO-sized chunks. `pace` sleeps between chunks the way IO
    /// cycles are spaced, so the writer's internal ring keeps up.
    /// The longest single `write` call in the last `write(_:seconds:...)`, in seconds.
    private var longestWrite: Double = 0

    @discardableResult
    private func write(_ file: RecordingFile, seconds: Double, rate: Double, chunk: Int = 512, pace: Bool = true) -> [Float] {
        let total = Int(seconds * rate)
        var all: [Float] = []
        var offset = 0
        longestWrite = 0
        while offset < total {
            let n = min(chunk, total - offset)
            var samples = tone(frames: n, rate: rate, offset: offset)
            all += samples
            let before = DispatchTime.now().uptimeNanoseconds
            samples.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                file.write(frames: UInt32(n), buffers: &list)
            }
            longestWrite = max(longestWrite, Double(DispatchTime.now().uptimeNanoseconds - before) / 1e9)
            offset += n
            if pace { Thread.sleep(forTimeInterval: 0.0005) }
        }
        return all
    }

    private func readSamples(_ url: URL, rate: Double) throws -> [Float] {
        var ref: ExtAudioFileRef?
        XCTAssertEqual(ExtAudioFileOpenURL(url as CFURL, &ref), noErr)
        let file = try XCTUnwrap(ref)
        defer { ExtAudioFileDispose(file) }
        var client = RecordingFile.float32(rate: rate, channels: 2)
        XCTAssertEqual(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
                                               UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client), noErr)
        var out: [Float] = []
        var buffer = [Float](repeating: 0, count: 4096 * 2)
        while true {
            var frames: UInt32 = 4096
            let status = buffer.withUnsafeMutableBytes { bytes -> OSStatus in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                return ExtAudioFileRead(file, &frames, &list)
            }
            XCTAssertEqual(status, noErr)
            if frames == 0 { break }
            out += buffer.prefix(Int(frames) * 2)
        }
        return out
    }

    private func check(format: RecordingFormat, rate: Double) throws -> (RecordingFile.Contents, RecordingCounters.Snapshot, [Float], URL) {
        let url = folder.appendingPathComponent("tone \(Int(rate)).\(format.fileExtension)")
        let file = try RecordingFile(url: url, format: format, clientFormat: RecordingFile.float32(rate: rate, channels: 2))
        let written = write(file, seconds: 1, rate: rate)
        XCTAssertEqual(file.close(), noErr)
        let counters = file.counters.snapshot()
        let (contents, status) = RecordingFile.readBack(url)
        XCTAssertEqual(status, noErr)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? -1
        print("\(url.lastPathComponent): \(contents?.frames ?? -1) frames at \(contents?.format.sampleRate ?? 0) Hz, \(size) bytes")
        return (try XCTUnwrap(contents), counters, written, url)
    }

    func testWAVAt48kIsBitIdentical() throws {
        let (contents, counters, written, url) = try check(format: .wav, rate: 48_000)
        XCTAssertEqual(counters.framesWritten, 48_000)
        XCTAssertEqual(counters.failedWrites, 0)
        XCTAssertEqual(contents.frames, 48_000)
        XCTAssertEqual(contents.duration, 1, accuracy: 1e-9)
        XCTAssertEqual(contents.formatID, kAudioFormatLinearPCM)
        XCTAssertEqual(contents.format.sampleRate, 48_000)
        XCTAssertEqual(contents.format.channels, 2)
        XCTAssertTrue(contents.format.isFloat32)
        XCTAssertEqual(try readSamples(url, rate: 48_000), written, "Float32 WAV holds the samples unchanged")
    }

    func testWAVAt88kKeepsTheRate() throws {
        let (contents, counters, written, url) = try check(format: .wav, rate: 88_200)
        XCTAssertEqual(counters.framesWritten, 88_200)
        XCTAssertEqual(contents.frames, 88_200)
        XCTAssertEqual(contents.format.sampleRate, 88_200)
        XCTAssertEqual(contents.duration, 1, accuracy: 1e-9)
        XCTAssertEqual(try readSamples(url, rate: 88_200), written)
    }

    func testM4AAt48k() throws {
        let (contents, counters, _, url) = try check(format: .m4a, rate: 48_000)
        XCTAssertEqual(counters.framesWritten, 48_000)
        XCTAssertEqual(counters.failedWrites, 0)
        XCTAssertEqual(contents.formatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(contents.format.sampleRate, 48_000)
        XCTAssertEqual(contents.format.channels, 2)
        XCTAssertEqual(Double(contents.frames), 48_000, accuracy: 2_048, "encoder priming and padding aside")
        let size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertLessThan(size, 48_000 * 8 / 4, "well under a quarter of the WAV")
    }

    func testM4AAt88kIsWrittenAt44k() throws {
        let (contents, counters, _, _) = try check(format: .m4a, rate: 88_200)
        XCTAssertEqual(counters.framesWritten, 88_200)
        XCTAssertEqual(contents.format.sampleRate, 44_100)
        XCTAssertEqual(contents.duration, 1, accuracy: 0.05, "converted, still one second")
    }

    func testNeverOverwritesAFile() throws {
        let url = folder.appendingPathComponent("taken.wav")
        try Data("keep me".utf8).write(to: url)
        XCTAssertThrowsError(try RecordingFile(url: url, format: .wav, clientFormat: RecordingFile.float32(rate: 48_000, channels: 2)))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "keep me")
    }

    func testAFailedSetupLeavesNoFile() throws {
        let url = folder.appendingPathComponent("bad client.wav")
        var aac = RecordingFile.float32(rate: 48_000, channels: 2)
        aac.mFormatID = kAudioFormatMPEG4AAC  // "The format must be linear PCM"
        XCTAssertThrowsError(try RecordingFile(url: url, format: .wav, clientFormat: aac)) { error in
            XCTAssertEqual((error as? TapFailure)?.step, "set the recording format")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWritesAfterCloseAreIgnored() throws {
        let url = folder.appendingPathComponent("closed.wav")
        let file = try RecordingFile(url: url, format: .wav, clientFormat: RecordingFile.float32(rate: 48_000, channels: 2))
        write(file, seconds: 0.1, rate: 48_000)
        file.close()
        write(file, seconds: 0.1, rate: 48_000)
        XCTAssertEqual(file.counters.snapshot().framesWritten, 4_800)
        XCTAssertEqual(RecordingFile.readBack(url).0?.frames, 4_800)
    }

    /// Writing far faster than real time can overflow the internal ring. Whatever happens, every
    /// frame offered is counted as written or dropped, and the file holds no more than was written.
    func testAnUnpacedBurstIsAccountedFor() throws {
        let url = folder.appendingPathComponent("burst.wav")
        let file = try RecordingFile(url: url, format: .wav, clientFormat: RecordingFile.float32(rate: 48_000, channels: 2))
        write(file, seconds: 60, rate: 48_000, chunk: 4_096, pace: false)
        file.close()
        let c = file.counters.snapshot()
        XCTAssertEqual(c.framesWritten + c.droppedFrames, 2_880_000)
        if c.failedWrites > 0 {
            XCTAssertEqual(c.lastError, kExtAudioFileError_AsyncWriteBufferOverflow)
        }
        let frames = try XCTUnwrap(RecordingFile.readBack(url).0?.frames)
        XCTAssertLessThanOrEqual(UInt64(frames), c.framesWritten)
        print("burst: \(c.framesWritten) frames written, \(c.failedWrites) failed writes, \(c.droppedFrames) frames dropped, \(frames) in the file, longest write \(longestWrite * 1000) ms")
        // A write that waited for the disk would be fatal on the IO thread. This runs on an ordinary
        // thread that can be preempted, so only a gross wait (most of a second) fails it.
        XCTAssertLessThan(longestWrite, 0.5)
    }
}
