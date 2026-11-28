import CoreAudio
import Foundation
import RoutingKit
import RoutingKitHAL

// patchbay-dump                 print devices, active apps and findings
// patchbay-dump --watch SECONDS also print every event for that long
// patchbay-dump --processes     list every audio client process
// patchbay-dump --aggregate-selftest
//                               make a private aggregate from the built-in speakers, read it,
//                               change it, remove it, and check nothing else changed

let arguments = CommandLine.arguments
if arguments.contains("--aggregate-selftest") { exit(AggregateSelfTest.run()) }
let initial = HALReader.snapshot()
print(TextReport.render(initial))

if arguments.contains("--processes") {
    print("\nProcesses")
    for g in AppGrouping.groups(in: initial) {
        print("  \(g.name) [\(g.kind)]")
        for p in g.processes {
            var flags: [String] = []
            if p.isRunningOutput { flags.append("out") }
            if p.isRunningInput { flags.append("in") }
            print("    pid \(p.pid) \(p.bundleID ?? "-") \(flags.joined(separator: ","))  \(p.executablePath ?? "?")")
        }
    }
}

/// Holds the previous snapshot between monitor callbacks, which all arrive on one serial queue.
final class Watcher: @unchecked Sendable {
    private var last: RoutingSnapshot
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    init(_ initial: RoutingSnapshot) { last = initial }

    func handle(_ new: RoutingSnapshot) {
        for e in EventDeriver.diff(from: last, to: new, ownChanges: []) {
            print("\(formatter.string(from: e.time))  [\(e.kind.rawValue)] \(e.summary)"
                  + " · cause: \(e.cause ?? "unknown") (\(e.confidence.rawValue))")
        }
        last = new
    }
}

if let i = arguments.firstIndex(of: "--watch"), i + 1 < arguments.count, let seconds = Double(arguments[i + 1]) {
    print("\nWatching for \(seconds) s")
    setvbuf(stdout, nil, _IOLBF, 0)
    let watcher = Watcher(initial)
    let monitor = HALMonitor { watcher.handle($0) }
    monitor.start()
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        monitor.stop()
        exit(0)
    }
    dispatchMain()
}

/// Exercises RoutingKitHAL's aggregate layer on real hardware without touching anything another
/// process can see. The aggregate is private (kAudioAggregateDeviceIsPrivateKey = 1: visible only
/// to this process and gone when it exits), uses only the built-in speakers, which are already
/// its clock, so no sample rate changes, and is destroyed on every path. It ends by comparing the
/// whole routing state with how it started.
enum AggregateSelfTest {
    static let hal = HALAggregates()
    nonisolated(unsafe) static var failures: [String] = []

    static func run() -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        let before = HALReader.snapshot()
        guard let speakers = before.devices.first(where: { $0.transport == .builtIn && $0.hasOutput && !$0.isHidden }) else {
            print("No built-in output to test with.")
            return 1
        }
        print("Speakers: \(speakers.name) [\(speakers.id)] \(speakers.uid), \(formatRate(speakers.nominalRate)), "
              + "clock domain \(HALAggregates.clockDomain(ofDeviceUID: speakers.uid))")
        let clocks = HALAggregates.clockDevices()
        print("Clock devices: " + (clocks.isEmpty ? "none" : clocks.map { "\($0.name) (\($0.uid), domain \($0.clockDomain))" }.joined(separator: ", ")))

        combinePass(speakers)
        mirrorPass(speakers)

        let after = HALReader.snapshot()
        let changes = differences(before, after)
        print("\nSystem state: " + (changes.isEmpty ? "unchanged (defaults, rates, volumes, mutes, exclusive use, device list)" : ""))
        for c in changes { print("  CHANGED: \(c)") }
        failures += changes.map { "system state: \($0)" }

