import AudioToolbox
import Darwin
import Foundation
import RoutingKit

/// The formats of audio files that playing apps have open, read from the files' headers. This is
/// the only way to learn a source format from outside an app: macOS doesn't report what an app
/// decodes. An open file is likely, not certainly, the one playing.
///
/// Listing a process's open files needs no permission for processes of the same user. Reading a
/// header opens the file, which for files in Desktop, Documents or Downloads makes macOS ask for
/// folder access, so callers only do it while `AppSettings.inspectSourceFiles` is on.
public enum SourceFiles {
    /// Extensions worth opening. Anything else a player has open (databases, caches, fonts) is
    /// skipped without being touched.
    public static let audioExtensions: Set<String> = [
        "aac", "adts", "aif", "aifc", "aiff", "alac", "amr", "caf", "flac", "m4a", "m4b", "m4p", "m4r",
        "mp1", "mp2", "mp3", "mp4", "mpa", "oga", "ogg", "opus", "sd2", "snd", "au", "w64", "wav", "wave",
    ]

    /// Paths of the regular files a process has open with an audio extension. Empty when the
    /// process has gone or belongs to another user.
    public static func openAudioFiles(pid: Int32) -> [String] {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        // Room for a few more descriptors opened between the two calls.
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let filled = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard filled > 0 else { return [] }

        var paths: [String] = []
        var seen = Set<String>()
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
                  info.pvip.vip_vi.vi_stat.vst_mode & S_IFMT == S_IFREG else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            guard audioExtensions.contains(ext), seen.insert(path).inserted else { continue }
            paths.append(path)
        }
        return paths
    }

    /// The format in a file's header, or nil when AudioToolbox can't read it.
    public static func readFormat(path: String) -> SourceFormat? {
        var file: AudioFileID?
        guard AudioFileOpenURL(URL(fileURLWithPath: path) as CFURL, .readPermission, 0, &file) == noErr,
              let file else { return nil }
        defer { AudioFileClose(file) }

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &asbd) == noErr else { return nil }

        var sourceBits: Int32 = 0
        size = UInt32(MemoryLayout<Int32>.size)
        let hasSourceBits = AudioFileGetProperty(file, kAudioFilePropertySourceBitDepth, &size, &sourceBits) == noErr
            && sourceBits != 0
        var bitRate: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        if AudioFileGetProperty(file, kAudioFilePropertyBitRate, &size, &bitRate) != noErr { bitRate = 0 }

        let (codec, lossy) = codecName(asbd.mFormatID)
        var bitDepth: Int?
        var isFloat = false
        if asbd.mFormatID == kAudioFormatLinearPCM {
            bitDepth = Int(asbd.mBitsPerChannel)
            isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        } else if !lossy {
            if hasSourceBits {
                // Negative means the source was floating point: -32 for float, -64 for double.
                bitDepth = Int(abs(sourceBits))
                isFloat = sourceBits < 0
            } else {
                bitDepth = losslessFlagBits(asbd.mFormatFlags)
            }
        }
        return SourceFormat(path: path, codec: codec, isLossy: lossy, sampleRate: asbd.mSampleRate,
                            bitDepth: bitDepth, isFloat: isFloat, channels: Int(asbd.mChannelsPerFrame),
                            bitRate: lossy && bitRate > 0 ? Int(bitRate) : nil)
    }

    /// Formats of the audio files each process has open, by pid. Headers are cached by path and
    /// modification time, so a repeat scan only lists descriptors, which takes microseconds per
    /// process. Blocks while it reads; call it off the main thread.
    public static func scan(pids: some Sequence<Int32>) -> [Int32: [SourceFormat]] {
        var result: [Int32: [SourceFormat]] = [:]
        for pid in pids {
            let formats = openAudioFiles(pid: pid).compactMap(cache.format)
            if !formats.isEmpty { result[pid] = formats }
        }
        return result
    }

    static let cache = HeaderCache()

    /// "FLAC", lossless; "AAC", lossy.
    static func codecName(_ id: AudioFormatID) -> (String, lossy: Bool) {
        switch id {
        case kAudioFormatLinearPCM: ("PCM", false)
        case kAudioFormatFLAC: ("FLAC", false)
        case kAudioFormatAppleLossless: ("ALAC", false)
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD,
             kAudioFormatMPEG4AAC_ELD, kAudioFormatMPEG4AAC_ELD_SBR, kAudioFormatMPEG4AAC_ELD_V2,
             kAudioFormatMPEG4AAC_Spatial:
            ("AAC", true)
        case kAudioFormatMPEGLayer3: ("MP3", true)
        case kAudioFormatMPEGLayer1, kAudioFormatMPEGLayer2: ("MPEG audio", true)
        case kAudioFormatOpus: ("Opus", true)
        case kAudioFormatAC3, kAudioFormat60958AC3: ("AC-3", true)
        case kAudioFormatEnhancedAC3: ("E-AC-3", true)
        case kAudioFormatAPAC: ("APAC", true)
        case kAudioFormatULaw: ("µ-law", true)
        case kAudioFormatALaw: ("A-law", true)
        case kAudioFormatAppleIMA4: ("IMA4", true)
        case kAudioFormatAMR: ("AMR", true)
        default: (fourCC(id), true)
        }
    }

    /// The source bit depth Apple's lossless decoders put in the format flags
    /// (kAppleLosslessFormatFlag_16BitSourceData and friends).
    static func losslessFlagBits(_ flags: AudioFormatFlags) -> Int? {
        switch flags {
        case 1: 16
        case 2: 20
        case 3: 24
        case 4: 32
        default: nil
        }
    }
}

/// Headers already read, by path, kept while the file's modification time and size stay the
/// same. Failed reads are cached too, so an unreadable file isn't opened on every scan.
final class HeaderCache: @unchecked Sendable {
    private struct Entry {
        var modified: Date
        var size: Int
        var format: SourceFormat?
    }

    /// More than enough for a few players' open files; cleared when exceeded.
    static let limit = 256

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func format(_ path: String) -> SourceFormat? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        lock.lock()
        let cached = entries[path]
        lock.unlock()
        if let cached, cached.modified == modified, cached.size == size { return cached.format }

        let format = SourceFiles.readFormat(path: path)
        lock.lock()
        if entries.count >= Self.limit { entries.removeAll() }
        entries[path] = Entry(modified: modified, size: size, format: format)
        lock.unlock()
        return format
    }
}
