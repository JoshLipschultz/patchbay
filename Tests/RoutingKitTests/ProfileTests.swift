import XCTest
@testable import RoutingKit

/// Profiles on fixtures: a desk setup with a USB DAC, a call setup, and the built-in Default.
private enum P {
    static let speakersUID = "uid-72", micUID = "uid-79", dacUID = "uid-90", airPodsUID = "uid-95"
    static let rox: Int32 = 10013

    static func dac(hog: Int32? = nil, rate: Double = 44_100, volume: Float? = 0.3) -> AudioDevice {
        var d = Fixture.device(Fixture.dac, "Studio DAC", .usb, out: 2, in: 0, rate: rate, hog: hog)
        d.outputVolume = volume
        return d
    }

    static let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)

    static let zoom = Fixture.process(10, pid: 2000, bundleID: "us.zoom.xos",
                                      path: "/Applications/zoom.us.app/Contents/MacOS/zoom.us", appName: "zoom.us",
                                      output: [Fixture.speakers], input: [Fixture.mic], playing: true, recording: true)
    static let patchbay = Fixture.process(11, pid: Fixture.ownPID, bundleID: "local.patchbay.prototype",
                                          path: "/Applications/Patchbay.app/Contents/MacOS/Patchbay", appName: "Patchbay",
                                          output: [Fixture.speakers], input: [Fixture.mic], playing: true, recording: true)

    /// Speakers free unless said otherwise, so defaults can move.
    static func mac(_ extra: [AudioDevice] = [], processes: [AudioProcess] = [Fixture.rox],
                    defaultOutput: DeviceID? = Fixture.speakers, at seconds: TimeInterval = 1_000) -> RoutingSnapshot {
        Fixture.mac(speakersHog: nil, extraDevices: extra, processes: processes, defaultOutput: defaultOutput,
                    at: Date(timeIntervalSince1970: seconds))
    }

    static func desk(activation: ProfileActivation = .automatic, reserve: Bool = false) -> Profile {
        Profile(name: "Desk", activation: activation, triggers: [.deviceConnected(uid: dacUID)],
                devices: ProfileDevices(output: [dacUID, speakersUID]), reserve: reserve,
                names: [dacUID: "Studio DAC", speakersUID: "MacBook Pro Speakers"])
    }

    static func call(activation: ProfileActivation = .automatic, apps: [String] = []) -> Profile {
        Profile(name: "Call", activation: activation, triggers: [.call(bundleIDs: apps)],
                devices: ProfileDevices(output: [airPodsUID, speakersUID], input: [airPodsUID, micUID]),
                appRules: ["com.spotify.client": AppRule(volume: 1, muted: true)],
                names: ["com.spotify.client": "Spotify"])
    }

    static func library(_ profiles: Profile...) -> [Profile] { ProfileLibrary(profiles: profiles).profiles }
}

final class ProfileLibraryTests: XCTestCase {
    func testDefaultIsAlwaysPresentAndLast() {
        let desk = P.desk()
        var lib = ProfileLibrary(profiles: [Profile.makeDefault(), desk])
        XCTAssertEqual(lib.profiles.map(\.name), ["Desk", "Default"])
        lib.remove(Profile.defaultID)
        XCTAssertEqual(lib.profiles.last?.isDefault, true, "Default can't be removed")
        XCTAssertEqual(ProfileLibrary().profiles.map(\.id), [Profile.defaultID])
    }

    func testMoveKeepsDefaultLast() {
        let a = Profile(name: "A"), b = Profile(name: "B"), c = Profile(name: "C")
        var lib = ProfileLibrary(profiles: [a, b, c])
        lib.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(lib.profiles.map(\.name), ["C", "A", "B", "Default"])
        lib.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(lib.profiles.map(\.name), ["A", "B", "C", "Default"])
        lib.move(fromOffsets: IndexSet(integer: 0), toOffset: 10)
        XCTAssertEqual(lib.profiles.map(\.name), ["B", "C", "A", "Default"])
    }

    func testRoundTripAndMissingKeys() throws {
        var desk = P.desk(reserve: true)
        desk.rates[P.dacUID] = 48_000
        desk.volumes[P.dacUID] = 0.5
        desk.appRules["us.zoom.xos"] = AppRule(volume: 0.5)
        let lib = ProfileLibrary(profiles: [desk])
        XCTAssertEqual(try ProfileLibrary.decode(lib.encoded()), lib)

        // An older file: no version, a profile with only an id and name, and no Default.
        let id = UUID()
        let old = #"{"profiles":[{"id":"\#(id.uuidString)","name":"Old"}]}"#
        let decoded = try ProfileLibrary.decode(Data(old.utf8))
        XCTAssertEqual(decoded.profiles.map(\.name), ["Old", "Default"])
        XCTAssertEqual(decoded.profiles[0].activation, .manual)
        XCTAssertEqual(decoded.profiles[0].devices, ProfileDevices())
    }

