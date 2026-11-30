import Foundation
import Observation
import RoutingKit

/// Saves events to disk and restores them at launch.
///
/// Every batch of events is appended to `history.jsonl` in the support directory. At launch the
/// file is pruned to the retention period and what's left goes back into the store, after this
/// run's events. Retention 0 keeps nothing: the file is deleted and nothing is written.
@MainActor
final class HistoryStore {
    private let settings: AppSettings
    private let file: HistoryFile

    init(store: RoutingStore, settings: AppSettings) {
        self.settings = settings
        file = HistoryFile(url: AppSettings.supportDirectory.appendingPathComponent("history.jsonl"))
        guard !AppSettings.isTestRun else { return }
        // Queued before any append, so the launch prune never races this run's events.
        file.load(keepingDays: settings.historyRetentionDays, now: Date()) { [weak store] past in
            Task { @MainActor in store?.restoreHistory(past) }
        }
        store.eventHandlers.append { [weak self] events in self?.append(events) }
        watchRetention()
    }

    /// This run's start marker, held back until the run records something else, so launches where
    /// nothing happened don't fill saved history with bare "started watching" rows.
    private var pendingStart: [RoutingEvent] = []

    private func append(_ events: [RoutingEvent]) {
        guard settings.historyRetentionDays > 0 else { return }
        let starts = events.filter { $0.kind == .watcher }
        let rest = events.filter { $0.kind != .watcher }
        pendingStart += starts
        guard !rest.isEmpty else { return }
        file.append(HistoryLog.encode(pendingStart + rest))
        pendingStart = []
    }

    /// Dropping retention to 0 deletes the file at once rather than at the next launch, since
    /// that's what someone turning history off expects. A shorter period prunes at once too.
    private func watchRetention() {
        withObservationTracking {
            _ = settings.historyRetentionDays
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.file.prune(keepingDays: self.settings.historyRetentionDays, now: Date())
                self.watchRetention()
            }
        }
    }
}

/// The history file, touched only on its own serial queue so disk work stays off the main thread
/// and appends land in order.
final class HistoryFile: Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "Patchbay.history", qos: .utility)

    init(url: URL) { self.url = url }

    /// Prune to the retention period and hand back what's left, oldest first.
    func load(keepingDays days: Int, now: Date, then done: @escaping @Sendable ([RoutingEvent]) -> Void) {
        queue.async { [url] in
            done(Self.prune(url, keepingDays: days, now: now))
        }
    }

    func prune(keepingDays days: Int, now: Date) {
        queue.async { [url] in _ = Self.prune(url, keepingDays: days, now: now) }
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [url] in
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private static func prune(_ url: URL, keepingDays days: Int, now: Date) -> [RoutingEvent] {
        guard days > 0 else {
            try? FileManager.default.removeItem(at: url)
            return []
        }
        guard let data = try? Data(contentsOf: url) else { return [] }
        let loaded = HistoryLog.load(data, keepingDays: days, now: now)
        if loaded.dropped > 0 { try? loaded.kept.write(to: url, options: .atomic) }
        return loaded.events
    }
}
