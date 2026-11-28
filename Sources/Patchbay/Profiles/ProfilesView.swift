import AppKit
import RoutingKit
import SwiftUI

/// Profiles in priority order beside the editor for the selected one.
struct ProfilesView: View {
    @Environment(ProfileEngine.self) private var profiles
    @State private var selection: UUID?

    var body: some View {
        HStack(spacing: 0) {
            list.frame(width: 250)
            Divider()
            Group {
                if let id = selection, profiles.profile(id) != nil {
                    ProfileEditor(id: id, selection: $selection)
                } else {
                    ContentUnavailableView("No profile selected", systemImage: "slider.horizontal.3",
                                           description: Text("Pick one on the left, or make one from the current setup."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let error = profiles.lastError {
                HStack(alignment: .firstTextBaseline) {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Spacer()
                    Button("Dismiss") { profiles.lastError = nil }.buttonStyle(.borderless)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.background)
            }
        }
        .navigationTitle("Profiles")
        .toolbar {
            ToolbarItem {
                Menu {
                    Button("New profile from current setup") { selection = profiles.addFromCurrentSetup().id }
                    Button("New empty profile") { selection = profiles.addEmpty().id }
                } label: {
                    Label("New profile", systemImage: "plus")
                } primaryAction: {
                    selection = profiles.addFromCurrentSetup().id
                }
                .help("New profile from current setup")
            }
        }
        .onAppear {
            if selection == nil { selection = profiles.activeProfileID ?? profiles.profiles.first?.id }
        }
    }

    private var list: some View {
        let others = profiles.profiles.filter { !$0.isDefault }
        return List(selection: $selection) {
            Section {
                ForEach(others) { profile in
                    ProfileRow(profile: profile).tag(profile.id)
                        .contextMenu { menu(for: profile) }
                }
                .onMove { profiles.move(fromOffsets: $0, toOffset: $1) }
                if others.isEmpty {
                    Text("Make one from the current setup with the + button.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                Text("Highest priority first")
            }
            if let builtIn = profiles.profiles.last, builtIn.isDefault {
                Section {
                    ProfileRow(profile: builtIn).tag(builtIn.id)
                        .contextMenu { menu(for: builtIn) }
                }
            }
        }
        .listStyle(.inset)
    }

    @ViewBuilder
    private func menu(for profile: Profile) -> some View {
        Button("Turn on now") { profiles.turnOn(profile.id) }
        if !profile.isDefault {
            Button("Duplicate") { selection = profiles.duplicate(profile.id)?.id ?? selection }
            Divider()
            Button("Delete", role: .destructive) {
                if selection == profile.id { selection = nil }
                profiles.remove(profile.id)
            }
        }
    }
}

private struct ProfileRow: View {
    @Environment(ProfileEngine.self) private var profiles
    @Environment(RoutingStore.self) private var store
    let profile: Profile

    private var isActive: Bool { profiles.activeProfileID == profile.id }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isActive ? Color.green : Color.secondary.opacity(0.5))
                .accessibilityLabel(isActive ? "On" : "Off")
            VStack(alignment: .leading, spacing: 1) {
                Text(profile.name.isEmpty ? "Untitled profile" : profile.name).lineLimit(1)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if profiles.suggestionID == profile.id {
                Pill(text: "Suggested", tint: .blue)
            }
        }
        .padding(.vertical, 2)
    }

    private var status: String {
        if isActive {
            switch profiles.hold {
            case .devices: return "On, paused after a manual change"
            case .profile: return "On, turned on by hand"
            case nil: return "On"
            }
        }
        if profile.isDefault { return "When no other profile applies" }
        let name = { (key: String) in profile.displayName(key, in: store.snapshot, groups: store.groups) }
        switch profile.activation {
        case .manual:
            return "Only when you turn it on"
        case .automatic, .suggest:
            guard let first = profile.triggers.first else { return "No triggers yet" }
            if profiles.suggestionID == profile.id { return "Matches now. Turn it on from the menu bar." }
            if profiles.matches(profile.id) { return "Matches now, but another profile is on" }
            let more = profile.triggers.count > 1 ? " or \(profile.triggers.count - 1) more" : ""
            let when = "When " + first.label(name).lowercasedFirstWord + more
            return profile.activation == .suggest ? "Asks first. " + when : when
        }
    }
}

extension String {
    /// "Any app is on a call" reads "any app is on a call" after "When"; names keep their case.
    fileprivate var lowercasedFirstWord: String { hasPrefix("Any app") ? "any app" + dropFirst(7) : self }
}
