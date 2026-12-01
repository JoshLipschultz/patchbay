import Foundation

/// A HAL audio object ID for a device. Only valid until the next reboot: code that persists a
/// device stores its `uid` instead.
public struct DeviceID: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let raw: UInt32
    public init(_ raw: UInt32) { self.raw = raw }
    public static func < (a: DeviceID, b: DeviceID) -> Bool { a.raw < b.raw }
    public var description: String { "\(raw)" }
}

public enum Transport: String, Sendable, Hashable {
    case builtIn, usb, bluetooth, bluetoothLE, hdmi, displayPort, airPlay, aggregate, virtual
    case thunderbolt, pci, fireWire, avb, continuityCapture, remote, unknown

    /// From the HAL's four-character transport code, such as "bltn" or "usb ".
    public init(fourCC: String) {
        switch fourCC {
        case "bltn": self = .builtIn
        case "usb ": self = .usb
        case "blue": self = .bluetooth
        case "blea": self = .bluetoothLE
        case "hdmi": self = .hdmi
        case "dprt": self = .displayPort
        case "airp": self = .airPlay
        case "grup": self = .aggregate
        case "virt": self = .virtual
        case "thun": self = .thunderbolt
        case "pci ": self = .pci
        case "1394": self = .fireWire
        case "eavb": self = .avb
        case "ccwd", "ccwl": self = .continuityCapture
        case "rscr", "rstr": self = .remote
        default: self = .unknown
        }
    }

    public var label: String {
        switch self {
        case .builtIn: "Built-in"
        case .usb: "USB"
        case .bluetooth: "Bluetooth"
        case .bluetoothLE: "Bluetooth LE"
        case .hdmi: "HDMI"
        case .displayPort: "DisplayPort"
        case .airPlay: "AirPlay"
        case .aggregate: "Aggregate"
        case .virtual: "Virtual"
        case .thunderbolt: "Thunderbolt"
        case .pci: "PCI"
        case .fireWire: "FireWire"
        case .avb: "AVB"
        case .continuityCapture: "Continuity"
        case .remote: "Remote"
        case .unknown: "Unknown"
        }
    }
}

/// The format a stream uses on the wire (the HAL's physical format).
public struct StreamFormat: Sendable, Hashable {
    public var channels: Int
    public var bitsPerChannel: Int
    public var isFloat: Bool
    public var isNonMixable: Bool
    public var sampleRate: Double

    public init(channels: Int, bitsPerChannel: Int, isFloat: Bool, isNonMixable: Bool, sampleRate: Double) {
        self.channels = channels
        self.bitsPerChannel = bitsPerChannel
        self.isFloat = isFloat
        self.isNonMixable = isNonMixable
        self.sampleRate = sampleRate
    }

    /// "Float32", "Int24", or "Int24, non-mixable".
    public var sampleType: String {
        let base = (isFloat ? "Float" : "Int") + "\(bitsPerChannel)"
        return isNonMixable ? base + ", non-mixable" : base
    }
}

/// A range from the HAL's list of available nominal rates. Most devices list single rates
/// (min == max); some list a continuous range.
public struct RateRange: Sendable, Hashable {
    public var min: Double
    public var max: Double
    public init(min: Double, max: Double) { self.min = min; self.max = max }

    public static let commonRates: [Double] = [
        8_000, 11_025, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000,
        88_200, 96_000, 176_400, 192_000, 352_800, 384_000,
    ]

    /// The rates to offer in a picker: each single rate, plus the common rates inside any
    /// continuous range. Sorted, without duplicates.
    public static func expand(_ ranges: [RateRange]) -> [Double] {
        var rates = Set<Double>()
        for r in ranges {
            if r.min == r.max {
                rates.insert(r.min)
            } else {
                for c in commonRates where c >= r.min && c <= r.max { rates.insert(c) }
            }
        }
        return rates.sorted()
    }
}

