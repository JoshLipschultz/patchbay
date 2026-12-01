import XCTest
@testable import RoutingKit

/// Signal paths built from fixtures: which stages appear, what each does to the samples, and how
/// each is known.
final class SignalPathTests: XCTestCase {
    // MARK: Helpers

    private let speakerFormat = StreamFormat(channels: 2, bitsPerChannel: 32, isFloat: true, isNonMixable: false, sampleRate: 44_100)

    private func speakers(hog: Int32? = nil, volume: Float? = 0.5, muted: Bool? = false,
                          format: StreamFormat? = nil) -> AudioDevice {
        var d = Fixture.device(Fixture.speakers, "MacBook Pro Speakers", .builtIn, out: 2, in: 0, rate: 44_100, hog: hog)
        d.outputVolume = volume
        d.outputMuted = muted
        d.outputFormat = format ?? speakerFormat
        return d
    }

    private func player(_ objectID: UInt32, pid: Int32, name: String, to devices: [DeviceID] = [Fixture.speakers],
                        playing: Bool = true, recording: Bool = false, from inputs: [DeviceID] = []) -> AudioProcess {
        Fixture.process(objectID, pid: pid, bundleID: "com.example.\(name.lowercased())",
                        path: "/Applications/\(name).app/Contents/MacOS/\(name)", appName: name,
                        output: devices, input: inputs, playing: playing, recording: recording)
    }

    private func snapshot(_ device: AudioDevice, _ processes: [AudioProcess], extra: [AudioDevice] = []) -> RoutingSnapshot {
        RoutingSnapshot(devices: [device] + extra, processes: processes, defaultOutput: device.id,
                        defaultInput: nil, defaultSystemOutput: device.id, ownPID: Fixture.ownPID)
    }

    private func outputPath(_ device: AudioDevice, _ processes: [AudioProcess], sources: [Int32: [SourceFormat]]? = nil,
                            rules: [String: AppRule] = [:], levels: [String: Float] = [:],
                            permission: CapturePermission = .granted, extra: [AudioDevice] = []) -> SignalPath {
        let s = snapshot(device, processes, extra: extra)
        return SignalPath.output(device: device, snapshot: s, sources: sources, rules: rules,
                                 taps: taps(s, rules, permission: permission), levels: levels, permission: permission)
    }

    /// The taps Patchbay would run for these rules.
    private func taps(_ s: RoutingSnapshot, _ rules: [String: AppRule], permission: CapturePermission = .granted) -> [String: TapPlan] {
        TapPlanner.plan(snapshot: s, rules: rules, groups: AppGrouping.groups(in: s), captureConfirmed: permission == .granted).taps
    }

    private func file(_ name: String, rate: Double, codec: String = "FLAC", bits: Int? = 24) -> SourceFormat {
        SourceFormat(path: "/Users/someone/Music/\(name)", codec: codec, isLossy: false, sampleRate: rate,
                     bitDepth: bits, channels: 2)
    }

    private func trunk(_ path: SignalPath, _ kind: SignalStage.Kind) throws -> SignalStage {
        try XCTUnwrap(path.trunk.first { $0.kind == kind }, "no \(kind) stage in the trunk")
    }

    private func stage(_ branch: SignalBranch, _ kind: SignalStage.Kind) throws -> SignalStage {
        try XCTUnwrap(branch.stages.first { $0.kind == kind }, "no \(kind) stage in \(branch.appName)")
    }

    // MARK: Output branches

    func testOneBranchPerAppPlayingToTheDevice() throws {
        let music = player(1, pid: 100, name: "Music")
        let idle = player(2, pid: 101, name: "Notes", playing: false)
        let elsewhere = player(3, pid: 102, name: "Zoom", to: [Fixture.airPods])
        let path = outputPath(speakers(), [music, idle, elsewhere])
        XCTAssertEqual(path.direction, .output)
        XCTAssertEqual(path.branches.map(\.appName), ["Music"],
                       "only processes running output to this device make a branch")
        XCTAssertEqual(path.branches[0].stages.map(\.kind), [.app, .source, .appProcessing, .resample])
        XCTAssertEqual(path.trunk.map(\.kind), [.mixer, .deviceFormat, .volume, .transducer, .endpoint])
    }