    func testUniqueName() {
        let lib = ProfileLibrary(profiles: [Profile(name: "Desk"), Profile(name: "Desk 2")])
        XCTAssertEqual(lib.uniqueName("Desk"), "Desk 3")
        XCTAssertEqual(lib.uniqueName("Call"), "Call")
    }

    func testFromCurrentSetupUsesAnExternalDeviceAsTheTrigger() {
        let s = P.mac([P.dac(rate: 96_000)], defaultOutput: Fixture.dac)
        let p = Profile.fromCurrentSetup(s, rules: ["us.zoom.xos": AppRule(volume: 0.4), "x": .neutral])
        XCTAssertEqual(p.name, "Studio DAC")
        XCTAssertEqual(p.activation, .automatic)
        XCTAssertEqual(p.triggers, [.deviceConnected(uid: P.dacUID)])
        XCTAssertEqual(p.devices.output, [P.dacUID])
        XCTAssertEqual(p.devices.alert, [], "alerts on the same device follow the output")
        XCTAssertEqual(p.devices.input, [P.micUID])
        XCTAssertEqual(p.rates, [P.dacUID: 96_000])
        XCTAssertEqual(Array(p.appRules.keys), ["us.zoom.xos"], "neutral rules aren't saved")

        let builtIn = Profile.fromCurrentSetup(P.mac(), rules: [:])
        XCTAssertEqual(builtIn.activation, .manual, "built-in devices are always there, so they make no trigger")
        XCTAssertEqual(builtIn.name, "New profile")
    }
}

final class ProfilePlanTests: XCTestCase {
    func testFirstDeviceInTheChainThatIsConnectedWins() {
        let desk = P.desk()
        let withDAC = ProfilePlanner.plan(desk, in: P.mac([P.dac()]))
        XCTAssertEqual(withDAC.targets.defaults[.output], P.dacUID)
        XCTAssertEqual(withDAC.preview.first, "Default output: MacBook Pro Speakers → Studio DAC")
        XCTAssertTrue(withDAC.actions.contains(.setDefault(.output, Fixture.dac)))

        let without = ProfilePlanner.plan(desk, in: P.mac())
        XCTAssertEqual(without.targets.defaults[.output], P.speakersUID)
        XCTAssertEqual(without.preview.first, "Default output stays on MacBook Pro Speakers")
        XCTAssertTrue(without.actions.isEmpty)
    }

    func testAlertsFollowTheOutputChainWhenTheirOwnIsEmpty() {
        let plan = ProfilePlanner.plan(P.desk(), in: P.mac([P.dac()]))
        XCTAssertEqual(plan.targets.defaults[.systemOutput], P.dacUID)
        XCTAssertTrue(plan.preview.contains("Alert sound output: MacBook Pro Speakers → Studio DAC"))

        var own = P.desk()
        own.devices.alert = [P.speakersUID]
        XCTAssertEqual(ProfilePlanner.plan(own, in: P.mac([P.dac()])).targets.defaults[.systemOutput], P.speakersUID)
    }

    func testNoChainLeavesTheRoleAlone() {
        let plan = ProfilePlanner.plan(P.desk(), in: P.mac([P.dac()]))
        XCTAssertNil(plan.targets.defaults[.input])
        XCTAssertFalse(plan.steps.contains { $0.key == .defaultDevice(.input) })
    }

    func testNothingInTheChainConnected() {
        let p = Profile(name: "Travel", devices: ProfileDevices(output: [P.airPodsUID, P.dacUID]),
                        names: [P.airPodsUID: "AirPods Pro", P.dacUID: "Studio DAC"])
        let plan = ProfilePlanner.plan(p, in: P.mac())
        XCTAssertEqual(plan.preview.first,
                       "Default output stays on MacBook Pro Speakers: none of AirPods Pro, Studio DAC is connected")
        XCTAssertTrue(plan.actions.isEmpty)
    }