public struct AudioDevice: Sendable, Hashable, Identifiable {
    public var id: DeviceID
    public var uid: String
    public var name: String
    public var manufacturer: String
    public var transport: Transport
    public var outputChannels: Int
    public var inputChannels: Int
    public var nominalRate: Double
    public var availableRates: [Double]
    /// The pid of the process with exclusive (hog mode) access, or nil when the device is shared.
    public var hogPID: Int32?
    public var isRunningSomewhere: Bool
    public var outputVolume: Float?
    public var outputMuted: Bool?
    /// Whether the HAL lets an app change the mute above.
    public var canSetOutputMute: Bool
    public var inputVolume: Float?
    public var outputFormat: StreamFormat?
    public var inputFormat: StreamFormat?
    public var bufferFrames: UInt32?
    public var isHidden: Bool
    /// The HAL's own statement of which default roles this device may fill. Note that a device
    /// can say yes and still not be the default: on a real Mac the default output went to none
    /// while another app held the only output exclusively, with this still reporting yes.
    public var canBeDefaultOutput: Bool
    public var canBeDefaultInput: Bool
    public var canBeDefaultSystemOutput: Bool

    public init(
        id: DeviceID, uid: String, name: String, manufacturer: String = "", transport: Transport,
        outputChannels: Int, inputChannels: Int, nominalRate: Double, availableRates: [Double],
        hogPID: Int32? = nil, isRunningSomewhere: Bool = false, outputVolume: Float? = nil,
        outputMuted: Bool? = nil, canSetOutputMute: Bool = false, inputVolume: Float? = nil, outputFormat: StreamFormat? = nil,
        inputFormat: StreamFormat? = nil, bufferFrames: UInt32? = nil, isHidden: Bool = false,
        canBeDefaultOutput: Bool? = nil, canBeDefaultInput: Bool? = nil, canBeDefaultSystemOutput: Bool? = nil
    ) {
        self.canBeDefaultOutput = canBeDefaultOutput ?? (outputChannels > 0)
        self.canBeDefaultInput = canBeDefaultInput ?? (inputChannels > 0)
        self.canBeDefaultSystemOutput = canBeDefaultSystemOutput ?? (outputChannels > 0)
        self.id = id
        self.uid = uid
        self.name = name
        self.manufacturer = manufacturer
        self.transport = transport
        self.outputChannels = outputChannels
        self.inputChannels = inputChannels
        self.nominalRate = nominalRate
        self.availableRates = availableRates
        self.hogPID = hogPID
        self.isRunningSomewhere = isRunningSomewhere
        self.outputVolume = outputVolume
        self.outputMuted = outputMuted
        self.canSetOutputMute = canSetOutputMute
        self.inputVolume = inputVolume
        self.outputFormat = outputFormat
        self.inputFormat = inputFormat
        self.bufferFrames = bufferFrames
        self.isHidden = isHidden
    }

    public var hasOutput: Bool { outputChannels > 0 }
    public var hasInput: Bool { inputChannels > 0 }

    /// The IO buffer in milliseconds at the current rate.
    public var bufferMilliseconds: Double? {
        guard let bufferFrames, nominalRate > 0 else { return nil }
        return Double(bufferFrames) / nominalRate * 1000
    }
}

/// One client process of the audio system, as the HAL reports it (macOS 14 and later).
public struct AudioProcess: Sendable, Hashable, Identifiable {
    /// The HAL's process object ID.
    public var objectID: UInt32
    public var pid: Int32
    public var bundleID: String?
    public var executablePath: String?
    /// The outermost .app bundle the executable lives in, if any. Helpers inside an app
    /// resolve to the app itself.
    public var appBundlePath: String?
    /// The display name from that bundle's Info.plist.
    public var appName: String?
    /// The bundle identifier of that outermost app, which helpers share. App rules key on it.
    public var appBundleID: String?
    public var isRunningInput: Bool
    public var isRunningOutput: Bool
    public var inputDevices: [DeviceID]
    public var outputDevices: [DeviceID]

