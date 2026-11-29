import Foundation

// Profiles: saved routing setups that switch on by trigger. Pure logic, so the rules for which
// profile is on and what it changes can be tested on fixtures. The app's ProfileEngine runs it
// on every snapshot and carries out the actions.

/// When a profile turns on by itself.
public enum ProfileActivation: String, Codable, Sendable, Hashable, CaseIterable {
    /// As soon as one of its triggers matches.
    case automatic
    /// Asks first: a matching trigger offers the profile, and the person accepts or dismisses it.
    case suggest
    /// Only when the person turns it on.
    case manual
}

/// What makes a profile apply. A trigger *matches* while its condition holds and *fires* at the
/// moment it starts to match.
public enum ProfileTrigger: Codable, Sendable, Hashable {
    /// A device with this UID is present. Matched by UID because object IDs change across
    /// reboots and reconnection.
    case deviceConnected(uid: String)
    /// An app is running input and output at once, which is what a call looks like to the HAL.
    /// Limited to these app keys (`AppGroup.ruleKey`, a bundle ID) when not empty.
    case call(bundleIDs: [String])
}

/// The default devices a profile wants, as fallback chains of device UIDs: the first device in a
/// chain that's connected wins.
public struct ProfileDevices: Codable, Sendable, Hashable {
    public var output: [String]
    /// Empty means alert sounds follow the output chain, which is what people usually want and
    /// matches how the popover moves both together.
    public var alert: [String]
    public var input: [String]

    public init(output: [String] = [], alert: [String] = [], input: [String] = []) {
        self.output = output
        self.alert = alert
        self.input = input
    }

    /// The chain that decides a default role.
    public func chain(for role: DefaultRole) -> [String] {
        switch role {
        case .output: output
        case .systemOutput: alert.isEmpty ? output : alert
        case .input: input
        }
    }

    public var isEmpty: Bool { output.isEmpty && alert.isEmpty && input.isEmpty }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        output = try c.decodeIfPresent([String].self, forKey: .output) ?? []
        alert = try c.decodeIfPresent([String].self, forKey: .alert) ?? []
        input = try c.decodeIfPresent([String].self, forKey: .input) ?? []
    }
}

public struct Profile: Codable, Sendable, Hashable, Identifiable {
    /// The built-in profile that applies when nothing else does. Fixed, so it survives renames
    /// and reordering in the saved file.
    public static let defaultID = UUID(uuidString: "00000000-0000-0000-0000-00000000DEFA")!

    public var id: UUID
    public var name: String
    public var activation: ProfileActivation
    /// Any one matching is enough.
    public var triggers: [ProfileTrigger]
    public var devices: ProfileDevices
    /// When another app holds a device in a chain exclusively, use the next one. Without it the
    /// default stays where macOS left it, which is none while the held device was the default.
    public var reserve: Bool
    /// Nominal rates to pin, by device UID. Skipped while another app holds the device
    /// exclusively: the HAL only lets the owner change the format then.
    public var rates: [String: Double]
    /// Output volume, 0...1, by device UID.
    public var volumes: [String: Float]
    /// Per-app level, mute and output, by `AppGroup.ruleKey`.
    public var appRules: [String: AppRule]
    /// Display names for the device UIDs and app keys this profile mentions, so it reads well
    /// while they're absent.
    public var names: [String: String]

    public init(id: UUID = UUID(), name: String, activation: ProfileActivation = .automatic,
                triggers: [ProfileTrigger] = [], devices: ProfileDevices = ProfileDevices(), reserve: Bool = false,
                rates: [String: Double] = [:], volumes: [String: Float] = [:], appRules: [String: AppRule] = [:],
                names: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.activation = activation
        self.triggers = triggers
        self.devices = devices
        self.reserve = reserve
        self.rates = rates
        self.volumes = volumes
        self.appRules = appRules
        self.names = names
    }

