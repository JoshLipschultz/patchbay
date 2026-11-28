import AVFoundation
import Foundation
import Observation

/// Plays one finished recording at a time, inline on the Recordings page.
@MainActor
@Observable
final class RecordingPlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var url: URL?
    private(set) var isPlaying = false
    private(set) var error: String?
    @ObservationIgnored private var player: AVAudioPlayer?

    func isPlaying(_ url: URL) -> Bool { isPlaying && self.url == url }

    /// Plays this file, or pauses it if it's the one playing, or resumes it if it's paused.
    func toggle(_ url: URL) {
        error = nil
        if self.url == url, let player {
            if player.isPlaying { player.pause() } else { player.play() }
            isPlaying = player.isPlaying
            return
        }
        stop()
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.play()
            self.player = player
            self.url = url
            isPlaying = player.isPlaying
        } catch {
            self.error = "\(url.deletingPathExtension().lastPathComponent) couldn't be played: \(error.localizedDescription)"
        }
    }

    func stop() {
        player?.stop()
        player = nil
        url = nil
        isPlaying = false
    }

    /// Seconds into the file, for the row that's playing.
    var currentTime: TimeInterval { player?.currentTime ?? 0 }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}