    func testHelpersJoinTheirAppsBranch() throws {
        let path = outputPath(speakers(), [
            Fixture.process(1, pid: 53237, bundleID: "com.google.Chrome",
                            path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                            appName: "Google Chrome", output: [Fixture.speakers], playing: true),
            Fixture.process(2, pid: 53322, bundleID: "com.google.Chrome.helper",
                            path: Fixture.chromeHelper.executablePath, appName: "Google Chrome",
                            output: [Fixture.speakers], playing: true),
        ])
        XCTAssertEqual(path.branches.count, 1)
        let app = try stage(path.branches[0], .app)
        XCTAssertEqual(app.title, "Google Chrome")
        XCTAssertEqual(app.detail, "2 processes")
        XCTAssertEqual(app.provenance, .hal)
        XCTAssertEqual(try trunk(path, .mixer).effect, .bypassed, "one app, even with helpers, isn't a mix")
    }

    func testSharedWebKitBranchSaysWhichAppIsUnknown() throws {
        let webKit = [Fixture.webKitA, Fixture.webKitB].map { p -> AudioProcess in
            var p = p
            p.isRunningOutput = true
            p.outputDevices = [Fixture.speakers]
            return p
        }
        let app = try stage(XCTUnwrap(outputPath(speakers(), webKit).branches.first), .app)
        XCTAssertEqual(app.detail, "Plays for several apps")
        XCTAssertTrue(app.explanation.contains("can't be told"))
    }