    public var id: UInt32 { objectID }

    public init(
        objectID: UInt32, pid: Int32, bundleID: String?, executablePath: String?,
        appBundlePath: String? = nil, appName: String? = nil, appBundleID: String? = nil,
        isRunningInput: Bool = false, isRunningOutput: Bool = false, inputDevices: [DeviceID] = [],
        outputDevices: [DeviceID] = []
    ) {
        self.objectID = objectID
        self.pid = pid
        self.bundleID = bundleID
        self.executablePath = executablePath
        self.appBundlePath = appBundlePath
        self.appName = appName
        self.appBundleID = appBundleID
        self.isRunningInput = isRunningInput
        self.isRunningOutput = isRunningOutput
        self.inputDevices = inputDevices
        self.outputDevices = outputDevices
    }
}

public enum DefaultRole: String, Sendable, Hashable, CaseIterable {
    case output, input, systemOutput

    public var label: String {
        switch self {
        case .output: "default output"
        case .input: "default input"
        case .systemOutput: "alert sound output"
        }
    }
}

/// Everything the routing layer knows at one moment.
public struct RoutingSnapshot: Sendable {
    public var devices: [AudioDevice]
    public var processes: [AudioProcess]
    public var defaultOutput: DeviceID?
    public var defaultInput: DeviceID?
    public var defaultSystemOutput: DeviceID?
    /// The pid of the process that took the snapshot, so its own changes can be told apart.
    public var ownPID: Int32
    public var takenAt: Date

    public init(
        devices: [AudioDevice], processes: [AudioProcess], defaultOutput: DeviceID?,
        defaultInput: DeviceID?, defaultSystemOutput: DeviceID?, ownPID: Int32, takenAt: Date = Date()
    ) {
        self.devices = devices
        self.processes = processes
        self.defaultOutput = defaultOutput
        self.defaultInput = defaultInput
        self.defaultSystemOutput = defaultSystemOutput
        self.ownPID = ownPID
        self.takenAt = takenAt
    }

    public static let empty = RoutingSnapshot(
        devices: [], processes: [], defaultOutput: nil, defaultInput: nil,
        defaultSystemOutput: nil, ownPID: 0, takenAt: .distantPast)

    public func device(_ id: DeviceID?) -> AudioDevice? {
        guard let id else { return nil }
        return devices.first { $0.id == id }
    }

    public func process(pid: Int32) -> AudioProcess? { processes.first { $0.pid == pid } }

    public func defaultDevice(_ role: DefaultRole) -> DeviceID? {
        switch role {
        case .output: defaultOutput
        case .input: defaultInput
        case .systemOutput: defaultSystemOutput
        }
    }

    public var outputDevices: [AudioDevice] { devices.filter { $0.hasOutput && !$0.isHidden } }
    public var inputDevices: [AudioDevice] { devices.filter { $0.hasInput && !$0.isHidden } }

    /// True when the observable state matches, ignoring when each snapshot was taken.
    public func sameState(as other: RoutingSnapshot) -> Bool {
        devices == other.devices && processes == other.processes
            && defaultOutput == other.defaultOutput && defaultInput == other.defaultInput
            && defaultSystemOutput == other.defaultSystemOutput
    }
}

/// "44.1 kHz", "48 kHz", "176.4 kHz", "22.05 kHz", "11.025 kHz".
public func formatRate(_ rate: Double) -> String {
    let k = rate / 1000
    if k == k.rounded() { return "\(Int(k)) kHz" }
    var digits = String(format: "%.3f", k)
    while digits.hasSuffix("0") { digits.removeLast() }
    return digits + " kHz"
}

/// A HAL four-character code as text: 0x626C746E is "bltn".
public func fourCC(_ value: UInt32) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
    guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return String(value) }
    return String(decoding: bytes, as: UTF8.self)
}