    /// Missing keys get defaults, so a file written by an older or newer build still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Profile"
        activation = (try? c.decodeIfPresent(ProfileActivation.self, forKey: .activation)) ?? .manual
        triggers = (try? c.decodeIfPresent([ProfileTrigger].self, forKey: .triggers)) ?? []
        devices = try c.decodeIfPresent(ProfileDevices.self, forKey: .devices) ?? ProfileDevices()
        reserve = try c.decodeIfPresent(Bool.self, forKey: .reserve) ?? false
        rates = try c.decodeIfPresent([String: Double].self, forKey: .rates) ?? [:]
        volumes = try c.decodeIfPresent([String: Float].self, forKey: .volumes) ?? [:]
        appRules = try c.decodeIfPresent([String: AppRule].self, forKey: .appRules) ?? [:]
        names = try c.decodeIfPresent([String: String].self, forKey: .names) ?? [:]
    }

    public static func makeDefault() -> Profile {
        Profile(id: defaultID, name: "Default", activation: .automatic)
    }

    public var isDefault: Bool { id == Self.defaultID }

    /// Whether its triggers are looked at. Default has none; manual profiles ignore theirs.
    public var canTrigger: Bool { !isDefault && activation != .manual && !triggers.isEmpty }

    /// A name for a device UID or app key: the live one when present, else the one saved here.
    public func displayName(_ key: String, in snapshot: RoutingSnapshot, groups: [AppGroup] = []) -> String {
        snapshot.devices.first { $0.uid == key }?.name
            ?? groups.first { $0.ruleKey == key }?.name
            ?? names[key] ?? key
    }

    /// A profile holding what's in effect now: the current defaults, the output's rate, and the
    /// app rules that aren't neutral. An external output or input becomes its trigger, since
    /// plugging that device in is usually what the setup is for.
    public static func fromCurrentSetup(_ snapshot: RoutingSnapshot, rules: [String: AppRule],
                                        groups: [AppGroup] = [], name: String? = nil) -> Profile {
        let output = snapshot.device(snapshot.defaultOutput)
        let alert = snapshot.device(snapshot.defaultSystemOutput)
        let input = snapshot.device(snapshot.defaultInput)
        var profile = Profile(name: name ?? "New profile", activation: .manual)
        for device in [output, alert, input].compactMap({ $0 }) { profile.names[device.uid] = device.name }
        if let output {
            profile.devices.output = [output.uid]
            profile.rates[output.uid] = output.nominalRate
        }
        if let alert, alert.id != output?.id { profile.devices.alert = [alert.uid] }
        if let input { profile.devices.input = [input.uid] }
        for (key, rule) in rules where !rule.isNeutral {
            profile.appRules[key] = rule
            if let group = groups.first(where: { $0.ruleKey == key }) { profile.names[key] = group.name }
        }
        let fixed: Set<Transport> = [.builtIn, .virtual, .aggregate, .unknown]
        if let external = [output, input].compactMap({ $0 }).first(where: { !fixed.contains($0.transport) }) {
            profile.triggers = [.deviceConnected(uid: external.uid)]
            profile.activation = .automatic
            if name == nil { profile.name = external.name }
        }
        return profile
    }
}

/// The saved profiles, highest priority first. Default is always there, always last, and can't be
/// removed: it's what applies when nothing else does.
public struct ProfileLibrary: Codable, Sendable, Hashable {
    public var version = 1
    public private(set) var profiles: [Profile]

    public init(profiles: [Profile] = []) {
        self.profiles = profiles
        normalize()
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        profiles = try c.decodeIfPresent([Profile].self, forKey: .profiles) ?? []
        normalize()
    }

