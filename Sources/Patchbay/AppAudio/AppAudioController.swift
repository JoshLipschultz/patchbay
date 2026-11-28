import Foundation
import Observation
import RoutingKit

/// Per-app volume, mute and rerouting, applied with process taps.
///
/// STUB from the foundation pass: rules are stored but not applied. The taps workstream replaces
/// the body of this class (keeping this interface) and owns this folder.
@MainActor
@Observable
final class AppAudioController {
    private(set) var permission: CapturePermission = .notDetermined
    /// Rules by `AppGroup.ruleKey`. Neutral rules are not stored.
    private(set) var rules: [String: AppRule] = [:]

    init(store: RoutingStore, settings: AppSettings) {}

    func rule(for key: String) -> AppRule { rules[key] ?? .neutral }

    func setRule(_ rule: AppRule, for key: String) {
        rules[key] = rule.isNeutral ? nil : rule
    }

    /// Recent peak level of an app's output, 0...1, while it is tapped. Nil when not measured.
    func level(for key: String) -> Float? { nil }
}