        print("\n" + (failures.isEmpty ? "Self-test passed." : "Self-test found \(failures.count) problem(s):"))
        for f in failures { print("  - \(f)") }
        return failures.isEmpty ? 0 : 1
    }

    /// Combine mode, with drift correction asked for at creation on the clock itself, to see
    /// whether the "drift" key is honoured, then each edit in turn.
    static func combinePass(_ speakers: AudioDevice) {
        print("\n== Combine (stacked = 0), drift asked for at creation ==")
        let draft = AggregateDraft(name: "Patchbay self-test", uid: "local.patchbay.selftest.\(UUID().uuidString)",
                                   mode: .combine, subDeviceUIDs: [speakers.uid], clockUID: speakers.uid)
        withAggregate(draft, driftCorrected: [speakers.uid]) { id in
            if let raw = HALAggregates.rawComposition(of: id) {
                print("Composition as read back:")
                printPlist(raw, indent: "  ")
            } else {
                fail("no composition dictionary")
            }
            let objects = HALAggregates.objectReport(of: id)
            print("ActiveSubDeviceList: " + objects.active.map { "\($0.id) class '\($0.classCode)' uid \($0.uid ?? "none")" }.joined(separator: "; "))
            print("Owned AudioSubDevice objects: " + objects.owned.map { "\($0.id) uid \($0.uid)" }.joined(separator: "; "))
            print("Settable (AudioObjectIsPropertySettable):")
            for r in HALAggregates.settability(of: id) {
                print("  \(r.name) '\(r.code)': " + (r.exists ? (r.settable.map { $0 ? "settable" : "read-only" } ?? "unknown") : "absent"))
            }
            guard let composition = HALAggregates.composition(of: id) else { return fail("composition(of:) returned nil") }
            describe(composition)
            if composition.isPrivate != true { fail("read back as public") }
            if composition.mode != .combine { fail("stacked read back as \(composition.mode)") }
            if composition.subDevices.map(\.uid) != [speakers.uid] { fail("sub-devices read back as \(composition.subDevices.map(\.uid))") }
            print("Drift at creation: asked on, read back " + (composition.subDevice(speakers.uid)?.driftCompensation == true ? "on" : "off"))

            let uid = speakers.uid
            watchedEdits(id, uid)
            edit(id, draft.uid, "Drift correction off", .driftCompensation(subDevice: uid, on: false)) {
                hal.setDriftCompensation(false, subDevice: uid, of: id)
            }
            edit(id, draft.uid, "Drift correction on", .driftCompensation(subDevice: uid, on: true)) {
                hal.setDriftCompensation(true, subDevice: uid, of: id)
            }
            edit(id, draft.uid, "Drift quality high (0x60)", .driftQuality(subDevice: uid, .high)) {
                hal.setDriftQuality(.high, subDevice: uid, of: id)
            }
            edit(id, draft.uid, "Drift quality minimum (0)", .driftQuality(subDevice: uid, .minimum)) {
                hal.setDriftQuality(.minimum, subDevice: uid, of: id)
            }
            edit(id, draft.uid, "Drift correction off again", .driftCompensation(subDevice: uid, on: false)) {
                hal.setDriftCompensation(false, subDevice: uid, of: id)
            }
            edit(id, draft.uid, "Drift on, quality low, before resetting the list", .driftQuality(subDevice: uid, .low)) {
                hal.setDriftCompensation(true, subDevice: uid, of: id) ?? hal.setDriftQuality(.low, subDevice: uid, of: id)
            }
            edit(id, draft.uid, "Full sub-device list = [speakers] (same list)", .subDevices([uid])) {
                hal.setSubDevices([uid], of: id)
            }
            if let after = HALAggregates.composition(of: id)?.subDevice(uid) {
                let kept = after.driftCompensation && after.driftQuality == .low
                print("    drift settings after setting the same list: " + (kept ? "kept" : "reset to drift \(after.driftCompensation ? "on" : "off") \(after.driftQuality.label)"))
            }
            _ = hal.setDriftCompensation(true, subDevice: uid, of: id) ?? hal.setDriftQuality(.low, subDevice: uid, of: id)
            if let before = HALAggregates.composition(of: id) {
                let plan = before.driftSettings(afterSettingSubDevices: [uid], clockDomains: [:])
                edit(id, draft.uid, "Same list again, putting drift settings back", .driftQuality(subDevice: uid, .low)) {
                    hal.setSubDevices([uid], of: id, drift: plan)
                }
                if HALAggregates.composition(of: id)?.subDevice(uid)?.driftCompensation != true { fail("drift not put back after a list change") }
            }
            edit(id, draft.uid, "Drift on, quality medium, before changing the mode", .driftQuality(subDevice: uid, .medium)) {
                hal.setDriftCompensation(true, subDevice: uid, of: id) ?? hal.setDriftQuality(.medium, subDevice: uid, of: id)
            }
            edit(id, draft.uid, "Composition with stacked = 1 (mode change)", .mode(.mirror)) {
                hal.setMode(.mirror, of: id)
            }
            if let c = HALAggregates.composition(of: id) {
                let sub = c.subDevice(uid)
                print("    mode now \(c.mode.label), \(c.outputChannels) out, same object \(c.deviceID == id), "
                      + "drift \(sub?.driftCompensation == true ? "on" : "off") \(sub?.driftQuality.label ?? "?")")
            }
            edit(id, draft.uid, "Composition with stacked = 0 (back)", .mode(.combine)) {
                hal.setMode(.combine, of: id)
            }
            edit(id, draft.uid, "Main sub-device = speakers", .mainSubDevice(uid)) {
                hal.setMainSubDevice(uid, of: id)
            }
            edit(id, draft.uid, "Clock device = speakers (an audio device, not an AudioClockDevice)", .clockDevice(uid)) {
                hal.setClockDevice(uid, of: id)
            }
            edit(id, draft.uid, "Clock device cleared (empty UID)", .clockDevice(nil)) {
                hal.setClockDevice(nil, of: id)
            }
        }
    }

    /// Whether HALAggregateMonitor hears edits by itself, through the HAL's property listeners,
    /// without being asked to read again. This is the app's path for changes made elsewhere.
    static func watchedEdits(_ id: DeviceID, _ uid: String) {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var reads = 0
            var latest: AggregateComposition?
        }
        let seen = Seen()
        let monitor = HALAggregateMonitor { _, compositions in
            seen.lock.lock()
            seen.reads += 1
            seen.latest = compositions.first
            seen.lock.unlock()
        }
        defer { monitor.stop() }
        monitor.track([id])
        _ = poll(seconds: 1) { seen.lock.withLock { seen.reads > 0 } }
        func heard(_ label: String, _ condition: @escaping (AggregateComposition) -> Bool, _ perform: () -> ControlError?) {
            let before = seen.lock.withLock { seen.reads }
            _ = perform()
            let shown = poll(seconds: 1) { seen.lock.withLock { seen.reads > before && seen.latest.map(condition) == true } }
            print("Monitor, \(label): " + (shown.map { "heard it after \(ms($0)) (\(seen.lock.withLock { seen.reads }) reads)" }
                                            ?? "didn't hear it within 1 s; the app reads again after its own changes"))
        }
        heard("drift on", { $0.subDevice(uid)?.driftCompensation == true }) { hal.setDriftCompensation(true, subDevice: uid, of: id) }
        heard("drift quality low", { $0.subDevice(uid)?.driftQuality == .low }) { hal.setDriftQuality(.low, subDevice: uid, of: id) }
        heard("clock device set", { $0.clockDevice != nil }) { hal.setClockDevice(uid, of: id) }
        heard("clock device cleared", { $0.clockDevice == nil }) { hal.setClockDevice(nil, of: id) }
        heard("mode change", { $0.mode == .mirror }) { hal.setMode(.mirror, of: id) }
        heard("mode back", { $0.mode == .combine }) { hal.setMode(.combine, of: id) }
    }

    /// Mirror mode: only checks that "stacked" round-trips and what channel count results.
    static func mirrorPass(_ speakers: AudioDevice) {
        print("\n== Mirror (stacked = 1), automatic drift ==")
        let draft = AggregateDraft(name: "Patchbay self-test mirror", uid: "local.patchbay.selftest.\(UUID().uuidString)",
                                   mode: .mirror, subDeviceUIDs: [speakers.uid])
        withAggregate(draft, driftCorrected: nil) { id in
            guard let composition = HALAggregates.composition(of: id) else { return fail("composition(of:) returned nil") }
            let raw = HALAggregates.rawComposition(of: id)
            print("stacked read back: \(raw?[kAudioAggregateDeviceIsStackedKey] ?? "absent"), "
                  + "\(composition.outputChannels) out \(composition.inputChannels) in")
            if composition.mode != .mirror { fail("stacked = 1 read back as \(composition.mode)") }
            print("Drift with automatic plan (the clock needs none): "
                  + (composition.subDevice(speakers.uid)?.driftCompensation == true ? "on" : "off"))
        }
    }

    /// Creates the aggregate, waits for it to be listed, runs `body`, and destroys it whatever
    /// happens in between.
    static func withAggregate(_ draft: AggregateDraft, driftCorrected: Set<String>?, _ body: (DeviceID) -> Void) {
        let description = HALAggregates.description(of: draft, isPrivate: true, driftCorrected: driftCorrected ?? [])
        guard (description[kAudioAggregateDeviceIsPrivateKey] as? Int) == 1 else {
            return fail("refusing to create: the description isn't private")
        }
        print("Asking for:")
        printPlist(description, indent: "  ")
        let start = Date()
        let id: DeviceID
        switch hal.create(draft, isPrivate: true, driftCorrected: driftCorrected) {
        case .failure(let error): return fail("create failed: \(error.code) \(error.message)")
        case .success(let created): id = created
        }
        defer {
            let asked = Date()
            if let error = hal.destroy(id) { fail("destroy failed: \(error.code) \(error.message)") }
            if let gone = poll(seconds: 3, { HALAggregates.deviceID(forUID: draft.uid) == nil && !listed(draft.uid) }) {
                print("Destroyed: gone from the device list after \(ms(gone)) (asked at +\(ms(asked.timeIntervalSince(start))))")
            } else {
                fail("still listed 3 s after destroy")
            }
        }
        print("Created: object \(id), AudioHardwareCreateAggregateDevice returned after \(ms(Date().timeIntervalSince(start)))")
        if let seen = poll(seconds: 2, { listed(draft.uid) }) {
            print("Listed in kAudioHardwarePropertyDevices for this process after \(ms(seen))")
        } else {
            print("Not in kAudioHardwarePropertyDevices for this process within 2 s")
        }
        if let device = HALReader.snapshot().devices.first(where: { $0.uid == draft.uid }) {
            print("As a device: \(device.name), transport \(device.transport.label), \(device.outputChannels) out \(device.inputChannels) in, "
                  + "\(formatRate(device.nominalRate)), hidden \(device.isHidden)")
        }
        body(id)
    }

    /// One change: what the HAL returned, and whether a fresh read shows it within a second.
    static func edit(_ id: DeviceID, _ uid: String, _ label: String, _ what: AggregateChange.What,
                     _ perform: () -> ControlError?) {
        let change = AggregateChange(what, aggregateUID: uid)
        let error = perform()
        var line = "\(label): " + (error.map { "refused \($0.code) (\($0.message))" } ?? "noErr")
        if error == nil {
            if let seen = poll(seconds: 1, { change.isApplied(listed: true, composition: HALAggregates.composition(of: id)) }) {
                line += ", shows after \(ms(seen))"
            } else {
                let composition = HALAggregates.composition(of: id)
                line += ", NOT applied after 1 s: " + change.whyNotApplied(listed: true, composition: composition, name: "the self-test aggregate")
            }
        }
        print(line)
        if let c = HALAggregates.composition(of: id) { print("    now: " + summary(c)) }
    }

    static func describe(_ c: AggregateComposition) {
        print("Parsed: \(c.name) [\(c.deviceID)] \(c.mode.label), \(c.isPrivate ? "private" : "public"), "
              + "\(c.outputChannels) out \(c.inputChannels) in at \(formatRate(c.sampleRate))")
        print("  clock: \(c.clockName ?? "none") (main \(c.mainSubDeviceUID ?? "none"), clock device \(c.clockDevice?.uid ?? "none"), domain \(c.clockDomain))")
        let pads = c.latencyPads(.output)
        for s in c.subDevices {
            print("  \(s.name): \(s.outputChannels) out \(s.inputChannels) in, latency \(s.outputLatency) out / \(s.inputLatency) in frames, "
                  + "extra \(s.extraOutputLatency)/\(s.extraInputLatency), domain \(s.clockDomain), "
                  + "\(formatRate(s.sampleRate)), role \(c.role(of: s).label), drift \(s.driftCompensation ? "on" : "off") "
                  + "\(s.driftQuality.label), pad \(pads[s.uid].map(String.init) ?? "-"), present \(s.isPresent)")
        }
        let map = c.channelMap(.output).map { ch in
            "\(ch.number)→" + ch.targets.map { "\($0.subDeviceName) \($0.channel)" }.joined(separator: "+")
                + (ch.stereoSide.map { $0 == .left ? " (L)" : " (R)" } ?? "")
        }
        print("  output map: " + map.joined(separator: ", ") + (c.channelMapMatchesDevice(.output) ? "" : " (doesn't match the device's count)"))
        print("  stereo pair reported: " + (c.outputStereoPair.map { "\($0.left), \($0.right)" } ?? "none"))
    }

    static func summary(_ c: AggregateComposition) -> String {
        "main \(c.mainSubDeviceUID ?? "none"), clock device \(c.clockDevice?.uid ?? "none"), "
            + c.subDevices.map { "\($0.name) drift \($0.driftCompensation ? "on" : "off") \($0.driftQuality.label)" }.joined(separator: "; ")
    }

    static func listed(_ uid: String) -> Bool { HALReader.snapshot().devices.contains { $0.uid == uid } }

    /// Polls until `condition` holds, servicing the run loop in case the HAL delivers its
    /// notifications there. Returns the time it took, or nil on timeout.
    static func poll(seconds: TimeInterval, _ condition: () -> Bool) -> TimeInterval? {
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            if condition() { return Date().timeIntervalSince(start) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition() ? Date().timeIntervalSince(start) : nil
    }

    static func ms(_ t: TimeInterval) -> String { "\(Int((t * 1000).rounded())) ms" }

    static func fail(_ message: String) {
        print("  FAIL: \(message)")
        failures.append(message)
    }

    static func printPlist(_ value: Any, indent: String) {
        if let dict = value as? [String: Any] {
            for key in dict.keys.sorted() {
                let v = dict[key]!
                if v is [String: Any] || v is [Any] {
                    print("\(indent)\(key):")
                    printPlist(v, indent: indent + "  ")
                } else {
                    print("\(indent)\(key) = \(v)")
                }
            }
        } else if let array = value as? [Any] {
            for (i, v) in array.enumerated() {
                print("\(indent)[\(i)]")
                printPlist(v, indent: indent + "  ")
            }
        } else {
            print("\(indent)\(value)")
        }
    }

    /// Everything a person or another app could notice, compared device by device.
    static func differences(_ a: RoutingSnapshot, _ b: RoutingSnapshot) -> [String] {
        var out: [String] = []
        for role in DefaultRole.allCases where a.defaultDevice(role) != b.defaultDevice(role) {
            out.append("\(role.label) \(a.defaultDevice(role).map(String.init(describing:)) ?? "none") → "
                       + "\(b.defaultDevice(role).map(String.init(describing:)) ?? "none")")
        }
        let before = Set(a.devices.map(\.uid)), after = Set(b.devices.map(\.uid))
        if before != after { out.append("device list \(before.sorted()) → \(after.sorted())") }
        for d in a.devices {
            guard let e = b.devices.first(where: { $0.uid == d.uid }) else { continue }
            if d.nominalRate != e.nominalRate { out.append("\(d.name) rate \(d.nominalRate) → \(e.nominalRate)") }
            if d.outputVolume != e.outputVolume { out.append("\(d.name) output volume \(String(describing: d.outputVolume)) → \(String(describing: e.outputVolume))") }
            if d.inputVolume != e.inputVolume { out.append("\(d.name) input volume \(String(describing: d.inputVolume)) → \(String(describing: e.inputVolume))") }
            if d.outputMuted != e.outputMuted { out.append("\(d.name) mute \(String(describing: d.outputMuted)) → \(String(describing: e.outputMuted))") }
            if d.hogPID != e.hogPID { out.append("\(d.name) exclusive \(String(describing: d.hogPID)) → \(String(describing: e.hogPID))") }
        }
        return out
    }
}