    /// rox takes the DAC exclusively, and macOS drops the default output to none.
    func testReserveMovesTheDefaultsToTheNextDeviceWhileOneIsHeld() {
        let held = P.mac([P.dac(hog: P.rox)], defaultOutput: nil)
        let reserve = ProfilePlanner.plan(P.desk(reserve: true), in: held)
        XCTAssertEqual(reserve.targets.defaults[.output], P.speakersUID)
        XCTAssertEqual(reserve.preview.first,
                       "Default output: none → MacBook Pro Speakers (rox has exclusive use of Studio DAC)")
        XCTAssertTrue(reserve.actions.contains(.setDefault(.output, Fixture.speakers)))
    }

    /// The HAL accepts making a held device the default and then ignores it, so don't ask.
    func testWithoutReserveAHeldDeviceIsNotRequested() {
        let held = P.mac([P.dac(hog: P.rox)], defaultOutput: nil)
        let plan = ProfilePlanner.plan(P.desk(), in: held)
        XCTAssertNil(plan.targets.defaults[.output])
        XCTAssertEqual(plan.preview.first, "Default output: can't use Studio DAC while rox has exclusive use")
        XCTAssertFalse(plan.actions.contains { if case .setDefault = $0 { true } else { false } })
    }

    func testHeldByThisAppIsNotHeld() {
        let plan = ProfilePlanner.plan(P.desk(reserve: true), in: P.mac([P.dac(hog: Fixture.ownPID)]))
        XCTAssertEqual(plan.targets.defaults[.output], P.dacUID)
    }

    func testPinnedRateIsSkippedWhileAnotherAppHoldsTheDevice() {
        var desk = P.desk()
        desk.rates[P.dacUID] = 48_000
        let free = ProfilePlanner.plan(desk, in: P.mac([P.dac()]))
        XCTAssertTrue(free.actions.contains(.setRate(Fixture.dac, 48_000)))
        XCTAssertTrue(free.preview.contains("Studio DAC rate: 44.1 kHz → 48 kHz"))

        let held = ProfilePlanner.plan(desk, in: P.mac([P.dac(hog: P.rox)]))
        XCTAssertFalse(held.actions.contains(.setRate(Fixture.dac, 48_000)))
        XCTAssertNil(held.targets.rates[P.dacUID])
        XCTAssertTrue(held.preview.contains("Studio DAC rate: skipped while rox has exclusive use"))

        desk.rates[P.dacUID] = 192_000
        XCTAssertTrue(ProfilePlanner.plan(desk, in: P.mac([P.dac()])).preview.contains("Studio DAC rate: 192 kHz isn't available"))

        desk.rates[P.dacUID] = 44_100
        let same = ProfilePlanner.plan(desk, in: P.mac([P.dac()]))
        XCTAssertTrue(same.preview.contains("Studio DAC rate stays at 44.1 kHz"))
        XCTAssertFalse(same.actions.contains { if case .setRate = $0 { true } else { false } })

        let absent = ProfilePlanner.plan(desk, in: P.mac())
        XCTAssertTrue(absent.preview.contains("Studio DAC rate: 44.1 kHz when it connects"))
    }

    func testVolume() {
        var desk = P.desk()
        desk.volumes[P.dacUID] = 0.5
        let plan = ProfilePlanner.plan(desk, in: P.mac([P.dac(volume: 0.3)]))
        XCTAssertTrue(plan.actions.contains(.setVolume(Fixture.dac, 0.5)))
        XCTAssertTrue(plan.preview.contains("Studio DAC volume: 30% → 50%"))
        let noControl = ProfilePlanner.plan(desk, in: P.mac([P.dac(volume: nil)]))
        XCTAssertTrue(noControl.preview.contains("Studio DAC volume: it has no volume control"))
        XCTAssertNil(noControl.targets.volumes[P.dacUID])
    }

    func testAppRulesAndTheirResetWhenLeaving() {
        let call = P.call()
        let on = ProfilePlanner.plan(call, in: P.mac(), rules: [:])
        XCTAssertTrue(on.actions.contains(.setAppRule(key: "com.spotify.client", AppRule(volume: 1, muted: true))))
        XCTAssertTrue(on.preview.contains("Spotify: normal → muted"))

        // Back to Default: Spotify's mute shouldn't outlive the call.
        let off = ProfilePlanner.plan(Profile.makeDefault(), in: P.mac(),
                                      rules: ["com.spotify.client": AppRule(muted: true)], leaving: call)
        XCTAssertEqual(off.actions, [.setAppRule(key: "com.spotify.client", .neutral)])
        XCTAssertEqual(off.preview, ["Spotify: muted → normal"])

        let already = ProfilePlanner.plan(call, in: P.mac(), rules: ["com.spotify.client": AppRule(muted: true)])
        XCTAssertTrue(already.preview.contains("Spotify stays muted"))
    }

