import AppKit
import RoutingKit
import RoutingKitHAL
import SwiftUI

/// The developer property inspector: the HAL object tree, and for the selected object every
/// property in a catalog built from the CoreAudio headers, with its code, scope, element,
/// decoded value and whether the HAL says it's settable. Read-only: it never sets a property.
struct InspectorView: View {
    @Environment(RoutingStore.self) private var store
    @State private var model = InspectorModel()

    var body: some View {
        HSplitView {
            InspectorTree(model: model)
                .frame(minWidth: 220, idealWidth: 270, maxWidth: 420)
            // The two minimums leave the sidebar its usual width at the window's minimum (820);
            // more and the split view narrows the sidebar, and keeps it narrow for every view.
            InspectorDetail(model: model)
                .frame(minWidth: 400, maxWidth: .infinity)
        }
        .navigationTitle("Property inspector")
        // Follow devices and processes coming and going.
        .task(id: treeKey) { await model.loadTree() }
        .onDisappear { model.stop() }
    }

    private var treeKey: [UInt32] {
        store.snapshot.devices.map(\.id.raw) + [0] + store.snapshot.processes.map(\.objectID)
    }
}

// MARK: - Tree

private struct InspectorTree: View {
    @Bindable var model: InspectorModel

    var body: some View {
        List(selection: $model.selectedNodeID) {
            if let root = model.root {
                NodeLabel(node: root).tag(root.id)
                ForEach(root.children ?? []) { group in
                    Section {
                        OutlineGroup(group.children ?? [], children: \.children) { node in
                            NodeLabel(node: node)
                        }
                    } header: {
                        HStack {
                            Text(group.title)
                            Spacer()
                            Text("\(group.children?.count ?? 0)").monospacedDigit()
                        }
                    }
                }
            } else {
                Text("Reading the HAL…").foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            Text("Private taps and private aggregates of other apps don't appear here.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.bar)
        }
    }
}

private struct NodeLabel: View {
    let node: HALNode

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(node.title).lineLimit(1).truncationMode(.middle)
                Text(node.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } icon: {
            Image(systemName: symbol)
        }
        .help(node.title)
    }

    private var symbol: String {
        switch node.kind {
        case .group: "folder"
        case .system: "macwindow"
        case .plugIn: "puzzlepiece.extension"
        case .box: "shippingbox"
        case .device: "hifispeaker"
        case .stream: "waveform"
        case .control: "slider.horizontal.3"
        case .process: "app"
        case .tap: "waveform.badge.magnifyingglass"
        case .clockDevice: "clock"
        case .subObject: "square.stack.3d.up"
        }
    }
}

// MARK: - Properties

private struct InspectorDetail: View {
    @Environment(RoutingStore.self) private var store
    @Bindable var model: InspectorModel

    var body: some View {
        if let node = model.selectedNode, node.objectID != nil {
            VSplitView {
                VStack(spacing: 0) {
                    header(node)
                    Divider()
                    table
                }
                .frame(minHeight: 240)
                bottom(node)
                    .frame(minHeight: 110, idealHeight: 150)
            }
        } else {
            ContentUnavailableView("Select an object", systemImage: "list.bullet.rectangle",
                                   description: Text("Pick the system object, a device, a stream, a process, a tap or a clock in the list."))
        }
    }

