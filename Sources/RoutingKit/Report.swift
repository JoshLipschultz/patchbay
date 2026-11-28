import Foundation

/// Why a change the HAL refused didn't happen, in words a person can act on.
public struct ControlError: Error, Sendable, Hashable {
    public var code: String
    public var message: String

    public init(statusFourCC code: String) {
        self.code = code
        switch code {
        case "!hog": message = "Another app has exclusive use of this device, so only it can change this."
        case "nope": message = "The device doesn't allow this change."
        case "unop": message = "The device doesn't support this."
        case "!dat": message = "The device doesn't support that format."
        case "!dev", "!obj": message = "The device is no longer available."
        case "stop": message = "The audio system isn't running."
        default: message = "The change failed (\(code))."
        }
    }
}

/// A plain-text view of a snapshot, for the dump tool and for bug reports.
public enum TextReport {
    public static func render(_ s: RoutingSnapshot) -> String {
        let groups = AppGrouping.groups(in: s)
        var lines: [String] = []
        func owner(_ pid: Int32) -> String { AppGrouping.name(ofPID: pid, in: s) ?? "pid \(pid)" }

        lines.append("Devices")
        for d in s.devices {
            var roles: [String] = []
            if d.id == s.defaultOutput { roles.append("default output") }
            if d.id == s.defaultSystemOutput { roles.append("alerts") }
            if d.id == s.defaultInput { roles.append("default input") }
            var line = "  [\(d.id)] \(d.name) · \(d.transport.label) · \(d.outputChannels) out \(d.inputChannels) in"
            line += " · \(formatRate(d.nominalRate))"
            if let f = d.outputFormat ?? d.inputFormat { line += " · \(f.sampleType)" }
            if let pid = d.hogPID { line += " · exclusive: \(owner(pid)) (pid \(pid))" }
            if d.isRunningSomewhere { line += " · running" }
            if d.isHidden { line += " · hidden" }
            if !roles.isEmpty { line += " · " + roles.joined(separator: ", ") }
            lines.append(line)
        }

        let active = groups.filter(\.isActive)
        lines.append("")
        lines.append("Apps: \(groups.count) from \(s.processes.count) processes, \(active.count) active")
        for g in active {
            var parts: [String] = []
            if g.isPlaying {
                let names = g.outputDevices.compactMap { s.device($0)?.name }
                parts.append("playing" + (names.isEmpty ? "" : " → " + names.joined(separator: ", ")))
            }
            if g.isRecording {
                let names = g.inputDevices.compactMap { s.device($0)?.name }
                parts.append("recording" + (names.isEmpty ? " ← unlisted device" : " ← " + names.joined(separator: ", ")))
            }
            lines.append("  \(g.name) (\(g.processes.count) process\(g.processes.count == 1 ? "" : "es")): "
                         + parts.joined(separator: "; "))
        }

        let findings = Findings.derive(from: s, groups: groups)
        lines.append("")
        lines.append("Findings: \(findings.isEmpty ? "none" : "")")
        for f in findings {
            lines.append("  [\(f.severity)] \(f.title). \(f.detail)" + (f.fix.map { " Fix: \($0.label)." } ?? ""))
        }
        return lines.joined(separator: "\n")
    }
}
