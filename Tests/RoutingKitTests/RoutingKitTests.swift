import XCTest
@testable import RoutingKit

final class GroupingTests: XCTestCase {
    func testOutermostAppBundleSkipsNestedHelperApps() {
        XCTAssertEqual(AppGrouping.outermostAppBundle(of: Fixture.chromeHelper.executablePath!),
                       "/Applications/Google Chrome.app")
        XCTAssertEqual(AppGrouping.outermostAppBundle(of: "/Applications/rox.app"), "/Applications/rox.app")
        XCTAssertNil(AppGrouping.outermostAppBundle(of: "/usr/sbin/coreaudiod"))
    }

    func testHelpersJoinTheirApp() {
        let groups = AppGrouping.groups(in: Fixture.mac())
        let chrome = try! XCTUnwrap(groups.first { $0.name == "Google Chrome" })
        XCTAssertEqual(chrome.pids, [53237, 53322])
        XCTAssertEqual(chrome.kind, .app)
    }

    func testWebKitProcessesAreOneSharedService() {
        let groups = AppGrouping.groups(in: Fixture.mac())
        let webKit = groups.filter { $0.kind == .sharedService }
        XCTAssertEqual(webKit.count, 1)
        XCTAssertEqual(webKit.first?.processes.count, 2)
    }

    func testKinds() {
        let byName = Dictionary(uniqueKeysWithValues: AppGrouping.groups(in: Fixture.mac()).map { ($0.name, $0.kind) })
        XCTAssertEqual(byName["Control Center"], .systemService, "apps inside /System/Library are part of macOS")
        XCTAssertEqual(byName["Audio MIDI Setup"], .app, "apps in /System/Applications are ones people open")
        XCTAssertEqual(byName["CoreSpeech"], .systemService)
        XCTAssertEqual(byName["sox"], .commandLine)
    }

    func testActiveGroupsSortFirst() {
        let groups = AppGrouping.groups(in: Fixture.mac())
        XCTAssertEqual(Array(groups.prefix(2).map(\.name)).sorted(), ["CoreSpeech", "rox"])
        XCTAssertTrue(groups.dropFirst(2).allSatisfy { !$0.isActive })
    }
}

final class FindingTests: XCTestCase {
    /// The real Mac: rox holds the only output, and the default output and alert output read
    /// as none. One finding, no fix, since there's nowhere else to go.
    func testMissingDefaultWhileOnlyOutputIsHeld() {
        let s = Fixture.mac(defaultOutput: nil)
        let blocking = Findings.derive(from: s, groups: AppGrouping.groups(in: s)).filter { $0.severity == .blocking }
        XCTAssertEqual(blocking.map(\.title),
                       ["There's no default output while rox has exclusive use of MacBook Pro Speakers"])
        XCTAssertNil(blocking.first?.fix)
    }

    func testMissingDefaultWhileHeldOffersAFreeDevice() {
        let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)
        let s = Fixture.mac(extraDevices: [airPods], defaultOutput: nil)
        let fix = Findings.derive(from: s, groups: AppGrouping.groups(in: s)).compactMap(\.fix).first
        XCTAssertEqual(fix, .setDefault(.output, Fixture.airPods, deviceName: "AirPods Pro"))
        XCTAssertEqual(fix?.label, "Send other apps to AirPods Pro")
    }

    func testExclusiveDefaultOutputWithNowhereElseHasNoFix() {
        let s = Fixture.mac()
        let blocking = Findings.derive(from: s, groups: AppGrouping.groups(in: s)).filter { $0.severity == .blocking }
        XCTAssertEqual(blocking.count, 1, "alerts on the same device are covered by the output finding")
        XCTAssertEqual(blocking.first?.title, "rox has exclusive use of MacBook Pro Speakers")
        XCTAssertNil(blocking.first?.fix)
    }

    func testExclusiveDefaultOutputOffersAnotherFreeDevice() {
        let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)
        let s = Fixture.mac(extraDevices: [airPods])
        let fix = Findings.derive(from: s, groups: AppGrouping.groups(in: s)).compactMap(\.fix).first
        XCTAssertEqual(fix, .setDefault(.output, Fixture.airPods, deviceName: "AirPods Pro"))
    }

    func testNoFindingWhenThisAppIsTheOwner() {
        let s = Fixture.mac(speakersHog: Fixture.ownPID)
        XCTAssertTrue(Findings.derive(from: s, groups: AppGrouping.groups(in: s)).allSatisfy { $0.severity != .blocking })
    }

    func testRecordingFromUnlistedDeviceIsReported() {
        let s = Fixture.mac()
        let info = Findings.derive(from: s, groups: AppGrouping.groups(in: s)).filter { $0.severity == .info }
        XCTAssertEqual(info.map(\.title), ["CoreSpeech is recording from a device that isn't listed"])
    }
}

