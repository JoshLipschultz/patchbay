import CoreAudio
import Foundation
import os

/// One logger for volume taps and one for recordings, so each supervised test reads one stream:
/// `log stream --predicate 'subsystem == "local.patchbay.prototype" AND category == "taps"'`.
public enum TapLog {
    public static let logger = Logger(subsystem: "local.patchbay.prototype", category: "taps")
    public static let recording = Logger(subsystem: "local.patchbay.prototype", category: "recording")

    /// "noErr", "'nope'", or the number when the code isn't four printable characters.
    public static func status(_ status: OSStatus) -> String {
        if status == noErr { return "noErr" }
        let value = UInt32(bitPattern: status)
        let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return "\(status)" }
        return "'" + String(decoding: bytes, as: UTF8.self) + "'"
    }
}

/// The format of a tap or a stream, from an AudioStreamBasicDescription.
public struct TapFormat: Sendable, Hashable, CustomStringConvertible {
    public var sampleRate: Double
    public var channels: Int
    public var bitsPerChannel: Int
    public var isFloat: Bool
    public var isInterleaved: Bool

    public init(_ asbd: AudioStreamBasicDescription) {
        sampleRate = asbd.mSampleRate
        channels = Int(asbd.mChannelsPerFrame)
        bitsPerChannel = Int(asbd.mBitsPerChannel)
        isFloat = asbd.mFormatID == kAudioFormatLinearPCM && asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        isInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    }

    /// What the IO block can read and write: 32-bit float samples.
    var isFloat32: Bool { isFloat && bitsPerChannel == 32 }

    public var description: String {
        let rate = sampleRate == sampleRate.rounded() ? "\(Int(sampleRate)) Hz" : "\(sampleRate) Hz"
        return "\(rate), \(channels) ch, \(isFloat ? "Float" : "Int")\(bitsPerChannel)"
            + (isInterleaved ? ", interleaved" : ", non-interleaved")
    }
}

/// HAL property reads for the tap session. Every read returns its status too, because the
/// supervised test logs the OSStatus of every call.
enum TapHAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func value<T: BitwiseCopyable>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress,
                                          initial: T) -> (T, OSStatus) {
        var a = address
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value)
        return (value, status)
    }

    static func array<T: BitwiseCopyable>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress,
                                          _: T.Type) -> ([T], OSStatus) {
        var a = address
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size)
        guard status == noErr else { return ([], status) }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return ([], noErr) }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { raw.deallocate() }
        status = AudioObjectGetPropertyData(object, &a, 0, nil, &size, raw)
        guard status == noErr else { return ([], status) }
        let typed = raw.bindMemory(to: T.self, capacity: count)
        return (Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride)), noErr)
    }

    static func string(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> (String?, OSStatus) {
        var a = address
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value)
        guard status == noErr, let value else { return (nil, status) }
        return (value.takeRetainedValue() as String, status)
    }

    /// Channels per buffer of the AudioBufferList the IOProc will see in one direction
    /// (kAudioDevicePropertyStreamConfiguration: "This corresponds to what will be passed into the
    /// IOProc", AudioHardware.h).
    static func bufferChannels(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> ([Int], OSStatus) {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size)
        guard status == noErr, size > 0 else { return ([], status) }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        status = AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw)
        guard status == noErr else { return ([], status) }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return (list.map { Int($0.mNumberChannels) }, noErr)
    }

    /// The virtual (IOProc-side) format of each stream in one direction: what the IOProc is
    /// handed, which for a tap stream can differ in rate from kAudioTapPropertyFormat.
    static func streamASBDs(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [AudioStreamBasicDescription] {
        let (streams, _) = array(device, address(kAudioDevicePropertyStreams, scope), AudioStreamID.self)
        return streams.compactMap { stream in
            let (asbd, status) = value(stream, address(kAudioStreamPropertyVirtualFormat), initial: AudioStreamBasicDescription())
            return status == noErr ? asbd : nil
        }
    }
}
