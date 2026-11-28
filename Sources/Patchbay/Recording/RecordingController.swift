import AppKit
import Foundation
import Observation
import RoutingKit
import RoutingKitTap

/// Recording apps' audio to files, each recording with its own unmuted tap, separate from any
/// volume or mute tap the same app has.
///
/// Owns the recordings in progress and the list of finished files in the recordings folder.
/// Follows each snapshot: an app's processes changing rebuilds its tap into the same file, its
/// apps quitting pauses it, and the device clocking it leaving ends it.
@MainActor
@Observable
final class RecordingController {
    struct Active: Identifiable, Equatable {
        let id: UUID
        let keys: [String]
        var names: [String]
        let startedAt: Date
        let url: URL
        let format: RecordingFormat
        var status: Status
        var level: Float = 0
        var bytes: Int64 = 0
        var framesWritten: UInt64 = 0
        var droppedFrames: UInt64 = 0
        /// The rate the file is written from, once a tap runs.
        var rate: Double = 0

        var title: String { names.isEmpty ? "Recording" : names.joined(separator: " + ") }
        /// Audio in the file so far, which is less than the elapsed time while the apps are quiet
        /// before their first sound.
        var recordedSeconds: Double { rate > 0 ? Double(framesWritten) / rate : 0 }
    }

    enum Status: Equatable {
        case starting
        /// The tap is set up; it starts with the apps' first sound.
        case waiting
        case recording
        /// IO runs while the apps play, and every sample is zero.
        case hearingNothing
        /// None of its apps is running. The file stays open.
        case paused
        case stopping
    }

    /// A finished file in the recordings folder.
    struct Saved: Identifiable, Hashable {
        var url: URL
        var apps: [String]
        var date: Date
        var duration: Double?
        var bytes: Int64
        var format: RecordingFormat?
        var id: URL { url }
        var name: String { url.deletingPathExtension().lastPathComponent }
    }

    private(set) var active: [Active] = []
    private(set) var saved: [Saved] = []
    /// The latest problem or notice, shown on the Recordings page until dismissed.
    var message: String?

    var folder: URL {
        didSet { defaults.set(folder.path, forKey: Self.folderKey); scan() }
    }
    var format: RecordingFormat {
        didSet { defaults.set(format.rawValue, forKey: Self.formatKey) }
    }

    var isRecording: Bool { !active.isEmpty }

    static let folderKey = "recordingFolder"
    static let formatKey = "recordingFormat"
    static let meterInterval: Duration = .milliseconds(50)
    /// `~/Music/Patchbay Recordings`. Music isn't one of the folders macOS asks permission for
    /// (tccd guards Desktop, Documents, Downloads, network and removable volumes), so writing here
    /// needs no prompt.
    static var defaultFolder: URL {
        FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Patchbay Recordings", isDirectory: true)
    }

    @ObservationIgnored private let store: RoutingStore
    @ObservationIgnored private let appAudio: AppAudioController
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let log = TapLog.recording
    @ObservationIgnored private var engines: [UUID: Engine] = [:]
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var lastSecond = Date()
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var isTerminating = false
    /// `-recordTestBundleID <id> [-recordTestSeconds N] [-recordTestFormat wav|m4a]`.
    @ObservationIgnored private var test: TestRun?

    private struct Engine {
        let session: RecordingSession
        var target: RecordingTarget
        var isPaused: Bool
        var monitor = RecordingMonitor()
        var lastFrames: UInt64 = 0
        var secondPeak: Float = 0
        var lastIOSeconds: Double = 0
    }

    private struct TestRun {
        let key: String
        let seconds: Double
        let format: RecordingFormat?
        var id: UUID?
    }

