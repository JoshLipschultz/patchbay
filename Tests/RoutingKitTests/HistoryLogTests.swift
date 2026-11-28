import XCTest
@testable import RoutingKit

final class HistoryLogTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func event(daysAgo: Double, _ summary: String) -> RoutingEvent {
        RoutingEvent(time: now.addingTimeInterval(-daysAgo * 86_400), kind: .defaults, summary: summary,
                     cause: nil, confidence: .unknown, reason: "")
    }

    func testRoundTripKeepsIDsAndSubsecondTimes() {
        var e = event(daysAgo: 0, "Default output: A → B")
        e.time = e.time.addingTimeInterval(0.123)
        let started = RoutingEvent.started(at: now, appName: "Patchbay")
        XCTAssertEqual(HistoryLog.decode(HistoryLog.encode([e, started])), [e, started])
    }

    func testOneEventPerLine() {
        let data = HistoryLog.encode([event(daysAgo: 0, "a"), event(daysAgo: 0, "b\nwith a newline")])
        XCTAssertEqual(data.split(separator: UInt8(ascii: "\n")).count, 2)
        XCTAssertEqual(data.last, UInt8(ascii: "\n"))
    }

    func testUnreadableAndPartialLinesAreSkipped() {
        var data = HistoryLog.encode([event(daysAgo: 0, "kept")])
        data.append(Data("not json\n".utf8))
        let partial = HistoryLog.encode([event(daysAgo: 0, "cut short")])
        data.append(partial.prefix(partial.count / 2))
        XCTAssertEqual(HistoryLog.decode(data).map(\.summary), ["kept"])
    }

    func testLoadKeepsOnlyTheRetentionPeriod() {
        let data = HistoryLog.encode([event(daysAgo: 10, "old"), event(daysAgo: 6.9, "recent"), event(daysAgo: 0, "today")])
        let loaded = HistoryLog.load(data + Data("garbage\n".utf8), keepingDays: 7, now: now)
        XCTAssertEqual(loaded.events.map(\.summary), ["recent", "today"])
        XCTAssertEqual(loaded.dropped, 2)
        XCTAssertEqual(HistoryLog.decode(loaded.kept).map(\.summary), ["recent", "today"])
    }

    func testKeptLinesAreCopiedAsWritten() {
        // A newer build might add a field; pruning shouldn't strip it.
        let line = String(decoding: HistoryLog.encode([event(daysAgo: 1, "x")]), as: UTF8.self)
            .replacingOccurrences(of: "{", with: #"{"future":true,"#)
        let loaded = HistoryLog.load(Data(line.utf8), keepingDays: 7, now: now)
        XCTAssertEqual(loaded.events.count, 1)
        XCTAssertEqual(String(decoding: loaded.kept, as: UTF8.self), line)
    }

    func testZeroDaysKeepsNothing() {
        let loaded = HistoryLog.load(HistoryLog.encode([event(daysAgo: 0, "today")]), keepingDays: 0, now: now)
        XCTAssertTrue(loaded.events.isEmpty)
        XCTAssertTrue(loaded.kept.isEmpty)
        XCTAssertEqual(loaded.dropped, 1)
    }

    func testEmptyFile() {
        let loaded = HistoryLog.load(Data(), keepingDays: 7, now: now)
        XCTAssertTrue(loaded.events.isEmpty)
        XCTAssertEqual(loaded.dropped, 0)
    }
}