    func testAppProcessingIsAlwaysUnknown() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")], sources: [100: [file("a.flac", rate: 44_100)]])
        let processing = try stage(path.branches[0], .appProcessing)
        XCTAssertEqual(processing.effect, .unknown)
        XCTAssertEqual(processing.provenance, .unknown)
    }

    // MARK: Source and resampling

    func testSourceSaysInspectionIsOffRatherThanUnknown() throws {
        let branch = outputPath(speakers(), [player(1, pid: 100, name: "Music")], sources: nil).branches[0]
        let source = try stage(branch, .source)
        XCTAssertEqual(source.detail, "Not inspected")
        XCTAssertEqual(source.provenance, .unknown)
        XCTAssertTrue(source.explanation.contains("Settings"))
        let resample = try stage(branch, .resample)
        XCTAssertEqual(resample.effect, .unknown)
        XCTAssertEqual(resample.provenance, .unknown)
    }

    func testInspectedWithNoFileOpenIsUnknown() throws {
        let branch = outputPath(speakers(), [player(1, pid: 100, name: "Safari")], sources: [:]).branches[0]
        let source = try stage(branch, .source)
        XCTAssertEqual(source.detail, "Unknown")
        XCTAssertTrue(source.explanation.contains("no audio file open"))
        XCTAssertEqual(try stage(branch, .resample).effect, .unknown)
    }

    func testMatchingRatesBypassTheResampler() throws {
        let branch = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                                sources: [100: [file("song.flac", rate: 44_100)]]).branches[0]
        let source = try stage(branch, .source)
        XCTAssertEqual(source.provenance, .file)
        XCTAssertEqual(source.detail, "FLAC · 24-bit · 44.1 kHz · 2 ch")
        XCTAssertTrue(source.explanation.contains("song.flac"))
        XCTAssertTrue(source.explanation.contains("likely, not certainly"), "an open file may not be the one playing")
        let resample = try stage(branch, .resample)
        XCTAssertEqual(resample.effect, .bypassed)
        XCTAssertEqual(resample.provenance, .inferred)
        XCTAssertEqual(resample.detail, "44.1 kHz in and out")
    }

    func testDifferentRatesResample() throws {
        let branch = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                                sources: [100: [file("hires.flac", rate: 96_000)]]).branches[0]
        let resample = try stage(branch, .resample)
        XCTAssertEqual(resample.effect, .changesSamples)
        XCTAssertEqual(resample.provenance, .inferred)
        XCTAssertEqual(resample.detail, "96 kHz → 44.1 kHz")
    }

    func testSeveralOpenFilesAtDifferentRatesLeaveResamplingUnknown() throws {
        let branch = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                                sources: [100: [file("a.flac", rate: 44_100), file("b.flac", rate: 96_000)]]).branches[0]
        let source = try stage(branch, .source)
        XCTAssertEqual(source.title, "Source files")
        XCTAssertEqual(source.detail, "2 files open")
        XCTAssertEqual(source.effect, .unknown)
        XCTAssertEqual(try stage(branch, .resample).effect, .unknown,
                       "which file plays isn't known, so neither is whether it's resampled")
    }

    func testSeveralFilesInOneFormatStillGiveARate() throws {
        let branch = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                                sources: [100: [file("a.flac", rate: 44_100), file("b.flac", rate: 44_100)]]).branches[0]
        XCTAssertEqual(try stage(branch, .source).provenance, .file)
        XCTAssertEqual(try stage(branch, .resample).effect, .bypassed)
    }

    func testFilesFromAnyProcessOfTheAppCountOnce() throws {
        let main = player(1, pid: 100, name: "Music")
        var helper = player(2, pid: 101, name: "Music", playing: false)
        helper.executablePath = "/Applications/Music.app/Contents/XPCServices/Helper.xpc/Contents/MacOS/Helper"
        helper.appBundlePath = "/Applications/Music.app"
        let song = file("song.flac", rate: 96_000)
        let branch = outputPath(speakers(), [main, helper], sources: [100: [song], 101: [song]]).branches[0]
        XCTAssertEqual(try stage(branch, .source).title, "Source file")
        XCTAssertEqual(try stage(branch, .resample).effect, .changesSamples)
    }

    func testLossySourceSummaryShowsBitRate() {
        let aac = SourceFormat(path: "/x/a.m4a", codec: "AAC", isLossy: true, sampleRate: 44_100, bitDepth: nil,
                               channels: 2, bitRate: 256_000)
        XCTAssertEqual(aac.summary, "AAC · 256 kbps · 44.1 kHz · 2 ch")
        let float = SourceFormat(path: "/x/a.caf", codec: "PCM", isLossy: false, sampleRate: 48_000, bitDepth: 32,
                                 isFloat: true, channels: 1)
        XCTAssertEqual(float.summary, "PCM · 32-bit float · 48 kHz · 1 ch")
    }

    // MARK: Patchbay rules

    func testActiveRuleAddsATapStage() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                              rules: ["com.example.music": AppRule(volume: 0.6)])
        let patchbay = try stage(path.branches[0], .patchbay)
        XCTAssertEqual(patchbay.provenance, .tap)
        XCTAssertEqual(patchbay.effect, .changesSamples)
        XCTAssertEqual(patchbay.detail, "Level 60%")
        XCTAssertEqual(path.branches[0].stages.last?.kind, .patchbay, "Patchbay acts on the app's output, last in the branch")
    }

    func testNeutralRuleAddsNoStage() {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                              rules: ["com.example.music": .neutral])
        XCTAssertFalse(path.branches[0].stages.contains { $0.kind == .patchbay })
    }

    func testRuleForAnotherAppAddsNoStage() {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                              rules: ["com.example.other": AppRule(muted: true)])
        XCTAssertFalse(path.branches[0].stages.contains { $0.kind == .patchbay })
    }

    func testMutedRuleAndMeasuredLevel() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                              rules: ["com.example.music": AppRule(volume: 0.8, muted: true)],
                              levels: ["com.example.music": 0.25])
        let patchbay = try stage(path.branches[0], .patchbay)
        XCTAssertEqual(patchbay.detail, "Muted · peak −12 dB")
        XCTAssertTrue(patchbay.explanation.contains("silences"))
    }

    func testRuleMovingTheAppNamesTheOtherDevice() throws {
        let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                              rules: ["com.example.music": AppRule(outputDeviceUID: airPods.uid)], extra: [airPods])
        let patchbay = try stage(path.branches[0], .patchbay)
        XCTAssertEqual(patchbay.detail, "Moved to AirPods Pro")
        XCTAssertEqual(patchbay.effect, .changesSamples, "it's silenced on this device")
    }

    func testRuleCantApplyWithoutPermission() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                              rules: ["com.example.music": AppRule(volume: 0.5)], permission: .denied)
        let patchbay = try stage(path.branches[0], .patchbay)
        XCTAssertEqual(patchbay.detail, "Not applied")
        XCTAssertEqual(patchbay.effect, .bypassed)
    }

    // MARK: Apps Patchbay plays on another device

    private let airPods: AudioDevice = {
        var d = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1, rate: 48_000)
        d.outputVolume = 0.5
        return d
    }()
    private let musicToAirPods = ["com.example.music": AppRule(outputDeviceUID: Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1).uid)]

    /// The path on the AirPods' page while the speakers are the default.
    private func airPodsPath(_ processes: [AudioProcess], rules: [String: AppRule], sources: [Int32: [SourceFormat]]? = nil,
                             permission: CapturePermission = .granted) -> SignalPath {
        let s = snapshot(speakers(), processes, extra: [airPods])
        return SignalPath.output(device: airPods, snapshot: s, sources: sources, rules: rules,
                                 taps: taps(s, rules, permission: permission), permission: permission)
    }

    func testMovedAppEndsAtPatchbayOnItsOwnDevice() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music"), player(2, pid: 200, name: "Zoom")],
                              rules: musicToAirPods, extra: [airPods])
        XCTAssertEqual(path.branches.map(\.appName), ["Music", "Zoom"])
        XCTAssertEqual(path.branches.map(\.joinsTrunk), [false, true], "Music is heard on the AirPods, not here")
        XCTAssertEqual(path.branches[0].stages.last?.detail, "Moved to AirPods Pro")
        let mixer = try trunk(path, .mixer)
        XCTAssertEqual(mixer.detail, "1 app")
        XCTAssertTrue(mixer.explanation.contains("Zoom"))
    }

    func testMixerWhenEveryAppIsMovedAway() throws {
        var device = speakers()
        device.isRunningSomewhere = true
        let mixer = try trunk(outputPath(device, [player(1, pid: 100, name: "Music")], rules: musicToAirPods, extra: [airPods]), .mixer)
        XCTAssertEqual(mixer.detail, "Nothing playing")
        XCTAssertTrue(mixer.explanation.contains("another"), mixer.explanation)
    }

    func testMovedAppShowsOnTheDeviceItIsHeardOn() throws {
        let path = airPodsPath([player(1, pid: 100, name: "Music")], rules: musicToAirPods,
                               sources: [100: [file("song.flac", rate: 44_100)]])
        XCTAssertEqual(path.branches.map(\.appName), ["Music"])
        let branch = path.branches[0]
        XCTAssertTrue(branch.joinsTrunk)
        XCTAssertTrue(try stage(branch, .app).explanation.contains("MacBook Pro Speakers"), "the HAL lists it there")
        XCTAssertEqual(try stage(branch, .app).detail, "pid 100")
        XCTAssertEqual(try stage(branch, .resample).effect, .bypassed, "44.1 kHz file, and the speakers it plays to run at 44.1")
        XCTAssertTrue(try stage(branch, .resample).explanation.contains("MacBook Pro Speakers"))
        let patchbay = try stage(branch, .patchbay)
        XCTAssertEqual(patchbay.detail, "Moved from MacBook Pro Speakers")
        XCTAssertEqual(patchbay.effect, .changesSamples)
        XCTAssertEqual(try trunk(path, .mixer).detail, "1 app")
    }

    func testMovedAppsLevelShowsWhereItIsHeard() throws {
        var rules = musicToAirPods
        rules["com.example.music"]?.volume = 0.36
        let path = airPodsPath([player(1, pid: 100, name: "Music")], rules: rules)
        XCTAssertEqual(try stage(path.branches[0], .patchbay).detail, "Moved from MacBook Pro Speakers at 36%")
    }

    func testMovedAppJoinsTheMixerWithTheAppsAlreadyThere() throws {
        let path = airPodsPath([player(1, pid: 100, name: "Music"), player(2, pid: 200, name: "Zoom", to: [Fixture.airPods])],
                               rules: musicToAirPods)
        XCTAssertEqual(Set(path.branches.map(\.appName)), ["Music", "Zoom"])
        XCTAssertEqual(try trunk(path, .mixer).detail, "2 apps")
    }

    func testAnAppPlayingToBothDevicesHasOneBranchOnEach() throws {
        let music = player(1, pid: 100, name: "Music", to: [Fixture.speakers, Fixture.airPods])
        let here = airPodsPath([music], rules: musicToAirPods)
        XCTAssertEqual(here.branches.count, 1)
        XCTAssertTrue(here.branches[0].joinsTrunk)
        let there = outputPath(speakers(), [music], rules: musicToAirPods, extra: [airPods])
        XCTAssertEqual(there.branches.map(\.joinsTrunk), [false])
    }

    func testIdleMovedAppIsOnNoPath() {
        XCTAssertTrue(airPodsPath([player(1, pid: 100, name: "Music", playing: false)], rules: musicToAirPods).branches.isEmpty)
    }

    func testAMovedAppThatIsMutedIsHeardNowhere() throws {
        var rules = musicToAirPods
        rules["com.example.music"]?.muted = true
        XCTAssertTrue(airPodsPath([player(1, pid: 100, name: "Music")], rules: rules).branches.isEmpty)
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")], rules: rules, extra: [airPods])
        XCTAssertEqual(try stage(path.branches[0], .patchbay).detail, "Muted")
        XCTAssertFalse(path.branches[0].joinsTrunk)
    }

    func testAMutedAppOnItsOwnDeviceStaysInTheMixer() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")], rules: ["com.example.music": AppRule(muted: true)])
        XCTAssertTrue(path.branches[0].joinsTrunk)
        XCTAssertEqual(try trunk(path, .mixer).detail, "1 app")
    }

    func testRuleForAnAbsentDeviceLeavesTheAppWhereItIs() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")], rules: musicToAirPods)
        XCTAssertEqual(try stage(path.branches[0], .patchbay).detail, "Unchanged", "it plays on its own device until the AirPods are back")
        XCTAssertTrue(path.branches[0].joinsTrunk)
    }

    func testATapThatOnlyListensMovesNothing() throws {
        let processes = [player(1, pid: 100, name: "Music")]
        for permission in [CapturePermission.notDetermined, .denied] {
            let path = outputPath(speakers(), processes, rules: musicToAirPods, permission: permission, extra: [airPods])
            XCTAssertTrue(path.branches[0].joinsTrunk)
            XCTAssertEqual(try stage(path.branches[0], .patchbay).detail, "Not applied")
            XCTAssertTrue(airPodsPath(processes, rules: musicToAirPods, permission: permission).branches.isEmpty)
        }
    }

    func testARuleWithNoTapIsNotApplied() throws {
        var held = airPods
        held.hogPID = 999
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")], rules: musicToAirPods, extra: [held])
        XCTAssertEqual(try stage(path.branches[0], .patchbay).detail, "Not applied", "another app holds the AirPods")
        XCTAssertTrue(path.branches[0].joinsTrunk)
    }

    /// Muting works while the permission is off, so the path says so.
    func testAMuteAppliesWithoutPermission() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music")],
                              rules: ["com.example.music": AppRule(muted: true)], permission: .denied)
        XCTAssertEqual(try stage(path.branches[0], .patchbay).detail, "Muted")
    }

    func testDecibels() {
        XCTAssertEqual(SignalPath.decibels(1), "0 dB")
        XCTAssertEqual(SignalPath.decibels(0.5), "−6 dB")
        XCTAssertEqual(SignalPath.decibels(0), "silent")
    }

    // MARK: Mixer

    func testMixerWithOneAppIsBypassed() throws {
        let mixer = try trunk(outputPath(speakers(), [player(1, pid: 100, name: "Music")]), .mixer)
        XCTAssertEqual(mixer.effect, .bypassed)
        XCTAssertEqual(mixer.provenance, .hal)
        XCTAssertTrue(mixer.explanation.contains("Music"))
    }

    func testMixerWithTwoAppsChangesSamples() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music"), player(2, pid: 200, name: "Zoom")])
        XCTAssertEqual(path.branches.count, 2)
        let mixer = try trunk(path, .mixer)
        XCTAssertEqual(mixer.effect, .changesSamples)
        XCTAssertEqual(mixer.detail, "2 apps")
    }

    func testMixerIsBypassedWhileTheDeviceIsHeld() throws {
        let rox = Fixture.rox
        let s = Fixture.mac(processes: [rox, Fixture.coreSpeech])
        let device = try XCTUnwrap(s.device(Fixture.speakers))
        let mixer = try trunk(SignalPath.output(device: device, snapshot: s, sources: nil, rules: [:], taps: [:]), .mixer)
        XCTAssertEqual(mixer.effect, .bypassed)
        XCTAssertEqual(mixer.detail, "Exclusive · rox")
        XCTAssertTrue(mixer.explanation.contains("exclusive use"))
    }

    func testMixerWithNothingPlaying() throws {
        let mixer = try trunk(outputPath(speakers(), []), .mixer)
        XCTAssertEqual(mixer.effect, .bypassed)
        XCTAssertEqual(mixer.detail, "Nothing playing")
    }

    /// Patchbay plays the apps it taps, so it isn't an app of its own on the path, but the HAL
    /// does mix its stream with the others.
    func testOwnProcessIsNotABranchButCountsInTheMixer() throws {
        let own = Fixture.process(9, pid: Fixture.ownPID, bundleID: "local.patchbay.prototype",
                                  path: "/Applications/Patchbay.app/Contents/MacOS/Patchbay", appName: "Patchbay",
                                  output: [Fixture.speakers], playing: true)
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music"), own])
        XCTAssertEqual(path.branches.map(\.appName), ["Music"])
        let mixer = try trunk(path, .mixer)
        XCTAssertEqual(mixer.effect, .changesSamples)
        XCTAssertTrue(mixer.explanation.contains("Patchbay"))
    }

    // MARK: Device format

    func testFloatDeviceFormatPassesThroughButIsInferred() throws {
        let format = try trunk(outputPath(speakers(), []), .deviceFormat)
        XCTAssertEqual(format.effect, .passesThrough)
        XCTAssertEqual(format.provenance, .inferred, "the snapshot has only the physical format; the mix format is inferred")
        XCTAssertEqual(format.detail, "Float32 · 2 ch · 44.1 kHz")
    }

    func testIntegerDeviceFormatRoundsTheMix() throws {
        let int24 = StreamFormat(channels: 2, bitsPerChannel: 24, isFloat: false, isNonMixable: false, sampleRate: 96_000)
        let format = try trunk(outputPath(speakers(format: int24), []), .deviceFormat)
        XCTAssertEqual(format.effect, .changesSamples)
        XCTAssertTrue(format.explanation.contains("24-bit integers"))
    }

    func testNonMixableFormatIsWrittenAsIs() throws {
        let int24 = StreamFormat(channels: 2, bitsPerChannel: 24, isFloat: false, isNonMixable: true, sampleRate: 96_000)
        let format = try trunk(outputPath(speakers(hog: 10013, format: int24), []), .deviceFormat)
        XCTAssertEqual(format.effect, .passesThrough)
        XCTAssertEqual(format.provenance, .hal)
    }

    func testMissingFormatIsUnknown() throws {
        var device = speakers()
        device.outputFormat = nil
        XCTAssertEqual(try trunk(outputPath(device, []), .deviceFormat).effect, .unknown)
    }

    func testVirtualDeviceSaysItGoesToSoftware() throws {
        let blackHole = Fixture.device(DeviceID(120), "BlackHole 2ch", .virtual, out: 2, in: 2)
        let path = outputPath(blackHole, [])
        XCTAssertTrue(try trunk(path, .deviceFormat).explanation.contains("virtual device"),
                      "the format stage says the device is virtual, not physical")
        XCTAssertEqual(try trunk(path, .transducer).title, "Software")
        XCTAssertEqual(try trunk(path, .endpoint).title, "Receiving app")
    }

    // MARK: Volume

    func testVolumeBelowFullChangesSamplesWithInferredPlace() throws {
        let volume = try trunk(outputPath(speakers(volume: 0.4), []), .volume)
        XCTAssertEqual(volume.effect, .changesSamples)
        XCTAssertEqual(volume.detail, "40%")
        XCTAssertEqual(volume.provenance, .inferred, "the level is reported, where it's applied isn't")
        XCTAssertTrue(volume.explanation.contains("inferred"))
    }

    func testFullVolumeIsBypassed() throws {
        let volume = try trunk(outputPath(speakers(volume: 1), []), .volume)
        XCTAssertEqual(volume.effect, .bypassed)
        XCTAssertEqual(volume.provenance, .hal)
    }

    func testMutedDevice() throws {
        let volume = try trunk(outputPath(speakers(volume: 1, muted: true), []), .volume)
        XCTAssertEqual(volume.detail, "Muted")
        XCTAssertEqual(volume.effect, .changesSamples)
        XCTAssertEqual(volume.provenance, .hal)
    }

    func testNoVolumeControlIsNotFullVolume() throws {
        let volume = try trunk(outputPath(speakers(volume: nil, muted: nil), []), .volume)
        XCTAssertEqual(volume.effect, .unknown)
        XCTAssertEqual(volume.detail, "Not reported")
    }

    // MARK: Transducer and endpoint

    func testTransducerByTransport() throws {
        func transducer(_ name: String, _ transport: Transport) throws -> SignalStage {
            let device = Fixture.device(DeviceID(130), name, transport, out: 2, in: 0)
            return try trunk(outputPath(device, []), .transducer)
        }
        let builtIn = try transducer("MacBook Pro Speakers", .builtIn)
        XCTAssertEqual(builtIn.detail, "Apple's speaker DSP")
        XCTAssertEqual(builtIn.effect, .changesSamples)
        XCTAssertEqual(builtIn.provenance, .inferred)

        XCTAssertEqual(try transducer("External Headphones", .builtIn).title, "Headphone jack")
        XCTAssertEqual(try transducer("AirPods Pro", .bluetooth).title, "Bluetooth codec")
        XCTAssertEqual(try transducer("AirPods Pro", .bluetooth).effect, .changesSamples)
        XCTAssertEqual(try transducer("AirPods Pro", .bluetoothLE).title, "Bluetooth codec")
        XCTAssertEqual(try transducer("Scarlett 2i2", .usb).title, "DAC")
        XCTAssertEqual(try transducer("Scarlett 2i2", .usb).effect, .unknown)
        XCTAssertEqual(try transducer("Apollo", .thunderbolt).title, "DAC")
        XCTAssertEqual(try transducer("Living Room", .airPlay).title, "Network stream")
        XCTAssertEqual(try transducer("LG TV", .hdmi).detail, "Over HDMI")
        XCTAssertEqual(try transducer("Studio Display", .displayPort).detail, "Over DisplayPort")
        XCTAssertEqual(try transducer("Mystery", .unknown).title, "Hardware")
    }

    func testEndpointIsInferred() throws {
        let endpoint = try trunk(outputPath(speakers(), []), .endpoint)
        XCTAssertEqual(endpoint.title, "Speakers")
        XCTAssertEqual(endpoint.provenance, .inferred)
        XCTAssertEqual(endpoint.effect, .passesThrough)
    }

    // MARK: Input

    private func mic(_ transport: Transport = .builtIn, gain: Float? = 0.75) -> AudioDevice {
        var d = Fixture.device(Fixture.mic, "MacBook Pro Microphone", transport, out: 0, in: 1)
        d.inputVolume = gain
        d.inputFormat = StreamFormat(channels: 1, bitsPerChannel: 32, isFloat: true, isNonMixable: false, sampleRate: 48_000)
        return d
    }

    private func inputPath(_ device: AudioDevice, _ processes: [AudioProcess]) -> SignalPath {
        let s = RoutingSnapshot(devices: [device, speakers()], processes: processes, defaultOutput: Fixture.speakers,
                                defaultInput: device.id, defaultSystemOutput: Fixture.speakers, ownPID: Fixture.ownPID)
        return SignalPath.input(device: device, snapshot: s)
    }

    func testBuiltInMicTrunkComesFirst() throws {
        let path = inputPath(mic(), [])
        XCTAssertEqual(path.direction, .input)
        XCTAssertEqual(path.trunk.map(\.kind), [.mic, .micProcessing, .inputGain, .deviceFormat])
        let array = try trunk(path, .micProcessing)
        XCTAssertEqual(array.title, "Mic array processing")
        XCTAssertEqual(array.provenance, .inferred)
        XCTAssertEqual(array.effect, .changesSamples)
        let gain = try trunk(path, .inputGain)
        XCTAssertEqual(gain.provenance, .hal)
        XCTAssertEqual(gain.detail, "75%")
    }

    func testUSBMicHasNoArrayProcessing() {
        let path = inputPath(mic(.usb), [])
        XCTAssertEqual(path.trunk.map(\.kind), [.mic, .inputGain, .deviceFormat])
    }

    func testBluetoothMicUsesACallCodec() throws {
        let codec = try trunk(inputPath(mic(.bluetooth), []), .micProcessing)
        XCTAssertEqual(codec.title, "Headset codec")
        XCTAssertEqual(codec.effect, .changesSamples)
    }

    func testMissingInputGainIsUnknown() throws {
        let gain = try trunk(inputPath(mic(gain: nil), []), .inputGain)
        XCTAssertEqual(gain.effect, .unknown)
    }

    func testRecordingAppGetsMicModeThenApp() throws {
        let recorder = player(1, pid: 100, name: "Voice Memos", to: [], playing: false, recording: true, from: [Fixture.mic])
        let path = inputPath(mic(), [recorder])
        let branch = try XCTUnwrap(path.branches.first)
        XCTAssertEqual(branch.stages.map(\.kind), [.micMode, .app], "the app comes last: the audio flows down to it")
        let mode = try stage(branch, .micMode)
        XCTAssertEqual(mode.provenance, .unknown)
        XCTAssertTrue(mode.explanation.contains("its own"))
    }

    func testCallInfersVoiceProcessing() throws {
        let call = player(1, pid: 100, name: "FaceTime", to: [Fixture.speakers], playing: true, recording: true,
                          from: [Fixture.mic])
        let branch = try XCTUnwrap(inputPath(mic(), [call]).branches.first)
        XCTAssertEqual(branch.stages.map(\.kind), [.voiceProcessing, .micMode, .app])
        let voice = try stage(branch, .voiceProcessing)
        XCTAssertEqual(voice.provenance, .inferred)
        XCTAssertEqual(voice.effect, .changesSamples)
    }

    func testUnlistedRecordersAreListedSeparately() {
        let recorder = player(1, pid: 100, name: "Voice Memos", to: [], playing: false, recording: true, from: [Fixture.mic])
        let path = inputPath(mic(), [recorder, Fixture.coreSpeech])
        XCTAssertEqual(path.branches.map(\.appName), ["Voice Memos"])
        XCTAssertEqual(path.unlistedRecorders.map(\.name), ["CoreSpeech"])
    }

    func testAppsRecordingFromAnotherDeviceAreNotOnThisPath() {
        let other = player(1, pid: 100, name: "Zoom", to: [], playing: false, recording: true, from: [Fixture.airPods])
        XCTAssertTrue(inputPath(mic(), [other]).branches.isEmpty)
    }

    // MARK: Whole paths

    func testStageIDsAreUniqueAndLookupWorks() throws {
        let path = outputPath(speakers(), [player(1, pid: 100, name: "Music"), player(2, pid: 200, name: "Zoom")],
                              sources: [:], rules: ["com.example.zoom": AppRule(volume: 0.3)])
        let ids = path.allStages.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
        let resample = try XCTUnwrap(path.branches.last?.stages.first { $0.kind == .resample })
        XCTAssertEqual(path.stage(id: resample.id), resample)
        XCTAssertNil(path.stage(id: "nope"))
    }

    /// The copy rules from the style guide: sentences that end with a full stop, and none of
    /// the words the app avoids.
    func testExplanationsFollowTheCopyRules() {
        let airPods = Fixture.device(Fixture.airPods, "AirPods Pro", .bluetooth, out: 2, in: 1)
        let paths = [
            outputPath(speakers(volume: 0.3), [player(1, pid: 100, name: "Music"), player(2, pid: 200, name: "Zoom")],
                       sources: [100: [file("a.flac", rate: 96_000)]],
                       rules: ["com.example.zoom": AppRule(outputDeviceUID: airPods.uid)], extra: [airPods]),
            outputPath(speakers(hog: 10013, volume: nil), [], sources: nil),
            outputPath(airPods, [player(1, pid: 100, name: "Music", to: [Fixture.airPods])]),
            inputPath(mic(), [player(1, pid: 100, name: "FaceTime", playing: true, recording: true, from: [Fixture.mic]),
                              Fixture.coreSpeech]),
        ]
        for stage in paths.flatMap(\.allStages) {
            XCTAssertFalse(stage.title.isEmpty)
            XCTAssertFalse(stage.detail.isEmpty, stage.id)
            XCTAssertTrue(stage.explanation.hasSuffix("."), "\(stage.id): \(stage.explanation)")
            for banned in ["successfully", "!", "please", "Please"] {
                XCTAssertFalse(stage.explanation.contains(banned), "\(stage.id): \(stage.explanation)")
            }
        }
        for p in Provenance.allCases { XCTAssertTrue(p.meaning.hasSuffix("."), p.rawValue) }
    }
}
