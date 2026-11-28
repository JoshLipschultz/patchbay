import Foundation
import Observation
import RoutingKitHAL

/// State for the property inspector: the HAL object tree, the selected object's properties, and
/// watching them change. Every HAL read happens off the main thread.
@MainActor
@Observable
final class InspectorModel {
    struct Change: Identifiable, Hashable {
        let id = UUID()
        let time: Date
        let rowID: String
        let property: String
        let place: String
        let old: String
        let new: String
        /// For lists, the items that came and went; a one-line value can't show the difference
        /// when the list is long.
        let added: [String]
        let removed: [String]

        /// "84 · Music → 85 · Music", or "+ 123 · patchbay-dump".
        var summary: String {
            guard added.isEmpty, removed.isEmpty else {
                return (added.map { "+ " + $0 } + removed.map { "− " + $0 }).joined(separator: "\n")
            }
            return "\(old) → \(new)"
        }
    }

    private(set) var root: HALNode?
    private(set) var rows: [HALPropertyRow] = []
    private(set) var loadingRows = false
    /// Rows that changed while watching, by row ID.
    private(set) var changed: Set<String> = []
    /// Newest first.
    private(set) var changes: [Change] = []

    var selectedNodeID: String? {
        didSet {
            guard oldValue != selectedNodeID else { return }
            selectedRowID = nil
            changed = []
            changes = []
            reloadRows()
            updateWatcher()
        }
    }
    var selectedRowID: HALPropertyRow.ID?
    var includeMissing = false { didSet { if oldValue != includeMissing { reloadRows() } } }
    var watching = false {
        didSet {
            guard oldValue != watching else { return }
            if !watching { changed = [] }
            updateWatcher()
        }
    }
    var filter = ""

    @ObservationIgnored private var watcher: HALPropertyWatcher?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var reloadPending = false

    /// Bursts of changes (a rate change touches a dozen properties) fold into one read.
    static let coalesce: Duration = .milliseconds(60)
    static let changeLimit = 200

    var selectedNode: HALNode? {
        guard let selectedNodeID else { return nil }
        return root?.flattened.first { $0.id == selectedNodeID }
    }

    var selectedRow: HALPropertyRow? { rows.first { $0.id == selectedRowID } }

    var visibleRows: [HALPropertyRow] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return rows }
        return rows.filter {
            $0.spec.name.localizedCaseInsensitiveContains(query) || $0.spec.code.localizedCaseInsensitiveContains(query)
                || $0.value.localizedCaseInsensitiveContains(query)
        }
    }

    func loadTree() async {
        let tree = await Task.detached(priority: .userInitiated) { HALInspector.tree() }.value
        root = tree
        if selectedNode == nil {
            selectedNodeID = tree.id
        } else {
            // The same object is still there, and its properties may have changed. The tree
            // reloads on the same device and process changes the watcher hears, so this read
            // records changes too, or a change could land between the two reads unlogged. The
            // watcher stays: the node's ID is its object ID, so it still points at the object.
            reloadRows(markChanges: watching)
            if watching, watcher == nil { updateWatcher() }
        }
    }

    func reloadRows(markChanges: Bool = false) {
        generation += 1
        let current = generation
        guard let object = selectedNode?.objectID else {
            rows = []
            return
        }
        let missing = includeMissing
        loadingRows = true
        Task {
            let new = await Task.detached(priority: .userInitiated) { HALInspector.rows(for: object, includeMissing: missing) }.value
            guard current == generation else { return }
            if markChanges { record(from: rows, to: new) }
            rows = new
            loadingRows = false
        }
    }

    private func record(from old: [HALPropertyRow], to new: [HALPropertyRow]) {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Date()
        for row in new {
            guard let previous = before[row.id], previous.fullValue != row.fullValue else { continue }
            changed.insert(row.id)
            let before = previous.fullValue.split(separator: "\n").map(String.init)
            let after = row.fullValue.split(separator: "\n").map(String.init)
            let isList = before.count > 1 || after.count > 1
            changes.insert(Change(time: now, rowID: row.id, property: row.spec.shortName,
                                  place: "\(row.scope.label.lowercased()) \(row.element)",
                                  old: previous.value, new: row.value,
                                  added: isList ? after.filter { !before.contains($0) } : [],
                                  removed: isList ? before.filter { !after.contains($0) } : []), at: 0)
        }
        if changes.count > Self.changeLimit { changes.removeLast(changes.count - Self.changeLimit) }
    }

    private func updateWatcher() {
        watcher?.stop()
        watcher = nil
        guard watching, let object = selectedNode?.objectID else { return }
        watcher = HALPropertyWatcher(object: object) { [weak self] _ in
            Task { @MainActor in self?.scheduleReload() }
        }
    }

    private func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        Task {
            try? await Task.sleep(for: Self.coalesce)
            reloadPending = false
            reloadRows(markChanges: true)
        }
    }

    func stop() {
        watching = false
        watcher?.stop()
        watcher = nil
    }
}