    public static func decode(_ data: Data) throws -> ProfileLibrary {
        try JSONDecoder().decode(ProfileLibrary.self, from: data)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Exactly one Default, at the end, and no repeated IDs.
    private mutating func normalize() {
        var seen = Set<UUID>()
        var others: [Profile] = []
        var builtIn: Profile?
        for p in profiles where seen.insert(p.id).inserted {
            if p.isDefault { builtIn = p } else { others.append(p) }
        }
        var base = builtIn ?? Profile.makeDefault()
        // Default has no triggers of its own and always qualifies.
        base.triggers = []
        base.activation = .automatic
        profiles = others + [base]
    }

    public func profile(_ id: UUID?) -> Profile? {
        guard let id else { return nil }
        return profiles.first { $0.id == id }
    }

    public mutating func insert(_ profile: Profile, at index: Int = 0) {
        guard !profile.isDefault, !profiles.contains(where: { $0.id == profile.id }) else { return }
        profiles.insert(profile, at: max(0, min(index, profiles.count - 1)))
    }

    public mutating func update(_ profile: Profile) {
        guard let i = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[i] = profile
        normalize()
    }

    public mutating func remove(_ id: UUID) {
        guard id != Profile.defaultID else { return }
        profiles.removeAll { $0.id == id }
    }

    /// Reorders the profiles above Default, with the offsets SwiftUI's `onMove` passes.
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var others = Array(profiles.dropLast())
        let valid = source.filter { $0 < others.count }
        let moving = valid.map { others[$0] }
        let destination = min(destination, others.count) - valid.filter { $0 < destination }.count
        for i in valid.sorted(by: >) { others.remove(at: i) }
        others.insert(contentsOf: moving, at: max(0, min(destination, others.count)))
        profiles = others + [profiles[profiles.count - 1]]
    }

    /// "Studio DAC", or "Studio DAC 2" when that's taken.
    public func uniqueName(_ base: String) -> String {
        let taken = Set(profiles.map(\.name))
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }
}

// MARK: Triggers

extension ProfileTrigger {
    public func isMet(in snapshot: RoutingSnapshot, groups: [AppGroup]) -> Bool {
        switch self {
        case .deviceConnected(let uid): snapshot.devices.contains { $0.uid == uid }
        case .call: callingApp(in: snapshot, groups: groups) != nil
        }
    }

    /// The app on a call. Judged per app rather than per process, since helpers often split input
    /// and output between them. Patchbay itself is left out: its taps run input and output too.
    /// System services and command-line tools aren't calls.
    public func callingApp(in snapshot: RoutingSnapshot, groups: [AppGroup]) -> AppGroup? {
        guard case .call(let bundleIDs) = self else { return nil }
        return groups.first { g in
            (g.kind == .app || g.kind == .sharedService) && g.isPlaying && g.isRecording
                && !g.pids.contains(snapshot.ownPID)
                && (bundleIDs.isEmpty || g.ruleKey.map(bundleIDs.contains) == true)
        }
    }

    /// For the editor: "Studio DAC connects", "Zoom is on a call".
    public func label(_ name: (String) -> String) -> String {
        switch self {
        case .deviceConnected(let uid): "\(name(uid)) connects"
        case .call(let ids): "\(Self.apps(ids, name)) is on a call"
        }
    }

    /// While it matches: "Studio DAC is connected".
    func whileLabel(_ name: (String) -> String) -> String {
        switch self {
        case .deviceConnected(let uid): "\(name(uid)) is connected"
        case .call(let ids): "\(Self.apps(ids, name).lowercasedFirstIfAny) is on a call"
        }
    }

    /// When it fires: "Studio DAC connected", "Zoom started a call".
    func firedLabel(_ name: (String) -> String, in snapshot: RoutingSnapshot, groups: [AppGroup]) -> String {
        switch self {
        case .deviceConnected(let uid): return "\(name(uid)) connected"
        case .call:
            guard let app = callingApp(in: snapshot, groups: groups) else { return "A call started" }
            return "\(app.name) started a call"
        }
    }

    /// When it stops matching: "Studio DAC disconnected", "The call ended".
    func endedLabel(_ name: (String) -> String) -> String {
        switch self {
        case .deviceConnected(let uid): "\(name(uid)) disconnected"
        case .call: "The call ended"
        }
    }

