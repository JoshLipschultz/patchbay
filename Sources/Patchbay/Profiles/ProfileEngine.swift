import AppKit
import Foundation
import Observation
import RoutingKit
import SwiftUI

/// Saved routing setups that switch on by trigger.
///
/// Runs `ProfileState` on every snapshot and carries out what `ProfilePlanner` says: defaults and
/// rates through the store, volume directly, app rules through `AppAudioController`. Profiles are
/// saved as JSON in the support directory.
@MainActor
@Observable
final class ProfileEngine {
    /// Highest priority first; Default last.
    private(set) var profiles: [Profile] = []
    private(set) var activeProfileID: UUID?
    private(set) var suggestionID: UUID?
    private(set) var hold: ProfileState.Hold?
    private(set) var matchingIDs: Set<UUID> = []
    /// A problem reading or saving profiles, or applying one.
    var lastError: String?

    /// The defaults at launch, restored on quit when Settings asks. Owned here so it lives as
    /// long as the app.
    let launchDefaults: LaunchDefaults

    @ObservationIgnored private let store: RoutingStore
    @ObservationIgnored private let appAudio: AppAudioController
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var library: ProfileLibrary
    @ObservationIgnored private var state = ProfileState()
    /// What the active profile resolved to when last applied, so only what changes is redone.
    @ObservationIgnored private var applied: ProfileTargets?
    /// The version of the active profile last applied, so rules removed by an edit or a switch
    /// go back to neutral.
    @ObservationIgnored private var appliedProfile: Profile?
    @ObservationIgnored private var previousSnapshot: RoutingSnapshot?
    /// Default changes this engine asked for, to tell them from ones made by hand.
    @ObservationIgnored private var ownChanges: [OwnChange] = []
    @ObservationIgnored private var evaluationScheduled = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?
    /// App rules this engine set and hasn't set back, saved across launches. AppAudioController
    /// keeps them as ordinary saved rules, so a profile that was on when Patchbay quit would
    /// otherwise leave its rules behind for good. At launch, those the active profile doesn't set
    /// go back to neutral, but only if nobody has changed them since.
    @ObservationIgnored private var appliedRules: [String: AppRule] = [:]
    @ObservationIgnored private var leftoversChecked = false
    static let appliedRulesKey = "profileAppliedRules"

