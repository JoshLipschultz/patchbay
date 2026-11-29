import Foundation

/// What macOS's privacy database says about System Audio Recording for this app, through TCC's
/// private preflight call. Read-only: preflight never shows a prompt.
///
/// Private SPI, so Patchbay only logs it at launch next to the inference from what taps hear.
/// Seen on macOS 27.2: 2 (not determined) while TCC's record didn't match the signature, 0 in a
/// process started after the person allowed it. A process that was running when they allowed it
/// kept answering 2, so the answer is cached per process: it can't notice a change mid-run. 1
/// (denied) is assumed, not yet seen.
public enum CapturePreflight {
    public enum Answer: String, Sendable {
        case granted, denied, notDetermined, unavailable
    }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32

    private static let preflight: Preflight? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let symbol = dlsym(handle, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(symbol, to: Preflight.self)
    }()

    /// A round trip to tccd, so call it off the main thread.
    public static func read() -> (answer: Answer, raw: Int?) {
        guard let preflight else { return (.unavailable, nil) }
        let raw = Int(preflight("kTCCServiceAudioCapture" as CFString, nil))
        switch raw {
        case 0: return (.granted, raw)
        case 1: return (.denied, raw)
        case 2: return (.notDetermined, raw)
        default: return (.unavailable, raw)
        }
    }
}
