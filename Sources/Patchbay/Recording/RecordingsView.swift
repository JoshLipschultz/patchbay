import RoutingKit
import SwiftUI

/// Recordings in progress, and the finished files in the recordings folder.
struct RecordingsView: View {
    @Environment(RecordingController.self) private var recordings
    @State private var player = RecordingPlayer()
    @State private var picking = false

    var body: some View {
        List {
            if let message = recordings.message ?? player.error {
                Section {
                    HStack(alignment: .firstTextBaseline) {
                        Label(message, systemImage: "info.circle")
                        Spacer()
                        Button("Dismiss") {
                            recordings.message = nil
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            Section("Recording now") {
                if recordings.active.isEmpty {
                    Text("Nothing is recording.").foregroundStyle(.secondary)
                }
                ForEach(recordings.active) { ActiveRecordingRow(recording: $0) }
            }
            Section("Recordings") {
                if recordings.saved.isEmpty {
                    Text("Finished recordings appear here.").foregroundStyle(.secondary)
                }
                ForEach(recordings.saved) { SavedRecordingRow(recording: $0, player: player) }
            }
        }
        .navigationTitle("Recordings")
        .navigationSubtitle(displayPath(recordings.folder))
        .toolbar {
            ToolbarItemGroup {
                Button {
                    recordings.reveal(recordings.folder)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .help("Show the recordings folder in Finder")
                Button {
                    picking = true
                } label: {
                    Label("Record apps…", systemImage: "record.circle")
                }
                .help("Choose apps to record together into one file")
            }
        }
        .sheet(isPresented: $picking) { RecordAppsSheet() }
        .onAppear { recordings.scan() }
        .onDisappear { player.stop() }
    }
}

/// "~/Music/Patchbay Recordings".
func displayPath(_ url: URL) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
}

private struct ActiveRecordingRow: View {
    @Environment(RecordingController.self) private var recordings
    @Environment(AppAudioController.self) private var appAudio
    let recording: RecordingController.Active

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "record.circle.fill")
                .font(.title2)
                .foregroundStyle(.red)
                .symbolEffect(.pulse, isActive: recording.status == .recording)
            VStack(alignment: .leading, spacing: 3) {
                Text(recording.title).lineLimit(1)
                HStack(spacing: 6) {
                    Elapsed(since: recording.startedAt)
                    Text("·")
                    Text(RecordingText.size(recording.bytes))
                    Text("·")
                    Text(recording.format.label)
                    if recording.droppedFrames > 0 {
                        Text("·")
                        Text("\(RecordingText.elapsed(Double(recording.droppedFrames) / max(recording.rate, 1))) lost")
                            .foregroundStyle(.orange)
                            .help("The disk didn't keep up, so some audio couldn't be written")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                statusLine
            }
            Spacer()
            PeakMeter(level: recording.status == .paused ? nil : recording.level).frame(width: 90)
            Button("Stop") { recordings.stop(recording.id) }
                .disabled(recording.status == .stopping)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Show in Finder") { recordings.reveal(recording.url) }
        }
    }

    @ViewBuilder private var statusLine: some View {
        let text = recording.status.text(permission: appAudio.permission)
        if recording.status == .hearingNothing {
            HStack(spacing: 6) {
                Label(text, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                if appAudio.permission != .granted {
                    Button("Open settings") { appAudio.openPrivacySettings() }
                        .controlSize(.small)
                }
            }
            .font(.caption)
        } else {
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct SavedRecordingRow: View {
    @Environment(RecordingController.self) private var recordings
    let recording: RecordingController.Saved
    let player: RecordingPlayer

    var body: some View {
        HStack(spacing: 12) {
            Button {
                player.toggle(recording.url)
            } label: {
                Image(systemName: player.isPlaying(recording.url) ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title2)
            }
            .buttonStyle(.borderless)
            .help(player.isPlaying(recording.url) ? "Pause" : "Play")
            .accessibilityLabel(player.isPlaying(recording.url) ? "Pause \(recording.name)" : "Play \(recording.name)")
            VStack(alignment: .leading, spacing: 3) {
                Text(recording.name).lineLimit(1).truncationMode(.middle)
                Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if player.url == recording.url {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Text(RecordingText.elapsed(player.currentTime)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Button {
                recordings.reveal(recording.url)
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show \(recording.name) in Finder")
            Button {
                if player.url == recording.url { player.stop() }
                recordings.trash(recording)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Move to Trash")
            .accessibilityLabel("Move \(recording.name) to the Trash")
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Show in Finder") { recordings.reveal(recording.url) }
            Button("Move to Trash") {
                if player.url == recording.url { player.stop() }
                recordings.trash(recording)
            }
        }
    }

    private var details: String {
        var parts: [String] = []
        if !recording.apps.isEmpty { parts.append(recording.apps.joined(separator: " + ")) }
        if recording.date != .distantPast { parts.append(recording.date.formatted(date: .abbreviated, time: .shortened)) }
        if let duration = recording.duration { parts.append(RecordingText.elapsed(duration)) }
        parts.append(RecordingText.size(recording.bytes))
        if let format = recording.format { parts.append(format == .wav ? "WAV" : "AAC") }
        return parts.joined(separator: " · ")
    }
}

/// Choosing several apps to record together into one file. Any app with a rule key can be chosen;
/// one that's quiet records nothing until it plays.
private struct RecordAppsSheet: View {
    @Environment(RoutingStore.self) private var store
    @Environment(RecordingController.self) private var recordings
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: [String] = []
    @State private var format: RecordingFormat = .wav

    private var candidates: [AppGroup] {
        var seen = Set<String>()
        return store.groups.filter { group in
            guard let key = group.ruleKey, !group.pids.contains(store.snapshot.ownPID), !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Record apps").font(.headline)
            Text("The apps you choose are mixed into one file. They keep playing as usual.")
                .font(.callout)
                .foregroundStyle(.secondary)
            List(candidates) { group in
                let key = group.ruleKey ?? group.id
                Toggle(isOn: Binding(
                    get: { chosen.contains(key) },
                    set: { on in
                        if on { chosen.append(key) } else { chosen.removeAll { $0 == key } }
                    })) {
                    HStack(spacing: 8) {
                        AppIcon(group: group, size: 18)
                        Text(group.name)
                        Spacer()
                        Text(group.isPlaying ? "Playing" : "Quiet").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
            }
            .frame(minHeight: 220)
            Picker("Format", selection: $format) {
                ForEach(RecordingFormat.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Text("Recording a call may need everyone's consent where you are.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(chosen.count > 1 ? "Record \(chosen.count) apps" : "Record") {
                    recordings.start(keys: chosen, format: format)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear { format = recordings.format }
    }
}