    private static func apps(_ ids: [String], _ name: (String) -> String) -> String {
        let names = ids.map(name)
        switch names.count {
        case 0: return "Any app"
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " or " + names[names.count - 1]
        }
    }
}

fileprivate extension String {
    /// "Any app" becomes "any app" mid-sentence; app names stay as they are.
    var lowercasedFirstIfAny: String { self == "Any app" ? "any app" : self }
}

// MARK: Which profile is on

/// Which profile is on and why, carried from one snapshot to the next.
///
/// The rules: the highest-priority profile with a matching trigger is on (a "suggest" profile only
/// once accepted), and Default when none matches. A choice made by hand holds until the next
/// automatic trigger fires: turning a profile on keeps it on, and changing a default device keeps
/// the active profile but stops it changing anything.
public struct ProfileState: Sendable, Hashable {
    public enum Hold: Sendable, Hashable {
        /// Turned on by hand.
        case profile(UUID)
        /// A default device was changed by hand: the active profile stays and applies nothing.
        case devices
    }

    public private(set) var activeID: UUID?
    public private(set) var hold: Hold?
    /// A "suggest" profile that matches and outranks the active one, waiting for an answer.
    public private(set) var suggestion: UUID?

    private var approved: UUID?
    private var dismissed: Set<UUID> = []
    private var matched: Set<TriggerKey> = []
    private var request: Request?
    private var hasEvaluated = false

    private struct TriggerKey: Sendable, Hashable {
        var profile: UUID
        var trigger: ProfileTrigger
    }

    private enum Request: Sendable, Hashable { case turnOn, accept, resume }

    public init() {}

    /// Whether any of a profile's triggers matched at the last evaluation.
    public func matches(_ id: UUID) -> Bool { matched.contains { $0.profile == id } }

    /// The profiles with a trigger that matched at the last evaluation.
    public var matchingProfiles: Set<UUID> { Set(matched.map(\.profile)) }

    /// Turn a profile on by hand. It stays on until an automatic trigger fires.
    public mutating func turnOn(_ id: UUID) {
        hold = .profile(id)
        approved = nil
        suggestion = nil
        request = .turnOn
    }

    public mutating func acceptSuggestion() {
        guard let id = suggestion else { return }
        approved = id
        dismissed.remove(id)
        hold = nil
        suggestion = nil
        request = .accept
    }

    /// Not now: the profile isn't offered again until its triggers stop matching and fire again.
    public mutating func dismissSuggestion() {
        guard let id = suggestion else { return }
        dismissed.insert(id)
        suggestion = nil
    }

    /// The person changed a default device themselves.
    public mutating func noteManualChange() { hold = .devices }

    /// Let profiles take over again after a manual change.
    public mutating func resume() {
        hold = nil
        request = .resume
    }

    /// Decide which profile is on for this snapshot. `profiles` is in priority order with Default
    /// last, as `ProfileLibrary` keeps it.
    public mutating func evaluate(_ profiles: [Profile], in snapshot: RoutingSnapshot,
                                  groups: [AppGroup]) -> ProfileDecision {
        let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let rank = Dictionary(profiles.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })

        var now = Set<TriggerKey>()
        for p in profiles where p.canTrigger {
            for t in p.triggers where t.isMet(in: snapshot, groups: groups) {
                now.insert(TriggerKey(profile: p.id, trigger: t))
            }
        }
        let fired = now.subtracting(matched), ended = matched.subtracting(now)
        matched = now
        func matching(_ id: UUID) -> Bool { now.contains { $0.profile == id } }

        // Automatic triggers end a hold; a "suggest" trigger only offers its profile.
        let firedAutomatic = fired.filter { byID[$0.profile]?.activation == .automatic }
        let wasHeld = hold != nil
        if !firedAutomatic.isEmpty { hold = nil }
        if case .profile(let id) = hold, byID[id] == nil { hold = nil }
        if let id = approved, !(matching(id) && byID[id]?.activation == .suggest) { approved = nil }
        dismissed = dismissed.filter(matching)

