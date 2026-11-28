import RoutingKit
import SwiftUI

/// Record, or while recording the elapsed time and stop, for one app's row in the window and the
/// popover.
struct RecordButton: View {
    @Environment(RecordingController.self) private var recordings
    let key: String
    let name: String

    var body: some View {
        if let recording = recordings.recording(for: key) {
            HStack(spacing: 4) {
                Elapsed(since: recording.startedAt).font(.caption).foregroundStyle(.red)
                Button {
                    recordings.stop(key: key)
                } label: {
                    Image(systemName: "stop.circle.fill").foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .disabled(recording.status == .stopping)
                .help(recording.names.count > 1 ? "Stop recording \(recording.title)" : "Stop recording")
                .accessibilityLabel("Stop recording \(name)")
            }
        } else {
            Button {
                recordings.start(keys: [key])
            } label: {
                Image(systemName: "record.circle").foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .help("Record \(name) to a file")
            .accessibilityLabel("Record \(name)")
        }
    }
}

/// "1:02", counting up once a second.
struct Elapsed: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            Text(RecordingText.elapsed(context.date.timeIntervalSince(since))).monospacedDigit()
        }
    }
}

/// A peak level on a 60 dB scale. Nil shows an empty, dimmed track.
struct PeakMeter: View {
    let level: Float?

    var body: some View {
        let dB = level.map { $0 > 0 ? 20 * log10(Double($0)) : -.infinity }
        let fraction = dB.map { max(0, min(1, ($0 + 60) / 60)) } ?? 0
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill((dB ?? -100) > -3 ? Color.orange : Color.green)
                    .frame(width: geometry.size.width * fraction)
            }
        }
        .frame(height: 5)
        .opacity(level == nil ? 0.5 : 1)
        .accessibilityLabel("Level")
        .accessibilityValue(dB.map { $0.isFinite ? String(format: "%.0f dB", $0) : "silent" } ?? "not measured")
    }
}

extension RecordingController.Status {
    /// One line for a recording in progress.
    func text(permission: CapturePermission) -> String {
        switch self {
        case .starting: "Starting…"
        case .waiting: "Waiting for sound"
        case .recording: "Recording"
        case .hearingNothing:
            permission == .granted ? "Hearing only silence so far" : "Hearing nothing — check System Audio Recording"
        case .paused: "Paused while none of its apps is running"
        case .stopping: "Finishing the file…"
        }
    }
}
