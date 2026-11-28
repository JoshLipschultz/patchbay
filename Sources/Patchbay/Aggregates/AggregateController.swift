import AppKit
import Foundation
import Observation
import RoutingKit
import RoutingKitHAL

/// Creating, editing and removing aggregate devices.
///
/// The routing snapshot lists aggregates but not their composition, and most edits (clock, drift
/// correction) change nothing the snapshot watches. So this keeps its own composition of each
/// aggregate, read off the main thread by an HALAggregateMonitor whenever the snapshot changes or
/// an aggregate property fires. Every change it makes is checked against fresh reads until it
/// shows or a deadline passes, because the HAL can return noErr for a change it doesn't make, and
/// destroying an aggregate is asynchronous by the header's own account.
@MainActor
@Observable
final class AggregateController {
    /// UserDefaults key for the UIDs of aggregates Patchbay made. Removing aggregates on quit
    /// touches only these.
    static let createdKey = "patchbayAggregateUIDs"
    /// When to look again after asking for a change, measured from the request. Edits showed
    /// within 5 ms and a destroyed aggregate left the list within 30 ms in the self-test; the
    /// later checks are for a busy system.
    static let verifySchedule: [Duration] = [.milliseconds(50), .milliseconds(250), .milliseconds(750), .milliseconds(2_500)]

    /// The latest composition of each aggregate in the snapshot.
    private(set) var compositions: [DeviceID: AggregateComposition] = [:]
    /// Aggregates the HAL lists but doesn't describe, so a view can say so instead of waiting.
    private(set) var unreadable: Set<DeviceID> = []
    /// Separate clocks (AudioClockDevices). Offered only in developer mode, since most are system
    /// clocks people don't recognise.
    private(set) var clockDevices: [AggregateClockDevice] = []
    private(set) var createdUIDs: Set<String>
    /// Changes asked for and not yet seen, so views can show that something is happening.
    private(set) var pending: [AggregateChange] = []

    @ObservationIgnored private let store: RoutingStore
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let hal = HALAggregates()
    @ObservationIgnored private var monitor: HALAggregateMonitor?
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?
    @ObservationIgnored private var knownDevices: Set<DeviceID> = []