        let previous = activeID
        let automatic = profiles.first { p in
            !p.isDefault && matching(p.id) && (p.activation == .automatic || (p.activation == .suggest && approved == p.id))
        }?.id ?? Profile.defaultID
        let active: UUID
        switch hold {
        case .profile(let id): active = id
        case .devices: active = previous.flatMap { byID[$0] == nil ? nil : $0 } ?? automatic
        case nil: active = automatic
        }
        activeID = active

        let activeRank = rank[active] ?? .max
        suggestion = profiles.first { p in
            p.activation == .suggest && !p.isDefault && p.id != active && p.id != approved
                && matching(p.id) && !dismissed.contains(p.id) && (rank[p.id] ?? .max) < activeRank
        }?.id

        let isFirst = !hasEvaluated
        hasEvaluated = true
        let request = self.request
        self.request = nil
        let firedForActive = fired.contains { $0.profile == active }

        let apply: ProfileDecision.Apply
        if hold == .devices {
            apply = .nothing
        } else if isFirst || active != previous || request != nil || firedForActive || (wasHeld && hold == nil) {
            apply = .everything
        } else {
            apply = .changes
        }

        // Why, for the history. Triggers are taken in the profile's own order, so the answer is stable.
        let activeProfile = byID[active]
        let name = activeProfile?.name ?? "Default"
        func names(_ p: Profile?) -> (String) -> String {
            { key in p?.displayName(key, in: snapshot, groups: groups) ?? key }
        }
        let firedTrigger = activeProfile?.triggers.first { fired.contains(TriggerKey(profile: active, trigger: $0)) }
        let matchingTrigger = activeProfile?.triggers.first { now.contains(TriggerKey(profile: active, trigger: $0)) }
        let previousProfile = previous.flatMap { byID[$0] }
        let endedCause = previous.flatMap { id in
            previousProfile?.triggers.first { ended.contains(TriggerKey(profile: id, trigger: $0)) }
        }.map { $0.endedLabel(names(previousProfile)) }

        var cause = "Patchbay", reason: String
        switch request {
        case .turnOn:
            cause = "You"
            reason = "You turned it on. It stays on until a trigger fires."
        case .accept:
            cause = "You"
            reason = "You accepted the suggestion"
                + (matchingTrigger.map { ". It stays on while \($0.whileLabel(names(activeProfile)))." } ?? ".")
        case .resume:
            cause = "You"
            reason = "You let profiles take over again after a manual change."
        case nil:
            if isFirst, let t = matchingTrigger {
                let condition = t.whileLabel(names(activeProfile))
                cause = condition.capitalizedFirst
                reason = "Patchbay started while \(condition), so \(name) turned on."
            } else if let t = firedTrigger {
                cause = t.firedLabel(names(activeProfile), in: snapshot, groups: groups)
                reason = "\(cause), which turns on \(name)."
            } else if let t = matchingTrigger {
                cause = endedCause ?? cause
                reason = "\(name) applies while \(t.whileLabel(names(activeProfile)))."
            } else {
                cause = endedCause ?? cause
                reason = "No other profile applies now, so \(name) does."
            }
        }

        return ProfileDecision(activeID: active, previousID: previous, isFirst: isFirst, apply: apply,
                               cause: cause, reason: reason)
    }
}

/// The outcome of one evaluation.
public struct ProfileDecision: Sendable, Hashable {
    public enum Apply: Sendable, Hashable {
        /// A default was changed by hand: change nothing until a trigger fires.
        case nothing
        /// Only what the profile now resolves to differently, such as the next device in a chain
        /// after one left. Anything a person changed since stays as they left it.
        case changes
        /// The whole profile: it just turned on, its trigger fired, or the person asked.
        case everything
    }

    public var activeID: UUID
    public var previousID: UUID?
    public var isFirst: Bool
    public var apply: Apply
    /// Who or what turned the profile on, for the history: "Studio DAC connected", "You".
    public var cause: String
    public var reason: String

