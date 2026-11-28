import CoreAudio
import Synchronization

/// The state shared between the main thread and one session's IO thread. Only atomics, so the IO
/// block never takes a lock. Floats are stored as their bit patterns: `Atomic` has no Float
/// conformance, and for the non-negative values here the bit order matches the numeric order.
public final class TapMeters: Sendable {
    private let targetGain = Atomic<UInt32>(Float(1).bitPattern)
    /// Output silence regardless of gain, while a replaced session is still playing.
    private let hold = Atomic<Bool>(false)
    /// Peaks since the last `read()`. The input peak is before gain, so a muted app still shows
    /// that it is playing and still proves the tap delivers audio.
    private let inputPeak = Atomic<UInt32>(0)
    private let outputPeak = Atomic<UInt32>(0)
    /// IO cycles so far, and the ones with any non-zero tap sample. A denied tap still runs and
    /// delivers zeros, so the second count is the only evidence that capture works.
    private let cycles = Atomic<UInt64>(0)
    private let audibleCycles = Atomic<UInt64>(0)
    /// The gain the last cycle ended on, so a change ramps over one buffer instead of clicking.
    /// Written only by the IO thread.
    private let appliedGain = Atomic<UInt32>(Float(1).bitPattern)

    public init(gain: Float, hold: Bool) {
        let g = Self.clamp(gain)
        targetGain.store(g.bitPattern, ordering: .relaxed)
        appliedGain.store((hold ? 0 : g).bitPattern, ordering: .relaxed)
        self.hold.store(hold, ordering: .relaxed)
    }

    public func setGain(_ gain: Float) { targetGain.store(Self.clamp(gain).bitPattern, ordering: .relaxed) }
    public func setHold(_ on: Bool) { hold.store(on, ordering: .relaxed) }
    public var gain: Float { Float(bitPattern: targetGain.load(ordering: .relaxed)) }
    /// IO cycles so far, without taking the peaks.
    public var cycleCount: UInt64 { cycles.load(ordering: .relaxed) }

    public struct Reading: Sendable, Equatable {
        public var inputPeak: Float
        public var outputPeak: Float
        public var cycles: UInt64
        public var audibleCycles: UInt64
    }

    /// Takes the peaks since the last read, and the cycle counts.
    public func read() -> Reading {
        Reading(inputPeak: Float(bitPattern: inputPeak.exchange(0, ordering: .relaxed)),
                outputPeak: Float(bitPattern: outputPeak.exchange(0, ordering: .relaxed)),
                cycles: cycles.load(ordering: .relaxed),
                audibleCycles: audibleCycles.load(ordering: .relaxed))
    }

    private static func clamp(_ gain: Float) -> Float { gain.isFinite ? max(0, min(1, gain)) : 0 }

    // MARK: IO thread

    /// Raises a stored peak. The only other writer is `read()` resetting it to zero, so the loop
    /// ends after at most a retry or two.
    @inline(__always)
    private static func raise(_ atomic: borrowing Atomic<UInt32>, to value: Float) {
        let bits = value.bitPattern
        var current = atomic.load(ordering: .relaxed)
        while bits > current {
            let (exchanged, original) = atomic.compareExchange(expected: current, desired: bits, ordering: .relaxed)
            if exchanged { return }
            current = original
        }
    }

    /// One IO cycle: tap input to the destination's output with gain. Called on the HAL's
    /// real-time IO thread, so: no allocation, no locks, no Objective-C, no Swift arrays, nothing
    /// that can block. The output buffers arrive zeroed (AudioDeviceIOBlock, AudioHardware.h), so
    /// any early return plays silence.
    @inline(__always)
    func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>,
                layout: TapIOLayout) {
        cycles.wrappingAdd(1, ordering: .relaxed)
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outList = UnsafeMutableAudioBufferListPointer(output)
        guard let left = Channel(inList, layout.tapLeft), let right = Channel(inList, layout.tapRight),
              let outLeft = Channel(outList, layout.outLeft), let outRight = Channel(outList, layout.outRight)
        else { return }
        // Two-argument min and max only: the three-or-more forms are variadic, and a variadic
        // argument can allocate an array.
        let frames = min(min(left.frames, right.frames), min(outLeft.frames, outRight.frames))
        guard frames > 0 else { return }

        let start = Float(bitPattern: appliedGain.load(ordering: .relaxed))
        let target = hold.load(ordering: .relaxed) ? 0 : Float(bitPattern: targetGain.load(ordering: .relaxed))
        let step = (target - start) / Float(frames)
        let mono = layout.isMonoOutput
        var gain = start
        var inPeak: Float = 0
        var outPeak: Float = 0
        for frame in 0..<frames {
            gain += step
            let l = left.base[frame * left.stride]
            let r = right.base[frame * right.stride]
            inPeak = max(inPeak, max(abs(l), abs(r)))
            if mono {
                let m = (l + r) * 0.5 * gain
                outLeft.base[frame * outLeft.stride] = m
                outPeak = max(outPeak, abs(m))
            } else {
                let ol = l * gain, or = r * gain
                outLeft.base[frame * outLeft.stride] = ol
                outRight.base[frame * outRight.stride] = or
                outPeak = max(outPeak, max(abs(ol), abs(or)))
            }
        }
        appliedGain.store(target.bitPattern, ordering: .relaxed)
        if inPeak > 0 { audibleCycles.wrappingAdd(1, ordering: .relaxed) }
        if inPeak.isFinite { Self.raise(inputPeak, to: inPeak) }
        if outPeak.isFinite { Self.raise(outputPeak, to: outPeak) }
    }
}

/// A channel in an AudioBufferList: buffer index and channel within that buffer's interleaved
/// frames.
public struct TapChannel: Sendable, Hashable, CustomStringConvertible {
    public var buffer: Int
    public var channel: Int
    public var description: String { "buffer \(buffer) ch \(channel)" }
}

/// Where the IO block reads the tap and writes the destination, worked out once at setup from the
/// aggregate's stream configuration so the IO block only does index arithmetic.
public struct TapIOLayout: Sendable, Hashable, CustomStringConvertible {
    public var tapLeft: TapChannel
    public var tapRight: TapChannel
    /// The same channel twice for a mono output: the block then mixes left and right.
    public var outLeft: TapChannel
    public var outRight: TapChannel
    public let isMonoOutput: Bool

    init(tapLeft: TapChannel, tapRight: TapChannel, outLeft: TapChannel, outRight: TapChannel) {
        self.tapLeft = tapLeft
        self.tapRight = tapRight
        self.outLeft = outLeft
        self.outRight = outRight
        isMonoOutput = outLeft == outRight
    }

    public var description: String {
        "tap L \(tapLeft), R \(tapRight) -> out L \(outLeft), R \(outRight)"
    }
}

/// A view of one channel in an IO buffer, checked against the buffer the HAL actually passed.
private struct Channel {
    let base: UnsafeMutablePointer<Float32>
    let stride: Int
    let frames: Int

    @inline(__always)
    init?(_ list: UnsafeMutableAudioBufferListPointer, _ position: TapChannel) {
        guard position.buffer >= 0, position.buffer < list.count else { return nil }
        let buffer = list[position.buffer]
        let channels = Int(buffer.mNumberChannels)
        // A stream turned off with kAudioDevicePropertyIOProcStreamUsage arrives with NULL mData.
        guard channels > 0, position.channel >= 0, position.channel < channels, let data = buffer.mData else { return nil }
        base = data.assumingMemoryBound(to: Float32.self) + position.channel
        stride = channels
        frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float32>.size * channels)
    }
}
