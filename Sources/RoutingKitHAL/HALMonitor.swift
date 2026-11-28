import CoreAudio
import Foundation
import RoutingKit

/// Watches the HAL and delivers a fresh snapshot whenever anything the routing layer shows
/// changes. Listeners and reads all run on one serial queue, so the main thread never blocks on
/// the HAL. Bursts of property changes (a device arriving fires many) coalesce into one read.
public final class HALMonitor: @unchecked Sendable {
    /// Coalescing window. Short enough to feel instant, long enough to fold a burst into one read.
    public static let coalesce: DispatchTimeInterval = .milliseconds(20)

    private struct Registration {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private let queue = DispatchQueue(label: "local.patchbay.hal", qos: .userInitiated)
    private let onSnapshot: @Sendable (RoutingSnapshot) -> Void
    // Everything below is touched only on `queue`.
    private var systemRegistrations: [Registration] = []
    private var objectRegistrations: [Registration] = []
    private var watchedDevices: Set<AudioObjectID> = []
    private var watchedProcesses: Set<AudioObjectID> = []
    private var refreshPending = false
    private var running = false

    public init(onSnapshot: @escaping @Sendable (RoutingSnapshot) -> Void) {
        self.onSnapshot = onSnapshot
    }

    deinit {
        // Listeners hold only weak references, so this is safe to skip; removing them is tidier.
        for r in systemRegistrations + objectRegistrations { remove(r) }
    }

    public func start() {
        queue.async {
            guard !self.running else { return }
            self.running = true
            let system: [AudioObjectPropertySelector] = [
                kAudioHardwarePropertyDevices,
                kAudioHardwarePropertyDefaultOutputDevice,
                kAudioHardwarePropertyDefaultInputDevice,
                kAudioHardwarePropertyDefaultSystemOutputDevice,
                kAudioHardwarePropertyProcessObjectList,
            ]
            self.systemRegistrations = system.compactMap { self.listen(HAL.system, HAL.address($0)) }
            self.refresh()
        }
    }

    public func stop() {
        queue.sync {
            running = false
            for r in systemRegistrations + objectRegistrations { remove(r) }
            systemRegistrations = []
            objectRegistrations = []
            watchedDevices = []
            watchedProcesses = []
        }
    }

    /// Read again now, for example right after making a change.
    public func refreshSoon() { queue.async { self.scheduleRefresh() } }

    private func scheduleRefresh() {
        guard running, !refreshPending else { return }
        refreshPending = true
        queue.asyncAfter(deadline: .now() + Self.coalesce) { [weak self] in
            guard let self else { return }
            self.refreshPending = false
            self.refresh()
        }
    }

    private func refresh() {
        guard running else { return }
        let snapshot = HALReader.snapshot()
        let devices = Set(snapshot.devices.map { AudioObjectID($0.id.raw) })
        let processes = Set(snapshot.processes.map(\.objectID))
        if devices != watchedDevices || processes != watchedProcesses {
            resubscribe(devices: devices, processes: processes)
            // Something may have changed between the read and the new listeners; read once more.
            // The next read finds the same objects, so this doesn't loop.
            scheduleRefresh()
        }
        onSnapshot(snapshot)
    }

    private func resubscribe(devices: Set<AudioObjectID>, processes: Set<AudioObjectID>) {
        for r in objectRegistrations { remove(r) }
        objectRegistrations = []
        let output = kAudioObjectPropertyScopeOutput, input = kAudioObjectPropertyScopeInput
        let deviceAddresses = [
            HAL.address(kAudioDevicePropertyNominalSampleRate),
            HAL.address(kAudioDevicePropertyHogMode),
            HAL.address(kAudioDevicePropertyDeviceIsRunningSomewhere),
            HAL.address(kAudioDevicePropertyBufferFrameSize),
            HAL.address(kAudioDevicePropertyStreamConfiguration, output),
            HAL.address(kAudioDevicePropertyStreamConfiguration, input),
            HAL.address(kAudioDevicePropertyVolumeScalar, output),
            HAL.address(kAudioDevicePropertyVolumeScalar, input),
            HAL.address(kAudioDevicePropertyMute, output),
            HAL.address(kAudioObjectPropertyName),
        ]
        let processAddresses = [
            HAL.address(kAudioProcessPropertyIsRunningInput),
            HAL.address(kAudioProcessPropertyIsRunningOutput),
            HAL.address(kAudioProcessPropertyDevices, input),
            HAL.address(kAudioProcessPropertyDevices, output),
        ]
        for d in devices {
            objectRegistrations += deviceAddresses.compactMap { listen(d, $0) }
        }
        for p in processes {
            objectRegistrations += processAddresses.compactMap { listen(p, $0) }
        }
        watchedDevices = devices
        watchedProcesses = processes
    }

    private func listen(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Registration? {
        guard HAL.has(object, address) else { return nil }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleRefresh() }
        var a = address
        guard AudioObjectAddPropertyListenerBlock(object, &a, queue, block) == noErr else { return nil }
        return Registration(object: object, address: address, block: block)
    }

    private func remove(_ r: Registration) {
        var a = r.address
        // Fails harmlessly for objects that are already gone.
        _ = AudioObjectRemovePropertyListenerBlock(r.object, &a, queue, r.block)
    }
}
