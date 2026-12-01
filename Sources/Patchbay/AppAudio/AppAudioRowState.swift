import Foundation
import RoutingKit

/// What an app row can offer for volume, mute and output, worked out in one place so the window
/// and the popover say the same thing.
struct AppAudioRowState {
    var key: String?
    /// Why the controls are off, in one line. Nil when they work.
    var disabledReason: String?
    /// A line under working controls: a fallback device, a tap that's starting, a failure.
    var note: String?
    var noteIsError = false

    var isEnabled: Bool { key != nil && disabledReason == nil }
}

extension AppAudioController {
    func rowState(for group: AppGroup, snapshot: RoutingSnapshot) -> AppAudioRowState {
        guard let key = group.ruleKey else {
            return AppAudioRowState(key: nil, disabledReason: "No bundle identifier to keep a rule under.")
        }
        var state = AppAudioRowState(key: key)
        if group.pids.contains(snapshot.ownPID) {
            state.disabledReason = TapSkipReason.ownProcess.explanation
        } else if let held = TapPlanner.exclusiveDevice(of: group, in: snapshot) {
            // Known before any rule exists, so the controls are off from the start.
            state.disabledReason = TapSkipReason.holdsDeviceExclusively(deviceName: held.name).explanation
        } else if let reason = skipReason(for: key) {
            if reason.disablesControls { state.disabledReason = reason.explanation } else { state.note = reason.explanation }
        } else if case .failed(let message)? = status(for: key) {
            state.note = message
            state.noteIsError = true
        } else if let plan = tapPlan(for: key), !plan.mutesApp {
            // A tap that only listens: the rule waits until Patchbay can hear the app.
            state.note = permission == .denied
                ? "Mute works, but volume and output need System Audio Recording."
                : "Applies once Patchbay hears the app play."
        } else if let plan = tapPlan(for: key), plan.requestedDeviceMissing {
            state.note = "The chosen output isn't connected, so it plays on \(plan.destinationName)."
        } else if status(for: key) == .starting {
            state.note = "Starting the tap…"
        } else if let device = mutedDestination(of: group, in: snapshot) {
            state.note = "Can't be heard: \(device.name) is muted."
        }
        return state
    }
}