    public var switched: Bool { activeID != previousID }
}

// MARK: What a profile changes

public enum ProfileAction: Sendable, Hashable {
    case setDefault(DefaultRole, DeviceID)
    case setRate(DeviceID, Double)
    case setVolume(DeviceID, Float)
    case setAppRule(key: String, AppRule)
}

/// One thing a profile sets, used to compare plans.
public enum PlanKey: Sendable, Hashable {
    case defaultDevice(DefaultRole)
    case rate(String)
    case volume(String)
    case appRule(String)
}

/// One line of "When this turns on", with the action behind it when there is one.
public struct PlanStep: Sendable, Hashable {
    public enum Status: Sendable, Hashable { case change, unchanged, skipped }

    public var key: PlanKey
    public var status: Status
    public var text: String
    public var action: ProfileAction?
}

/// What a profile resolves to against one snapshot: the device or value it wants for each thing
/// it sets. Kept between evaluations so only what resolves differently is applied again.
public struct ProfileTargets: Sendable, Hashable {
    public var defaults: [DefaultRole: String] = [:]
    public var rates: [String: Double] = [:]
    public var volumes: [String: Float] = [:]
    public var appRules: [String: AppRule] = [:]

    public init() {}

    func same(as other: ProfileTargets, at key: PlanKey) -> Bool {
        switch key {
        case .defaultDevice(let role): defaults[role] == other.defaults[role]
        case .rate(let uid): rates[uid] == other.rates[uid]
        case .volume(let uid): volumes[uid] == other.volumes[uid]
        case .appRule(let k): appRules[k] == other.appRules[k]
        }
    }
}

public struct ProfilePlan: Sendable, Hashable {
    public var targets: ProfileTargets
    public var steps: [PlanStep]

    /// Everything that differs from the snapshot.
    public var actions: [ProfileAction] { steps.compactMap(\.action) }

    /// Only the actions whose target moved since `applied`. Something the HAL ignored, or a
    /// person changed back, isn't retried until what the profile wants changes.
    public func actions(since applied: ProfileTargets?) -> [ProfileAction] {
        guard let applied else { return actions }
        return steps.filter { !targets.same(as: applied, at: $0.key) }.compactMap(\.action)
    }

    /// The lines that say what will change, for "When this turns on".
    public var preview: [String] { steps.map(\.text) }
}

