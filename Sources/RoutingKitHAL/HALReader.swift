import CoreAudio
import Darwin
import Foundation
import RoutingKit

/// Reads the whole routing state from the HAL. Takes a few milliseconds; call it off the main
/// thread (HALMonitor does).
public enum HALReader {
    public static func snapshot() -> RoutingSnapshot {
        let deviceIDs = HAL.array(HAL.system, HAL.address(kAudioHardwarePropertyDevices), AudioObjectID.self)
        let processIDs = HAL.array(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList), AudioObjectID.self)

        func defaultDevice(_ selector: AudioObjectPropertySelector) -> DeviceID? {
            guard let id = HAL.value(HAL.system, HAL.address(selector), AudioObjectID.self),
                  id != AudioObjectID(kAudioObjectUnknown) else { return nil }
            return DeviceID(id)
        }

        return RoutingSnapshot(
            // Patchbay's own tap aggregates are private plumbing for per-app rules; other apps
            // can't see them and they come and go with each tap, so they're left out.
            devices: deviceIDs.map(device).filter(\.isListable),
            processes: processIDs.compactMap(process),
            defaultOutput: defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),
            defaultInput: defaultDevice(kAudioHardwarePropertyDefaultInputDevice),
            defaultSystemOutput: defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice),
            ownPID: getpid(),
            takenAt: Date())
    }

    static func device(_ id: AudioObjectID) -> AudioDevice {
        let output = kAudioObjectPropertyScopeOutput, input = kAudioObjectPropertyScopeInput
        let ranges = HAL.array(id, HAL.address(kAudioDevicePropertyAvailableNominalSampleRates), AudioValueRange.self)
            .map { RateRange(min: $0.mMinimum, max: $0.mMaximum) }
        let nominal = HAL.value(id, HAL.address(kAudioDevicePropertyNominalSampleRate), Float64.self) ?? 0
        var rates = RateRange.expand(ranges)
        if nominal > 0, !rates.contains(nominal) { rates = (rates + [nominal]).sorted() }
        let hog = HAL.value(id, HAL.address(kAudioDevicePropertyHogMode), pid_t.self)
        let transport = HAL.value(id, HAL.address(kAudioDevicePropertyTransportType), UInt32.self) ?? 0

        return AudioDevice(
            id: DeviceID(id),
            uid: HAL.string(id, HAL.address(kAudioDevicePropertyDeviceUID)) ?? "",
            name: HAL.string(id, HAL.address(kAudioObjectPropertyName)) ?? "Device \(id)",
            manufacturer: HAL.string(id, HAL.address(kAudioObjectPropertyManufacturer)) ?? "",
            transport: Transport(fourCC: fourCC(transport)),
            outputChannels: HAL.channelCount(id, output),
            inputChannels: HAL.channelCount(id, input),
            nominalRate: nominal,
            availableRates: rates,
            hogPID: hog.flatMap { $0 == -1 ? nil : $0 },
            isRunningSomewhere: flag(id, HAL.address(kAudioDevicePropertyDeviceIsRunningSomewhere)),
            outputVolume: HAL.value(id, HAL.address(kAudioDevicePropertyVolumeScalar, output), Float32.self),
            outputMuted: HAL.value(id, HAL.address(kAudioDevicePropertyMute, output), UInt32.self).map { $0 != 0 },
            canSetOutputMute: HAL.isSettable(id, HAL.address(kAudioDevicePropertyMute, output)),
            inputVolume: HAL.value(id, HAL.address(kAudioDevicePropertyVolumeScalar, input), Float32.self),
            outputFormat: physicalFormat(id, output),
            inputFormat: physicalFormat(id, input),
            bufferFrames: HAL.value(id, HAL.address(kAudioDevicePropertyBufferFrameSize), UInt32.self),
            isHidden: flag(id, HAL.address(kAudioDevicePropertyIsHidden)),
            canBeDefaultOutput: flag(id, HAL.address(kAudioDevicePropertyDeviceCanBeDefaultDevice, output)),
            canBeDefaultInput: flag(id, HAL.address(kAudioDevicePropertyDeviceCanBeDefaultDevice, input)),
            canBeDefaultSystemOutput: flag(id, HAL.address(kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, output)))
    }

    static func process(_ id: AudioObjectID) -> AudioProcess? {
        guard let pid = HAL.value(id, HAL.address(kAudioProcessPropertyPID), pid_t.self) else { return nil }
        let bundleID = HAL.string(id, HAL.address(kAudioProcessPropertyBundleID)).flatMap { $0.isEmpty ? nil : $0 }
        let path = executablePath(pid)
        let appPath = path.flatMap(AppGrouping.outermostAppBundle)
        func devices(_ scope: AudioObjectPropertyScope) -> [DeviceID] {
            HAL.array(id, HAL.address(kAudioProcessPropertyDevices, scope), AudioObjectID.self).map(DeviceID.init)
        }
        return AudioProcess(
            objectID: id, pid: pid, bundleID: bundleID, executablePath: path,
            appBundlePath: appPath, appName: appPath.map(AppNames.shared.name),
            appBundleID: appPath.flatMap(AppNames.shared.bundleID),
            isRunningInput: flag(id, HAL.address(kAudioProcessPropertyIsRunningInput)),
            isRunningOutput: flag(id, HAL.address(kAudioProcessPropertyIsRunningOutput)),
            inputDevices: devices(kAudioObjectPropertyScopeInput),
            outputDevices: devices(kAudioObjectPropertyScopeOutput))
    }

    private static func flag(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        (HAL.value(id, address, UInt32.self) ?? 0) != 0
    }

    /// The physical format of a device's first stream in one direction.
    private static func physicalFormat(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> StreamFormat? {
        guard let stream = HAL.array(device, HAL.address(kAudioDevicePropertyStreams, scope), AudioStreamID.self).first,
              let asbd = HAL.value(stream, HAL.address(kAudioStreamPropertyPhysicalFormat), AudioStreamBasicDescription.self)
        else { return nil }
        return StreamFormat(
            channels: Int(asbd.mChannelsPerFrame),
            bitsPerChannel: Int(asbd.mBitsPerChannel),
            isFloat: asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            isNonMixable: asbd.mFormatFlags & kAudioFormatFlagIsNonMixable != 0,
            sampleRate: asbd.mSampleRate)
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN; the macro doesn't import into Swift.
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }
}

/// App display names from Info.plist, cached because the snapshot is re-read on every change.
final class AppNames: @unchecked Sendable {
    static let shared = AppNames()
    private let lock = NSLock()
    private var cache: [String: String] = [:]
    private var identifiers: [String: String?] = [:]

    func bundleID(_ bundlePath: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = identifiers[bundlePath] { return cached }
        let id = Bundle(path: bundlePath)?.bundleIdentifier
        identifiers[bundlePath] = id
        return id
    }

    func name(_ bundlePath: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[bundlePath] { return cached }
        let bundle = Bundle(path: bundlePath)
        let name = (bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
        cache[bundlePath] = name
        return name
    }
}
