import Foundation

/// A change the person can make with one click to resolve a finding.
public enum Fix: Sendable, Hashable {
    case setDefault(DefaultRole, DeviceID, deviceName: String)

    public var label: String {
        switch self {
        case .setDefault(.output, _, let name): "Send other apps to \(name)"
        case .setDefault(.systemOutput, _, let name): "Play alerts on \(name)"
        case .setDefault(.input, _, let name): "Use \(name) for input"
        }
    }
}

/// Something about the current routing worth telling the person, derived only from facts the HAL
/// reports for any app.
public struct Finding: Sendable, Hashable, Identifiable {
    public enum Severity: Int, Sendable, Hashable, Comparable {
        case blocking, warning, info
        public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }

    public var id: String
    public var severity: Severity
    public var title: String
    public var detail: String
    public var fix: Fix?
}

public enum Findings {
    public static func derive(from snapshot: RoutingSnapshot, groups: [AppGroup]) -> [Finding] {
        var findings: [Finding] = []

        func ownerName(_ pid: Int32) -> String {
            AppGrouping.name(ofPID: pid, in: snapshot) ?? "pid \(pid)"
        }

        // Exclusive use that affects a default role, in one of two shapes:
        //  - the default device itself is held by another process, so apps that use the default
        //    can't start on it;
        //  - there is no default at all while a device for that role is held. Seen on a real Mac:
        //    with the only output held exclusively, the default output went to none, even though
        //    the device still reported it could be the default. The HAL doesn't document this, so
        //    the finding states the two facts side by side rather than a cause.
        let roles: [(role: DefaultRole, held: String, missing: String)] = [
            (.output, "Apps that play to the default output can't start on it.",
             "Apps that play to the default output have nowhere to play."),
            (.systemOutput, "Alert sounds and sound effects can't play.",
             "Alert sounds and sound effects have nowhere to play."),
            (.input, "Apps that record from the default input can't start on it.",
             "Apps that record from the default input have nothing to record from."),
        ]
        var covered: Set<String> = []
        for (role, heldText, missingText) in roles {
            let candidates = role == .input ? snapshot.inputDevices : snapshot.outputDevices
            if let id = snapshot.defaultDevice(role) {
                guard let device = snapshot.device(id), let owner = device.hogPID, owner != snapshot.ownPID else { continue }
                // Alerts usually share the default output; one finding covers both.
                if role == .systemOutput, covered.contains("held:\(id)") { continue }
                covered.insert("held:\(id)")
                let alternative = alternativeDevice(for: role, avoiding: id, in: snapshot)
                findings.append(Finding(
                    id: "exclusive:\(role.rawValue):\(id)", severity: .blocking,
                    title: "\(ownerName(owner)) has exclusive use of \(device.name)",
                    detail: heldText + (alternative == nil ? " There's no other device to move them to." : ""),
                    fix: alternative.map { .setDefault(role, $0.id, deviceName: $0.name) }))
            } else if let held = candidates.first(where: { $0.hogPID != nil && $0.hogPID != snapshot.ownPID }),
                      let owner = held.hogPID {
                if role == .systemOutput, covered.contains("missing:\(held.id)") { continue }
                covered.insert("missing:\(held.id)")
                let alternative = alternativeDevice(for: role, avoiding: held.id, in: snapshot)
                let noun = role == .systemOutput ? "alert output" : role.label
                findings.append(Finding(
                    id: "missing-while-held:\(role.rawValue)", severity: .blocking,
                    title: "There's no \(noun) while \(ownerName(owner)) has exclusive use of \(held.name)",
                    detail: missingText + (alternative == nil
                        ? " No other device can take over, so this lasts until \(ownerName(owner)) lets go."
                        : ""),
                    fix: alternative.map { .setDefault(role, $0.id, deviceName: $0.name) }))
            } else if !candidates.isEmpty, role != .systemOutput {
                findings.append(Finding(
                    id: "nodefault:\(role.rawValue)", severity: .warning,
                    title: "There's no \(role.label)",
                    detail: "macOS hasn't picked a device for this role.",
                    fix: candidates.first.map { .setDefault(role, $0.id, deviceName: $0.name) }))
            }
        }

        // Processes recording from something outside the public device list.
        // Patchbay itself records from its private tap aggregates, which the snapshot leaves out.
        for group in groups where group.isRecordingFromUnlistedDevice && !group.pids.contains(snapshot.ownPID) {
            findings.append(Finding(
                id: "unlisted-input:\(group.id)", severity: .info,
                title: "\(group.name) is recording from a device that isn't listed",
                detail: "It runs input, but none of the devices it uses are in the public device list, "
                    + "so its source can't be shown.",
                fix: nil))
        }

        return findings.sorted { $0.severity < $1.severity }
    }

    /// The device to move a role to: one that isn't the blocked one, isn't held exclusively by
    /// anyone, and has the right direction. Prefers built-in devices, which can't disappear.
    static func alternativeDevice(for role: DefaultRole, avoiding blocked: DeviceID,
                                  in snapshot: RoutingSnapshot) -> AudioDevice? {
        let candidates = (role == .input ? snapshot.inputDevices : snapshot.outputDevices)
            .filter { $0.id != blocked && $0.hogPID == nil && $0.transport != .aggregate }
        return candidates.first { $0.transport == .builtIn } ?? candidates.first
    }
}
