import CoreAudio
import Foundation
import RoutingKit

/// The changes the routing prototype can make. Each returns nil on success, or why it failed.
public struct HALControl: Sendable {
    public init() {}

    public func setDefault(_ role: DefaultRole, to device: DeviceID) -> ControlError? {
        let selector: AudioObjectPropertySelector = switch role {
        case .output: kAudioHardwarePropertyDefaultOutputDevice
        case .input: kAudioHardwarePropertyDefaultInputDevice
        case .systemOutput: kAudioHardwarePropertyDefaultSystemOutputDevice
        }
        return check(HAL.set(HAL.system, HAL.address(selector), AudioObjectID(device.raw)))
    }

    /// Fails with "!hog" while another process has exclusive use of the device.
    public func setNominalRate(_ rate: Double, on device: DeviceID) -> ControlError? {
        check(HAL.set(AudioObjectID(device.raw), HAL.address(kAudioDevicePropertyNominalSampleRate), Float64(rate)))
    }

    /// The output volume of the main element, the control the system volume uses.
    public func setOutputVolume(_ volume: Float, on device: DeviceID) -> ControlError? {
        let address = HAL.address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)
        guard HAL.has(AudioObjectID(device.raw), address) else {
            return ControlError(statusFourCC: "unop")
        }
        return check(HAL.set(AudioObjectID(device.raw), address, Float32(max(0, min(1, volume)))))
    }

    /// The output mute of the main element.
    public func setOutputMuted(_ muted: Bool, on device: DeviceID) -> ControlError? {
        let address = HAL.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        guard HAL.has(AudioObjectID(device.raw), address) else { return ControlError(statusFourCC: "unop") }
        return check(HAL.set(AudioObjectID(device.raw), address, UInt32(muted ? 1 : 0)))
    }

    private func check(_ status: OSStatus) -> ControlError? {
        status == noErr ? nil : ControlError(statusFourCC: fourCC(UInt32(bitPattern: status)))
    }
}
