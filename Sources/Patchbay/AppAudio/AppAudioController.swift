import AppKit
import CoreAudio
import Foundation
import Observation
import RoutingKit
import RoutingKitTap

/// Per-app volume, mute and rerouting, applied with process taps.
///
/// Re-plans on every snapshot with the pure `TapPlanner` and makes the running sessions match:
/// start what's new, apply gain changes live, replace a session whose processes, destination or
/// muting changed, stop the rest. Rules are saved in UserDefaults under `appRules`.
///
/// A tap mutes its app even when macOS won't let Patchbay hear it, so volume and output rules
/// start with a tap that only listens, and switch to one that mutes once any tap has delivered a
/// non-zero sample this run. Mute rules mute from the start.
@MainActor
@Observable
final class AppAudioController {
    /// Inferred, since macOS has no call to ask: `.granted` once any tap delivers a non-zero sample,
    /// `.denied` when taps of playing apps deliver nothing but zeros (see `checkPermission`).
    private(set) var permission: CapturePermission = .notDetermined
    /// Rules by `AppGroup.ruleKey`. Neutral rules are not stored.
    private(set) var rules: [String: AppRule] = [:]
    /// The latest plan: which apps are tapped, and why the others with rules aren't.
    private(set) var plan = TapPlanResult()
    private(set) var statuses: [String: TapStatus] = [:]
    /// The tap's own format per app, once its session runs.
    private(set) var formats: [String: TapFormat] = [:]
    /// Meter levels, kept apart from everything else so only the meters redraw at 20 Hz.
    private(set) var levels: [String: Float] = [:]

    enum TapStatus: Equatable {
        case starting
        /// Running, and no audio has arrived yet: tap auto start holds IO until the app plays.
        case waiting
        case playing
        case failed(String)
    }

    static let rulesKey = "appRules"
    /// Set once any tap on this Mac has delivered audio, so a later run waits longer before
    /// warning that the permission is off. Only the warning waits: it's stored by bundle ID while
    /// the permission follows the code signature, so it is never taken as the permission itself.
    static let heardKey = "tapAudioHeard"
    /// How long taps of playing apps may deliver only zeros before Patchbay warns that it can't
    /// hear them: long enough to ride out an app starting with a moment of digital silence. A
    /// paused player can keep its stream open and send zeros for longer, so once a tap has been
    /// heard on this Mac, much longer. Nothing is muted on this guess: until a tap is heard, only
    /// mute rules mute.
    static let silenceBeforeDenied: TimeInterval = 6
    static let silenceBeforeDeniedOnceHeard: TimeInterval = 30
    /// How long a replacement session may take to start reading before the old one is stopped anyway.
    static let replaceTimeout: TimeInterval = 1.5
    static let meterInterval: Duration = .milliseconds(50)

    @ObservationIgnored private let store: RoutingStore
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let log = TapLog.logger
    @ObservationIgnored private var sessions: [String: Running] = [:]
    @ObservationIgnored private var retiring: [Retiring] = []
    /// A plan that failed to start isn't retried until something about it changes.
    @ObservationIgnored private var failedIdentities: [String: TapPlan.Identity] = [:]
    @ObservationIgnored private var silentSince: [String: Date] = [:]
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var openedSettings = false
    @ObservationIgnored private var retriedOnActivation = false
    @ObservationIgnored private var isTerminating = false
    /// Set by `-tapTestBundleID`: the test rule is applied without being saved, and levels are
    /// logged once a second.
    @ObservationIgnored private let testKey: String?
    /// `-tapTestFailRebuild YES`, with a test key: every replacement session fails.
    @ObservationIgnored private var failRebuildsForTesting = false
    @ObservationIgnored private var secondPeaks: [String: (input: Float, output: Float)] = [:]
    @ObservationIgnored private var lastSecondLog = Date()
    @ObservationIgnored private var lastSecondCycles: [String: UInt64] = [:]

    private struct Running {
        let session: TapSession
        let token: UUID
        var plan: TapPlan
    }

