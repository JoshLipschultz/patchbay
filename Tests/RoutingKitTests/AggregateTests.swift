import XCTest
@testable import RoutingKit

/// Aggregates on fixtures. The speakers' clock domain, latency and rate are the values the
/// self-test read on a real MacBook Pro.
final class AggregateTests: XCTestCase {
    static let speakersDomain: UInt32 = 1_835_100_526

    static func sub(_ uid: String, out: Int = 2, in inputs: Int = 0, latency: Int = 0, inputLatency: Int = 0,
                    extra: Double = 0, domain: UInt32 = 0, rate: Double = 48_000, drift: Bool = false,
                    present: Bool = true) -> AggregateSubDevice {
        AggregateSubDevice(uid: uid, name: uid.capitalized, outputChannels: out, inputChannels: inputs,
                           outputLatency: latency, inputLatency: inputLatency, extraOutputLatency: extra,
                           driftCompensation: drift, clockDomain: domain, sampleRate: rate, isPresent: present)
    }

    static let speakers = sub("speakers", latency: 1484, domain: speakersDomain, rate: 88_200)

    static func aggregate(_ subs: [AggregateSubDevice], mode: AggregateMode = .combine, main: String? = nil,
                          clock: AggregateClockDevice? = nil, outputChannels: Int? = nil,
                          pair: AggregateComposition.ChannelPair? = nil, rate: Double = 48_000) -> AggregateComposition {
        AggregateComposition(deviceID: DeviceID(120), uid: "local.patchbay.aggregate.test", name: "Test", mode: mode,
                             subDevices: subs, mainSubDeviceUID: main ?? subs.first?.uid, clockDevice: clock,
                             outputChannels: outputChannels, outputStereoPair: pair, sampleRate: rate)
    }

    // MARK: Mode

    func testModeIsTheStackedKey() {
        XCTAssertEqual(AggregateMode(isStacked: true), .mirror)
        XCTAssertEqual(AggregateMode(isStacked: false), .combine)
        XCTAssertTrue(AggregateMode.mirror.isStacked)
        XCTAssertFalse(AggregateMode.combine.isStacked)
    }

    // MARK: Clock and drift

    func testTheClockIsNeverDriftCorrected() {
        let a = Self.aggregate([Self.speakers, Self.sub("dac", domain: 7)])
        XCTAssertEqual(a.clockUID, "speakers")
        XCTAssertFalse(a.needsDriftCorrection(Self.speakers))
        XCTAssertEqual(a.driftCorrectionNeeded.map(\.uid), ["dac"])
    }

    func testTheClocksNonzeroDomainIsKeptInStepByHardware() {
        let mic = Self.sub("mic", out: 0, in: 1, domain: Self.speakersDomain)
        let a = Self.aggregate([Self.speakers, mic])
        XCTAssertFalse(a.needsDriftCorrection(mic))
        XCTAssertEqual(a.role(of: mic), .synced)
    }

    func testZeroDomainsNeverMatch() {
        // The header: 0 is unspecified and separate from every other domain, even another 0.
        let a = Self.aggregate([Self.sub("one"), Self.sub("two")])
        XCTAssertEqual(a.driftCorrectionNeeded.map(\.uid), ["two"])
    }

    func testAClockDeviceTakesOverTheTimeBase() {
        let clock = AggregateClockDevice(uid: "word-clock", name: "Word clock", clockDomain: 9)
        let synced = Self.sub("synced", domain: 9)
        let a = Self.aggregate([Self.speakers, synced], clock: clock)
        XCTAssertEqual(a.clockUID, "word-clock")
        XCTAssertEqual(a.clockName, "Word clock")
        XCTAssertEqual(a.driftCorrectionNeeded.map(\.uid), ["speakers"], "the main sub-device is no longer the clock")
    }

    func testRoles() {
        let corrected = Self.sub("corrected", domain: 3, drift: true)
        let drifting = Self.sub("drifting", domain: 4)
        let synced = Self.sub("synced", domain: Self.speakersDomain)
        let a = Self.aggregate([Self.speakers, corrected, drifting, synced])
        XCTAssertEqual(a.subDevices.map(a.role), [.clock, .driftCorrected, .uncorrected, .synced])
        XCTAssertEqual(a.uncorrected.map(\.uid), ["drifting"])
    }