final class EventTests: XCTestCase {
    private func later(_ s: RoutingSnapshot, by seconds: TimeInterval = 1) -> RoutingSnapshot {
        var s = s
        s.takenAt = s.takenAt.addingTimeInterval(seconds)
        return s
    }

    func testRateChangeWhileHoggedIsCreditedToTheOwner() {
        let old = Fixture.mac()
        var new = later(old)
        new.devices[0].nominalRate = 48_000
        let events = EventDeriver.diff(from: old, to: new, ownChanges: [])
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].summary, "MacBook Pro Speakers rate 44.1 kHz → 48 kHz")
        XCTAssertEqual(events[0].cause, "rox")
        XCTAssertEqual(events[0].confidence, .high)
    }

    func testRateChangeOnSharedDeviceIsUnknown() {
        let old = Fixture.mac(speakersHog: nil)
        var new = later(old)
        new.devices[0].nominalRate = 48_000
        let e = EventDeriver.diff(from: old, to: new, ownChanges: [])
        XCTAssertEqual(e.map(\.confidence), [.unknown])
        XCTAssertNil(e.first?.cause)
    }

    func testOwnChangeIsCertainOnlyInsideTheWindow() {
        let old = Fixture.mac(speakersHog: nil)
        var new = later(old)
        new.devices[0].nominalRate = 48_000
        let asked = OwnChange(.rate(Fixture.speakers, 48_000), at: new.takenAt.addingTimeInterval(-1))
        XCTAssertEqual(EventDeriver.diff(from: old, to: new, ownChanges: [asked]).first?.cause, "Patchbay")
        let stale = OwnChange(.rate(Fixture.speakers, 48_000), at: new.takenAt.addingTimeInterval(-10))
        XCTAssertEqual(EventDeriver.diff(from: old, to: new, ownChanges: [stale]).first?.confidence, .unknown)
    }

    func testTakingAndReleasingExclusiveUse() {
        let free = Fixture.mac(speakersHog: nil)
        let held = later(Fixture.mac())
        XCTAssertEqual(EventDeriver.diff(from: free, to: held, ownChanges: []).map(\.summary),
                       ["rox took exclusive use of MacBook Pro Speakers"])
        XCTAssertEqual(EventDeriver.diff(from: held, to: later(free, by: 2), ownChanges: []).map(\.summary),
                       ["rox released MacBook Pro Speakers"])
    }

    /// Seen on the real Mac: quitting rox released the speakers and removed its process object
    /// in the same snapshot.
    func testOwnerQuittingReadsAsQuitNotRelease() {
        let held = Fixture.mac(defaultOutput: nil)
        var gone = later(Fixture.mac(speakersHog: nil))
        gone.processes.removeAll { $0.pid == Fixture.rox.pid }
        let exclusive = EventDeriver.diff(from: held, to: gone, ownChanges: []).filter { $0.kind == .exclusive }
        XCTAssertEqual(exclusive.map(\.summary), ["rox quit, which released MacBook Pro Speakers"])
        XCTAssertEqual(exclusive.first?.confidence, .certain)
    }

    func testDefaultGoingToNoneAsExclusiveUseIsTakenIsLinkedToTheOwner() {
        let free = Fixture.mac(speakersHog: nil)
        let held = later(Fixture.mac(defaultOutput: nil))
        let defaults = EventDeriver.diff(from: free, to: held, ownChanges: []).filter { $0.kind == .defaults }
        XCTAssertEqual(defaults.map(\.summary), ["Default output: MacBook Pro Speakers → none",
                                                 "Alert sound output: MacBook Pro Speakers → none"])
        XCTAssertTrue(defaults.allSatisfy { $0.cause == "rox" && $0.confidence == .likely })
        let restored = EventDeriver.diff(from: held, to: later(free, by: 2), ownChanges: []).filter { $0.kind == .defaults }
        XCTAssertTrue(restored.allSatisfy { $0.cause == "macOS" && $0.confidence == .likely })
        XCTAssertEqual(restored.count, 2)
    }

    func testDefaultFallbackAfterDisconnectIsLikelyMacOS() {
        let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)
        let old = Fixture.mac(speakersHog: nil, extraDevices: [airPods], defaultOutput: Fixture.airPods)
        let new = later(Fixture.mac(speakersHog: nil, defaultOutput: Fixture.speakers))
        let events = EventDeriver.diff(from: old, to: new, ownChanges: [])
        XCTAssertEqual(events.first?.summary, "AirPods Pro disconnected")
        let fallback = events.filter { $0.kind == .defaults }
        XCTAssertEqual(fallback.count, 2, "output and alerts both moved")
        XCTAssertTrue(fallback.allSatisfy { $0.cause == "macOS" && $0.confidence == .likely })
    }

    func testDefaultChangeWithoutCauseIsUnknown() {
        let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)
        let old = Fixture.mac(speakersHog: nil, extraDevices: [airPods])
        var new = later(old)
        new.defaultOutput = Fixture.airPods
        let e = EventDeriver.diff(from: old, to: new, ownChanges: [])
        XCTAssertEqual(e.map(\.summary), ["Default output: MacBook Pro Speakers → AirPods Pro"])
        XCTAssertEqual(e.first?.confidence, .unknown)
    }

    func testProcessActivity() {
        let old = Fixture.mac()
        var new = later(old)
        new.processes[2].isRunningOutput = true
        new.processes[2].outputDevices = [Fixture.speakers]
        new.processes.removeLast()
        let summaries = EventDeriver.diff(from: old, to: new, ownChanges: []).map(\.summary)
        XCTAssertEqual(summaries, ["Google Chrome started playing on MacBook Pro Speakers", "sox disconnected from audio"])
    }

    /// Seen on the real Mac: setting the held speakers as the default output returned noErr and
    /// changed nothing.
    func testAcceptedButIgnoredDefaultChangeIsExplained() {
        let s = Fixture.mac(defaultOutput: nil)
        let asked = OwnChange(.defaultDevice(.output, Fixture.speakers), at: s.takenAt)
        XCTAssertFalse(asked.isApplied(in: s))
        XCTAssertEqual(asked.whyNotApplied(in: s),
                       "macOS accepted the change but didn't make MacBook Pro Speakers the default output: "
                           + "rox has exclusive use of it.")
        XCTAssertTrue(asked.isApplied(in: Fixture.mac(speakersHog: nil)))
    }

    func testIdenticalSnapshotsProduceNoEvents() {
        let s = Fixture.mac()
        XCTAssertTrue(EventDeriver.diff(from: s, to: later(s), ownChanges: []).isEmpty)
        XCTAssertTrue(s.sameState(as: later(s)))
    }
}

final class FormattingTests: XCTestCase {
    func testRates() {
        XCTAssertEqual(formatRate(44_100), "44.1 kHz")
        XCTAssertEqual(formatRate(48_000), "48 kHz")
        XCTAssertEqual(formatRate(176_400), "176.4 kHz")
        XCTAssertEqual(formatRate(22_050), "22.05 kHz")
        XCTAssertEqual(formatRate(11_025), "11.025 kHz")
    }

    func testRateRangesExpand() {
        XCTAssertEqual(RateRange.expand([.init(min: 48_000, max: 48_000), .init(min: 44_100, max: 44_100)]),
                       [44_100, 48_000])
        XCTAssertEqual(RateRange.expand([.init(min: 40_000, max: 100_000)]), [44_100, 48_000, 88_200, 96_000])
    }

    func testFourCC() {
        XCTAssertEqual(fourCC(0x626C_746E), "bltn")
        XCTAssertEqual(fourCC(0x2168_6F67), "!hog")
        XCTAssertEqual(Transport(fourCC: "usb "), .usb)
    }

    func testControlErrorExplainsExclusiveUse() {
        XCTAssertEqual(ControlError(statusFourCC: "!hog").message,
                       "Another app has exclusive use of this device, so only it can change this.")
    }
}