public enum ProfilePlanner {
    /// Resolve a profile against a snapshot.
    ///
    /// - Parameters:
    ///   - rules: the app rules in effect now, by app key.
    ///   - previous: the profile that was on, so the app rules it set that this one doesn't go
    ///     back to neutral. Pass the earlier version of the same profile after an edit.
    public static func plan(_ profile: Profile, in snapshot: RoutingSnapshot, rules: [String: AppRule] = [:],
                            leaving previous: Profile? = nil, groups: [AppGroup]? = nil) -> ProfilePlan {
        let groups = groups ?? AppGrouping.groups(in: snapshot)
        var steps: [PlanStep] = []
        var targets = ProfileTargets()
        let names = (previous?.names ?? [:]).merging(profile.names) { _, new in new }
        func name(_ key: String) -> String {
            snapshot.devices.first { $0.uid == key }?.name ?? groups.first { $0.ruleKey == key }?.name ?? names[key] ?? key
        }
        func device(_ uid: String) -> AudioDevice? { snapshot.devices.first { $0.uid == uid } }
        func otherOwner(_ d: AudioDevice) -> Int32? { d.hogPID.flatMap { $0 == snapshot.ownPID ? nil : $0 } }
        func ownerName(_ pid: Int32) -> String { AppGrouping.name(ofPID: pid, in: snapshot) ?? "pid \(pid)" }
        func percent(_ v: Float) -> String { "\(Int((v * 100).rounded()))%" }
        func sortedKeys<V>(_ d: [String: V]) -> [String] {
            d.keys.sorted { (name($0), $0) < (name($1), $1) }
        }

        // Default devices: the first device in each chain that's connected and can take the role.
        for role in [DefaultRole.output, .systemOutput, .input] {
            let chain = profile.devices.chain(for: role)
            guard !chain.isEmpty else { continue }
            let key = PlanKey.defaultDevice(role)
            let label = role.label.capitalizedFirst
            let current = snapshot.device(snapshot.defaultDevice(role))
            let currentName = current?.name ?? "none"
            var passedOver: [String] = []
            var chosen: AudioDevice?
            for uid in chain {
                guard let d = device(uid), canFill(role, with: d) else { continue }
                if profile.reserve, let owner = otherOwner(d) {
                    passedOver.append("\(ownerName(owner)) has exclusive use of \(d.name)")
                    continue
                }
                chosen = d
                break
            }
            guard let d = chosen else {
                let why = !passedOver.isEmpty ? passedOver.joined(separator: "; ")
                    : chain.count == 1 ? "\(name(chain[0])) isn't connected"
                    : "none of \(chain.map(name).joined(separator: ", ")) is connected"
                steps.append(PlanStep(key: key, status: .skipped, text: "\(label) stays on \(currentName): \(why)"))
                continue
            }
            // Without reserve a held device still wins, but asking the HAL to make it the default
            // returns success and changes nothing, so there's nothing to do.
            if let owner = otherOwner(d) {
                steps.append(PlanStep(key: key, status: .skipped,
                                      text: "\(label): can't use \(d.name) while \(ownerName(owner)) has exclusive use"))
                continue
            }
            targets.defaults[role] = d.uid
            let note = passedOver.isEmpty ? "" : " (\(passedOver.joined(separator: "; ")))"
            if current?.id == d.id {
                steps.append(PlanStep(key: key, status: .unchanged, text: "\(label) stays on \(d.name)\(note)"))
            } else {
                steps.append(PlanStep(key: key, status: .change, text: "\(label): \(currentName) → \(d.name)\(note)",
                                      action: .setDefault(role, d.id)))
            }
        }

        for uid in sortedKeys(profile.rates) {
            let rate = profile.rates[uid]!
            let key = PlanKey.rate(uid)
            guard let d = device(uid) else {
                steps.append(PlanStep(key: key, status: .skipped, text: "\(name(uid)) rate: \(formatRate(rate)) when it connects"))
                continue
            }
            if let owner = otherOwner(d) {
                steps.append(PlanStep(key: key, status: .skipped,
                                      text: "\(d.name) rate: skipped while \(ownerName(owner)) has exclusive use"))
                continue
            }
            guard d.availableRates.isEmpty || d.availableRates.contains(rate) else {
                steps.append(PlanStep(key: key, status: .skipped, text: "\(d.name) rate: \(formatRate(rate)) isn't available"))
                continue
            }
            targets.rates[uid] = rate
            if d.nominalRate == rate {
                steps.append(PlanStep(key: key, status: .unchanged, text: "\(d.name) rate stays at \(formatRate(rate))"))
            } else {
                steps.append(PlanStep(key: key, status: .change,
                                      text: "\(d.name) rate: \(formatRate(d.nominalRate)) → \(formatRate(rate))",
                                      action: .setRate(d.id, rate)))
            }
        }

        for uid in sortedKeys(profile.volumes) {
            let volume = max(0, min(1, profile.volumes[uid]!))
            let key = PlanKey.volume(uid)
            guard let d = device(uid) else {
                steps.append(PlanStep(key: key, status: .skipped, text: "\(name(uid)) volume: \(percent(volume)) when it connects"))
                continue
            }
            guard let now = d.outputVolume else {
                steps.append(PlanStep(key: key, status: .skipped, text: "\(d.name) volume: it has no volume control"))
                continue
            }
            targets.volumes[uid] = volume
            if abs(now - volume) < 0.005 {
                steps.append(PlanStep(key: key, status: .unchanged, text: "\(d.name) volume stays at \(percent(volume))"))
            } else {
                steps.append(PlanStep(key: key, status: .change, text: "\(d.name) volume: \(percent(now)) → \(percent(volume))",
                                      action: .setVolume(d.id, volume)))
            }
        }

        // App rules. Ones the previous profile set and this one doesn't go back to neutral, so a
        // profile's mute doesn't outlive it.
        var wanted = profile.appRules
        for key in (previous?.appRules ?? [:]).keys where wanted[key] == nil { wanted[key] = .neutral }
        func describe(_ rule: AppRule) -> String {
            var parts: [String] = []
            if rule.muted { parts.append("muted") } else if rule.volume < 1 { parts.append("at \(percent(rule.volume))") }
            if let uid = rule.outputDeviceUID { parts.append("on \(name(uid))") }
            return parts.isEmpty ? "normal" : parts.joined(separator: " ")
        }
        for key in sortedKeys(wanted) {
            let target = wanted[key]!
            let current = rules[key] ?? .neutral
            targets.appRules[key] = target
            if current == target {
                // Nothing to say about an app that stays normal.
                if profile.appRules[key] != nil {
                    steps.append(PlanStep(key: .appRule(key), status: .unchanged, text: "\(name(key)) stays \(describe(target))"))
                }
            } else {
                steps.append(PlanStep(key: .appRule(key), status: .change,
                                      text: "\(name(key)): \(describe(current)) → \(describe(target))",
                                      action: .setAppRule(key: key, target)))
            }
        }

        return ProfilePlan(targets: targets, steps: steps)
    }

