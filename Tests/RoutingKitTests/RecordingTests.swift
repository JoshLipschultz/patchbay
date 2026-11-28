import XCTest
@testable import RoutingKit

final class RecordingNamingTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    /// 2026-11-28 14:03:27 UTC.
    private let date = Date(timeIntervalSince1970: 1_795_874_607)

    func testBaseName() {
        XCTAssertEqual(RecordingNaming.baseName(apps: ["Spotify"], date: date, timeZone: utc), "Spotify 2026-11-28 14.03")
        XCTAssertEqual(RecordingNaming.baseName(apps: ["Spotify", "Safari"], date: date, timeZone: utc),
                       "Spotify + Safari 2026-11-28 14.03")
        XCTAssertEqual(RecordingNaming.baseName(apps: [], date: date, timeZone: utc), "Recording 2026-11-28 14.03")
    }

    func testSanitize() {
        XCTAssertEqual(RecordingNaming.sanitize("AC/DC: Live"), "AC-DC- Live")
        XCTAssertEqual(RecordingNaming.sanitize("  Two\n lines\t"), "Two lines")
        XCTAssertEqual(RecordingNaming.sanitize(".hidden"), "hidden", "a leading dot would hide the file")
        XCTAssertEqual(RecordingNaming.baseName(apps: ["/", ""], date: date, timeZone: utc), "- 2026-11-28 14.03")
    }

    func testLongNamesAreCut() {
        let apps = (1...30).map { "Application number \($0)" }
        let name = RecordingNaming.baseName(apps: apps, date: date, timeZone: utc)
        XCTAssertTrue(name.hasSuffix("… 2026-11-28 14.03"))
        XCTAssertLessThanOrEqual(name.count, RecordingNaming.maxAppsLength + 1 + 17)
    }

    func testUniqueNamesNeverOverwrite() {
        let base = "Spotify 2026-11-28 14.03"
        XCTAssertEqual(RecordingNaming.uniqueFileName(base: base, format: .wav, existing: []), "Spotify 2026-11-28 14.03.wav")
        XCTAssertEqual(RecordingNaming.uniqueFileName(base: base, format: .wav, existing: ["Spotify 2026-11-28 14.03.wav"]),
                       "Spotify 2026-11-28 14.03 2.wav")
        XCTAssertEqual(RecordingNaming.uniqueFileName(base: base, format: .wav,
                                                      existing: ["spotify 2026-11-28 14.03.WAV", "Spotify 2026-11-28 14.03 2.wav"]),
                       "Spotify 2026-11-28 14.03 3.wav", "compared without case")
        XCTAssertEqual(RecordingNaming.uniqueFileName(base: base, format: .m4a, existing: ["Spotify 2026-11-28 14.03.wav"]),
                       "Spotify 2026-11-28 14.03.m4a", "another format is another file")
    }

    func testParseReadsBackWhatWasWritten() throws {
        let parsed = try XCTUnwrap(RecordingNaming.parse(fileName: "Spotify + Safari 2026-11-28 14.03 2.wav", timeZone: utc))
        XCTAssertEqual(parsed.apps, ["Spotify", "Safari"])
        XCTAssertEqual(parsed.date, Date(timeIntervalSince1970: 1_795_874_580))
        XCTAssertEqual(RecordingNaming.parse(fileName: "Google Chrome 2026-01-02 03.04.m4a", timeZone: utc)?.apps, ["Google Chrome"])
        XCTAssertNil(RecordingNaming.parse(fileName: "holiday.wav"))
        XCTAssertNil(RecordingNaming.parse(fileName: "Notes 2026-13-02 03.04.wav", timeZone: utc), "no month 13")
    }

    func testFormats() {
        XCTAssertEqual(RecordingFormat(fileExtension: "WAV"), .wav)
        XCTAssertEqual(RecordingFormat(fileExtension: "m4a"), .m4a)
        XCTAssertNil(RecordingFormat(fileExtension: "mp3"))
    }
}

