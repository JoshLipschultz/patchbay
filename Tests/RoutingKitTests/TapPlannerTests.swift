import XCTest
@testable import RoutingKit

final class TapPlannerTests: XCTestCase {
    private let dac = Fixture.device(Fixture.dac, "USB DAC", .usb, out: 2, in: 0)
    private let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)

    private func plan(_ snapshot: RoutingSnapshot, _ rules: [String: AppRule],
                      captureConfirmed: Bool = true) -> TapPlanResult {
        TapPlanner.plan(snapshot: snapshot, rules: rules, groups: AppGrouping.groups(in: snapshot),
                        captureConfirmed: captureConfirmed)
    }

    /// The speakers are free in these cases; the default fixture has rox holding them.
    private func freeMac(extraDevices: [AudioDevice] = [], processes: [AudioProcess]? = nil,
                         defaultOutput: DeviceID? = Fixture.speakers) -> RoutingSnapshot {
        Fixture.mac(speakersHog: nil, extraDevices: extraDevices, processes: processes, defaultOutput: defaultOutput)
    }

    func testNeutralRulesNeedNoTap() {
        let result = plan(freeMac(), ["com.google.Chrome": .neutral, "com.zealsprince.rox": AppRule(volume: 1)])
        XCTAssertEqual(result, TapPlanResult())
    }

    func testRulesForAppsThatAreNotRunningAreIgnored() {
        XCTAssertEqual(plan(freeMac(), ["com.example.gone": AppRule(muted: true)]), TapPlanResult())
    }

    func testVolumeRuleTapsEveryProcessOfTheAppOnTheDefaultOutputWhileIdle() throws {
        let tap = try XCTUnwrap(plan(freeMac(), ["com.google.Chrome": AppRule(volume: 0.5)]).taps["com.google.Chrome"])
        XCTAssertEqual(tap.processObjectIDs, [3, 4], "the helper joins the app's tap")
        XCTAssertEqual(tap.destination, Fixture.speakers)
        XCTAssertEqual(tap.destinationUID, "uid-72")
        XCTAssertEqual(tap.gain, 0.5)
        XCTAssertEqual(tap.name, "Google Chrome")
        XCTAssertFalse(tap.followsClock, "an idle app will start on the default output")
        XCTAssertFalse(tap.requestedDeviceMissing)
    }

    func testMuteIsZeroGain() throws {
        let tap = try XCTUnwrap(plan(freeMac(), ["com.google.Chrome": AppRule(volume: 0.8, muted: true)]).taps.first?.value)
        XCTAssertEqual(tap.gain, 0)
    }

    func testRuleDeviceIsResolvedByUID() throws {
        let s = freeMac(extraDevices: [airPods])
        let tap = try XCTUnwrap(plan(s, ["com.zealsprince.rox": AppRule(outputDeviceUID: "uid-95")]).taps["com.zealsprince.rox"])
        XCTAssertEqual(tap.destination, Fixture.airPods)
        XCTAssertEqual(tap.appDevice, Fixture.speakers)
        XCTAssertTrue(tap.followsClock, "rox plays on the speakers' clock, the tap is played on the AirPods'")
    }

    func testMissingRuleDeviceFallsBackToTheAppsOwnDevice() throws {
        let tap = try XCTUnwrap(plan(freeMac(), ["com.zealsprince.rox": AppRule(volume: 0.3, outputDeviceUID: "uid-95")])
            .taps["com.zealsprince.rox"])
        XCTAssertEqual(tap.destination, Fixture.speakers)
        XCTAssertTrue(tap.requestedDeviceMissing)
        XCTAssertFalse(tap.followsClock)
    }

    func testTheDeviceTheAppPlaysToBeatsTheDefault() throws {
        let rox = Fixture.process(1, pid: 10013, bundleID: "com.zealsprince.rox",
                                  path: "/Applications/rox.app/Contents/MacOS/rox", appName: "rox",
                                  output: [Fixture.dac], playing: true)
        let s = freeMac(extraDevices: [dac], processes: [rox, Fixture.chrome])
        let tap = try XCTUnwrap(plan(s, ["com.zealsprince.rox": AppRule(volume: 0.5)]).taps["com.zealsprince.rox"])
        XCTAssertEqual(tap.destination, Fixture.dac)
        XCTAssertFalse(tap.followsClock)
    }

    func testPlayingProcessesDecideTheDeviceOverIdleOnes() {
        let main = Fixture.process(3, pid: 53237, bundleID: "com.google.Chrome",
                                   path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                                   output: [Fixture.airPods], playing: false)
        let helper = Fixture.process(4, pid: 53322, bundleID: "com.google.Chrome.helper",
                                     path: Fixture.chromeHelper.executablePath, output: [Fixture.dac], playing: true)
        let s = freeMac(extraDevices: [dac, airPods], processes: [main, helper])
        XCTAssertEqual(TapPlanner.appDevice(of: [main, helper], in: s), Fixture.dac)
    }

    func testAnAppHoldingADeviceExclusivelyGetsNoTap() {
        let result = plan(Fixture.mac(), ["com.zealsprince.rox": AppRule(volume: 0.5)])
        XCTAssertNil(result.taps["com.zealsprince.rox"])
        XCTAssertEqual(result.skipped["com.zealsprince.rox"], .holdsDeviceExclusively(deviceName: "MacBook Pro Speakers"))
    }

    func testExclusiveUseOfAnyDeviceCountsNotJustTheDestination() {
        let heldDAC = Fixture.device(Fixture.dac, "USB DAC", .usb, out: 2, in: 0, hog: 10013)
        let result = plan(freeMac(extraDevices: [heldDAC]), ["com.zealsprince.rox": AppRule(outputDeviceUID: "uid-72")])
        XCTAssertEqual(result.skipped["com.zealsprince.rox"], .holdsDeviceExclusively(deviceName: "USB DAC"))
    }

    func testADestinationHeldByAnotherAppIsSkipped() {
        // rox holds the speakers; Chrome, idle, would start on them.
        let result = plan(Fixture.mac(), ["com.google.Chrome": AppRule(volume: 0.5)])
        XCTAssertNil(result.taps["com.google.Chrome"])
        XCTAssertEqual(result.skipped["com.google.Chrome"],
                       .destinationHeld(deviceName: "MacBook Pro Speakers", ownerPID: 10013))
    }

    func testAnotherDeviceIsFineWhileTheDefaultIsHeld() throws {
        let s = Fixture.mac(extraDevices: [airPods])
        let tap = try XCTUnwrap(plan(s, ["com.google.Chrome": AppRule(outputDeviceUID: "uid-95")]).taps["com.google.Chrome"])
        XCTAssertEqual(tap.destination, Fixture.airPods)
    }

    func testNoOutputAnywhereIsSkipped() {
        let s = freeMac(processes: [Fixture.chrome, Fixture.chromeHelper], defaultOutput: nil)
        XCTAssertEqual(plan(s, ["com.google.Chrome": AppRule(muted: true)]).skipped["com.google.Chrome"], .noOutputDevice)
    }

    func testPatchbayNeverTapsItself() {
        let own = Fixture.process(20, pid: Fixture.ownPID, bundleID: "local.patchbay.prototype",
                                  path: "/Applications/Patchbay.app/Contents/MacOS/Patchbay", appName: "Patchbay",
                                  output: [Fixture.speakers], playing: true)
        let result = plan(freeMac(processes: [own, Fixture.chrome]), ["local.patchbay.prototype": AppRule(volume: 0.2)])
        XCTAssertTrue(result.taps.isEmpty)
        XCTAssertEqual(result.skipped["local.patchbay.prototype"], .ownProcess)
    }

    func testTheSharedWebKitServiceIsOneTap() throws {
        let tap = try XCTUnwrap(plan(freeMac(), ["com.apple.WebKit.GPU": AppRule(volume: 0.4)]).taps["com.apple.WebKit.GPU"])
        XCTAssertEqual(tap.processObjectIDs, [5, 6])
    }

    func testCopiesOfOneAppShareARule() throws {
        let other = Fixture.process(30, pid: 60000, bundleID: "com.google.Chrome",
                                    path: "/Users/me/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        let s = freeMac(processes: [Fixture.chrome, Fixture.chromeHelper, other])
        let tap = try XCTUnwrap(plan(s, ["com.google.Chrome": AppRule(volume: 0.5)]).taps["com.google.Chrome"])
        XCTAssertEqual(tap.processObjectIDs, [3, 4, 30])
    }

    // MARK: Patchbay's own aggregates

    private var tapAggregate: AudioDevice {
        AudioDevice(id: DeviceID(200), uid: TapPlanner.aggregateUIDPrefix + "ABC", name: "Patchbay tap for rox",
                    transport: .aggregate, outputChannels: 2, inputChannels: 2, nominalRate: 48_000,
                    availableRates: [48_000])
    }

    func testOwnAggregatesAreNeverADestination() throws {
        XCTAssertTrue(tapAggregate.isTapAggregate)
        let s = freeMac(extraDevices: [tapAggregate])
        let tap = try XCTUnwrap(plan(s, ["com.zealsprince.rox": AppRule(outputDeviceUID: tapAggregate.uid)]).taps.first?.value)
        XCTAssertEqual(tap.destination, Fixture.speakers)
        XCTAssertTrue(tap.requestedDeviceMissing)
    }

    /// Starting a session adds an aggregate and Patchbay's own process to the next snapshot. The
    /// plan for the tapped app must not change, or every start would trigger a rebuild.
    func testPlanIsStableWhenPatchbaysOwnSessionAppears() {
        let rules = ["com.zealsprince.rox": AppRule(volume: 0.5)]
        let before = plan(freeMac(), rules)
        let own = Fixture.process(20, pid: Fixture.ownPID, bundleID: "local.patchbay.prototype",
                                  path: "/Applications/Patchbay.app/Contents/MacOS/Patchbay", appName: "Patchbay",
                                  output: [Fixture.speakers], playing: true)
        var after = freeMac(extraDevices: [tapAggregate],
                            processes: (Fixture.mac().processes) + [own])
        after.takenAt = Date(timeIntervalSince1970: 2_000)
        XCTAssertEqual(before, plan(after, rules))
    }

    func testGainChangesKeepTheIdentity() throws {
        let a = try XCTUnwrap(plan(freeMac(), ["com.google.Chrome": AppRule(volume: 0.5)]).taps.first?.value)
        let b = try XCTUnwrap(plan(freeMac(), ["com.google.Chrome": AppRule(volume: 0.5, muted: true)]).taps.first?.value)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.identity, b.identity)
    }

    func testANewHelperChangesTheIdentity() throws {
        let rules = ["com.google.Chrome": AppRule(volume: 0.5)]
        let a = try XCTUnwrap(plan(freeMac(processes: [Fixture.chrome]), rules).taps.first?.value)
        let b = try XCTUnwrap(plan(freeMac(processes: [Fixture.chrome, Fixture.chromeHelper]), rules).taps.first?.value)
        XCTAssertNotEqual(a.identity, b.identity)
    }

    func testExclusiveDeviceOfAGroup() {
        let s = Fixture.mac()
        let groups = AppGrouping.groups(in: s)
        let rox = groups.first { $0.name == "rox" }!
        let chrome = groups.first { $0.name == "Google Chrome" }!
        XCTAssertEqual(TapPlanner.exclusiveDevice(of: rox, in: s)?.name, "MacBook Pro Speakers")
        XCTAssertNil(TapPlanner.exclusiveDevice(of: chrome, in: s))
    }

    // MARK: Muting only once Patchbay can hear

    func testMuteRuleMutesBeforeAnythingIsHeard() throws {
        let tap = try XCTUnwrap(plan(freeMac(), ["com.google.Chrome": AppRule(muted: true)], captureConfirmed: false)
            .taps["com.google.Chrome"])
        XCTAssertTrue(tap.mutesApp, "a denied tap still mutes, which is what a mute rule asks for")
        XCTAssertEqual(tap.playedGain, 0)
    }

    func testVolumeRuleOnlyListensUntilATapIsHeard() throws {
        let tap = try XCTUnwrap(plan(freeMac(), ["com.google.Chrome": AppRule(volume: 0.25)], captureConfirmed: false)
            .taps["com.google.Chrome"])
        XCTAssertFalse(tap.mutesApp, "muting while Patchbay may hear only zeros would silence the app")
        XCTAssertEqual(tap.gain, 0.25)
        XCTAssertEqual(tap.playedGain, 0, "the app is still heard on its own device, so Patchbay plays nothing")
    }

    func testRerouteOnlyListensUntilATapIsHeard() throws {
        let snapshot = freeMac(extraDevices: [dac])
        let tap = try XCTUnwrap(plan(snapshot, ["com.google.Chrome": AppRule(outputDeviceUID: "uid-\(Fixture.dac)")],
                                     captureConfirmed: false).taps["com.google.Chrome"])
        XCTAssertFalse(tap.mutesApp)
        XCTAssertEqual(tap.destination, Fixture.dac, "the listening tap is already built on the destination")
    }

    func testConfirmedCaptureMutesAndPlaysAtTheRuleGain() throws {
        let tap = try XCTUnwrap(plan(freeMac(), ["com.google.Chrome": AppRule(volume: 0.25)]).taps["com.google.Chrome"])
        XCTAssertTrue(tap.mutesApp)
        XCTAssertEqual(tap.playedGain, 0.25)
    }

    func testHearingTheAppChangesTheIdentitySoTheTapIsRebuilt() throws {
        let rules = ["com.google.Chrome": AppRule(volume: 0.25)]
        let listening = try XCTUnwrap(plan(freeMac(), rules, captureConfirmed: false).taps["com.google.Chrome"])
        let muting = try XCTUnwrap(plan(freeMac(), rules, captureConfirmed: true).taps["com.google.Chrome"])
        XCTAssertNotEqual(listening.identity, muting.identity)
        var same = listening
        same.mutesApp = true
        XCTAssertEqual(same.identity, muting.identity, "nothing else differs")
    }

    func testMutingAVolumeRuleSwitchesToAMutingTap() throws {
        let listening = try XCTUnwrap(plan(freeMac(), ["com.google.Chrome": AppRule(volume: 0.25)], captureConfirmed: false)
            .taps["com.google.Chrome"])
        let muted = try XCTUnwrap(plan(freeMac(), ["com.google.Chrome": AppRule(volume: 0.25, muted: true)],
                                       captureConfirmed: false).taps["com.google.Chrome"])
        XCTAssertNotEqual(listening.identity, muted.identity)
        XCTAssertTrue(muted.mutesApp)
    }
}
