import CoreAudio
import Foundation
import Observation
import RoutingKit
import RoutingKitHAL

/// What the signal path needs beyond the snapshot: the formats of audio files playing apps have
/// open, and the public process taps on the system. Both are read off the main thread.
///
/// Owned by the device detail view for now. The source-format cache itself is shared
/// (`SourceFiles` keeps one per process), so a new model per view costs only a descriptor
/// listing; see the integration request for moving the scan into the store.
@MainActor
@Observable
final class SignalPathModel {
    /// Audio files by pid, or nil while file inspection is off or before the first scan.
    private(set) var sources: [Int32: [SourceFormat]]?
    private(set) var taps: [HALTapInfo] = []
    private(set) var tapsLoaded = false

    @ObservationIgnored private var tapWatcher: HALPropertyWatcher?

    /// How often to look again for open files. Players change files without any HAL property
    /// changing, so this polls; a repeat scan only lists descriptors, as headers are cached.
    static let sourceInterval: Duration = .seconds(2)

    /// Scans the given processes' open audio files now and then every `sourceInterval`, until
    /// the calling task is cancelled. Run it from `.task(id:)` keyed on the pids and setting.
    func scanSources(pids: Set<Int32>, enabled: Bool) async {
        guard enabled else {
            sources = nil
            return
        }
        while !Task.isCancelled {
            let found = await Task.detached(priority: .utility) { SourceFiles.scan(pids: pids) }.value
            guard !Task.isCancelled else { return }
            if found != sources { sources = found }
            try? await Task.sleep(for: Self.sourceInterval)
        }
    }

    /// Reads the public taps and listens for the list to change.
    func watchTaps() async {
        if tapWatcher == nil {
            tapWatcher = HALPropertyWatcher(
                object: AudioObjectID(kAudioObjectSystemObject),
                address: AudioObjectPropertyAddress(
                    mSelector: kAudioHardwarePropertyTapList, mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain)
            ) { [weak self] _ in
                Task { @MainActor in await self?.reloadTaps() }
            }
        }
        await reloadTaps()
    }

    func stopWatchingTaps() {
        tapWatcher?.stop()
        tapWatcher = nil
    }

    private func reloadTaps() async {
        let found = await Task.detached(priority: .utility) { HALInspector.publicTaps() }.value
        if found != taps { taps = found }
        tapsLoaded = true
    }
}