final class RecordingPlannerTests: XCTestCase {
    private let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)

    private func free(_ processes: [AudioProcess]? = nil, extra: [AudioDevice] = []) -> RoutingSnapshot {
        Fixture.mac(speakersHog: nil, extraDevices: extra, processes: processes)
    }

    func testCoversEveryProcessOfEveryChosenApp() {
        let s = free()
        let target = RecordingPlanner.target(keys: ["com.google.Chrome", "com.apple.WebKit.GPU"],
                                             groups: AppGrouping.groups(in: s), snapshot: s)
        XCTAssertEqual(target.names, ["Google Chrome", "WebKit, shared by Safari and other apps"])
        XCTAssertEqual(target.processObjectIDs, [3, 4, 5, 6])
    }

    func testClockIsTheDeviceTheAppsPlayTo() {
        let rox = Fixture.process(1, pid: 10013, bundleID: "com.zealsprince.rox",
                                  path: "/Applications/rox.app/Contents/MacOS/rox", appName: "rox",
                                  output: [Fixture.airPods], playing: true)
        let s = free([rox], extra: [airPods])
        let target = RecordingPlanner.target(keys: ["com.zealsprince.rox"], groups: AppGrouping.groups(in: s), snapshot: s)
        XCTAssertEqual(target.clockDevice, Fixture.airPods)
        XCTAssertEqual(target.clockDeviceUID, "uid-95")
        XCTAssertFalse(target.followsClock)
    }

    func testIdleAppsAreClockedByTheDefaultOutput() {
        let s = free()
        let target = RecordingPlanner.target(keys: ["com.google.Chrome"], groups: AppGrouping.groups(in: s), snapshot: s)
        XCTAssertEqual(target.clockDevice, Fixture.speakers)
        XCTAssertEqual(target.appDevices, [])
    }

    func testAHeldDeviceIsNeverTheClock() {
        // rox holds the speakers and plays on them; the recording runs on the AirPods' clock.
        let s = Fixture.mac(extraDevices: [airPods])
        let target = RecordingPlanner.target(keys: ["com.zealsprince.rox"], groups: AppGrouping.groups(in: s), snapshot: s)
        XCTAssertEqual(target.clockDevice, Fixture.airPods)
        XCTAssertTrue(target.followsClock)
    }

    func testNoFreeOutputMeansNoClock() {
        let s = Fixture.mac()
        let target = RecordingPlanner.target(keys: ["com.zealsprince.rox"], groups: AppGrouping.groups(in: s), snapshot: s)
        XCTAssertNil(target.clockDevice)
    }

    func testPatchbayItselfIsNeverRecorded() {
        let own = Fixture.process(20, pid: Fixture.ownPID, bundleID: "local.patchbay.prototype",
                                  path: "/Applications/Patchbay.app/Contents/MacOS/Patchbay", appName: "Patchbay",
                                  output: [Fixture.speakers], playing: true)
        let s = free([own])
        let target = RecordingPlanner.target(keys: ["local.patchbay.prototype"], groups: AppGrouping.groups(in: s), snapshot: s)
        XCTAssertEqual(target.processObjectIDs, [])
    }

    func testChanges() {
        let groupsBefore = AppGrouping.groups(in: free([Fixture.chrome]))
        let before = RecordingPlanner.target(keys: ["com.google.Chrome"], groups: groupsBefore, snapshot: free([Fixture.chrome]))
        let withHelper = free([Fixture.chrome, Fixture.chromeHelper])
        let after = RecordingPlanner.target(keys: ["com.google.Chrome"], groups: AppGrouping.groups(in: withHelper),
                                            snapshot: withHelper, clock: before.clockDevice)
        XCTAssertEqual(RecordingPlanner.change(from: before, to: before, isPaused: false), .none)
        XCTAssertEqual(RecordingPlanner.change(from: before, to: after, isPaused: false), .retarget)

        let quit = free([Fixture.rox])
        let gone = RecordingPlanner.target(keys: ["com.google.Chrome"], groups: AppGrouping.groups(in: quit),
                                           snapshot: quit, clock: before.clockDevice)
        XCTAssertEqual(RecordingPlanner.change(from: before, to: gone, isPaused: false), .pause)
        XCTAssertEqual(RecordingPlanner.change(from: before, to: gone, isPaused: true), .none)
        XCTAssertEqual(RecordingPlanner.change(from: before, to: after, isPaused: true), .resume)
    }

    func testMovingToAnotherDeviceRebuildsForDriftButPausingDoesNot() {
        let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)
        func rox(_ device: DeviceID?, playing: Bool) -> AudioProcess {
            Fixture.process(1, pid: 10013, bundleID: "com.zealsprince.rox", path: "/Applications/rox.app/Contents/MacOS/rox",
                            appName: "rox", output: device.map { [$0] } ?? [], playing: playing)
        }
        func target(_ p: AudioProcess) -> RecordingTarget {
            let s = Fixture.mac(speakersHog: nil, extraDevices: [airPods], processes: [p])
            return RecordingPlanner.target(keys: ["com.zealsprince.rox"], groups: AppGrouping.groups(in: s),
                                           snapshot: s, clock: Fixture.speakers)
        }
        let onSpeakers = target(rox(Fixture.speakers, playing: true))
        let paused = target(rox(nil, playing: false))
        let onAirPods = target(rox(Fixture.airPods, playing: true))
        XCTAssertEqual(RecordingPlanner.change(from: onSpeakers, to: paused, isPaused: false), .none)
        XCTAssertEqual(RecordingPlanner.change(from: onSpeakers, to: onAirPods, isPaused: false), .retarget)
        XCTAssertEqual(RecordingPlanner.change(from: onAirPods, to: onSpeakers, isPaused: false), .none,
                       "drift correction can stay on")
    }

    func testTheClockDeviceLeavingEndsTheRecording() {
        let s = free(extra: [airPods])
        let before = RecordingPlanner.target(keys: ["com.google.Chrome"], groups: AppGrouping.groups(in: s),
                                             snapshot: s, clock: Fixture.airPods)
        XCTAssertEqual(before.clockDevice, Fixture.airPods)
        let unplugged = free()
        let after = RecordingPlanner.target(keys: ["com.google.Chrome"], groups: AppGrouping.groups(in: unplugged),
                                            snapshot: unplugged, clock: Fixture.airPods)
        guard case .end = RecordingPlanner.change(from: before, to: after, isPaused: false) else {
            return XCTFail("expected the recording to end")
        }
    }
}

