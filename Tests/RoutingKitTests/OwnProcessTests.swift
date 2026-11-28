import XCTest
@testable import RoutingKit

/// Patchbay plays and records through its own private tap aggregates. Those are plumbing: they
/// shouldn't read as app activity in history or as an unlisted recorder in findings.
final class OwnProcessTests: XCTestCase {
    private let patchbay = Fixture.process(40, pid: Fixture.ownPID, bundleID: "local.patchbay.prototype",
                                           path: "/Applications/Patchbay.app/Contents/MacOS/Patchbay",
                                           appName: "Patchbay")

    func testOwnPlayingAndRecordingAreNotEvents() {
        let old = Fixture.mac(processes: [Fixture.rox, patchbay])
        var busy = patchbay
        busy.isRunningOutput = true
        busy.isRunningInput = true
        var new = Fixture.mac(processes: [Fixture.rox, busy])
        new.takenAt = old.takenAt.addingTimeInterval(1)
        XCTAssertTrue(EventDeriver.diff(from: old, to: new, ownChanges: []).isEmpty)
    }

    func testOwnRecordingIsNotAnUnlistedRecorder() {
        var recording = patchbay
        recording.isRunningInput = true
        let s = Fixture.mac(processes: [recording])
        let findings = Findings.derive(from: s, groups: AppGrouping.groups(in: s))
        XCTAssertFalse(findings.contains { $0.id.hasPrefix("unlisted-input") })
    }
}