    private func header(_ node: HALNode) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.title).font(.title3.weight(.semibold)).textSelection(.enabled)
                    Text(subtitle(node)).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                if model.loadingRows { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 14) {
                Toggle("Watch for changes", isOn: $model.watching)
                Toggle("Show properties it doesn't have", isOn: $model.includeMissing)
                Spacer()
                TextField("Filter", text: $model.filter)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
            }
            .controlSize(.small)
            if let owner = otherOwner(node) {
                Label("Held exclusively by \(store.ownerName(owner)). Its rate and formats still report settable, but a change from any other process fails with '!hog'.",
                      systemImage: "lock.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            Text("Read-only. Settable is what the HAL reports, which can mislead: see the notes on each property.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
    }

    private func subtitle(_ node: HALNode) -> String {
        let className = HALCatalog.className(node.classID) ?? "class '\(fourCC(node.classID))'"
        var parts = ["Object \(node.objectID.map(String.init) ?? "-")", className]
        if node.baseClassID != 0, let base = HALCatalog.className(node.baseClassID) { parts.append("base \(base)") }
        return parts.joined(separator: " · ")
    }

    /// The pid holding this device exclusively, when it isn't Patchbay.
    private func otherOwner(_ node: HALNode) -> Int32? {
        guard node.kind == .device, let id = node.objectID, let device = store.snapshot.device(DeviceID(id)) else { return nil }
        return store.otherOwner(of: device)
    }

    private var table: some View {
        Table(model.visibleRows, selection: $model.selectedRowID) {
            TableColumn("Property") { row in
                Text(row.spec.shortName)
                    .foregroundStyle(row.exists ? .primary : .tertiary)
                    .help(row.spec.name)
            }
            .width(min: 120, ideal: 170)
            // Value right after the name: the table is wider than the pane at most window sizes and
            // scrolls sideways, so what matters most comes first.
            TableColumn("Value") { row in
                HStack(spacing: 4) {
                    if model.changed.contains(row.id) {
                        Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.orange)
                            .help("Changed while watching")
                    }
                    Text(row.value).lineLimit(1).foregroundStyle(row.exists ? .primary : .tertiary)
                }
            }
            .width(min: 140, ideal: 240)
            TableColumn("Code") { row in
                Text("'\(row.spec.code)'").font(.system(.body, design: .monospaced))
                    .foregroundStyle(row.exists ? .primary : .tertiary)
            }
            .width(58)
            TableColumn("Scope") { row in Text(row.scope.label).foregroundStyle(.secondary) }
                .width(78)
            TableColumn("Element") { row in Text("\(row.element)").monospacedDigit().foregroundStyle(.secondary) }
                .width(54)
            TableColumn("Settable") { row in
                Text(settableText(row)).foregroundStyle(.secondary)
                    .help(row.notes.first { $0.contains("'!hog'") } ?? "")
            }
            .width(64)
        }
        .contextMenu(forSelectionType: HALPropertyRow.ID.self) { ids in
            if let id = ids.first, let row = model.rows.first(where: { $0.id == id }), let node = model.selectedNode {
                Button("Copy as Swift") { copy(HALInspector.swiftSnippet(for: row, on: node)) }
                Button("Copy value") { copy(row.fullValue) }
                Button("Copy constant name") { copy(row.spec.name) }
            }
        }
    }

    private func settableText(_ row: HALPropertyRow) -> String {
        guard row.exists, let settable = row.settable else { return "—" }
        if settable, row.notes.contains(where: { $0.contains("'!hog'") }) { return "Yes*" }
        return settable ? "Yes" : "No"
    }

    @ViewBuilder
    private func bottom(_ node: HALNode) -> some View {
        HStack(alignment: .top, spacing: 0) {
            rowDetail(node)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if model.watching {
                Divider()
                changeLog
                    .frame(width: 260)
            }
        }
    }

    @ViewBuilder
    private func rowDetail(_ node: HALNode) -> some View {
        if let row = model.selectedRow {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.spec.name).font(.headline).textSelection(.enabled)
                        Spacer()
                        Button("Copy value") { copy(row.fullValue) }
                        Button("Copy as Swift") { copy(HALInspector.swiftSnippet(for: row, on: node)) }
                    }
                    .controlSize(.small)
                    Text("'\(row.spec.code)' · \(row.scope.label) scope · element \(row.element) · settable: \(settableText(row))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(row.fullValue)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    ForEach(row.notes, id: \.self) { note in
                        Label(note, systemImage: note.contains("'!hog'") ? "exclamationmark.triangle" : "info.circle")
                            .font(.callout)
                            .foregroundStyle(note.contains("'!hog'") ? Color.orange : Color.secondary)
                    }
                    DisclosureGroup("Swift") {
                        Text(HALInspector.swiftSnippet(for: row, on: node))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
            }
        } else {
            Text("Select a property to see its full value and copy it as Swift. The snippet looks the object up by UID where it has one, since object IDs change across reboots.")
                .foregroundStyle(.secondary)
                .padding(12)
        }
    }

    private var changeLog: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Changes").font(.headline).padding(12)
            if model.changes.isEmpty {
                Text("Nothing has changed since watching began.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            }
            List(model.changes) { change in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(change.property).fontWeight(.medium)
                        Spacer()
                        Text(change.time, format: .dateTime.hour().minute().second()).monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text(change.summary).font(.caption).lineLimit(4)
                    Text(change.place).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .listStyle(.plain)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
