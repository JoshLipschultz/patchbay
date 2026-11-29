import Foundation

/// What macOS's privacy database says about System Audio Recording for this app, through TCC's
/// private preflight call. Read-only: preflight never shows a prompt.
///
/// Private SPI, so for now Patchbay only logs it next to the inference from what taps hear, to
/// learn whether it tracks the setting, including a change while Patchbay runs. Run from a shell,
/// it answered 2 for audio capture and 0 for screen capture (granted to that shell's app), which
/// suggests 0 granted, 1 denied, 2 not determined; the raw value is logged until that's settled.
public enum CapturePreflight {
    public enum Answer: String, Sendable {
        case granted, denied, notDetermined, unavailable
    }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int

    private static let preflight: Preflight? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let symbol = dlsym(handle, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(symbol, to: Preflight.self)
    }()

    /// A round trip to tccd, so call it off the main thread.
    public static func read() -> (answer: Answer, raw: Int?) {
        guard let preflight else { return (.unavailable, nil) }
        let raw = preflight("kTCCServiceAudioCapture" as CFString, nil)
        switch raw {
        case 0: return (.granted, raw)
        case 1: return (.denied, raw)
        case 2: return (.notDetermined, raw)
        default: return (.unavailable, raw)
        }
    }
}