    func testOnlyWhatResolvesDifferentlyIsAppliedAgain() {
        var desk = P.desk()
        desk.volumes[P.dacUID] = 0.5
        let first = ProfilePlanner.plan(desk, in: P.mac([P.dac()]))
        let applied = first.targets

        // Someone moved the volume and the default afterwards. Same targets, so nothing is redone.
        let moved = P.mac([P.dac(volume: 0.8)], defaultOutput: Fixture.speakers)
        XCTAssertEqual(ProfilePlanner.plan(desk, in: moved).actions(since: applied), [])

        // The DAC leaves: the chain now resolves to the speakers, and only that is applied.
        let gone = P.mac([P.airPods], defaultOutput: Fixture.airPods)
        XCTAssertEqual(ProfilePlanner.plan(desk, in: gone).actions(since: applied),
                       [.setDefault(.output, Fixture.speakers), .setDefault(.systemOutput, Fixture.speakers)])
    }
}

final class ProfileStateTests: XCTestCase {
    private func run(_ state: inout ProfileState, _ profiles: [Profile], _ s: RoutingSnapshot) -> ProfileDecision {
        state.evaluate(profiles, in: s, groups: AppGrouping.groups(in: s))
    }

    func testDefaultWhenNothingMatches() {
        var state = ProfileState()
        let d = run(&state, P.library(P.desk()), P.mac())
        XCTAssertEqual(d.activeID, Profile.defaultID)
        XCTAssertTrue(d.isFirst)
        XCTAssertEqual(d.apply, .everything)
    }

    func testDeviceTriggerTurnsAProfileOnAndOff() {
        let desk = P.desk()
        let profiles = P.library(desk)
        var state = ProfileState()
        _ = run(&state, profiles, P.mac())
        let on = run(&state, profiles, P.mac([P.dac()]))
        XCTAssertEqual(on.activeID, desk.id)
        XCTAssertEqual(on.cause, "Studio DAC connected")
        XCTAssertEqual(on.reason, "Studio DAC connected, which turns on Desk.")
        XCTAssertEqual(on.apply, .everything)

        let steady = run(&state, profiles, P.mac([P.dac()]))
        XCTAssertFalse(steady.switched)
        XCTAssertEqual(steady.apply, .changes)

        let off = run(&state, profiles, P.mac())
        XCTAssertEqual(off.activeID, Profile.defaultID)
        XCTAssertEqual(off.cause, "Studio DAC disconnected")
    }

    func testAtLaunchAMatchingTriggerReadsAsAlreadyTrue() {
        var state = ProfileState()
        let d = run(&state, P.library(P.desk()), P.mac([P.dac()]))
        XCTAssertEqual(d.cause, "Studio DAC is connected")
        XCTAssertEqual(d.reason, "Patchbay started while Studio DAC is connected, so Desk turned on.")
    }

    func testPriorityIsListOrder() {
        let desk = P.desk(), call = P.call()
        let s = P.mac([P.dac(), P.airPods], processes: [P.zoom])
        var state = ProfileState()
        XCTAssertEqual(run(&state, P.library(call, desk), s).activeID, call.id)
        var other = ProfileState()
        XCTAssertEqual(run(&other, P.library(desk, call), s).activeID, desk.id)
    }

    func testALowerProfileTakesOverWhenAHigherOneEnds() {
        let desk = P.desk(), call = P.call()
        let profiles = P.library(call, desk)
        var state = ProfileState()
        _ = run(&state, profiles, P.mac([P.dac()], processes: [P.zoom]))
        let after = run(&state, profiles, P.mac([P.dac()], processes: []))
        XCTAssertEqual(after.activeID, desk.id)
        XCTAssertEqual(after.cause, "The call ended")
        XCTAssertEqual(after.reason, "Desk applies while Studio DAC is connected.")
    }