    func testChoosingAnotherMainSubDeviceMovesTheClock() {
        let dac = Self.sub("dac", domain: 7)
        let a = Self.aggregate([Self.speakers, dac], main: "dac")
        XCTAssertEqual(a.role(of: dac), .clock)
        XCTAssertEqual(a.role(of: Self.speakers), .uncorrected)
    }

    // MARK: Latency

    func testPadsAlignEveryDeviceToTheSlowest() {
        let a = Self.aggregate([Self.sub("fast", latency: 512), Self.sub("slow", latency: 1024)])
        XCTAssertEqual(a.latencyPads(.output), ["fast": 512, "slow": 0])
        XCTAssertEqual(a.alignedLatency(.output), 1024)
    }

    func testPadsCompareTimeNotFrames() {
        // 441 frames at 44.1 kHz and 480 at 48 kHz are both 10 ms.
        let a = Self.aggregate([Self.sub("cd", latency: 441, rate: 44_100), Self.sub("dvd", latency: 480)])
        XCTAssertEqual(a.latencyPads(.output), ["cd": 0, "dvd": 0])
        // The real speakers: 1484 frames at 88.2 kHz is 16.8 ms, 808 frames at 48 kHz.
        let b = Self.aggregate([Self.speakers, Self.sub("dac", latency: 0)])
        XCTAssertEqual(b.latencyPads(.output)["dac"], 808)
        XCTAssertEqual(b.latencyPads(.output)["speakers"], 0)
    }

    func testPadsCountExtraLatency() {
        let a = Self.aggregate([Self.sub("a", latency: 100, extra: 400), Self.sub("b", latency: 300)])
        XCTAssertEqual(a.latencyPads(.output), ["a": 0, "b": 200])
    }

    func testPadsSkipAbsentDevicesAndOtherDirections() {
        let mic = Self.sub("mic", out: 0, in: 1, inputLatency: 50)
        let gone = Self.sub("gone", latency: 9_000, present: false)
        let a = Self.aggregate([Self.sub("out", latency: 100), mic, gone])
        XCTAssertEqual(a.latencyPads(.output), ["out": 0])
        XCTAssertEqual(a.latencyPads(.input), ["mic": 0])
    }

    // MARK: Channels

    func testCombinePlacesDevicesEndToEnd() {
        let a = Self.aggregate([Self.sub("speakers"), Self.sub("interface", out: 8)])
        let map = a.channelMap(.output)
        XCTAssertEqual(map.count, 10)
        XCTAssertEqual(a.outputChannels, 10)
        XCTAssertEqual(map[2].targets, [.init(subDeviceUID: "interface", subDeviceName: "Interface", channel: 1)])
        XCTAssertEqual(map[0].stereoSide, .left)
        XCTAssertEqual(map[1].stereoSide, .right)
        XCTAssertNil(map[2].stereoSide)
        XCTAssertEqual(a.stereoPairTargets(.output), ["speakers"])
        XCTAssertEqual(a.outsideStereoPair(.output).map(\.uid), ["interface"],
                       "apps that play stereo reach only the first device")
        XCTAssertEqual(a.channelRange(of: a.subDevices[1], .output), 3...10)
    }

    func testAReportedStereoPairMovesTheDefaultPair() {
        let a = Self.aggregate([Self.sub("speakers"), Self.sub("interface", out: 8)],
                               pair: .init(left: 3, right: 4))
        XCTAssertEqual(a.stereoPairTargets(.output), ["interface"])
        XCTAssertEqual(a.outsideStereoPair(.output).map(\.uid), ["speakers"])
    }

    func testAbsentDevicesContributeNoChannels() {
        let a = Self.aggregate([Self.sub("gone", present: false), Self.sub("speakers")])
        XCTAssertEqual(a.channelMap(.output).map { $0.targets[0].subDeviceUID }, ["speakers", "speakers"])
        XCTAssertNil(a.channelRange(of: a.subDevices[0], .output))
    }

    func testAMismatchedChannelCountIsFlagged() {
        let a = Self.aggregate([Self.sub("speakers"), Self.sub("interface", out: 8)], outputChannels: 8)
        XCTAssertFalse(a.channelMapMatchesDevice(.output))
        XCTAssertTrue(Self.aggregate([Self.sub("speakers")]).channelMapMatchesDevice(.output))
    }

