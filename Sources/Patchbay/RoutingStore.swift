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
    var lastError: String?

    @ObservationIgnored private var monitor: HALMonitor?
    @ObservationIgnored private var ownChanges: [OwnChange] = []
    @ObservationIgnored private let control = HALControl()

    init() {
        let monitor = HALMonitor { [weak self] snapshot in
            guard let self else { return }
            Task { @MainActor in self.apply(snapshot) }
        }
        self.monitor = monitor
        monitor.start()
    }

    var blockingFindings: [Finding] { findings.filter { $0.severity == .blocking } }
    var activeGroups: [AppGroup] { groups.filter(\.isActive) }

    func groups(using device: DeviceID) -> [AppGroup] {
        groups.filter { $0.outputDevices.contains(device) || $0.inputDevices.contains(device) }
    }

    func ownerName(_ pid: Int32) -> String {
        pid == snapshot.ownPID ? Self.appName : (AppGrouping.name(ofPID: pid, in: snapshot) ?? "pid \(pid)")
    }

    private func apply(_ new: RoutingSnapshot) {
        let now = new.takenAt
        ownChanges.removeAll { now.timeIntervalSince($0.at) > EventDeriver.ownChangeWindow }
        if hasSnapshot {
            guard !new.sameState(as: snapshot) else { return }
            let derived = EventDeriver.diff(from: snapshot, to: new, ownChanges: ownChanges, appName: Self.appName)
            events.insert(contentsOf: derived.reversed(), at: 0)
            if events.count > Self.historyLimit { events.removeLast(events.count - Self.historyLimit) }
        } else {
            events = [.started(at: now, appName: Self.appName)]
            hasSnapshot = true
        }
        snapshot = new
        groups = AppGrouping.groups(in: new)
        findings = Findings.derive(from: new, groups: groups)
    }

    // MARK: Changes

    func setDefault(_ role: DefaultRole, to device: DeviceID) {
        apply(OwnChange(.defaultDevice(role, device), at: Date()), control.setDefault(role, to: device))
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
        }
    }

    /// The pid holding a device exclusively, when that isn't this app.
    func otherOwner(of device: AudioDevice) -> Int32? {
        device.hogPID.flatMap { $0 == snapshot.ownPID ? nil : $0 }
    }
}