    func testCallTrigger() {
        let call = P.call()
        let groups = { (s: RoutingSnapshot) in AppGrouping.groups(in: s) }
        let trigger = call.triggers[0]
        let zoom = P.mac(processes: [P.zoom])
        XCTAssertEqual(trigger.callingApp(in: zoom, groups: groups(zoom))?.name, "zoom.us")

        let own = P.mac(processes: [P.patchbay])
        XCTAssertFalse(trigger.isMet(in: own, groups: groups(own)), "Patchbay's own taps aren't a call")

        // CoreSpeech records and rox plays, but no one app does both.
        let split = P.mac(processes: [Fixture.coreSpeech, Fixture.rox])
        XCTAssertFalse(trigger.isMet(in: split, groups: groups(split)))

        let onlyTeams = ProfileTrigger.call(bundleIDs: ["com.microsoft.teams2"])
        XCTAssertFalse(onlyTeams.isMet(in: zoom, groups: groups(zoom)))
        XCTAssertTrue(ProfileTrigger.call(bundleIDs: ["us.zoom.xos"]).isMet(in: zoom, groups: groups(zoom)))

        var state = ProfileState()
        _ = run(&state, P.library(call), P.mac())
        XCTAssertEqual(run(&state, P.library(call), zoom).cause, "zoom.us started a call")
    }

    func testManualProfilesIgnoreTheirTriggers() {
        let desk = P.desk(activation: .manual)
        var state = ProfileState()
        XCTAssertEqual(run(&state, P.library(desk), P.mac([P.dac()])).activeID, Profile.defaultID)
        XCTAssertFalse(state.matches(desk.id))
    }

    func testTurningOnByHandHoldsUntilAnAutomaticTriggerFires() {
        let movie = Profile(name: "Movie", activation: .manual)
        let desk = P.desk(), call = P.call()
        let profiles = P.library(call, desk, movie)
        var state = ProfileState()
        _ = run(&state, profiles, P.mac([P.dac()]))

        state.turnOn(movie.id)
        let d = run(&state, profiles, P.mac([P.dac()]))
        XCTAssertEqual(d.activeID, movie.id)
        XCTAssertEqual(d.cause, "You")
        XCTAssertEqual(d.apply, .everything)

        // Desk still matches, but nothing new fired.
        XCTAssertEqual(run(&state, profiles, P.mac([P.dac()])).activeID, movie.id)
        XCTAssertEqual(state.hold, .profile(movie.id))

        let fired = run(&state, profiles, P.mac([P.dac()], processes: [P.zoom]))
        XCTAssertEqual(fired.activeID, call.id)
        XCTAssertNil(state.hold)
    }

    func testAManualDefaultChangeFreezesTheProfileUntilATriggerFires() {
        let desk = P.desk()
        let profiles = P.library(desk)
        var state = ProfileState()
        _ = run(&state, profiles, P.mac([P.dac()]))

        state.noteManualChange()
        XCTAssertEqual(run(&state, profiles, P.mac([P.dac()])).apply, .nothing)

        // The DAC leaving would normally hand over to Default; the hold keeps everything as is.
        let gone = run(&state, profiles, P.mac())
        XCTAssertEqual(gone.activeID, desk.id)
        XCTAssertEqual(gone.apply, .nothing)

        let back = run(&state, profiles, P.mac([P.dac()]))
        XCTAssertNil(state.hold)
        XCTAssertEqual(back.activeID, desk.id)
        XCTAssertEqual(back.apply, .everything, "the trigger firing re-applies the whole profile")
    }

    func testResumeEndsAHold() {
        var state = ProfileState()
        let profiles = P.library(P.desk())
        _ = run(&state, profiles, P.mac([P.dac()]))
        state.noteManualChange()
        state.resume()
        let d = run(&state, profiles, P.mac([P.dac()]))
        XCTAssertEqual(d.apply, .everything)
        XCTAssertEqual(d.cause, "You")
    }

    func testSuggestProfilesAskFirst() {
        let call = P.call(activation: .suggest)
        let profiles = P.library(call)
        var state = ProfileState()
        _ = run(&state, profiles, P.mac())

        let asked = run(&state, profiles, P.mac(processes: [P.zoom]))
        XCTAssertEqual(asked.activeID, Profile.defaultID)
        XCTAssertEqual(state.suggestion, call.id)

        state.acceptSuggestion()
        let accepted = run(&state, profiles, P.mac(processes: [P.zoom]))
        XCTAssertEqual(accepted.activeID, call.id)
        XCTAssertEqual(accepted.cause, "You")
        XCTAssertNil(state.suggestion)

        // Accepting lasts for this call only.
        XCTAssertEqual(run(&state, profiles, P.mac()).activeID, Profile.defaultID)
        _ = run(&state, profiles, P.mac(processes: [P.zoom]))
        XCTAssertEqual(state.suggestion, call.id)
    }