    init(store: RoutingStore, settings: AppSettings, appAudio: AppAudioController) {
        self.store = store
        self.appAudio = appAudio
        folder = defaults.string(forKey: Self.folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultFolder
        format = defaults.string(forKey: Self.formatKey).flatMap(RecordingFormat.init(rawValue:)) ?? .wav

        let args = UserDefaults.standard
        if let key = args.string(forKey: "recordTestBundleID"), !key.isEmpty {
            let seconds = args.string(forKey: "recordTestSeconds").flatMap(Double.init) ?? 10
            let format = args.string(forKey: "recordTestFormat").flatMap(RecordingFormat.init(fileExtension:))
            test = TestRun(key: key, seconds: max(1, seconds), format: format)
            log.notice("test mode: record \(key, privacy: .public) for \(seconds, privacy: .public) s as \(format?.rawValue ?? self.format.rawValue, privacy: .public)")
        }

        store.snapshotHandlers.append { [weak self] _ in self?.follow() }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            // Synchronous on purpose: the files have to be finished before the process exits.
            MainActor.assumeIsolated { self?.stopAll() }
        }
    }

    // MARK: Asking

    /// The recording that includes this app, if any.
    func recording(for key: String) -> Active? { active.first { $0.keys.contains(key) } }

    // MARK: Starting and stopping

    /// Starts one recording of these apps, mixed into one file. Returns its ID, or nil with
    /// `message` set.
    @discardableResult
    func start(keys: [String], format chosen: RecordingFormat? = nil) -> UUID? {
        guard !keys.isEmpty, !isTerminating else { return nil }
        let target = RecordingPlanner.target(keys: keys, groups: store.groups, snapshot: store.snapshot)
        guard target.clockDevice != nil else {
            message = "There's no output device free to run a recording on."
            return nil
        }
        let names = target.names.isEmpty ? keys : target.names
        let format = chosen ?? self.format
        let url: URL
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            let name = RecordingNaming.uniqueFileName(base: RecordingNaming.baseName(apps: names, date: Date()),
                                                      format: format, existing: existing.union(active.map(\.url.lastPathComponent)))
            url = folder.appendingPathComponent(name)
        } catch {
            message = "The recordings folder couldn't be made: \(error.localizedDescription)"
            return nil
        }

