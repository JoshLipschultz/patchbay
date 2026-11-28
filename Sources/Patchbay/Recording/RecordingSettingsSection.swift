import AppKit
import RoutingKit
import SwiftUI

/// The Recording section of Settings: where files go, and in which format.
struct RecordingSettingsSection: View {
    @Environment(RecordingController.self) private var recordings

    var body: some View {
        @Bindable var recordings = recordings
        Section {
            LabeledContent {
                HStack {
                    Button("Choose…") { choose() }
                    Button("Show in Finder") { recordings.reveal(recordings.folder) }
                }
            } label: {
                Text("Folder")
                Text(displayPath(recordings.folder))
            }
            Picker(selection: $recordings.format) {
                ForEach(RecordingFormat.allCases, id: \.self) { Text($0.label).tag($0) }
            } label: {
                Text("Format")
                Text(recordings.format == .wav
                     ? "The apps' audio exactly as it plays."
                     : "About a tenth of the size, with a small loss in quality.")
            }
        } header: {
            Text("Recording")
        } footer: {
            Text("Recording a call may need everyone's consent where you are.")
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where Patchbay saves recordings."
        let current = recordings.folder
        panel.directoryURL = FileManager.default.fileExists(atPath: current.path) ? current : current.deletingLastPathComponent()
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in recordings.folder = url }
        }
    }
}