    func testADismissedSuggestionWaitsForTheTriggerToFireAgain() {
        let call = P.call(activation: .suggest)
        let profiles = P.library(call)
        var state = ProfileState()
        _ = run(&state, profiles, P.mac(processes: [P.zoom]))
        state.dismissSuggestion()
        _ = run(&state, profiles, P.mac(processes: [P.zoom]))
        XCTAssertNil(state.suggestion)
        _ = run(&state, profiles, P.mac())
        _ = run(&state, profiles, P.mac(processes: [P.zoom]))
        XCTAssertEqual(state.suggestion, call.id)
    }

    func testASuggestionOnlyComesFromAProfileThatOutranksTheActiveOne() {
        let call = P.call(activation: .suggest), desk = P.desk()
        var state = ProfileState()
        _ = run(&state, P.library(desk, call), P.mac([P.dac()], processes: [P.zoom]))
        XCTAssertNil(state.suggestion)
        var other = ProfileState()
        _ = run(&other, P.library(call, desk), P.mac([P.dac()], processes: [P.zoom]))
        XCTAssertEqual(other.suggestion, call.id)
    }

    func testRemovingTheProfileTurnedOnByHandEndsTheHold() {
        let movie = Profile(name: "Movie", activation: .manual)
        var state = ProfileState()
        _ = run(&state, P.library(movie), P.mac())
        state.turnOn(movie.id)
        _ = run(&state, P.library(movie), P.mac())
        let d = run(&state, P.library(), P.mac())
        XCTAssertEqual(d.activeID, Profile.defaultID)
        XCTAssertNil(state.hold)
    }
}

final class ManualChangeTests: XCTestCase {
    private let old = P.mac([P.airPods], at: 1_000)

    private func moved(to id: DeviceID?, removing: DeviceID? = nil, at seconds: TimeInterval = 1_001) -> RoutingSnapshot {
        var s = old
        s.takenAt = Date(timeIntervalSince1970: seconds)
        s.defaultOutput = id
        if let removing { s.devices.removeAll { $0.id == removing } }
        return s
    }

    func testAnUnexplainedChangeIsByHand() {
        XCTAssertTrue(ProfilePlanner.defaultsChangedByHand(from: old, to: moved(to: Fixture.airPods), engineChanges: []))
    }

    func testTheEnginesOwnChangeIsNot() {
        let asked = OwnChange(.defaultDevice(.output, Fixture.airPods), at: Date(timeIntervalSince1970: 1_000.5))
        XCTAssertFalse(ProfilePlanner.defaultsChangedByHand(from: old, to: moved(to: Fixture.airPods), engineChanges: [asked]))
    }

    func testMacOSReplacingADeviceThatLeftIsNot() {
        let s = P.mac([P.airPods], defaultOutput: Fixture.airPods)
        var gone = s
        gone.takenAt = s.takenAt.addingTimeInterval(1)
        gone.devices.removeAll { $0.id == Fixture.airPods }
        gone.defaultOutput = Fixture.speakers
        XCTAssertFalse(ProfilePlanner.defaultsChangedByHand(from: s, to: gone, engineChanges: []))
    }

    func testAnAppTakingExclusiveUseIsNot() {
        var held = moved(to: nil)
        held.devices[0].hogPID = P.rox
        XCTAssertFalse(ProfilePlanner.defaultsChangedByHand(from: old, to: held, engineChanges: []))
    }

    func testNoDefaultChangeIsNot() {
        var s = old
        s.takenAt = s.takenAt.addingTimeInterval(1)
        s.devices[0].nominalRate = 48_000
        XCTAssertFalse(ProfilePlanner.defaultsChangedByHand(from: old, to: s, engineChanges: []))
    }
}

/// The engine's loop on fixtures, step for step as `ProfileEngine` runs it: note a change made by
/// hand, evaluate, plan, keep only new actions, and credit its own default changes. Each action is
/// carried out on a copy of the snapshot, as the HAL would, to catch feedback loops.
final class ProfileLoopTests: XCTestCase {
    private struct Engine {
        let profiles: [Profile]
        var state = ProfileState()
        var applied: ProfileTargets?
        var appliedProfile: Profile?
        var own: [OwnChange] = []
        var previous: RoutingSnapshot?

        init(_ profiles: Profile...) { self.profiles = ProfileLibrary(profiles: profiles).profiles }