    /// An old session kept playing while its replacement starts silent, so a rebuild neither
    /// lets the app through unchanged nor plays it twice.
    private struct Retiring {
        /// The session being replaced, with its token and plan, so it can take over again if its
        /// replacement fails.
        let oldRunning: Running
        var old: TapSession { oldRunning.session }
        let replacement: TapSession
        let since: Date
        var fadedAt: Date?
    }

    init(store: RoutingStore, settings: AppSettings) {
        self.store = store
        self.settings = settings
        defaults = .standard

        // `-tapTestBundleID com.example.app -tapTestGain 0.5 [-tapTestOutputUID <uid>]`, read from
        // the arguments domain like `-initialView`. A test run leaves the saved rules alone both
        // ways: it doesn't apply them, so only the test app is tapped, and it doesn't save.
        let args = UserDefaults.standard
        testKey = args.string(forKey: "tapTestBundleID").flatMap { $0.isEmpty ? nil : $0 }
        if testKey == nil, let data = defaults.data(forKey: Self.rulesKey),
           let saved = try? JSONDecoder().decode([String: AppRule].self, from: data) {
            rules = saved.filter { !$0.value.isNeutral }
        }
        // `-tapTestMuteFirst <seconds>`: the test rule starts muted and becomes the rule above after
        // that long, so a rebuild from a muting tap to a listening one can be tested.
        var unmuteLater: (rule: AppRule, after: Double)?
        if let testKey {
            let gain = args.string(forKey: "tapTestGain").flatMap(Float.init) ?? 1
            let uid = args.string(forKey: "tapTestOutputUID").flatMap { $0.isEmpty ? nil : $0 }
            let rule = AppRule(volume: max(0, min(1, gain)), outputDeviceUID: uid)
            rules[testKey] = rule.isNeutral ? nil : rule
            failRebuildsForTesting = args.bool(forKey: "tapTestFailRebuild")
            let muteFirst = args.double(forKey: "tapTestMuteFirst")
            if muteFirst > 0 {
                rules[testKey] = AppRule(volume: rule.volume, muted: true, outputDeviceUID: uid)
                unmuteLater = (rule, muteFirst)
                log.notice("test mode: muted for the first \(muteFirst, privacy: .public) s")
            }
            log.notice("test mode: \(testKey, privacy: .public) gain \(rule.volume, privacy: .public) output \(uid ?? "follow the app", privacy: .public)\(rule.isNeutral ? " (neutral: no tap)" : "", privacy: .public); saved rules are neither applied nor changed this run")
        }

        store.snapshotHandlers.append { [weak self] _ in self?.replan() }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAll(wait: true) }
        })
        // Coming back from System Settings after opening it from the banner, try again. Also once
        // after a first-ever denial: the first tap shows the macOS prompt, and a slow answer to
        // it looks like silence.
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.permission == .denied else { return }
                let firstTime = !self.defaults.bool(forKey: Self.heardKey) && !self.retriedOnActivation
                guard self.openedSettings || firstTime else { return }
                self.openedSettings = false
                self.retriedOnActivation = true
                self.retry()
            }
        })
        logPreflight()
        replan()
        if let testKey, let unmuteLater {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(unmuteLater.after))
                self?.log.notice("test mode: unmuting")
                self?.setRule(unmuteLater.rule, for: testKey)
            }
        }
    }

    func rule(for key: String) -> AppRule { rules[key] ?? .neutral }

    func setRule(_ rule: AppRule, for key: String) {
        rules[key] = rule.isNeutral ? nil : rule
        if failedIdentities[key] != nil { failedIdentities[key] = nil }
        save()
        replan()
    }

    /// Back to normal: no rule, so no tap, and the app plays as it would without Patchbay.
    func resetRule(for key: String) { setRule(.neutral, for: key) }

    /// Every app back to normal, running or not.
    func resetAllRules() {
        guard !rules.isEmpty else { return }
        rules = [:]
        failedIdentities = [:]
        save()
        replan()
    }

    /// Recent peak level of an app's output, 0...1, while it is tapped. Nil when not measured.
    /// Measured before Patchbay's gain, so a muted app still shows that it is playing.
    func level(for key: String) -> Float? { levels[key] }

    func status(for key: String) -> TapStatus? { statuses[key] }

    /// A session is running or starting for this app (not failed, not paused).
    func isTapped(_ key: String) -> Bool {
        switch statuses[key] {
        case .starting?, .waiting?, .playing?: true
        case .failed?, nil: false
        }
    }
    func tapPlan(for key: String) -> TapPlan? { plan.taps[key] }
    func skipReason(for key: String) -> TapSkipReason? { plan.skipped[key] }

    /// Privacy & Security, System Audio Recording. The anchor and legacy pane ID come from the
    /// Privacy settings extension on macOS 27 (`Privacy_AudioCapture` next to
    /// `TCCServiceAudioCapture` in its binary; `legacyBundleIdentifier` com.apple.preference.security
    /// and `allowsXAppleSystemPreferencesURLScheme` in its Info.plist). Falls back to the pane itself.
    func openPrivacySettings() {
        openedSettings = true
        let urls = ["x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
                    "x-apple.systempreferences:com.apple.preference.security"]
        for string in urls {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    /// A tap delivered a non-zero sample, so System Audio Recording is on. Recordings report here
    /// too; they only ever prove it's on, and never conclude it's off. Re-plans, so listening taps
    /// become muting ones and their rules take effect.
    func noteCaptureHeard(from name: String) {
        guard permission != .granted else { return }
        permission = .granted
        retriedOnActivation = false
        defaults.set(true, forKey: Self.heardKey)
        log.notice("\(name, privacy: .public): a tap delivers audio, so System Audio Recording is on; applying volume and output rules")
        replan()
    }

    /// Forget the conclusion that taps can't hear anything and rebuild every session, in case the
    /// permission was turned on since: whether a running tap starts delivering audio then is
    /// unknown, while a new one is checked when it's made.
    func retry() {
        permission = .notDetermined
        failedIdentities.removeAll()
        silentSince.removeAll()
        log.notice("trying the taps again")
        for (key, running) in sessions { replace(key, with: running.plan) }
        replan()
    }

    private func save() {
        guard testKey == nil else { return }
        if let data = try? JSONEncoder().encode(rules) { defaults.set(data, forKey: Self.rulesKey) }
    }

    // MARK: Planning

    private func replan() {
        let next = TapPlanner.plan(snapshot: store.snapshot, rules: rules, groups: store.groups,
                                   captureConfirmed: permission == .granted)
        if next != plan { plan = next }
        reconcile()
    }

    private func reconcile() {
        guard !isTerminating else { return }
        // Taps keep running when permission is inferred to be off: a mute rule's tap silences its
        // app either way, and a volume or output rule's tap only listens until a tap is heard, so
        // it leaves the app alone. The inference rests on silence and can be wrong (an idle app
        // can hold its output open and send zeros), so it changes nothing that's playing.
        let wanted = plan.taps
        for key in sessions.keys where wanted[key] == nil { stop(key) }
        for (key, tap) in wanted {
            if var running = sessions[key] {
                // A rebuild that failed keeps the old session running; don't retry it on every
                // snapshot, only once something about the plan changes again.
                if running.plan.identity != tap.identity, failedIdentities[key] == tap.identity {
                    // Still give the kept session the latest level, when it mutes the same way.
                    // (One that mutes while the rule doesn't was stopped when the rebuild failed.)
                    if running.plan.mutesApp == tap.mutesApp { running.session.meters.setGain(tap.playedGain) }
                    continue
                }
                if running.plan.identity == tap.identity {
                    if running.plan != tap {
                        running.session.meters.setGain(tap.playedGain)
                        running.plan = tap
                        sessions[key] = running
                    }
                } else {
                    replace(key, with: tap)
                }
            } else if failedIdentities[key] != tap.identity {
                failedIdentities[key] = nil
                start(key, tap, hold: false)
            }
        }
        for key in statuses.keys where sessions[key] == nil && !isFailed(key) { statuses[key] = nil }
        // A failure is forgotten once the app no longer needs a tap, so it's tried again later.
        for key in failedIdentities.keys where plan.taps[key] == nil {
            failedIdentities[key] = nil
            statuses[key] = nil
        }
        publishTaps()
        updateMeterTask()
    }

    /// Where Patchbay plays apps now. From the sessions, not the plan: an app whose tap failed is
    /// heard on its own device.
    private func publishTaps() { store.setTaps(sessions.mapValues(\.plan)) }

    /// The muted device an app is being heard on, or rather isn't.
    func mutedDestination(of group: AppGroup, in snapshot: RoutingSnapshot) -> AudioDevice? {
        Findings.mutedDestination(of: group, in: snapshot, taps: store.taps)
    }

    private func isFailed(_ key: String) -> Bool {
        if case .failed = statuses[key] { return true }
        return false
    }

    @discardableResult
    private func start(_ key: String, _ tap: TapPlan, hold: Bool) -> TapSession {
        var spec = TapSessionSpec(key: key, name: tap.name, processObjectIDs: tap.processObjectIDs,
                                  destinationID: tap.destination.raw, destinationUID: tap.destinationUID,
                                  followsClock: tap.followsClock, mutesApp: tap.mutesApp)
        spec.failsForTesting = hold && failRebuildsForTesting
        let token = UUID()
        let session = TapSession(spec: spec, gain: tap.playedGain, hold: hold, aggregateUIDPrefix: TapPlanner.aggregateUIDPrefix) {
            [weak self] state in
            Task { @MainActor in self?.handle(state, key: key, token: token) }
        }
        sessions[key] = Running(session: session, token: token, plan: tap)
        // A replacement keeps the status the person already sees.
        if !hold || statuses[key] == nil { statuses[key] = .starting }
        session.start()
        return session
    }

    private func replace(_ key: String, with tap: TapPlan) {
        guard let current = sessions[key] else { return }
        log.notice("\(tap.name, privacy: .public): rebuilding for processes \(tap.processObjectIDs, privacy: .public) on \(tap.destinationUID, privacy: .public), \(tap.mutesApp ? "muting" : "listening", privacy: .public)")
        // The session that plays until the new one takes over. If the current one is itself a
        // replacement that hasn't taken over yet, the one it was replacing is still the one
        // playing: keep that, and drop the unfinished one, which is silent.
        var playing = current
        if let index = retiring.firstIndex(where: { $0.replacement === current.session }) {
            let r = retiring.remove(at: index)
            if r.fadedAt == nil {
                log.notice("\(tap.name, privacy: .public): dropping the rebuild that hadn't taken over yet")
                current.session.stop()
                playing = r.oldRunning
            } else {
                r.old.stop()
            }
        }
        let replacement = start(key, tap, hold: true)
        retiring.append(Retiring(oldRunning: playing, replacement: replacement, since: Date()))
    }

    private func stop(_ key: String) {
        guard let running = sessions.removeValue(forKey: key) else { return }
        for (index, r) in retiring.enumerated().reversed() where r.replacement === running.session {
            r.old.stop()
            retiring.remove(at: index)
        }
        running.session.stop()
        levels[key] = nil
        formats[key] = nil
        silentSince[key] = nil
    }

    /// Quitting: tear everything down in order, waiting briefly. If a teardown is stuck, the HAL
    /// removes a process's private taps and aggregates when it exits anyway.
    private func stopAll(wait: Bool) {
        isTerminating = true
        let all = sessions.values.map(\.session) + retiring.map(\.old)
        sessions.removeAll()
        retiring.removeAll()
        meterTask?.cancel()
        meterTask = nil
        guard !all.isEmpty else { return }
        let group = DispatchGroup()
        for session in all { session.stop(group: group) }
        guard wait else { return }
        if group.wait(timeout: .now() + .seconds(1)) == .timedOut {
            log.error("teardown of \(all.count, privacy: .public) tap sessions didn't finish before quitting")
        } else {
            log.notice("stopped \(all.count, privacy: .public) tap sessions before quitting")
        }
    }

    private func handle(_ state: TapSessionState, key: String, token: UUID) {
        guard let running = sessions[key], running.token == token else { return }
        switch state {
        case .starting:
            break
        case .running(let tap, _):
            formats[key] = tap
            statuses[key] = running.session.meters.cycleCount > 0 ? .playing : .waiting
        case .failed(let step, let status):
            failedIdentities[key] = running.plan.identity
            // A failed rebuild: the session it was replacing stays, as close to the rule as it can
            // get, unless it mutes the app while the rule no longer does. Keeping that one would
            // silence the app against the rule, so it stops too and the app plays as it would
            // without Patchbay.
            if let index = retiring.firstIndex(where: { $0.replacement === running.session }) {
                let r = retiring.remove(at: index)
                let wanted = running.plan
                let failure = "\(step): \(TapLog.status(status))"
                if r.oldRunning.plan.mutesApp, !wanted.mutesApp {
                    r.old.stop()
                    log.error("\(wanted.name, privacy: .public): rebuilding failed (\(failure, privacy: .public)); the previous tap mutes the app and the rule no longer does, so it stops too")
                } else {
                    if r.oldRunning.plan.mutesApp == wanted.mutesApp { r.old.meters.setGain(wanted.playedGain) }
                    r.old.meters.setHold(false)
                    sessions[key] = r.oldRunning
                    log.error("\(wanted.name, privacy: .public): rebuilding failed (\(failure, privacy: .public)); keeping the previous tap")
                    publishTaps()
                    updateMeterTask()
                    return
                }
            }
            statuses[key] = .failed("Couldn't \(step): \(TapLog.status(status))")
            sessions[key] = nil
            levels[key] = nil
            publishTaps()
            updateMeterTask()
        case .stopped:
            break
        }
    }

    // MARK: Meters, permission and replacement, at 20 Hz while anything runs

    private func updateMeterTask() {
        let needed = !sessions.isEmpty || !retiring.isEmpty
        if needed, meterTask == nil {
            meterTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.meterInterval)
                    self?.tick()
                }
            }
        } else if !needed, let task = meterTask {
            task.cancel()
            meterTask = nil
            if !levels.isEmpty { levels.removeAll() }
        }
    }

    private func tick() {
        let now = Date()
        var nextLevels = levels
        for (key, running) in sessions {
            let reading = running.session.meters.read()
            let shown = max(reading.inputPeak, (nextLevels[key] ?? 0) * 0.85)
            nextLevels[key] = shown < 0.001 ? 0 : shown
            if reading.cycles > 0, statuses[key] == .waiting { statuses[key] = .playing }
            if reading.audibleCycles > 0 { noteCaptureHeard(from: running.plan.name) }
            checkPermission(key, reading: reading, now: now)
            let peaks = secondPeaks[key] ?? (0, 0)
            secondPeaks[key] = (max(peaks.input, reading.inputPeak), max(peaks.output, reading.outputPeak))
        }
        for key in nextLevels.keys where sessions[key] == nil { nextLevels[key] = nil }
        // Redraw only for a visible change.
        if nextLevels.keys != levels.keys || nextLevels.contains(where: { abs($0.value - (levels[$0.key] ?? 0)) > 0.004 }) {
            levels = nextLevels
        }
        advanceReplacements(now: now)
        if testKey != nil, now.timeIntervalSince(lastSecondLog) >= 1 { logSecond(now: now) }
    }

    /// Logs TCC's answer at launch beside what the taps will show. Changes nothing. Read once:
    /// a process keeps the answer it got first (see CapturePreflight).
    private func logPreflight() {
        Task.detached(priority: .utility) { [log] in
            let (answer, raw) = CapturePreflight.read()
            log.notice("TCC preflight for System Audio Recording at launch: \(answer.rawValue, privacy: .public) (\(raw.map(String.init) ?? "no call", privacy: .public))")
        }
    }

    /// No status code says a tap is denied: every call returns noErr and the tap delivers zeros
    /// (reported by developers; Apple's forums say there's no API to check). So: when a tapped app
    /// reports it's playing, IO cycles arrive, and none has carried a non-zero sample for a few
    /// seconds, conclude Patchbay can't hear it. Any non-zero sample, from any tap, means granted.
    private func checkPermission(_ key: String, reading: TapMeters.Reading, now: Date) {
        guard permission == .notDetermined else { return }
        let playing = store.groups.contains { $0.ruleKey == key && $0.isPlaying }
        guard playing, reading.cycles > 0, reading.audibleCycles == 0 else {
            silentSince[key] = nil
            return
        }
        let since = silentSince[key] ?? now
        silentSince[key] = since
        let limit = defaults.bool(forKey: Self.heardKey) ? Self.silenceBeforeDeniedOnceHeard : Self.silenceBeforeDenied
        guard now.timeIntervalSince(since) >= limit else { return }
        log.error("\(key, privacy: .public): \(reading.cycles, privacy: .public) IO cycles, all silent, over \(Int(limit), privacy: .public) s while the app plays. Concluding System Audio Recording is off for Patchbay; mute rules keep muting, volume and output rules leave the app alone")
        permission = .denied
        silentSince.removeAll()
        replan()
    }

    /// Crossfade from an old session to its replacement once the replacement reads the tap (or
    /// after a timeout, when the app is quiet), then stop the old one.
    private func advanceReplacements(now: Date) {
        for index in retiring.indices.reversed() {
            var r = retiring[index]
            if let faded = r.fadedAt {
                // Both gain ramps last one IO buffer; this is several.
                if now.timeIntervalSince(faded) >= 0.1 {
                    r.old.stop()
                    retiring.remove(at: index)
                }
                continue
            }
            if r.replacement.meters.cycleCount > 0 || now.timeIntervalSince(r.since) >= Self.replaceTimeout {
                r.replacement.meters.setHold(false)
                r.old.meters.setHold(true)
                r.fadedAt = now
                retiring[index] = r
            }
        }
        if retiring.isEmpty, sessions.isEmpty { updateMeterTask() }
    }

    /// The supervised test's once-a-second line per tapped app.
    private func logSecond(now: Date) {
        lastSecondLog = now
        for (key, running) in sessions {
            let peaks = secondPeaks[key] ?? (0, 0)
            let cycles = running.session.meters.cycleCount
            // A rebuilt session counts from zero again.
            let previous = lastSecondCycles[key] ?? 0
            let delta = cycles >= previous ? cycles - previous : cycles
            lastSecondCycles[key] = cycles
            let tapRate = formats[key].map { "\($0.sampleRate)" } ?? "?"
            let deviceRate = store.snapshot.device(running.plan.destination).map { "\($0.nominalRate)" } ?? "?"
            let gain = running.session.meters.gain
            log.notice("\(running.plan.name, privacy: .public): peak in \(peaks.input, format: .fixed(precision: 6), privacy: .public) out \(peaks.output, format: .fixed(precision: 6), privacy: .public) gain \(gain, format: .fixed(precision: 3), privacy: .public), \(delta, privacy: .public) cycles/s (\(cycles, privacy: .public) total), tap \(tapRate, privacy: .public) Hz, \(running.plan.destinationName, privacy: .public) \(deviceRate, privacy: .public) Hz, permission \(self.permission.rawValue, privacy: .public)")
        }
        secondPeaks.removeAll()
    }
}

extension TapSkipReason {
    /// One line for the row, saying why Patchbay leaves the app alone.
    var explanation: String {
        switch self {
        case .ownProcess: "Patchbay's own sound."
        case .holdsDeviceExclusively(let device): "Has exclusive use of \(device), so Patchbay stays out of its way."
        case .destinationHeld(let device, _): "\(device) is in exclusive use by another app. Choose another output."
        case .noOutputDevice: "There's no output device to play it on."
        }
    }

    /// Whether the volume and mute controls can do anything at all.
    var disablesControls: Bool {
        switch self {
        case .ownProcess, .holdsDeviceExclusively: true
        case .destinationHeld, .noOutputDevice: false
        }
    }
}
