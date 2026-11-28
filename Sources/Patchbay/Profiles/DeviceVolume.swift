import CoreAudio
import RoutingKit

/// Sets a device's output volume for a profile.
///
/// INTEGRATION POINT: this belongs in `HALControl` with a `RoutingStore.setVolume`, next to
/// defaults and rates. It lives here until then because profiles are the only feature that sets
/// device volume. It writes the main element's volume scalar, the same property the snapshot
/// reads, so a device whose snapshot has no `outputVolume` is never asked.
enum DeviceVolume {
    /// Nil on success, or why it failed.
    static func set(_ volume: Float, on device: DeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        let id = AudioObjectID(device.raw)
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &address, &settable) == noErr, settable.boolValue else {
            return "The device doesn't let other apps change its volume."
        }
        var value = Float32(max(0, min(1, volume)))
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        return status == noErr ? nil : ControlError(statusFourCC: fourCC(UInt32(bitPattern: status))).message
    }
}