        mutating func step(_ s: RoutingSnapshot) -> (ProfileDecision, [ProfileAction]) {
            own.removeAll { s.takenAt.timeIntervalSince($0.at) > EventDeriver.ownChangeWindow }
            let active = profiles.first { $0.id == state.activeID }
            if let previous, active?.devices.isEmpty == false,
               ProfilePlanner.defaultsChangedByHand(from: previous, to: s, engineChanges: own) {
                state.noteManualChange()
            }
            previous = s
            let groups = AppGrouping.groups(in: s)
            let decision = state.evaluate(profiles, in: s, groups: groups)
            guard decision.apply != .nothing, let profile = profiles.first(where: { $0.id == decision.activeID }) else {
                return (decision, [])
            }
            let plan = ProfilePlanner.plan(profile, in: s, leaving: appliedProfile, groups: groups)
            let actions = decision.apply == .everything ? plan.actions : plan.actions(since: applied)
            applied = plan.targets
            appliedProfile = profile
            for case .setDefault(let role, let id) in actions { own.append(OwnChange(.defaultDevice(role, id), at: s.takenAt)) }
            return (decision, actions)
        }
    }

    /// What the HAL would show a moment after the actions.
    private func carryOut(_ actions: [ProfileAction], on s: RoutingSnapshot) -> RoutingSnapshot {
        var s = s
        s.takenAt = s.takenAt.addingTimeInterval(0.1)
        for action in actions {
            switch action {
            case .setDefault(.output, let id): s.defaultOutput = id
            case .setDefault(.systemOutput, let id): s.defaultSystemOutput = id
            case .setDefault(.input, let id): s.defaultInput = id
            case .setRate(let id, let rate): if let i = s.devices.firstIndex(where: { $0.id == id }) { s.devices[i].nominalRate = rate }
            case .setVolume(let id, let v): if let i = s.devices.firstIndex(where: { $0.id == id }) { s.devices[i].outputVolume = v }
            case .setAppRule: break
            }
        }
        return s
    }

    private func at(_ seconds: TimeInterval, _ s: RoutingSnapshot) -> RoutingSnapshot {
        var s = s
        s.takenAt = Date(timeIntervalSince1970: seconds)
        return s
    }

    func testApplyingAProfileSettlesInOneStep() {
        var desk = P.desk()
        desk.rates[P.dacUID] = 48_000
        var engine = Engine(desk)
        XCTAssertEqual(engine.step(at(1_000, P.mac())).1, [])

        let plugged = at(1_010, P.mac([P.dac()]))
        let (on, actions) = engine.step(plugged)
        XCTAssertEqual(on.activeID, desk.id)
        XCTAssertEqual(Set(actions), [.setDefault(.output, Fixture.dac), .setDefault(.systemOutput, Fixture.dac),
                                      .setRate(Fixture.dac, 48_000)])
        let settled = carryOut(actions, on: plugged)
        let (after, again) = engine.step(settled)
        XCTAssertEqual(again, [], "its own changes don't trigger more")
        XCTAssertNil(engine.state.hold, "its own changes aren't taken as made by hand")
        XCTAssertEqual(after.apply, .changes)
    }

    func testAChangeByHandHoldsUntilTheTriggerFiresAgain() {
        var engine = Engine(P.desk())
        let plugged = at(1_000, P.mac([P.dac()]))
        let settled = carryOut(engine.step(plugged).1, on: plugged)
        _ = engine.step(settled)

        // The person picks the speakers for output in Sound settings.
        var byHand = at(1_010, settled)
        byHand.defaultOutput = Fixture.speakers
        let (held, none) = engine.step(byHand)
        XCTAssertEqual(none, [])
        XCTAssertEqual(held.apply, .nothing)
        XCTAssertEqual(engine.state.hold, .devices)

        // Unplugging: macOS moves alerts off the DAC. Still held, so nothing moves.
        var unplugged = at(1_020, byHand)
        unplugged.devices.removeAll { $0.id == Fixture.dac }
        unplugged.defaultSystemOutput = Fixture.speakers
        XCTAssertEqual(engine.step(unplugged).1, [])
        XCTAssertEqual(engine.state.hold, .devices, "macOS replacing a device that left isn't a change by hand")

        // Plugging back in fires Desk's trigger, which ends the hold and applies everything.
        let replugged = at(1_030, P.mac([P.dac()]))
        let (back, actions) = engine.step(replugged)
        XCTAssertEqual(back.apply, .everything)
        XCTAssertEqual(Set(actions), [.setDefault(.output, Fixture.dac), .setDefault(.systemOutput, Fixture.dac)])
        XCTAssertNil(engine.state.hold)
    }