        let id = UUID()
        let session = RecordingSession(url: url, format: format, aggregateUIDPrefix: TapPlanner.aggregateUIDPrefix) { [weak self] event in
            Task { @MainActor in self?.handle(event, id: id) }
        }
        let paused = target.processObjectIDs.isEmpty
        engines[id] = Engine(session: session, target: target, isPaused: paused)
        active.append(Active(id: id, keys: keys, names: names, startedAt: Date(), url: url, format: format,
                             status: paused ? .paused : .starting))
        log.notice("\(names.joined(separator: " + "), privacy: .public): recording to \(url.path, privacy: .public), clock \(target.clockDeviceUID ?? "?", privacy: .public), processes \(target.processObjectIDs, privacy: .public)")
        if !paused { session.tap(spec(target, names: names)) }
        updateMeterTask()
        return id
    }

    func stop(_ id: UUID) {
        guard let engine = engines[id], let index = active.firstIndex(where: { $0.id == id }),
              active[index].status != .stopping else { return }
        active[index].status = .stopping
        engine.session.stop()
    }

    /// Stops every recording this app is part of.
    func stop(key: String) {
        for recording in active where recording.keys.contains(key) { stop(recording.id) }
    }

    /// Quitting: finish every file, waiting a few seconds at most. A WAV's length is written when it
    /// is closed, so this matters more than for taps.
    private func stopAll() {
        isTerminating = true
        meterTask?.cancel()
        meterTask = nil
        let sessions = engines.values.map(\.session)
        guard !sessions.isEmpty else { return }
        let group = DispatchGroup()
        for session in sessions { session.stop(group: group) }
        if group.wait(timeout: .now() + .seconds(3)) == .timedOut {
            log.error("\(sessions.count, privacy: .public) recordings weren't finished before quitting")
        } else {
            log.notice("finished \(sessions.count, privacy: .public) recordings before quitting")
        }
    }

    private func spec(_ target: RecordingTarget, names: [String], keepDrift: Bool = false) -> RecordingSpec {
        RecordingSpec(name: names.joined(separator: " + "), processObjectIDs: target.processObjectIDs,
                      clockDeviceID: target.clockDevice?.raw ?? 0, clockDeviceUID: target.clockDeviceUID ?? "",
                      followsClock: target.followsClock || keepDrift)
    }

    // MARK: Following the snapshot

    private func follow() {
        if var run = test, run.id == nil, store.hasSnapshot {
            run.id = start(keys: [run.key], format: run.format)
            test = run
            if let id = run.id {
                let seconds = run.seconds
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(seconds))
                    self?.log.notice("test mode: \(seconds, privacy: .public) s are up, stopping")
                    self?.stop(id)
                }
            }
        }
        for recording in active where recording.status != .stopping {
            guard var engine = engines[recording.id] else { continue }
            let next = RecordingPlanner.target(keys: recording.keys, groups: store.groups, snapshot: store.snapshot,
                                               clock: engine.target.clockDevice)
            switch RecordingPlanner.change(from: engine.target, to: next, isPaused: engine.isPaused) {
            case .none:
                break
            case .retarget:
                log.notice("\(recording.title, privacy: .public): processes now \(next.processObjectIDs, privacy: .public), rebuilding the tap into the same file")
                engine.session.tap(spec(next, names: recording.names, keepDrift: engine.target.followsClock))
                engine.target = next
            case .pause:
                log.notice("\(recording.title, privacy: .public): none of its apps is running, pausing")
                engine.session.pause()
                engine.isPaused = true
            case .resume:
                log.notice("\(recording.title, privacy: .public): its apps are back, resuming into the same file")
                engine.session.tap(spec(next, names: recording.names, keepDrift: engine.target.followsClock))
                engine.target = next
                engine.isPaused = false
                setStatus(.starting, for: recording.id)
            case .end(let reason):
                message = "\(recording.title): \(reason) What came before is saved."
                stop(recording.id)
            }
            engines[recording.id] = engine
        }
    }

    private func handle(_ event: RecordingEvent, id: UUID) {
        guard let index = active.firstIndex(where: { $0.id == id }) else { return }
        switch event {
        case .tapping(_, let written):
            active[index].rate = written.sampleRate
            if active[index].status == .starting { active[index].status = .waiting }
        case .paused:
            if active[index].status != .stopping { active[index].status = .paused }
        case .failed(let failure):
            let saved = active[index].framesWritten > 0 ? " What was recorded is saved." : ""
            message = "\(active[index].title): couldn't \(failure.step) (\(TapLog.status(failure.status))).\(saved)"
            stop(id)
        case .ended(let reason):
            message = "\(active[index].title): \(reason)"
        case .finished(let frames, let status, let removedEmpty):
            let recording = active.remove(at: index)
            let ioSeconds = engines.removeValue(forKey: id)?.lastIOSeconds ?? 0
            if removedEmpty {
                message = "Nothing was recorded from \(recording.title), so no file was kept."
            } else if status != noErr {
                message = "\(recording.title) may be incomplete: closing the file returned \(TapLog.status(status))."
            }
            log.notice("\(recording.title, privacy: .public): finished, \(frames, privacy: .public) frames")
            if test?.id == id { logTestResult(recording, ioSeconds: ioSeconds, removed: removedEmpty) }
            updateMeterTask()
            scan()
        }
    }

    private func setStatus(_ status: Status, for id: UUID) {
        guard let index = active.firstIndex(where: { $0.id == id }) else { return }
        if active[index].status != status { active[index].status = status }
    }

    // MARK: Meters, health and the test log, at 20 Hz while anything records

    private func updateMeterTask() {
        if !engines.isEmpty, meterTask == nil {
            meterTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.meterInterval)
                    self?.tick()
                }
            }
        } else if engines.isEmpty, let task = meterTask {
            task.cancel()
            meterTask = nil
        }
    }

    private func tick() {
        let now = Date()
        let everySecond = now.timeIntervalSince(lastSecond) >= 1
        if everySecond { lastSecond = now }
        var next = active
        for index in next.indices {
            let id = next[index].id
            guard var engine = engines[id] else { continue }
            let reading = engine.session.meters.read()
            let counters = engine.session.counters.snapshot()
            next[index].level = max(reading.peak, next[index].level * 0.85)
            if next[index].level < 0.001 { next[index].level = 0 }
            next[index].framesWritten = counters.framesWritten
            next[index].droppedFrames = counters.droppedFrames
            engine.secondPeak = max(engine.secondPeak, reading.peak)
            engine.lastIOSeconds = reading.ioSeconds
            if reading.audibleCycles > 0 { appAudio.noteCaptureHeard(from: next[index].title) }

            let keys = next[index].keys
            let playing = store.groups.contains { g in g.isPlaying && (g.ruleKey.map(keys.contains) ?? false) }
            let health = engine.monitor.update(cycles: reading.cycles, audibleCycles: reading.audibleCycles,
                                               appsPlaying: playing, now: now)
            // Paused and stopping come from the session; starting lasts until its tap is up.
            let status = next[index].status
            let followsHealth = !engine.isPaused && status != .paused && status != .stopping
                && (status != .starting || reading.cycles > 0)
            if followsHealth {
                next[index].status = switch health {
                case .waiting: .waiting
                case .recording: .recording
                case .hearingNothing: .hearingNothing
                }
            }
            if everySecond {
                let size = (try? FileManager.default.attributesOfItem(atPath: next[index].url.path)[.size] as? Int64) ?? nil
                next[index].bytes = size ?? 0
                if test?.id == id {
                    log.notice("\(next[index].title, privacy: .public): peak \(engine.secondPeak, format: .fixed(precision: 4), privacy: .public), \(counters.framesWritten, privacy: .public) frames written (+\(counters.framesWritten - min(counters.framesWritten, engine.lastFrames), privacy: .public)), \(counters.failedWrites, privacy: .public) failed writes, \(counters.droppedFrames, privacy: .public) frames dropped, \(reading.cycles, privacy: .public) IO cycles, \(next[index].bytes, privacy: .public) bytes, status \(String(describing: next[index].status), privacy: .public)")
                }
                engine.lastFrames = counters.framesWritten
                engine.secondPeak = 0
            }
            engines[id] = engine
        }
        if next != active { active = next }
    }

    /// The test's last lines: the file as read back, against how long IO actually ran.
    private func logTestResult(_ recording: Active, ioSeconds: Double, removed: Bool) {
        let url = recording.url
        let log = self.log
        guard !removed else {
            return log.notice("test mode: nothing was recorded, so \(url.path, privacy: .public) was removed. Was the app playing?")
        }
        Task.detached {
            let (contents, status) = RecordingFile.readBack(url)
            if let contents {
                log.notice("test mode: \(url.path, privacy: .public) read back: \(contents.frames, privacy: .public) frames, \(contents.duration, format: .fixed(precision: 3), privacy: .public) s, \(contents.format.description, privacy: .public); IO ran \(ioSeconds, format: .fixed(precision: 3), privacy: .public) s between its first and last cycle")
            } else {
                log.error("test mode: \(url.path, privacy: .public) couldn't be read back: \(TapLog.status(status), privacy: .public)")
            }
        }
    }

    // MARK: The folder

    /// Lists the finished recordings in the folder, reading each file's length off the main thread.
    func scan() {
        let folder = self.folder
        // By name: the folder listing's URLs needn't compare equal to the ones built here.
        let recordingNow = Set(active.map(\.url.lastPathComponent))
        Task.detached(priority: .utility) {
            let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey, .isRegularFileKey]
            let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                     options: [.skipsHiddenFiles])) ?? []
            var found: [Saved] = []
            for url in urls where !recordingNow.contains(url.lastPathComponent) {
                guard let format = RecordingFormat(fileExtension: url.pathExtension) else { continue }
                let values = try? url.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile ?? false else { continue }
                let parsed = RecordingNaming.parse(fileName: url.lastPathComponent)
                found.append(Saved(url: url, apps: parsed?.apps ?? [], date: parsed?.date ?? values?.creationDate ?? .distantPast,
                                   duration: RecordingFile.readBack(url).0?.duration,
                                   bytes: Int64(values?.fileSize ?? 0), format: format))
            }
            found.sort { $0.date > $1.date }
            await MainActor.run { [found] in self.saved = found }
        }
    }

    /// Moves a recording to the Trash, never deleting it outright.
    func trash(_ recording: Saved) {
        do {
            try FileManager.default.trashItem(at: recording.url, resultingItemURL: nil)
        } catch {
            message = "\(recording.name) couldn't be moved to the Trash: \(error.localizedDescription)"
        }
        scan()
    }

    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}