    func testMirrorSendsEachChannelToEveryDevice() {
        let a = Self.aggregate([Self.sub("speakers"), Self.sub("interface", out: 8)], mode: .mirror)
        let map = a.channelMap(.output)
        XCTAssertEqual(map.count, 8)
        XCTAssertEqual(map[0].targets.map(\.subDeviceUID), ["speakers", "interface"])
        XCTAssertEqual(map[4].targets.map(\.subDeviceUID), ["interface"])
        XCTAssertEqual(a.stereoPairTargets(.output), ["speakers", "interface"])
        XCTAssertTrue(a.outsideStereoPair(.output).isEmpty)
        XCTAssertEqual(a.channelRange(of: a.subDevices[0], .output), 1...2)
    }

    func testNoStereoPairOnOneChannel() {
        let a = Self.aggregate([Self.sub("mono", out: 1)])
        XCTAssertNil(a.stereoPair(.output))
        XCTAssertTrue(a.channelMap(.output).allSatisfy { $0.stereoSide == nil })
    }

    // MARK: Drift quality

    func testDriftQualityPresets() {
        typealias Q = AggregateSubDevice.DriftQuality
        XCTAssertEqual(Q.presets.map(\.raw), [0, 0x20, 0x40, 0x60, 0x7F])
        XCTAssertEqual(Q.maximum.label, "Maximum")
        XCTAssertEqual(Q(raw: 0x50).label, "Custom (80)")
        XCTAssertEqual(Q(raw: 0x50).nearestPreset, .medium)
        XCTAssertEqual(Q(raw: 128).nearestPreset, .maximum)
        XCTAssertLessThan(Q.low, Q.high)
    }

    // MARK: Drafts

    func testDraftProblems() {
        XCTAssertEqual(AggregateDraft(name: "  ", mode: .mirror, subDeviceUIDs: ["a"]).problem, "Give it a name.")
        XCTAssertEqual(AggregateDraft(name: "Both", mode: .mirror, subDeviceUIDs: []).problem, "Pick at least one device.")
        XCTAssertEqual(AggregateDraft(name: "Both", mode: .mirror, subDeviceUIDs: ["a", "a"]).problem,
                       "Each device can be in it once.")
        XCTAssertNil(AggregateDraft(name: "Both", mode: .mirror, subDeviceUIDs: ["a", "b"]).problem)
        XCTAssertTrue(AggregateDraft(name: "x", mode: .combine, subDeviceUIDs: []).uid.hasPrefix(AggregateDraft.uidPrefix))
    }

    func testDraftClockFallsBackToTheFirstDevice() {
        XCTAssertEqual(AggregateDraft(name: "x", mode: .mirror, subDeviceUIDs: ["a", "b"]).effectiveClockUID, "a")
        XCTAssertEqual(AggregateDraft(name: "x", mode: .mirror, subDeviceUIDs: ["a", "b"], clockUID: "b").effectiveClockUID, "b")
        XCTAssertEqual(AggregateDraft(name: "x", mode: .mirror, subDeviceUIDs: ["a"], clockUID: "gone").effectiveClockUID, "a")
    }

    func testDraftTurnsOnDriftCorrectionWhereNeeded() {
        let draft = AggregateDraft(name: "x", mode: .mirror, subDeviceUIDs: ["speakers", "mic", "airpods"], clockUID: "speakers")
        let domains: [String: UInt32] = ["speakers": 5, "mic": 5, "airpods": 0]
        XCTAssertEqual(draft.driftCorrected(clockDomains: domains), ["airpods"])
    }

