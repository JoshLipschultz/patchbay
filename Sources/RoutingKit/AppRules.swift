import Foundation

/// What a person has asked for one app's audio: a level, mute, and optionally another output.
/// Applied with a process tap, so it needs the System Audio Recording permission.
public struct AppRule: Codable, Hashable, Sendable {
    /// Linear gain, 0...1. 1 leaves the app's level alone.
    public var volume: Float
    public var muted: Bool
    /// Play the app on this device instead of the one it chose. Stored by UID, which survives
    /// reboots; nil keeps the app's own device.
    public var outputDeviceUID: String?

    public init(volume: Float = 1, muted: Bool = false, outputDeviceUID: String? = nil) {
        self.volume = volume
        self.muted = muted
        self.outputDeviceUID = outputDeviceUID
    }

    public static let neutral = AppRule()

    /// A rule that changes nothing, so no tap is needed.
    public var isNeutral: Bool { volume >= 1 && !muted && outputDeviceUID == nil }

    /// The gain to apply to samples.
    public var effectiveGain: Float { muted ? 0 : max(0, min(1, volume)) }
}

/// Whether this app may capture other apps' audio (System Audio Recording). macOS has no public
/// call to ask ahead of time, and no status code says no: AudioHardware.h and
/// AudioHardwareTapping.h define none, and developers report that a denied tap returns noErr from
/// every call and then delivers zeros. So it's inferred: granted once a tap carries a non-zero
/// sample, denied when taps of apps that report playing carry only zeros for a while.
public enum CapturePermission: String, Sendable, Hashable {
    case notDetermined, granted, denied
}