    init(store: RoutingStore, settings: AppSettings, defaults: UserDefaults = .standard) {
        self.store = store
        self.settings = settings
        self.defaults = defaults
        createdUIDs = Set(defaults.stringArray(forKey: Self.createdKey) ?? [])

        let monitor = HALAggregateMonitor { [weak self] tracked, compositions in
            guard let self else { return }
            Task { @MainActor in self.apply(compositions, tracked: tracked) }
        }
        self.monitor = monitor
        store.snapshotHandlers.append { [weak self] snapshot in self?.snapshotChanged(snapshot) }
        if store.hasSnapshot { snapshotChanged(store.snapshot) }

        // Synchronous on the main thread on purpose: a Task started here wouldn't run before exit.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeCreatedAggregatesIfAsked() }
        }
    }

    // MARK: Reading

    func composition(_ id: DeviceID) -> AggregateComposition? { compositions[id] }

    /// Made by Patchbay: remembered when it was made, or carrying Patchbay's UID prefix (for
    /// aggregates made before the defaults were cleared). Only remembered ones are removed on quit.
    func isMadeByPatchbay(_ c: AggregateComposition) -> Bool {
        createdUIDs.contains(c.uid) || c.uid.hasPrefix(AggregateDraft.uidPrefix)
    }

    func isPending(_ uid: String) -> Bool { pending.contains { $0.aggregateUID == uid } }

    /// An aggregate holding process taps: plumbing the app audio feature makes, private to this
    /// process, which shouldn't be edited here (and, ideally, isn't listed in the sidebar).
    func isTapAggregate(_ id: DeviceID) -> Bool { (compositions[id]?.tapCount ?? 0) > 0 }

    private func snapshotChanged(_ snapshot: RoutingSnapshot) {
        let ids = snapshot.devices.filter { $0.transport == .aggregate }.map(\.id)
        monitor?.track(ids)
        // Drop what left at once rather than waiting for the read.
        let present = Set(ids)
        if compositions.keys.contains(where: { !present.contains($0) }) {
            compositions = compositions.filter { present.contains($0.key) }
        }
        // Clock devices come and go with hardware, so they are read again only when devices do.
        let devices = Set(snapshot.devices.map(\.id))
        guard devices != knownDevices else { return }
        knownDevices = devices
        Task { @MainActor [weak self] in
            let clocks = await Task.detached(priority: .utility) { HALAggregates.clockDevices() }.value
            guard let self, clocks != self.clockDevices else { return }
            self.clockDevices = clocks
        }
    }

    private func apply(_ list: [AggregateComposition], tracked: [DeviceID]) {
        // Only aggregates still in the snapshot: a read can finish after one has gone.
        let present = Set(store.snapshot.devices.map(\.id))
        let new = Dictionary(list.filter { present.contains($0.deviceID) }.map { ($0.deviceID, $0) },
                             uniquingKeysWith: { a, _ in a })
        if new != compositions { compositions = new }
        let missing = Set(tracked).subtracting(new.keys).intersection(present)
        if missing != unreadable { unreadable = missing }
    }

    // MARK: Changes

    /// Makes a public aggregate: the point of one is that other apps can use it.
    func create(_ draft: AggregateDraft) {
        if let problem = draft.problem {
            store.lastError = problem
            return
        }
        // Remembered before asking, so it is removed on quit even if Patchbay is interrupted
        // between the call and the check.
        remember(draft.uid)
        let hal = hal
        perform(AggregateChange(.create(draft), aggregateUID: draft.uid), name: draft.trimmedName) {
            switch hal.create(draft, isPrivate: false) {
            case .success: nil
            case .failure(let error): error
            }
        } onFailure: { [weak self] in
            self?.forget(draft.uid)
        }
    }

    func setMode(_ mode: AggregateMode, of c: AggregateComposition) {
        guard mode != c.mode else { return }
        let hal = hal, id = c.deviceID
        perform(AggregateChange(.mode(mode), aggregateUID: c.uid), name: c.name) { hal.setMode(mode, of: id) }
    }

    /// A sub-device becomes the main sub-device. A clock device, if one is set, is cleared first,
    /// since it would otherwise keep controlling the time base.
    func setClock(subDevice uid: String, of c: AggregateComposition) {
        let hal = hal, id = c.deviceID
        if c.clockDevice != nil {
            perform(AggregateChange(.clockDevice(nil), aggregateUID: c.uid), name: c.name) { hal.setClockDevice(nil, of: id) }
        }
        guard uid != c.mainSubDeviceUID else { return }
        perform(AggregateChange(.mainSubDevice(uid), aggregateUID: c.uid), name: c.name) { hal.setMainSubDevice(uid, of: id) }
    }

    func setClock(device uid: String, of c: AggregateComposition) {
        let hal = hal, id = c.deviceID
        perform(AggregateChange(.clockDevice(uid), aggregateUID: c.uid), name: c.name) { hal.setClockDevice(uid, of: id) }
    }

    func setDriftCompensation(_ on: Bool, subDevice uid: String, of c: AggregateComposition) {
        let hal = hal, id = c.deviceID
        perform(AggregateChange(.driftCompensation(subDevice: uid, on: on), aggregateUID: c.uid), name: c.name) {
            hal.setDriftCompensation(on, subDevice: uid, of: id)
        }
    }

    func setDriftQuality(_ quality: AggregateSubDevice.DriftQuality, subDevice uid: String, of c: AggregateComposition) {
        let hal = hal, id = c.deviceID
        perform(AggregateChange(.driftQuality(subDevice: uid, quality), aggregateUID: c.uid), name: c.name) {
            hal.setDriftQuality(quality, subDevice: uid, of: id)
        }
    }

    /// Turns drift correction on for every sub-device that needs it and lacks it.
    func correctDrift(of c: AggregateComposition) {
        for sub in c.uncorrected { setDriftCompensation(true, subDevice: sub.uid, of: c) }
    }

    /// Changes which devices are in the aggregate and their order. Setting the list resets every
    /// sub-device's drift correction, so the settings are put back straight after, and each one
    /// is checked like any other change. When the clock leaves, the first remaining device takes
    /// over.
    func setSubDevices(_ uids: [String], of c: AggregateComposition) {
        guard !uids.isEmpty, uids != c.subDevices.map(\.uid) else { return }
        let hal = hal, id = c.deviceID, name = c.name
        lastErrorReset()
        let list = AggregateChange(.subDevices(uids), aggregateUID: c.uid)
        pending.append(list)
        Task { @MainActor [weak self] in
            let (error, plan, connected) = await Task.detached(priority: .userInitiated) {
                let domains = Dictionary(uniqueKeysWithValues: uids.map { ($0, HALAggregates.clockDomain(ofDeviceUID: $0)) })
                let plan = c.driftSettings(afterSettingSubDevices: uids, clockDomains: domains)
                let listError = hal.setSubDevices(uids, of: id, drift: plan)
                var mainError: ControlError?
                if let main = c.mainSubDeviceUID, !uids.contains(main), let first = uids.first, c.clockDevice == nil {
                    mainError = hal.setMainSubDevice(first, of: id)
                }
                let connected = Set(uids.filter { HALAggregates.deviceID(forUID: $0) != nil })
                return (listError ?? mainError, plan, connected)
            }.value
            guard let self else { return }
            // A device that isn't connected has no drift setting to check.
            var changes = [list] + plan.filter { connected.contains($0.key) }.flatMap { uid, setting in
                [AggregateChange(.driftCompensation(subDevice: uid, on: setting.on), aggregateUID: c.uid),
                 AggregateChange(.driftQuality(subDevice: uid, setting.quality), aggregateUID: c.uid)]
            }
            if let main = c.mainSubDeviceUID, !uids.contains(main), let first = uids.first, c.clockDevice == nil {
                changes.append(AggregateChange(.mainSubDevice(first), aggregateUID: c.uid))
            }
            self.pending.append(contentsOf: changes.dropFirst())
            self.finish(changes, name: name, error: error)
        }
    }

    func destroy(_ c: AggregateComposition) {
        let hal = hal, id = c.deviceID, uid = c.uid
        perform(AggregateChange(.destroy, aggregateUID: uid), name: c.name) { hal.destroy(id) } onApplied: { [weak self] in
            self?.forget(uid)
        }
    }

    // MARK: Checking

    /// Runs one change off the main thread, then checks it shows.
    private func perform(_ change: AggregateChange, name: String, _ work: @escaping @Sendable () -> ControlError?,
                         onFailure: (@MainActor () -> Void)? = nil, onApplied: (@MainActor () -> Void)? = nil) {
        lastErrorReset()
        pending.append(change)
        Task { @MainActor [weak self] in
            let error = await Task.detached(priority: .userInitiated) { work() }.value
            guard let self else { return }
            self.finish([change], name: name, error: error, onFailure: onFailure, onApplied: onApplied)
        }
    }

    /// Reports a refusal at once; otherwise looks again on `verifySchedule` until every change
    /// shows, and reports the first that never did.
    private func finish(_ changes: [AggregateChange], name: String, error: ControlError?,
                        onFailure: (@MainActor () -> Void)? = nil, onApplied: (@MainActor () -> Void)? = nil) {
        if let error {
            done(changes)
            store.lastError = error.message
            onFailure?()
            return
        }
        monitor?.refreshSoon()
        store.refreshSoon()
        Task { @MainActor [weak self] in
            let start = ContinuousClock.now
            var remaining = changes
            var last: (listed: Bool, composition: AggregateComposition?) = (false, nil)
            for deadline in Self.verifySchedule {
                try? await Task.sleep(until: start + deadline, clock: .continuous)
                guard let uid = remaining.first?.aggregateUID else { break }
                last = await Task.detached(priority: .userInitiated) {
                    let id = HALAggregates.deviceID(forUID: uid)
                    return (id != nil, id.flatMap(HALAggregates.composition))
                }.value
                remaining.removeAll { $0.isApplied(listed: last.listed, composition: last.composition) }
                if remaining.isEmpty { break }
            }
            guard let self else { return }
            self.done(changes)
            self.monitor?.refreshSoon()
            if let failed = remaining.first {
                self.store.lastError = failed.whyNotApplied(listed: last.listed, composition: last.composition, name: name)
                onFailure?()
            } else {
                onApplied?()
            }
        }
    }

    private func done(_ changes: [AggregateChange]) {
        for change in changes {
            if let i = pending.firstIndex(of: change) { pending.remove(at: i) }
        }
    }

    /// Like RoutingStore's own changes, a new request clears the previous error.
    private func lastErrorReset() { store.lastError = nil }

    // MARK: Made by Patchbay

    private func remember(_ uid: String) {
        createdUIDs.insert(uid)
        defaults.set(createdUIDs.sorted(), forKey: Self.createdKey)
    }

    private func forget(_ uid: String) {
        createdUIDs.remove(uid)
        defaults.set(createdUIDs.sorted(), forKey: Self.createdKey)
    }

    /// Removes the aggregates Patchbay made, when the setting asks for it. Runs synchronously in
    /// willTerminate; AudioHardwareDestroyAggregateDevice returns at once and coreaudiod finishes
    /// the removal after Patchbay has gone.
    private func removeCreatedAggregatesIfAsked() {
        guard settings.removeAggregatesOnQuit else { return }
        for uid in createdUIDs {
            guard let id = HALAggregates.deviceID(forUID: uid) else { continue }
            if hal.destroy(id) == nil { createdUIDs.remove(uid) }
        }
        defaults.set(createdUIDs.sorted(), forKey: Self.createdKey)
    }
}