    func testDriftSettingsAfterAListChange() {
        let dac = Self.sub("dac", domain: 7, drift: true)
        var a = Self.aggregate([Self.speakers, dac])
        a.subDevices[1].driftQuality = .low
        let plan = a.driftSettings(afterSettingSubDevices: ["speakers", "dac", "airpods", "mic"],
                                   clockDomains: ["airpods": 0, "mic": Self.speakersDomain])
        XCTAssertEqual(plan["dac"], .init(on: true, quality: .low), "devices that stay keep their settings")
        XCTAssertEqual(plan["speakers"], .init(on: false, quality: .maximum))
        XCTAssertEqual(plan["airpods"], .init(on: true, quality: .maximum))
        XCTAssertEqual(plan["mic"], .init(on: false, quality: .maximum), "same clock domain as the clock")

        // Removing the clock makes the first remaining device the clock.
        XCTAssertEqual(a.clockUID(afterSettingSubDevices: ["airpods", "dac"]), "airpods")
        let moved = a.driftSettings(afterSettingSubDevices: ["airpods", "dac"], clockDomains: ["airpods": 0])
        XCTAssertEqual(moved["airpods"], .init(on: false, quality: .maximum))
    }

    // MARK: Checking changes

    func testChangesAreCheckedAgainstWhatTheHALShows() {
        let dac = Self.sub("dac", domain: 7)
        let a = Self.aggregate([Self.speakers, dac])
        func change(_ what: AggregateChange.What) -> AggregateChange { AggregateChange(what, aggregateUID: a.uid) }

        let draft = AggregateDraft(name: "Test", uid: a.uid, mode: .combine, subDeviceUIDs: ["speakers", "dac"])
        XCTAssertTrue(change(.create(draft)).isApplied(listed: true, composition: a))
        XCTAssertFalse(change(.create(draft)).isApplied(listed: false, composition: nil))
        var mirrored = draft
        mirrored.mode = .mirror
        XCTAssertFalse(change(.create(mirrored)).isApplied(listed: true, composition: a))

        XCTAssertTrue(change(.destroy).isApplied(listed: false, composition: nil))
        XCTAssertFalse(change(.destroy).isApplied(listed: true, composition: a), "destroying is asynchronous")

        XCTAssertTrue(change(.subDevices(["speakers", "dac"])).isApplied(listed: true, composition: a))
        XCTAssertFalse(change(.subDevices(["dac", "speakers"])).isApplied(listed: true, composition: a), "order is channel order")
        XCTAssertTrue(change(.mode(.combine)).isApplied(listed: true, composition: a))
        XCTAssertFalse(change(.mainSubDevice("dac")).isApplied(listed: true, composition: a))
        XCTAssertTrue(change(.clockDevice(nil)).isApplied(listed: true, composition: a))
        XCTAssertFalse(change(.clockDevice("word-clock")).isApplied(listed: true, composition: a))
        XCTAssertFalse(change(.driftCompensation(subDevice: "dac", on: true)).isApplied(listed: true, composition: a))
        XCTAssertTrue(change(.driftQuality(subDevice: "dac", .maximum)).isApplied(listed: true, composition: a))
        XCTAssertFalse(change(.driftQuality(subDevice: "missing", .maximum)).isApplied(listed: true, composition: a))
    }

    func testWhyAChangeDidntShow() {
        let a = Self.aggregate([Self.speakers, Self.sub("dac", domain: 7)])
        let main = AggregateChange(.mainSubDevice("dac"), aggregateUID: a.uid)
        XCTAssertEqual(main.whyNotApplied(listed: true, composition: a, name: "Studio"),
                       "macOS accepted Dac as the clock for Studio but kept Speakers.")
        let drift = AggregateChange(.driftCompensation(subDevice: "dac", on: true), aggregateUID: a.uid)
        XCTAssertEqual(drift.whyNotApplied(listed: true, composition: a, name: "Studio"),
                       "macOS accepted turning drift correction on for Dac but didn't.")
        let draft = AggregateDraft(name: "Studio", mode: .combine, subDeviceUIDs: ["speakers", "dac", "airpods"])
        XCTAssertEqual(AggregateChange(.create(draft), aggregateUID: draft.uid).whyNotApplied(listed: true, composition: a, name: "Studio"),
                       "Studio appeared without one of its devices.")
        XCTAssertEqual(AggregateChange(.destroy, aggregateUID: a.uid).whyNotApplied(listed: true, composition: a, name: "Studio"),
                       "macOS accepted removing Studio but it is still listed.")
    }

    func testControlErrorWithOwnMessage() {
        let e = ControlError(code: "!agg", message: "That device isn't an aggregate.")
        XCTAssertEqual(e.code, "!agg")
        XCTAssertEqual(e.message, "That device isn't an aggregate.")
    }
}