    /// Whether a person changed a default device between two snapshots: a default moved and
    /// nothing explains it. Uses the same attribution as the history, crediting only the changes
    /// the profile engine asked for. So macOS replacing a device that left, and an app taking
    /// exclusive use, don't count; the popover, Control Center and Sound settings do.
    public static func defaultsChangedByHand(from old: RoutingSnapshot, to new: RoutingSnapshot,
                                             engineChanges: [OwnChange]) -> Bool {
        guard DefaultRole.allCases.contains(where: { old.defaultDevice($0) != new.defaultDevice($0) }) else { return false }
        return EventDeriver.diff(from: old, to: new, ownChanges: engineChanges)
            .contains { $0.kind == .defaults && $0.cause == nil }
    }
}

extension ProfilePlanner {
    /// Whether the HAL lets a device fill a default role, so it can stand in a chain for it.
    public static func canFill(_ role: DefaultRole, with d: AudioDevice) -> Bool {
        switch role {
        case .output: d.hasOutput && d.canBeDefaultOutput
        case .systemOutput: d.hasOutput && d.canBeDefaultSystemOutput
        case .input: d.hasInput && d.canBeDefaultInput
        }
    }

    /// The rules the engine set that are still as it set them. One that differs was changed by
    /// someone else since, so it's no longer the profile's to undo, even if it's later set back to
    /// the same value by hand.
    public static func stillApplied(_ applied: [String: AppRule],
                                    currentRule: (String) -> AppRule) -> [String: AppRule] {
        applied.filter { currentRule($0.key) == $0.value }
    }

    /// App rules a profile set and hadn't set back when Patchbay quit, settled once at the next
    /// launch. Each one the active profile doesn't set goes back to neutral if it's still what the
    /// profile set; one changed since is the person's now, so it stays. Either way it's no longer
    /// tracked, so setting it to the same value by hand later doesn't make a launch reset it.
    ///
    /// - Returns: the keys to set to neutral, and what is still tracked.
    public static func settleLeftovers(applied: [String: AppRule], active: Profile,
                                       currentRule: (String) -> AppRule) -> (reset: [String], applied: [String: AppRule]) {
        var reset: [String] = []
        var stillApplied = applied
        for (key, rule) in applied where active.appRules[key] == nil {
            if currentRule(key) == rule { reset.append(key) }
            stillApplied[key] = nil
        }
        return (reset.sorted(), stillApplied)
    }
}

fileprivate extension String {
    /// "default output" becomes "Default output".
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
