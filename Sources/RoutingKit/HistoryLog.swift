import Foundation

/// Saved history as JSON lines: one event per line, appended as events happen.
///
/// Lines rather than one JSON array so that appending never rewrites the file, and a line cut
/// short by a crash costs only that event. Dates use the default encoding, a Double, because ISO
/// 8601 drops the fractions of a second that order events within a batch.
public enum HistoryLog {
    public static func encode(_ events: [RoutingEvent]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        for event in events {
            guard let line = try? encoder.encode(event) else { continue }
            data.append(line)
            data.append(newline)
        }
        return data
    }

    /// Every readable event, in file order. Lines that don't decode are skipped.
    public static func decode(_ data: Data) -> [RoutingEvent] {
        let decoder = JSONDecoder()
        return lines(of: data).compactMap { try? decoder.decode(RoutingEvent.self, from: $0) }
    }

    /// The earliest time kept when keeping `days` of history.
    public static func cutoff(keepingDays days: Int, now: Date) -> Date {
        now.addingTimeInterval(-Double(max(0, days)) * 86_400)
    }

    public struct Loaded: Sendable {
        /// The events within the retention period, in file order.
        public var events: [RoutingEvent]
        /// The file's contents with older and unreadable lines removed. Kept lines are copied
        /// byte for byte, so fields a newer build wrote survive.
        public var kept: Data
        /// How many lines were left out.
        public var dropped: Int
    }

    /// The events to restore at launch, and what the file should hold afterwards.
    public static func load(_ data: Data, keepingDays days: Int, now: Date) -> Loaded {
        guard days > 0 else { return Loaded(events: [], kept: Data(), dropped: lines(of: data).count) }
        let cutoff = cutoff(keepingDays: days, now: now)
        let decoder = JSONDecoder()
        var events: [RoutingEvent] = []
        var kept = Data()
        var dropped = 0
        for line in lines(of: data) {
            guard let event = try? decoder.decode(RoutingEvent.self, from: line), event.time >= cutoff else {
                dropped += 1
                continue
            }
            events.append(event)
            kept.append(line)
            kept.append(newline)
        }
        return Loaded(events: events, kept: kept, dropped: dropped)
    }

    private static let newline = UInt8(ascii: "\n")

    /// Non-empty lines.
    private static func lines(of data: Data) -> [Data] {
        data.split(separator: newline, omittingEmptySubsequences: true).map { Data($0) }
    }
}