    init(store: RoutingStore, appAudio: AppAudioController, settings: AppSettings) {
        self.store = store
        self.appAudio = appAudio
        launchDefaults = LaunchDefaults(store: store, settings: settings)
        fileURL = AppSettings.supportDirectory.appendingPathComponent("profiles.json")
        library = ProfileLibrary()
        library = load()
        profiles = library.profiles
        if let data = UserDefaults.standard.data(forKey: Self.appliedRulesKey),
           let saved = try? JSONDecoder().decode([String: AppRule].self, from: data) {
            appliedRules = saved
        }
        store.snapshotHandlers.append { [weak self] snapshot in self?.snapshotChanged(snapshot) }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNow() }
        }
    }

    // MARK: Reading

    // Views read through the observed properties, not `library`, so they redraw on every edit.
    var activeProfile: Profile? { profile(activeProfileID) }
    var activeProfileName: String? { activeProfile?.name }
    var suggestedProfile: Profile? { profile(suggestionID) }

    func profile(_ id: UUID?) -> Profile? {
        guard let id else { return nil }
        return profiles.first { $0.id == id }
    }

    /// Whether a profile's triggers matched at the last evaluation.
    func matches(_ id: UUID) -> Bool { matchingIDs.contains(id) }

    /// What turning a profile on would change now.
    func preview(of profile: Profile) -> ProfilePlan {
        ProfilePlanner.plan(profile, in: store.snapshot, rules: currentRules(profile, appliedProfile),
                            leaving: appliedProfile, groups: store.groups)
    }

    // MARK: Choosing by hand

    func turnOn(_ id: UUID) {
        state.turnOn(id)
        evaluate()
    }

    func acceptSuggestion() {
        state.acceptSuggestion()
        evaluate()
    }

    func dismissSuggestion() {
        state.dismissSuggestion()
        publish()
    }

    /// Let profiles change things again after a default was changed by hand.
    func resume() {
        state.resume()
        evaluate()
    }

    // MARK: Editing

    /// Adds a profile holding the current setup, at the top of the list, and returns it.
    @discardableResult
    func addFromCurrentSetup() -> Profile {
        let rules = Dictionary(store.groups.compactMap { g in g.ruleKey.map { ($0, appAudio.rule(for: $0)) } },
                               uniquingKeysWith: { a, _ in a })
        var profile = Profile.fromCurrentSetup(store.snapshot, rules: rules, groups: store.groups)
        profile.name = library.uniqueName(profile.name)
        return add(profile)
    }

    @discardableResult
    func addEmpty() -> Profile {
        add(Profile(name: library.uniqueName("New profile"), activation: .manual))
    }

    @discardableResult
    func duplicate(_ id: UUID) -> Profile? {
        guard var copy = library.profile(id), !copy.isDefault else { return nil }
        copy.id = UUID()
        copy.name = library.uniqueName(copy.name)
        let index = (library.profiles.firstIndex { $0.id == id } ?? -1) + 1
        return add(copy, at: index)
    }

    @discardableResult
    private func add(_ profile: Profile, at index: Int = 0) -> Profile {
        library.insert(profile, at: index)
        changed()
        return profile
    }

    func update(_ profile: Profile) {
        guard library.profile(profile.id) != profile else { return }
        library.update(profile)
        changed()
    }

    func remove(_ id: UUID) {
        library.remove(id)
        changed()
    }

    /// Reorders the profiles above Default.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        library.move(fromOffsets: source, toOffset: destination)
        changed()
    }

    private func changed() {
        profiles = library.profiles
        scheduleSave()
        scheduleEvaluation()
    }

    // MARK: Evaluating

    private func snapshotChanged(_ snapshot: RoutingSnapshot) {
        let now = snapshot.takenAt
        ownChanges.removeAll { now.timeIntervalSince($0.at) > EventDeriver.ownChangeWindow }
        // Judged here, before evaluating, so the person's change is seen before anything could
        // move the default back. Only matters while the active profile sets defaults.
        if let previous = previousSnapshot, activeProfile?.devices.isEmpty == false,
           ProfilePlanner.defaultsChangedByHand(from: previous, to: snapshot, engineChanges: ownChanges) {
            state.noteManualChange()
        }
        previousSnapshot = snapshot
        scheduleEvaluation()
    }

    /// One evaluation per main-actor turn, after the store has finished with the snapshot: its
    /// event handlers run after the snapshot handlers, and recording an event in between would
    /// interleave them.
    private func scheduleEvaluation() {
        guard !evaluationScheduled else { return }
        evaluationScheduled = true
        Task { @MainActor [weak self] in self?.evaluate() }
    }

    private func evaluate() {
        evaluationScheduled = false
        guard store.hasSnapshot else { return }
        let snapshot = store.snapshot
        let decision = state.evaluate(library.profiles, in: snapshot, groups: store.groups)
        publish()
        guard let profile = library.profile(decision.activeID) else { return }
        if !leftoversChecked {
            leftoversChecked = true
            let settled = ProfilePlanner.settleLeftovers(applied: appliedRules, active: profile,
                                                         currentRule: { appAudio.rule(for: $0) })
            for key in settled.reset { appAudio.setRule(.neutral, for: key) }
            appliedRules = settled.applied
            saveAppliedRules()
        }
        // Stop tracking rules changed by hand since the engine set them. The planner sets nothing
        // when a rule already matches its target, so without this a rule the person changed back
        // would stay tracked and could be reset at a later launch.
        let owned = ProfilePlanner.stillApplied(appliedRules, currentRule: { appAudio.rule(for: $0) })
        if owned != appliedRules {
            appliedRules = owned
            saveAppliedRules()
        }

        var actions: [ProfileAction] = []
        var plan: ProfilePlan?
        if decision.apply != .nothing {
            let leaving = appliedProfile
            let built = ProfilePlanner.plan(profile, in: snapshot, rules: currentRules(profile, leaving),
                                            leaving: leaving, groups: store.groups)
            actions = decision.apply == .everything ? built.actions : built.actions(since: applied)
            applied = built.targets
            appliedProfile = profile
            plan = built
        }

        if decision.switched, !(decision.isFirst && profile.isDefault && actions.isEmpty) {
            let changes = plan?.steps.compactMap { step in step.action.flatMap { actions.contains($0) ? step.text : nil } } ?? []
            let reason = decision.reason + (changes.isEmpty ? "" : " " + changes.joined(separator: ". ") + ".")
            store.record(RoutingEvent(time: Date(), kind: .profiles, summary: "Profile \(profile.name) turned on",
                                      cause: decision.cause, confidence: .certain, reason: reason))
        }
        perform(actions)
    }

    private func perform(_ actions: [ProfileAction]) {
        for action in actions {
            switch action {
            case .setDefault(let role, let device):
                ownChanges.append(OwnChange(.defaultDevice(role, device), at: Date()))
                store.setDefault(role, to: device)
            case .setRate(let device, let rate):
                store.setRate(rate, on: device)
            case .setVolume(let device, let volume):
                store.setOutputVolume(volume, on: device)
                store.refreshSoon()
            case .setAppRule(let key, let rule):
                appAudio.setRule(rule, for: key)
                appliedRules[key] = rule.isNeutral ? nil : rule
                saveAppliedRules()
            }
        }
    }

    private func saveAppliedRules() {
        guard !AppSettings.isTestRun else { return }
        if let data = try? JSONEncoder().encode(appliedRules) {
            UserDefaults.standard.set(data, forKey: Self.appliedRulesKey)
        }
    }

    private func publish() {
        if activeProfileID != state.activeID { activeProfileID = state.activeID }
        if suggestionID != state.suggestion { suggestionID = state.suggestion }
        if hold != state.hold { hold = state.hold }
        if matchingIDs != state.matchingProfiles { matchingIDs = state.matchingProfiles }
    }

    /// The rules in effect for the apps two profiles mention.
    private func currentRules(_ profile: Profile, _ other: Profile?) -> [String: AppRule] {
        let keys = Set(profile.appRules.keys).union((other?.appRules ?? [:]).keys)
        return Dictionary(uniqueKeysWithValues: keys.map { ($0, appAudio.rule(for: $0)) })
    }

    // MARK: Saving

    private func load() -> ProfileLibrary {
        guard let data = try? Data(contentsOf: fileURL) else { return ProfileLibrary() }
        do {
            return try ProfileLibrary.decode(data)
        } catch {
            // Keep the unreadable file rather than overwrite it with an empty list.
            let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
                .replacingOccurrences(of: ":", with: "-")
            let aside = fileURL.deletingLastPathComponent().appendingPathComponent("profiles (unreadable \(stamp)).json")
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            lastError = "Saved profiles couldn't be read, so they were set aside as “\(aside.lastPathComponent)”."
            return ProfileLibrary()
        }
    }

    /// Edits arrive per keystroke; write once they pause.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard !AppSettings.isTestRun else { return }
        do {
            try library.encoded().write(to: fileURL, options: .atomic)
        } catch {
            lastError = "Profiles couldn't be saved: \(error.localizedDescription)"
        }
    }
}

/// The active profile in the popover header, or a suggestion to turn one on.
struct ProfileChip: View {
    @Environment(ProfileEngine.self) private var profiles

    var body: some View {
        if let suggested = profiles.suggestedProfile {
            HStack(spacing: 2) {
                Button { profiles.acceptSuggestion() } label: {
                    Pill(text: "Turn on \(suggested.name)?", systemImage: "slider.horizontal.3", tint: .blue)
                }
                .buttonStyle(.plain)
                .help("Its trigger matches. Click to turn it on.")
                Button { profiles.dismissSuggestion() } label: {
                    Image(systemName: "xmark").font(.caption2).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Not now")
                .accessibilityLabel("Not now")
            }
        } else if let active = profiles.activeProfile, !(active.isDefault && profiles.profiles.count == 1) {
            let held = profiles.hold == .devices
            Pill(text: active.name, systemImage: held ? "pause.circle" : nil, tint: active.isDefault ? .secondary : .green)
                .help(held ? "\(active.name) is paused because a default device was changed by hand. "
                    + "It takes over again when a trigger fires." : "The profile that's on")
        }
    }
}
