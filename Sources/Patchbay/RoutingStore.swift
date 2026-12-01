import Foundation
import Observation
import RoutingKit
import RoutingKitHAL

/// The app's single source of truth: the latest snapshot and everything derived from it.
@MainActor
@Observable
final class RoutingStore {
    static let appName = "Patchbay"
    static let historyLimit = 2_000

    private(set) var snapshot = RoutingSnapshot.empty
    private(set) var groups: [AppGroup] = []
    private(set) var findings: [Finding] = []
    /// Newest first.
    private(set) var events: [RoutingEvent] = []
    private(set) var hasSnapshot = false
    /// The taps running now, by rule key, from `AppAudioController`: a tapped app is heard where
    /// Patchbay plays it, which the snapshot can't show.
    private(set) var taps: [String: TapPlan] = [:]
    var lastError: String?

    @ObservationIgnored private var monitor: HALMonitor?
    @ObservationIgnored private var ownChanges: [OwnChange] = []
    @ObservationIgnored private let control = HALControl()

    /// Called on every new state, after the store has updated. Feature controllers (taps,
    /// profiles, aggregates) register here instead of editing this class.
    @ObservationIgnored var snapshotHandlers: [@MainActor (RoutingSnapshot) -> Void] = []
    /// Called with each batch of new events, oldest first. Saved history registers here.
    @ObservationIgnored var eventHandlers: [@MainActor ([RoutingEvent]) -> Void] = []

    init() {
        let monitor = HALMonitor { [weak self] snapshot in
            guard let self else { return }
            Task { @MainActor in self.apply(snapshot) }
        }
        self.monitor = monitor
        monitor.start()
    }

    var blockingFindings: [Finding] { findings.filter { $0.severity == .blocking } }
    /// Apps playing or recording, not counting Patchbay itself, which plays while it taps.
    var activeGroups: [AppGroup] { groups.filter { $0.isActive && !$0.pids.contains(snapshot.ownPID) } }

    func groups(using device: DeviceID) -> [AppGroup] {
        groups.filter { $0.outputDevices.contains(device) || $0.inputDevices.contains(device) }
    }

    func ownerName(_ pid: Int32) -> String {
        pid == snapshot.ownPID ? Self.appName : (AppGrouping.name(ofPID: pid, in: snapshot) ?? "pid \(pid)")
    }

    private func apply(_ new: RoutingSnapshot) {
        let now = new.takenAt
        ownChanges.removeAll { now.timeIntervalSince($0.at) > EventDeriver.ownChangeWindow }
        var derived: [RoutingEvent]
        if hasSnapshot {
            guard !new.sameState(as: snapshot) else { return }
            derived = EventDeriver.diff(from: snapshot, to: new, ownChanges: ownChanges, appName: Self.appName)
        } else {
            derived = [.started(at: now, appName: Self.appName)]
            hasSnapshot = true
        }
        events.insert(contentsOf: derived.reversed(), at: 0)
        if events.count > Self.historyLimit { events.removeLast(events.count - Self.historyLimit) }
        snapshot = new
        groups = AppGrouping.groups(in: new)
        findings = Findings.derive(from: new, groups: groups, taps: taps)
        for handler in snapshotHandlers { handler(new) }
        if !derived.isEmpty { for handler in eventHandlers { handler(derived) } }
    }

    /// Puts saved events from earlier runs after this run's, newest first overall.
    func restoreHistory(_ past: [RoutingEvent]) {
        let known = Set(events.map(\.id))
        events.append(contentsOf: past.sorted { $0.time > $1.time }.filter { !known.contains($0.id) })
        if events.count > Self.historyLimit { events.removeLast(events.count - Self.historyLimit) }
    }

    /// Record an event that didn't come from a snapshot diff, such as a profile switching on.
    func record(_ event: RoutingEvent) {
        events.insert(event, at: 0)
        for handler in eventHandlers { handler([event]) }
    }

    /// Look a device up by UID, which survives reboots, unlike its object ID.
    func device(uid: String) -> AudioDevice? { snapshot.devices.first { $0.uid == uid } }

    /// Ask the monitor to read again soon, after a change made outside this store.
    func refreshSoon() { monitor?.refreshSoon() }

    // MARK: Changes

    func setDefault(_ role: DefaultRole, to device: DeviceID) {
        apply(OwnChange(.defaultDevice(role, device), at: Date()), control.setDefault(role, to: device))
    }

    func setOutputVolume(_ volume: Float, on device: DeviceID) {
        apply(OwnChange(.volume(device, volume), at: Date()), control.setOutputVolume(volume, on: device))
    }

    func setOutputMuted(_ muted: Bool, on device: DeviceID) {
        apply(OwnChange(.mute(device, muted), at: Date()), control.setOutputMuted(muted, on: device))
    }

    /// Called as taps start, change and stop, so findings follow where apps are heard.
    func setTaps(_ new: [String: TapPlan]) {
        guard new != taps else { return }
        taps = new
        findings = Findings.derive(from: snapshot, groups: groups, taps: new)
    }

    func setRate(_ rate: Double, on device: DeviceID) {
        apply(OwnChange(.rate(device, rate), at: Date()), control.setNominalRate(rate, on: device))
    }

    /// How long to wait before deciding an accepted change was ignored. Defaults and rates settle
    /// well within this on real hardware; a rate change can take a few hundred milliseconds.
    static let verifyDelay: Duration = .milliseconds(750)

    private func apply(_ change: OwnChange, _ error: ControlError?) {
        ownChanges.append(change)
        lastError = error?.message
        monitor?.refreshSoon()
        guard error == nil else { return }
        // The HAL can return success and then not make the change, so check what actually happened.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.verifyDelay)
            guard let self, !change.isApplied(in: self.snapshot) else { return }
            self.lastError = change.whyNotApplied(in: self.snapshot)
        }
    }

    func perform(_ fix: Fix) {
        switch fix {
        case .setDefault(let role, let device, _):
            setDefault(role, to: device)
            // Alerts follow the output when they were stranded together.
            if role == .output, snapshot.defaultSystemOutput == nil || snapshot.defaultSystemOutput == snapshot.defaultOutput {
                setDefault(.systemOutput, to: device)
            }
        case .unmute(let device, _):
            setOutputMuted(false, on: device)
        }
    }

    /// The pid holding a device exclusively, when that isn't this app.
    func otherOwner(of device: AudioDevice) -> Int32? {
        device.hogPID.flatMap { $0 == snapshot.ownPID ? nil : $0 }
    }
}