    /// The HAL can accept a change and not make it. Nothing is asked again until the target moves.
    func testAnIgnoredChangeIsNotRetried() {
        var engine = Engine(P.desk())
        let plugged = at(1_000, P.mac([P.dac()]))
        XCTAssertFalse(engine.step(plugged).1.isEmpty)
        // Next snapshot: something unrelated changed, the default didn't.
        var ignored = at(1_000.5, plugged)
        ignored.processes = []
        XCTAssertEqual(engine.step(ignored).1, [])
        XCTAssertEqual(engine.step(at(1_001, ignored)).1, [])
    }

    func testReserveFollowsExclusiveUseBothWays() {
        var engine = Engine(P.desk(reserve: true))
        let plugged = at(1_000, P.mac([P.dac()]))
        let settled = carryOut(engine.step(plugged).1, on: plugged)
        _ = engine.step(settled)

        // rox takes the DAC; macOS drops the defaults to none.
        var taken = at(1_010, settled)
        taken.devices[taken.devices.firstIndex { $0.id == Fixture.dac }!].hogPID = P.rox
        taken.defaultOutput = nil
        taken.defaultSystemOutput = nil
        let moved = engine.step(taken).1
        XCTAssertEqual(Set(moved), [.setDefault(.output, Fixture.speakers), .setDefault(.systemOutput, Fixture.speakers)])
        XCTAssertNil(engine.state.hold, "exclusive use dropping the default isn't a change by hand")
        let onSpeakers = carryOut(moved, on: taken)
        XCTAssertEqual(engine.step(onSpeakers).1, [])

        // rox lets go: back to the DAC.
        var released = at(1_020, onSpeakers)
        released.devices[released.devices.firstIndex { $0.id == Fixture.dac }!].hogPID = nil
        XCTAssertEqual(Set(engine.step(released).1),
                       [.setDefault(.output, Fixture.dac), .setDefault(.systemOutput, Fixture.dac)])
    }
}

/// Rules a profile left behind when Patchbay quit, settled at the next launch.
final class ProfileLeftoverTests: XCTestCase {
    private let half = AppRule(volume: 0.5), quarter = AppRule(volume: 0.25), muted = AppRule(muted: true)

    func testAnUnchangedLeftoverGoesBackToNeutralAndIsForgotten() {
        let settled = ProfilePlanner.settleLeftovers(applied: ["music": half], active: .makeDefault(),
                                                     currentRule: { _ in self.half })
        XCTAssertEqual(settled.reset, ["music"])
        XCTAssertEqual(settled.applied, [:])
    }

    func testALeftoverChangedSinceStaysAndIsForgotten() {
        let settled = ProfilePlanner.settleLeftovers(applied: ["music": half], active: .makeDefault(),
                                                     currentRule: { _ in self.quarter })
        XCTAssertEqual(settled.reset, [])
        XCTAssertEqual(settled.applied, [:], "a rule the person changed is no longer the profile's to undo")
    }

    func testARuleTheActiveProfileSetsIsLeftAlone() {
        let active = Profile(name: "Desk", appRules: ["music": half])
        let settled = ProfilePlanner.settleLeftovers(applied: ["music": half, "zoom": muted], active: active,
                                                     currentRule: { $0 == "zoom" ? self.muted : self.half })
        XCTAssertEqual(settled.reset, ["zoom"])
        XCTAssertEqual(settled.applied, ["music": half])
    }

    func testARuleChangedByHandIsNoLongerTracked() {
        let applied = ["music": muted, "zoom": half]
        let owned = ProfilePlanner.stillApplied(applied, currentRule: { $0 == "music" ? .neutral : self.half })
        XCTAssertEqual(owned, ["zoom": half], "unmuted by hand, so a later mute by hand isn't the profile's")
    }

    func testAMuteByHandAfterUnmutingIsNotResetAtLaunch() {
        // Meeting muted Music; the person unmuted it, then later muted it again themselves.
        let afterUnmute = ProfilePlanner.stillApplied(["music": muted], currentRule: { _ in .neutral })
        let settled = ProfilePlanner.settleLeftovers(applied: afterUnmute, active: .makeDefault(),
                                                     currentRule: { _ in self.muted })
        XCTAssertEqual(settled.reset, [])
    }

    func testARuleAlreadyBackToNeutralIsJustForgotten() {
        let settled = ProfilePlanner.settleLeftovers(applied: ["music": half], active: .makeDefault(),
                                                     currentRule: { _ in .neutral })
        XCTAssertEqual(settled.reset, [])
        XCTAssertEqual(settled.applied, [:])
    }
}