final class RecordingMonitorTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 0)

    func testWaitingUntilIOStarts() {
        var m = RecordingMonitor()
        XCTAssertEqual(m.update(cycles: 0, audibleCycles: 0, appsPlaying: true, now: t0), .waiting)
    }

    func testHearingNothingOnlyAfterTheThresholdWhileTheAppsPlay() {
        var m = RecordingMonitor(threshold: 6)
        XCTAssertEqual(m.update(cycles: 10, audibleCycles: 0, appsPlaying: true, now: t0), .recording)
        XCTAssertEqual(m.update(cycles: 500, audibleCycles: 0, appsPlaying: true, now: t0 + 5.9), .recording)
        XCTAssertEqual(m.update(cycles: 600, audibleCycles: 0, appsPlaying: true, now: t0 + 6), .hearingNothing)
    }

    func testSilenceWhileTheAppsArePausedIsFine() {
        var m = RecordingMonitor(threshold: 6)
        XCTAssertEqual(m.update(cycles: 10, audibleCycles: 0, appsPlaying: false, now: t0), .recording)
        XCTAssertEqual(m.update(cycles: 900, audibleCycles: 0, appsPlaying: false, now: t0 + 60), .recording)
        XCTAssertEqual(m.update(cycles: 910, audibleCycles: 0, appsPlaying: true, now: t0 + 61), .recording,
                       "the clock starts again when the apps start playing")
    }

    func testAnySoundClearsIt() {
        var m = RecordingMonitor(threshold: 6)
        _ = m.update(cycles: 10, audibleCycles: 0, appsPlaying: true, now: t0)
        XCTAssertEqual(m.update(cycles: 900, audibleCycles: 0, appsPlaying: true, now: t0 + 7), .hearingNothing)
        XCTAssertEqual(m.update(cycles: 910, audibleCycles: 1, appsPlaying: true, now: t0 + 8), .recording)
    }
}

final class RecordingTextTests: XCTestCase {
    func testElapsed() {
        XCTAssertEqual(RecordingText.elapsed(0), "0:00")
        XCTAssertEqual(RecordingText.elapsed(5.9), "0:05")
        XCTAssertEqual(RecordingText.elapsed(754), "12:34")
        XCTAssertEqual(RecordingText.elapsed(3723), "1:02:03")
        XCTAssertEqual(RecordingText.elapsed(-3), "0:00")
        XCTAssertEqual(RecordingText.elapsed(.nan), "0:00")
    }

    func testSize() {
        XCTAssertEqual(RecordingText.size(512), "512 bytes")
        XCTAssertEqual(RecordingText.size(88_400), "88 KB")
        XCTAssertEqual(RecordingText.size(1_500_000), "1.5 MB")
        XCTAssertEqual(RecordingText.size(2_340_000_000), "2.3 GB")
    }
}
