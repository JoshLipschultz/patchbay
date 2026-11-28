import CoreAudio
import Darwin
import Foundation
import RoutingKit

// The developer property inspector's view of the HAL: the object tree, every property in a
// catalog built from AudioHardware.h and AudioHardwareBase.h, decoded values, and Swift snippets.
// Strictly read-only: nothing here sets a property. Listeners are the only thing it registers.

// MARK: - Catalog

/// A four-character code as the UInt32 the HAL uses: "nsrt" is 0x6E737274.
public func fourCharCode(_ code: String) -> UInt32 {
    code.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
}

/// What a property needs passed in before it can be read. These aren't read blindly: a wrong
/// guess at the input returns an error at best.
public enum HALInput: String, Sendable, Hashable {
    /// A CFString UID or bundle ID as the qualifier.
    case uid
    /// A pid_t as the qualifier.
    case pid
    /// An AudioValueTranslation holding an item ID.
    case translation
    /// A value to convert, passed in the data itself (scalar to decibels and back).
    case value
    /// An IOProc ID, which only the process that made it has.
    case ioProc
}

/// How a property's data is laid out, from the header comment that defines it.
public enum HALValueType: Sendable, Hashable {
    case uint32, flag, fourCC, classID, transport, terminalType, direction, scope, osStatus
    case pid, objectID, objectIDList, uint32List, fourCCList
    case float32, float64, valueRange, valueRangeList
    case string, url, stringArray, dictionary
    case asbd, rangedFormatList, bufferList, channelLayout
    case tapDescription
    /// Needs input before it can be read.
    case needs(HALInput)
    /// Not something an app reads: set-only, notification-only, or an object the reader must
    /// manage (an os_workgroup).
    case notRead(String)
}

public enum HALScope: String, Sendable, Hashable, CaseIterable {
    case global, input, output, playThrough

    public var raw: AudioObjectPropertyScope {
        switch self {
        case .global: kAudioObjectPropertyScopeGlobal
        case .input: kAudioObjectPropertyScopeInput
        case .output: kAudioObjectPropertyScopeOutput
        case .playThrough: kAudioObjectPropertyScopePlayThrough
        }
    }

    public var label: String {
        switch self {
        case .global: "Global"
        case .input: "Input"
        case .output: "Output"
        case .playThrough: "Play-through"
        }
    }

    /// The Swift constant, for snippets.
    public var constantName: String {
        switch self {
        case .global: "kAudioObjectPropertyScopeGlobal"
        case .input: "kAudioObjectPropertyScopeInput"
        case .output: "kAudioObjectPropertyScopeOutput"
        case .playThrough: "kAudioObjectPropertyScopePlayThrough"
        }
    }

    init?(raw: AudioObjectPropertyScope) {
        guard let match = Self.allCases.first(where: { $0.raw == raw }) else { return nil }
        self = match
    }
}

/// One property from the headers: its code, constant name, data type, and where it lives.
public struct HALPropertySpec: Sendable, Hashable {
    /// The four-character code, as written in the header: "nsrt".
    public var code: String
    /// The constant name: "kAudioDevicePropertyNominalSampleRate".
    public var name: String
    public var type: HALValueType
    /// The scopes to look in. Most properties are global; per-direction ones are in input and
    /// output.
    public var scopes: [HALScope]
    /// Also look at each channel (elements 1...n), as for per-channel volume and mute.
    public var perChannel: Bool
    /// Something about the property its value doesn't say, such as that it describes the
    /// reading process rather than the system.
    public var note: String?
    /// Reports settable even while another process holds the device exclusively, when a change
    /// from anyone but the owner fails with '!hog'.
    public var hogSensitive: Bool

    public var selector: AudioObjectPropertySelector { fourCharCode(code) }

    /// "NominalSampleRate", for the table.
    public var shortName: String {
        for prefix in ["kAudioAggregateDeviceProperty", "kAudioEndPointDeviceProperty", "kAudioTransportManagerProperty",
                       "kAudioClockDeviceProperty", "kAudioHardwareProperty", "kAudioSubDeviceProperty",
                       "kAudioSubTapProperty", "kAudioDeviceProperty", "kAudioStreamProperty", "kAudioProcessProperty",
                       "kAudioObjectProperty", "kAudioPlugInProperty", "kAudioControlProperty", "kAudioBoxProperty",
                       "kAudioTapProperty", "kAudioLevelControlProperty", "kAudioBooleanControlProperty",
                       "kAudioSelectorControlProperty", "kAudioSliderControlProperty", "kAudioStereoPanControlProperty"]
        where name.hasPrefix(prefix) {
            return String(name.dropFirst(prefix.count))
        }
        return name
    }
}

public enum HALCatalog {
    private static let io: [HALScope] = [.input, .output]
    private static let perProcess = "Describes the process reading it (here, Patchbay), not the system."

    private static func p(_ code: String, _ name: String, _ type: HALValueType, _ scopes: [HALScope] = [.global],
                          perChannel: Bool = false, note: String? = nil, hogSensitive: Bool = false) -> HALPropertySpec {
        HALPropertySpec(code: code, name: name, type: type, scopes: scopes, perChannel: perChannel, note: note,
                        hogSensitive: hogSensitive)
    }

    /// AudioHardwareBase.h, AudioObject: every object has some of these.
    public static let object: [HALPropertySpec] = [
        p("bcls", "kAudioObjectPropertyBaseClass", .classID),
        p("clas", "kAudioObjectPropertyClass", .classID),
        p("stdv", "kAudioObjectPropertyOwner", .objectID),
        p("lnam", "kAudioObjectPropertyName", .string),
        p("lmod", "kAudioObjectPropertyModelName", .string),
        p("lmak", "kAudioObjectPropertyManufacturer", .string),
        p("lchn", "kAudioObjectPropertyElementName", .string, [.global, .input, .output], perChannel: true),
        p("lccn", "kAudioObjectPropertyElementCategoryName", .string, [.global, .input, .output], perChannel: true),
        p("lcnn", "kAudioObjectPropertyElementNumberName", .string, [.global, .input, .output], perChannel: true),
        p("ownd", "kAudioObjectPropertyOwnedObjects", .objectIDList,
          note: "Read without a qualifier, so it lists objects of every class."),
        p("iden", "kAudioObjectPropertyIdentify", .flag),
        p("snum", "kAudioObjectPropertySerialNumber", .string),
        p("fwvn", "kAudioObjectPropertyFirmwareVersion", .string),
        p("oplg", "kAudioObjectPropertyCreator", .string),
        p("lisa", "kAudioObjectPropertyListenerAdded", .notRead("For drivers: tells an object a listener was added.")),
        p("lisr", "kAudioObjectPropertyListenerRemoved", .notRead("For drivers: tells an object a listener was removed.")),
    ]

    /// AudioHardware.h, the system object.
    public static let system: [HALPropertySpec] = [
        p("dev#", "kAudioHardwarePropertyDevices", .objectIDList),
        p("dIn ", "kAudioHardwarePropertyDefaultInputDevice", .objectID),
        p("dOut", "kAudioHardwarePropertyDefaultOutputDevice", .objectID,
          note: "Reads as none while another app holds the only output exclusively, which the header doesn't say."),
        p("sOut", "kAudioHardwarePropertyDefaultSystemOutputDevice", .objectID),
        p("uidd", "kAudioHardwarePropertyTranslateUIDToDevice", .needs(.uid)),
        p("stmo", "kAudioHardwarePropertyMixStereoToMono", .flag),
        p("plg#", "kAudioHardwarePropertyPlugInList", .objectIDList),
        p("bidp", "kAudioHardwarePropertyTranslateBundleIDToPlugIn", .needs(.uid)),
        p("tmg#", "kAudioHardwarePropertyTransportManagerList", .objectIDList),
        p("tmbi", "kAudioHardwarePropertyTranslateBundleIDToTransportManager", .needs(.uid)),
        p("box#", "kAudioHardwarePropertyBoxList", .objectIDList),
        p("uidb", "kAudioHardwarePropertyTranslateUIDToBox", .needs(.uid)),
        p("clk#", "kAudioHardwarePropertyClockDeviceList", .objectIDList),
        p("uidc", "kAudioHardwarePropertyTranslateUIDToClockDevice", .needs(.uid)),
        p("main", "kAudioHardwarePropertyProcessIsMain", .flag, note: perProcess),
        p("inot", "kAudioHardwarePropertyIsInitingOrExiting", .flag, note: perProcess),
        p("euid", "kAudioHardwarePropertyUserIDChanged", .notRead("Set-only: a process sets it after changing its user ID.")),
        p("pmin", "kAudioHardwarePropertyProcessInputMute", .flag, note: perProcess),
        p("pmut", "kAudioHardwarePropertyProcessIsAudible", .flag, note: perProcess),
        p("slep", "kAudioHardwarePropertySleepingIsAllowed", .flag, note: perProcess),
        p("unld", "kAudioHardwarePropertyUnloadingIsAllowed", .flag, note: perProcess),
        p("hogr", "kAudioHardwarePropertyHogModeIsAllowed", .flag, note: perProcess),
        p("user", "kAudioHardwarePropertyUserSessionIsActiveOrHeadless", .flag),
        p("srst", "kAudioHardwarePropertyServiceRestarted", .uint32,
          note: "Its value means nothing. It changes when coreaudiod restarts, which is what to listen for."),
        p("powh", "kAudioHardwarePropertyPowerHint", .uint32, note: perProcess),
        p("prs#", "kAudioHardwarePropertyProcessObjectList", .objectIDList),
        p("id2p", "kAudioHardwarePropertyTranslatePIDToProcessObject", .needs(.pid)),
        p("tps#", "kAudioHardwarePropertyTapList", .objectIDList,
          note: "Lists only public taps. A private tap is visible only to the process that made it."),
        p("uidt", "kAudioHardwarePropertyTranslateUIDToTap", .needs(.uid)),
    ]

    /// AudioHardwareBase.h, AudioPlugIn.
    public static let plugIn: [HALPropertySpec] = [
        p("piid", "kAudioPlugInPropertyBundleID", .string),
        p("dev#", "kAudioPlugInPropertyDeviceList", .objectIDList),
        p("uidd", "kAudioPlugInPropertyTranslateUIDToDevice", .needs(.uid)),
        p("box#", "kAudioPlugInPropertyBoxList", .objectIDList),
        p("uidb", "kAudioPlugInPropertyTranslateUIDToBox", .needs(.uid)),
        p("clk#", "kAudioPlugInPropertyClockDeviceList", .objectIDList),
        p("uidc", "kAudioPlugInPropertyTranslateUIDToClockDevice", .needs(.uid)),
    ]

    /// AudioHardwareBase.h, AudioTransportManager.
    public static let transportManager: [HALPropertySpec] = [
        p("end#", "kAudioTransportManagerPropertyEndPointList", .objectIDList),
        p("uide", "kAudioTransportManagerPropertyTranslateUIDToEndPoint", .needs(.uid)),
        p("tran", "kAudioTransportManagerPropertyTransportType", .transport),
    ]

    /// AudioHardwareBase.h, AudioBox.
    public static let box: [HALPropertySpec] = [
        p("buid", "kAudioBoxPropertyBoxUID", .string),
        p("tran", "kAudioBoxPropertyTransportType", .transport),
        p("bhau", "kAudioBoxPropertyHasAudio", .flag),
        p("bhvi", "kAudioBoxPropertyHasVideo", .flag),
        p("bhmi", "kAudioBoxPropertyHasMIDI", .flag),
        p("bpro", "kAudioBoxPropertyIsProtected", .flag),
        p("bxon", "kAudioBoxPropertyAcquired", .flag),
        p("bxof", "kAudioBoxPropertyAcquisitionFailed", .osStatus),
        p("bdv#", "kAudioBoxPropertyDeviceList", .objectIDList),
        p("bcl#", "kAudioBoxPropertyClockDeviceList", .objectIDList),
    ]

    /// AudioHardwareBase.h and AudioHardware.h, AudioDevice.
    public static let device: [HALPropertySpec] = [
        p("capp", "kAudioDevicePropertyConfigurationApplication", .string),
        p("uid ", "kAudioDevicePropertyDeviceUID", .string, note: "Survives reboots, unlike the object ID."),
        p("muid", "kAudioDevicePropertyModelUID", .string),
        p("tran", "kAudioDevicePropertyTransportType", .transport),
        p("akin", "kAudioDevicePropertyRelatedDevices", .objectIDList),
        p("clkd", "kAudioDevicePropertyClockDomain", .uint32),
        p("livn", "kAudioDevicePropertyDeviceIsAlive", .flag),
        p("goin", "kAudioDevicePropertyDeviceIsRunning", .flag),
        p("dflt", "kAudioDevicePropertyDeviceCanBeDefaultDevice", .flag, io,
          note: "Can say yes while the device isn't the default, such as while another app holds it exclusively."),
        p("sflt", "kAudioDevicePropertyDeviceCanBeDefaultSystemDevice", .flag, io),
        p("ltnc", "kAudioDevicePropertyLatency", .uint32, io),
        p("stm#", "kAudioDevicePropertyStreams", .objectIDList, [.global, .input, .output]),
        p("ctrl", "kAudioObjectPropertyControlList", .objectIDList),
        p("saft", "kAudioDevicePropertySafetyOffset", .uint32, io),
        p("nsrt", "kAudioDevicePropertyNominalSampleRate", .float64, hogSensitive: true),
        p("nsr#", "kAudioDevicePropertyAvailableNominalSampleRates", .valueRangeList),
        p("icon", "kAudioDevicePropertyIcon", .url),
        p("hidn", "kAudioDevicePropertyIsHidden", .flag),
        p("dch2", "kAudioDevicePropertyPreferredChannelsForStereo", .uint32List, io),
        p("srnd", "kAudioDevicePropertyPreferredChannelLayout", .channelLayout, io),
        p("resc", "kAudioDevicePropertyWantsControlsRestored", .flag),
        p("resf", "kAudioDevicePropertyWantsStreamFormatsRestored", .flag),
        p("plug", "kAudioDevicePropertyPlugIn", .osStatus),
        p("diff", "kAudioDevicePropertyDeviceHasChanged", .uint32,
          note: "Its value means nothing. Listen to it to hear about big changes to the device."),
        p("gone", "kAudioDevicePropertyDeviceIsRunningSomewhere", .flag),
        p("stpd", "kAudioDevicePropertyIOStoppedAbnormally", .uint32, note: "Its value means nothing. Listen to it."),
        p("oink", "kAudioDevicePropertyHogMode", .pid,
          note: "Settable means this process may ask for exclusive use, not that it would get it."),
        p("fsiz", "kAudioDevicePropertyBufferFrameSize", .uint32,
          note: "Each process can ask for its own buffer size; this is the one Patchbay's process gets."),
        p("fsz#", "kAudioDevicePropertyBufferFrameSizeRange", .valueRange),
        p("vfsz", "kAudioDevicePropertyUsesVariableBufferFrameSizes", .uint32),
        p("ncyc", "kAudioDevicePropertyIOCycleUsage", .float32, note: perProcess),
        p("slay", "kAudioDevicePropertyStreamConfiguration", .bufferList, io),
        p("suse", "kAudioDevicePropertyIOProcStreamUsage", .needs(.ioProc), io),
        p("asrt", "kAudioDevicePropertyActualSampleRate", .float64),
        p("apcd", "kAudioDevicePropertyClockDevice", .string),
        p("oswg", "kAudioDevicePropertyIOThreadOSWorkgroup", .notRead("Returns an os_workgroup the reader must release; not read here.")),
        p("appm", "kAudioDevicePropertyProcessMute", .flag, io, note: perProcess),
        p("vAd+", "kAudioDevicePropertyVoiceActivityDetectionEnable", .flag, [.input], note: perProcess),
        p("vAdS", "kAudioDevicePropertyVoiceActivityDetectionState", .flag, [.input], note: perProcess),
        p("eord", "kAudioDevicePropertySuggestedReferenceDevice", .string, [.input]),
        p("jack", "kAudioDevicePropertyJackIsConnected", .flag, io, perChannel: true),
        p("volm", "kAudioDevicePropertyVolumeScalar", .float32, io, perChannel: true),
        p("vold", "kAudioDevicePropertyVolumeDecibels", .float32, io, perChannel: true),
        p("vdb#", "kAudioDevicePropertyVolumeRangeDecibels", .valueRange, io, perChannel: true),
        p("v2db", "kAudioDevicePropertyVolumeScalarToDecibels", .needs(.value), io, perChannel: true),
        p("db2v", "kAudioDevicePropertyVolumeDecibelsToScalar", .needs(.value), io, perChannel: true),
        p("span", "kAudioDevicePropertyStereoPan", .float32, io, perChannel: true),
        p("spn#", "kAudioDevicePropertyStereoPanChannels", .uint32List, io, perChannel: true),
        p("mute", "kAudioDevicePropertyMute", .flag, io, perChannel: true),
        p("solo", "kAudioDevicePropertySolo", .flag, io, perChannel: true),
        p("phan", "kAudioDevicePropertyPhantomPower", .flag, io, perChannel: true),
        p("phsi", "kAudioDevicePropertyPhaseInvert", .flag, io, perChannel: true),
        p("clip", "kAudioDevicePropertyClipLight", .flag, io, perChannel: true),
        p("talb", "kAudioDevicePropertyTalkback", .flag, io, perChannel: true),
        p("lsnb", "kAudioDevicePropertyListenback", .flag, io, perChannel: true),
        p("ssrc", "kAudioDevicePropertyDataSource", .fourCCList, io),
        p("ssc#", "kAudioDevicePropertyDataSources", .fourCCList, io),
        p("lscn", "kAudioDevicePropertyDataSourceNameForIDCFString", .needs(.translation), io),
        p("ssck", "kAudioDevicePropertyDataSourceKindForID", .needs(.translation), io),
        p("csrc", "kAudioDevicePropertyClockSource", .fourCCList, [.global, .input, .output]),
        p("csc#", "kAudioDevicePropertyClockSources", .fourCCList, [.global, .input, .output]),
        p("lcsn", "kAudioDevicePropertyClockSourceNameForIDCFString", .needs(.translation), [.global, .input, .output]),
        p("csck", "kAudioDevicePropertyClockSourceKindForID", .needs(.translation), [.global, .input, .output]),
        p("thru", "kAudioDevicePropertyPlayThru", .flag, [.playThrough], perChannel: true),
        p("thrs", "kAudioDevicePropertyPlayThruSolo", .flag, [.playThrough], perChannel: true),
        p("mvsc", "kAudioDevicePropertyPlayThruVolumeScalar", .float32, [.playThrough], perChannel: true),
        p("mvdb", "kAudioDevicePropertyPlayThruVolumeDecibels", .float32, [.playThrough], perChannel: true),
        p("mvd#", "kAudioDevicePropertyPlayThruVolumeRangeDecibels", .valueRange, [.playThrough], perChannel: true),
        p("mv2d", "kAudioDevicePropertyPlayThruVolumeScalarToDecibels", .needs(.value), [.playThrough], perChannel: true),
        p("mv2s", "kAudioDevicePropertyPlayThruVolumeDecibelsToScalar", .needs(.value), [.playThrough], perChannel: true),
        p("mspn", "kAudioDevicePropertyPlayThruStereoPan", .float32, [.playThrough], perChannel: true),
        p("msp#", "kAudioDevicePropertyPlayThruStereoPanChannels", .uint32List, [.playThrough], perChannel: true),
        p("mdds", "kAudioDevicePropertyPlayThruDestination", .fourCCList, [.playThrough]),
        p("mdd#", "kAudioDevicePropertyPlayThruDestinations", .fourCCList, [.playThrough]),
        p("mddc", "kAudioDevicePropertyPlayThruDestinationNameForIDCFString", .needs(.translation), [.playThrough]),
        p("nlvl", "kAudioDevicePropertyChannelNominalLineLevel", .fourCCList, io, perChannel: true),
        p("nlv#", "kAudioDevicePropertyChannelNominalLineLevels", .fourCCList, io, perChannel: true),
        p("lcnl", "kAudioDevicePropertyChannelNominalLineLevelNameForIDCFString", .needs(.translation), io),
        p("hipf", "kAudioDevicePropertyHighPassFilterSetting", .fourCCList, io, perChannel: true),
        p("hip#", "kAudioDevicePropertyHighPassFilterSettings", .fourCCList, io, perChannel: true),
        p("hipl", "kAudioDevicePropertyHighPassFilterSettingNameForIDCFString", .needs(.translation), io),
        p("svlm", "kAudioDevicePropertySubVolumeScalar", .float32, io, perChannel: true),
        p("svld", "kAudioDevicePropertySubVolumeDecibels", .float32, io, perChannel: true),
        p("svd#", "kAudioDevicePropertySubVolumeRangeDecibels", .valueRange, io, perChannel: true),
        p("sv2d", "kAudioDevicePropertySubVolumeScalarToDecibels", .needs(.value), io, perChannel: true),
        p("sd2v", "kAudioDevicePropertySubVolumeDecibelsToScalar", .needs(.value), io, perChannel: true),
        p("smut", "kAudioDevicePropertySubMute", .flag, io, perChannel: true),
    ]

    /// AudioHardware.h, AudioAggregateDevice.
    public static let aggregate: [HALPropertySpec] = [
        p("grup", "kAudioAggregateDevicePropertyFullSubDeviceList", .stringArray),
        p("agrp", "kAudioAggregateDevicePropertyActiveSubDeviceList", .objectIDList),
        p("acom", "kAudioAggregateDevicePropertyComposition", .dictionary),
        p("amst", "kAudioAggregateDevicePropertyMainSubDevice", .string),
        p("apcd", "kAudioAggregateDevicePropertyClockDevice", .string),
        p("tap#", "kAudioAggregateDevicePropertyTapList", .stringArray),
        p("atap", "kAudioAggregateDevicePropertySubTapList", .objectIDList),
    ]

    /// AudioHardwareBase.h, AudioEndPointDevice.
    public static let endPointDevice: [HALPropertySpec] = [
        p("acom", "kAudioEndPointDevicePropertyComposition", .dictionary),
        p("agrp", "kAudioEndPointDevicePropertyEndPointList", .objectIDList),
        p("priv", "kAudioEndPointDevicePropertyIsPrivate", .pid),
    ]

    /// AudioHardware.h, AudioSubDevice and AudioSubTap, owned by aggregates.
    public static let subDevice: [HALPropertySpec] = [
        p("xltc", "kAudioSubDevicePropertyExtraLatency", .float64),
        p("drft", "kAudioSubDevicePropertyDriftCompensation", .flag),
        p("drfq", "kAudioSubDevicePropertyDriftCompensationQuality", .uint32),
    ]
    public static let subTap: [HALPropertySpec] = [
        p("xltc", "kAudioSubTapPropertyExtraLatency", .float64),
        p("drft", "kAudioSubTapPropertyDriftCompensation", .flag),
        p("drfq", "kAudioSubTapPropertyDriftCompensationQuality", .uint32),
    ]

    /// AudioHardwareBase.h, AudioClockDevice.
    public static let clockDevice: [HALPropertySpec] = [
        p("cuid", "kAudioClockDevicePropertyDeviceUID", .string),
        p("tran", "kAudioClockDevicePropertyTransportType", .transport),
        p("clkd", "kAudioClockDevicePropertyClockDomain", .uint32),
        p("livn", "kAudioClockDevicePropertyDeviceIsAlive", .flag),
        p("goin", "kAudioClockDevicePropertyDeviceIsRunning", .flag),
        p("ltnc", "kAudioClockDevicePropertyLatency", .uint32),
        p("ctrl", "kAudioClockDevicePropertyControlList", .objectIDList),
        p("nsrt", "kAudioClockDevicePropertyNominalSampleRate", .float64),
        p("nsr#", "kAudioClockDevicePropertyAvailableNominalSampleRates", .valueRangeList),
    ]

    /// AudioHardwareBase.h, AudioStream.
    public static let stream: [HALPropertySpec] = [
        p("sact", "kAudioStreamPropertyIsActive", .flag),
        p("sdir", "kAudioStreamPropertyDirection", .direction),
        p("term", "kAudioStreamPropertyTerminalType", .terminalType),
        p("schn", "kAudioStreamPropertyStartingChannel", .uint32),
        p("ltnc", "kAudioStreamPropertyLatency", .uint32),
        p("sfmt", "kAudioStreamPropertyVirtualFormat", .asbd, hogSensitive: true),
        p("sfma", "kAudioStreamPropertyAvailableVirtualFormats", .rangedFormatList),
        p("pft ", "kAudioStreamPropertyPhysicalFormat", .asbd, hogSensitive: true),
        p("pfta", "kAudioStreamPropertyAvailablePhysicalFormats", .rangedFormatList),
    ]

    /// AudioHardware.h, the process object (macOS 14 and later).
    public static let process: [HALPropertySpec] = [
        p("ppid", "kAudioProcessPropertyPID", .pid),
        p("pbid", "kAudioProcessPropertyBundleID", .string),
        p("pdv#", "kAudioProcessPropertyDevices", .objectIDList, io),
        p("pir?", "kAudioProcessPropertyIsRunning", .flag),
        p("piri", "kAudioProcessPropertyIsRunningInput", .flag),
        p("piro", "kAudioProcessPropertyIsRunningOutput", .flag),
    ]

    /// AudioHardware.h, the tap object (macOS 14.2 and later).
    public static let tap: [HALPropertySpec] = [
        p("tuid", "kAudioTapPropertyUID", .string),
        p("tdsc", "kAudioTapPropertyDescription", .tapDescription),
        p("tfmt", "kAudioTapPropertyFormat", .asbd),
    ]

    /// AudioHardwareBase.h, AudioControl and its subclasses.
    public static let control: [HALPropertySpec] = [
        p("cscp", "kAudioControlPropertyScope", .scope),
        p("celm", "kAudioControlPropertyElement", .uint32),
    ]
    public static let sliderControl: [HALPropertySpec] = [
        p("sdrv", "kAudioSliderControlPropertyValue", .uint32),
        p("sdrr", "kAudioSliderControlPropertyRange", .uint32List),
    ]
    public static let levelControl: [HALPropertySpec] = [
        p("lcsv", "kAudioLevelControlPropertyScalarValue", .float32),
        p("lcdv", "kAudioLevelControlPropertyDecibelValue", .float32),
        p("lcdr", "kAudioLevelControlPropertyDecibelRange", .valueRange),
        p("lcsd", "kAudioLevelControlPropertyConvertScalarToDecibels", .needs(.value)),
        p("lcds", "kAudioLevelControlPropertyConvertDecibelsToScalar", .needs(.value)),
    ]
    public static let booleanControl: [HALPropertySpec] = [
        p("bcvl", "kAudioBooleanControlPropertyValue", .flag),
    ]
    public static let selectorControl: [HALPropertySpec] = [
        p("scci", "kAudioSelectorControlPropertyCurrentItem", .fourCCList),
        p("scai", "kAudioSelectorControlPropertyAvailableItems", .fourCCList),
        p("scin", "kAudioSelectorControlPropertyItemName", .needs(.translation)),
        p("clkk", "kAudioSelectorControlPropertyItemKind", .needs(.translation)),
    ]
    public static let stereoPanControl: [HALPropertySpec] = [
        p("spcv", "kAudioStereoPanControlPropertyValue", .float32),
        p("spcc", "kAudioStereoPanControlPropertyPanningChannels", .uint32List),
    ]

    /// Every group, for checking the catalog against the headers.
    public static let all: [[HALPropertySpec]] = [
        object, system, plugIn, transportManager, box, device, aggregate, endPointDevice, subDevice, subTap,
        clockDevice, stream, process, tap, control, sliderControl, levelControl, booleanControl, selectorControl,
        stereoPanControl,
    ]

    static let levelClasses: Set<String> = ["levl", "vlme", "subv"]
    static let booleanClasses: Set<String> = ["togl", "mute", "solo", "jack", "subm", "phan", "phsi", "clip", "talb", "lsnb"]
    static let selectorClasses: Set<String> = ["slct", "dsrc", "dest", "clck", "nlvl", "hipf"]

    /// The properties for an object, from its class and base class. A subclass's entry replaces
    /// its parent's for the same code, such as the aggregate's clock device.
    public static func specs(classID: AudioClassID, baseClassID: AudioClassID) -> [HALPropertySpec] {
        let classes = Set([fourCC(classID), fourCC(baseClassID)])
        func any(_ codes: Set<String>) -> Bool { !classes.isDisjoint(with: codes) }
        var groups = [object]
        if any(["asys"]) { groups.append(system) }
        if any(["aplg", "trpm"]) { groups.append(plugIn) }
        if any(["trpm"]) { groups.append(transportManager) }
        if any(["abox"]) { groups.append(box) }
        if any(["adev", "aagg", "edev", "endp", "asub"]) { groups.append(device) }
        if any(["aagg"]) { groups.append(aggregate) }
        if any(["edev"]) { groups.append(endPointDevice) }
        if any(["asub"]) { groups.append(subDevice) }
        if any(["stap"]) { groups.append(subTap) }
        if any(["aclk"]) { groups.append(clockDevice) }
        if any(["astr"]) { groups.append(stream) }
        if any(["clnt"]) { groups.append(process) }
        if any(["tcls"]) { groups.append(tap) }
        let isControl = any(["actl", "sldr", "span"]) || any(levelClasses) || any(booleanClasses) || any(selectorClasses)
        if isControl { groups.append(control) }
        if any(["sldr"]) { groups.append(sliderControl) }
        if any(levelClasses) { groups.append(levelControl) }
        if any(booleanClasses) { groups.append(booleanControl) }
        if any(selectorClasses) { groups.append(selectorControl) }
        if any(["span"]) && !any(["adev"]) { groups.append(stereoPanControl) }

        var specs: [HALPropertySpec] = []
        for spec in groups.joined() {
            if let i = specs.firstIndex(where: { $0.code == spec.code }) { specs[i] = spec } else { specs.append(spec) }
        }
        return specs
    }

    /// "kAudioDeviceClassID", for labels.
    public static func className(_ classID: AudioClassID) -> String? {
        classNames[fourCC(classID)]
    }

    static let classNames: [String: String] = [
        "aobj": "kAudioObjectClassID", "asys": "kAudioSystemObjectClassID", "aplg": "kAudioPlugInClassID",
        "trpm": "kAudioTransportManagerClassID", "abox": "kAudioBoxClassID", "adev": "kAudioDeviceClassID",
        "aclk": "kAudioClockDeviceClassID", "edev": "kAudioEndPointDeviceClassID", "endp": "kAudioEndPointClassID",
        "astr": "kAudioStreamClassID", "actl": "kAudioControlClassID", "sldr": "kAudioSliderControlClassID",
        "levl": "kAudioLevelControlClassID", "vlme": "kAudioVolumeControlClassID", "subv": "kAudioLFEVolumeControlClassID",
        "togl": "kAudioBooleanControlClassID", "mute": "kAudioMuteControlClassID", "solo": "kAudioSoloControlClassID",
        "jack": "kAudioJackControlClassID", "subm": "kAudioLFEMuteControlClassID", "phan": "kAudioPhantomPowerControlClassID",
        "phsi": "kAudioPhaseInvertControlClassID", "clip": "kAudioClipLightControlClassID",
        "talb": "kAudioTalkbackControlClassID", "lsnb": "kAudioListenbackControlClassID",
        "slct": "kAudioSelectorControlClassID", "dsrc": "kAudioDataSourceControlClassID",
        "dest": "kAudioDataDestinationControlClassID", "clck": "kAudioClockSourceControlClassID",
        "nlvl": "kAudioLineLevelControlClassID", "hipf": "kAudioHighPassFilterControlClassID",
        "span": "kAudioStereoPanControlClassID", "aagg": "kAudioAggregateDeviceClassID",
        "asub": "kAudioSubDeviceClassID", "stap": "kAudioSubTapClassID", "clnt": "kAudioProcessClassID",
        "tcls": "kAudioTapClassID",
    ]

    /// Plain names for control classes, for the tree.
    static let controlNames: [String: String] = [
        "vlme": "Volume", "subv": "LFE volume", "levl": "Level", "mute": "Mute", "solo": "Solo", "jack": "Jack",
        "subm": "LFE mute", "phan": "Phantom power", "phsi": "Phase invert", "clip": "Clip light",
        "talb": "Talkback", "lsnb": "Listenback", "togl": "Switch", "dsrc": "Data source", "dest": "Data destination",
        "clck": "Clock source", "nlvl": "Line level", "hipf": "High-pass filter", "slct": "Selector",
        "sldr": "Slider", "span": "Stereo pan", "actl": "Control",
    ]
}

// MARK: - Object tree

/// How to find an object again from code: by something that survives a reboot where there is
/// one, since object IDs don't.
public enum HALLocator: Sendable, Hashable {
    case system
    case device(uid: String)
    case stream(deviceUID: String, scope: HALScope, index: Int)
    case control(deviceUID: String, classCode: String, scope: HALScope, element: UInt32)
    /// A sub-device or sub-tap, by its index among the aggregate's owned objects of that class.
    case owned(parentUID: String, classCode: String, index: Int)
    case process(pid: Int32)
    case tap(uid: String)
    case clockDevice(uid: String)
    case plugIn(bundleID: String)
    case box(uid: String)
    /// Nothing stable to find it by: use the object ID, valid until the next reboot.
    case objectID(AudioObjectID)
}

public struct HALNode: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable {
        case group, system, plugIn, box, device, stream, control, process, tap, clockDevice, subObject
    }

    public var id: String
    /// Nil for a heading such as "Devices".
    public var objectID: AudioObjectID?
    public var kind: Kind
    public var classID: AudioClassID
    public var baseClassID: AudioClassID
    public var title: String
    public var subtitle: String
    public var locator: HALLocator?
    /// Nil for leaves, which is what an outline needs.
    public var children: [HALNode]?

    public init(id: String, objectID: AudioObjectID?, kind: Kind, classID: AudioClassID, baseClassID: AudioClassID,
                title: String, subtitle: String, locator: HALLocator?, children: [HALNode]?) {
        self.id = id
        self.objectID = objectID
        self.kind = kind
        self.classID = classID
        self.baseClassID = baseClassID
        self.title = title
        self.subtitle = subtitle
        self.locator = locator
        self.children = children
    }

    /// Every node below this one, depth first, including itself.
    public var flattened: [HALNode] { [self] + (children ?? []).flatMap(\.flattened) }

    static func group(_ id: String, _ title: String, _ children: [HALNode]) -> HALNode {
        HALNode(id: "group:" + id, objectID: nil, kind: .group, classID: 0, baseClassID: 0, title: title,
                subtitle: "\(children.count)", locator: nil, children: children)
    }
}

/// One row of the property table.
public struct HALPropertyRow: Sendable, Hashable, Identifiable {
    public var spec: HALPropertySpec
    public var scope: HALScope
    public var element: UInt32
    /// False for catalog entries this object doesn't have, shown only on request.
    public var exists: Bool
    /// One line for the table.
    public var value: String
    /// Everything, for the detail pane: long lists, dictionaries, every field of a format.
    public var fullValue: String
    public var status: OSStatus
    public var settable: Bool?
    public var notes: [String]

    public var id: String { "\(spec.code).\(scope.rawValue).\(element)" }

    public init(spec: HALPropertySpec, scope: HALScope, element: UInt32, exists: Bool, value: String,
                fullValue: String, status: OSStatus, settable: Bool?, notes: [String]) {
        self.spec = spec
        self.scope = scope
        self.element = element
        self.exists = exists
        self.value = value
        self.fullValue = fullValue
        self.status = status
        self.settable = settable
        self.notes = notes
    }
}

public enum HALInspector {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    /// The whole object tree under the system object. Takes a few milliseconds on a small
    /// setup; call it off the main thread.
    public static func tree() -> HALNode {
        let publicDevices = HAL.array(system, HAL.address(kAudioHardwarePropertyDevices), AudioObjectID.self)
        let plugIns = HAL.array(system, HAL.address(kAudioHardwarePropertyPlugInList), AudioObjectID.self)
        let boxIDs = HAL.array(system, HAL.address(kAudioHardwarePropertyBoxList), AudioObjectID.self)
        // Plug-ins and boxes also list devices that aren't in the public list. On a real Mac the
        // accessibility plug-in's box holds two hidden speech devices that only it lists.
        var deviceIDs = publicDevices
        let more = plugIns.map { HAL.array($0, HAL.address(kAudioPlugInPropertyDeviceList), AudioObjectID.self) }
            + boxIDs.map { HAL.array($0, HAL.address(kAudioBoxPropertyDeviceList), AudioObjectID.self) }
        for d in more.joined() where !deviceIDs.contains(d) { deviceIDs.append(d) }
        let devices = deviceIDs.map { deviceNode($0, listed: publicDevices.contains($0)) }
        let processes = HAL.array(system, HAL.address(kAudioHardwarePropertyProcessObjectList), AudioObjectID.self)
            .map(processNode)
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        let taps = HAL.array(system, HAL.address(kAudioHardwarePropertyTapList), AudioObjectID.self).map(tapNode)
        let clocks = HAL.array(system, HAL.address(kAudioHardwarePropertyClockDeviceList), AudioObjectID.self).map { id in
            let uid = HAL.string(id, HAL.address(kAudioClockDevicePropertyDeviceUID))
            return node(id, kind: .clockDevice, title: name(of: id) ?? uid ?? "Clock \(id)",
                        locator: uid.map { .clockDevice(uid: $0) })
        }
        let boxes = boxIDs.map { id in
            let uid = HAL.string(id, HAL.address(kAudioBoxPropertyBoxUID))
            return node(id, kind: .box, title: name(of: id) ?? uid ?? "Box \(id)", locator: uid.map { .box(uid: $0) })
        }
        let plugInNodes = plugIns.map { id in
            let bundleID = HAL.string(id, HAL.address(kAudioPlugInPropertyBundleID))
            return node(id, kind: .plugIn, title: bundleID ?? name(of: id) ?? "Plug-in \(id)",
                        locator: bundleID.map { .plugIn(bundleID: $0) })
        }
        var root = node(system, kind: .system, title: "System object", locator: .system)
        root.children = [
            .group("devices", "Devices", devices),
            .group("processes", "Processes", processes),
            .group("taps", "Taps", taps),
            .group("clocks", "Clock devices", clocks),
            .group("plugins", "Plug-ins", plugInNodes),
            .group("boxes", "Boxes", boxes),
        ]
        return root
    }

    private static func node(_ id: AudioObjectID, kind: HALNode.Kind, title: String, extra: String? = nil,
                             locator: HALLocator?, children: [HALNode]? = nil) -> HALNode {
        let classID = HAL.value(id, HAL.address(kAudioObjectPropertyClass), AudioClassID.self) ?? 0
        let baseClassID = HAL.value(id, HAL.address(kAudioObjectPropertyBaseClass), AudioClassID.self) ?? 0
        let subtitle = ["'\(fourCC(classID))'", "\(id)", extra].compactMap { $0 }.joined(separator: " · ")
        return HALNode(id: "obj:\(id)", objectID: id, kind: kind, classID: classID, baseClassID: baseClassID,
                       title: title, subtitle: subtitle, locator: locator ?? .objectID(id), children: children)
    }

    private static func deviceNode(_ id: AudioObjectID, listed: Bool) -> HALNode {
        let uid = HAL.string(id, HAL.address(kAudioDevicePropertyDeviceUID))
        var children: [HALNode] = []
        for scope in [HALScope.output, .input] {
            let streams = HAL.array(id, HAL.address(kAudioDevicePropertyStreams, scope.raw), AudioObjectID.self)
            for (index, stream) in streams.enumerated() {
                let format = HAL.value(stream, HAL.address(kAudioStreamPropertyPhysicalFormat), AudioStreamBasicDescription.self)
                children.append(node(stream, kind: .stream, title: "\(scope.label) stream \(index + 1)",
                                     extra: format.map(shortFormat),
                                     locator: uid.map { .stream(deviceUID: $0, scope: scope, index: index) }))
            }
        }
        for control in HAL.array(id, HAL.address(kAudioObjectPropertyControlList), AudioObjectID.self) {
            let classID = HAL.value(control, HAL.address(kAudioObjectPropertyClass), AudioClassID.self) ?? 0
            let baseID = HAL.value(control, HAL.address(kAudioObjectPropertyBaseClass), AudioClassID.self) ?? 0
            let scopeRaw = HAL.value(control, HAL.address(kAudioControlPropertyScope), AudioObjectPropertyScope.self)
                ?? kAudioObjectPropertyScopeGlobal
            let scope = HALScope(raw: scopeRaw) ?? .global
            let element = HAL.value(control, HAL.address(kAudioControlPropertyElement), UInt32.self) ?? 0
            let kindName = HALCatalog.controlNames[fourCC(classID)]
                ?? HALCatalog.controlNames[fourCC(baseID)].map { "\($0) '\(fourCC(classID))'" } ?? "Control"
            let place = element == 0 ? scope.label.lowercased() : "\(scope.label.lowercased()), channel \(element)"
            children.append(node(control, kind: .control, title: "\(kindName) (\(place))",
                                 locator: uid.map { .control(deviceUID: $0, classCode: fourCC(classID), scope: scope, element: element) }))
        }
        // An aggregate owns a sub-device or sub-tap object for each device and tap in it.
        var ownedIndex: [String: Int] = [:]
        for owned in HAL.array(id, HAL.address(kAudioObjectPropertyOwnedObjects), AudioObjectID.self) {
            let classID = HAL.value(owned, HAL.address(kAudioObjectPropertyClass), AudioClassID.self) ?? 0
            let code = fourCC(classID)
            guard code == "asub" || code == "stap" else { continue }
            let index = ownedIndex[code, default: 0]
            ownedIndex[code] = index + 1
            children.append(node(owned, kind: .subObject,
                                 title: (code == "asub" ? "Sub-device: " : "Sub-tap: ") + (name(of: owned) ?? "\(owned)"),
                                 locator: uid.map { .owned(parentUID: $0, classCode: code, index: index) }))
        }
        let hidden = (HAL.value(id, HAL.address(kAudioDevicePropertyIsHidden), UInt32.self) ?? 0) != 0
        let extra = hidden ? "hidden" : (listed ? nil : "not in the device list")
        return node(id, kind: .device, title: name(of: id) ?? uid ?? "Device \(id)", extra: extra,
                    locator: uid.map { .device(uid: $0) }, children: children.isEmpty ? nil : children)
    }

    private static func processNode(_ id: AudioObjectID) -> HALNode {
        let pid = HAL.value(id, HAL.address(kAudioProcessPropertyPID), pid_t.self) ?? -1
        let bundleID = HAL.string(id, HAL.address(kAudioProcessPropertyBundleID)).flatMap { $0.isEmpty ? nil : $0 }
        let title = bundleID ?? executableName(pid) ?? "Process \(id)"
        return node(id, kind: .process, title: title, extra: "pid \(pid)", locator: .process(pid: pid))
    }

    private static func tapNode(_ id: AudioObjectID) -> HALNode {
        let uid = HAL.string(id, HAL.address(kAudioTapPropertyUID))
        let tapName = readTapDescription(id).map(\.name).flatMap { $0.isEmpty ? nil : $0 }
        return node(id, kind: .tap, title: tapName ?? uid ?? "Tap \(id)", locator: uid.map { .tap(uid: $0) })
    }

    static func name(of id: AudioObjectID) -> String? {
        HAL.string(id, HAL.address(kAudioObjectPropertyName)).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func executableName(_ pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: buffer.prefix(Int(length)), as: UTF8.self)).lastPathComponent
    }

    // MARK: Properties

    /// Every catalog property the object has, decoded. With `includeMissing`, also one row for
    /// each catalog entry it doesn't have. Blocks on the HAL; call it off the main thread.
    public static func rows(for object: AudioObjectID, includeMissing: Bool = false) -> [HALPropertyRow] {
        let classID = HAL.value(object, HAL.address(kAudioObjectPropertyClass), AudioClassID.self) ?? 0
        let baseClassID = HAL.value(object, HAL.address(kAudioObjectPropertyBaseClass), AudioClassID.self) ?? 0
        let hogOwner = otherHogOwner(of: object)
        var rows: [HALPropertyRow] = []
        for spec in HALCatalog.specs(classID: classID, baseClassID: baseClassID) {
            var found = false
            for scope in spec.scopes {
                for element in elements(of: object, spec: spec, scope: scope) {
                    let address = HAL.address(spec.selector, scope.raw, element)
                    guard HAL.has(object, address) else { continue }
                    found = true
                    rows.append(row(object, spec: spec, scope: scope, element: element, hogOwner: hogOwner))
                }
            }
            if !found, includeMissing {
                rows.append(HALPropertyRow(spec: spec, scope: spec.scopes[0], element: 0, exists: false, value: "—",
                                           fullValue: "This object doesn't have this property.", status: 0,
                                           settable: nil, notes: []))
            }
        }
        return rows
    }

    /// One property, read again: for watching a single row.
    public static func row(_ object: AudioObjectID, spec: HALPropertySpec, scope: HALScope, element: UInt32) -> HALPropertyRow {
        row(object, spec: spec, scope: scope, element: element, hogOwner: otherHogOwner(of: object))
    }

    /// The main element, plus each channel for per-channel properties. Capped, so a 64-channel
    /// interface doesn't fill the table.
    private static func elements(of object: AudioObjectID, spec: HALPropertySpec, scope: HALScope) -> [UInt32] {
        guard spec.perChannel, scope != .global else { return [kAudioObjectPropertyElementMain] }
        let channels = min(HAL.channelCount(object, scope == .playThrough ? kAudioObjectPropertyScopeOutput : scope.raw), 64)
        return [kAudioObjectPropertyElementMain] + (channels > 0 ? Array(1...UInt32(channels)) : [])
    }

    private static func row(_ object: AudioObjectID, spec: HALPropertySpec, scope: HALScope, element: UInt32,
                            hogOwner: pid_t?) -> HALPropertyRow {
        let address = HAL.address(spec.selector, scope.raw, element)
        var settableFlag = DarwinBoolean(false)
        var a = address
        let settable = AudioObjectIsPropertySettable(object, &a, &settableFlag) == noErr ? settableFlag.boolValue : nil
        let (short, full, status) = read(object, address, spec.type)

        var notes: [String] = []
        if let note = spec.note { notes.append(note) }
        if spec.hogSensitive, settable == true, let owner = hogOwner {
            let who = executableName(owner).map { "\($0) (pid \(owner))" } ?? "pid \(owner)"
            notes.append("Reports settable, but while \(who) has exclusive use of the device, a change from any other process fails with '!hog'.")
        }
        switch spec.type {
        case .needs(let input): notes.append(inputNote(input))
        case .notRead(let why): notes.append(why)
        default: break
        }
        return HALPropertyRow(spec: spec, scope: scope, element: element, exists: true, value: short, fullValue: full,
                              status: status, settable: settable, notes: notes)
    }

    static func inputNote(_ input: HALInput) -> String {
        switch input {
        case .uid: "Takes a UID or bundle ID as its qualifier, so it isn't read here."
        case .pid: "Takes a pid as its qualifier, so it isn't read here."
        case .translation: "Takes an item ID in an AudioValueTranslation, so it isn't read here."
        case .value: "Converts a value passed in with it, so it isn't read here."
        case .ioProc: "Takes an IOProc ID, which only the process that made it has."
        }
    }

    /// The pid holding the device (or the stream's device) exclusively, when that isn't this
    /// process.
    static func otherHogOwner(of object: AudioObjectID) -> pid_t? {
        var device = object
        let classID = HAL.value(object, HAL.address(kAudioObjectPropertyClass), AudioClassID.self) ?? 0
        if fourCC(classID) == "astr" {
            device = HAL.value(object, HAL.address(kAudioObjectPropertyOwner), AudioObjectID.self) ?? object
        }
        guard let pid = HAL.value(device, HAL.address(kAudioDevicePropertyHogMode), pid_t.self),
              pid != -1, pid != getpid() else { return nil }
        return pid
    }

    // MARK: Reading and decoding

    /// A property's value as one line and in full, and the status of the read.
    static func read(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress,
                     _ type: HALValueType) -> (String, String, OSStatus) {
        switch type {
        case .needs:
            return ("Needs input", "Not read: it needs input.", 0)
        case .notRead:
            return ("Not read", "Not read.", 0)
        case .string, .url, .stringArray, .dictionary:
            let (value, status) = readCF(object, address)
            guard status == noErr else { return failure(status) }
            guard let value else { return ("none", "The HAL returned no object.", status) }
            let text = describeCF(value, type)
            return (oneLine(text), text, status)
        case .tapDescription:
            let (description, status) = readTapObject(object, address)
            guard status == noErr else { return failure(status) }
            guard let description else { return ("none", "The HAL returned no description.", status) }
            let text = describe(description)
            return (oneLine(text), text, status)
        default:
            let (data, status) = readBytes(object, address)
            guard status == noErr, let data else { return failure(status) }
            let text = decode(data, type)
            return (oneLine(text), text, status)
        }
    }

    private static func failure(_ status: OSStatus) -> (String, String, OSStatus) {
        let code = fourCC(UInt32(bitPattern: status))
        return ("Error '\(code)'", "The read failed with \(status) ('\(code)').", status)
    }

    private static func oneLine(_ text: String) -> String {
        let line = text.split(separator: "\n", omittingEmptySubsequences: true).joined(separator: "; ")
        return line.count > 160 ? String(line.prefix(159)) + "…" : line
    }

    private static func readBytes(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> (Data?, OSStatus) {
        var a = address
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size)
        guard status == noErr else { return (nil, status) }
        guard size > 0 else { return (Data(), noErr) }
        // 16-byte alignment suits every struct the HAL returns.
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        status = AudioObjectGetPropertyData(object, &a, 0, nil, &size, raw)
        guard status == noErr else { return (nil, status) }
        return (Data(bytes: raw, count: Int(size)), noErr)
    }

    /// CF results follow the header's rule that the caller releases them, so they're taken
    /// retained and released by Swift.
    private static func readCF(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> (AnyObject?, OSStatus) {
        var a = address
        var value: Unmanaged<AnyObject>?
        var size = UInt32(MemoryLayout<Unmanaged<AnyObject>?>.size)
        let status = AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value)
        return (status == noErr ? value?.takeRetainedValue() : nil, status)
    }

    /// The tap description is an Objective-C object, and unlike the CF properties the header
    /// doesn't say who releases it. Reading it unretained risks a small leak per read instead of
    /// a crash from releasing it twice. Unverified: no public tap existed on the Mac this was
    /// written on, and this app doesn't create taps to find out.
    private static func readTapObject(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> (CATapDescription?, OSStatus) {
        var a = address
        var value: Unmanaged<AnyObject>?
        var size = UInt32(MemoryLayout<Unmanaged<AnyObject>?>.size)
        let status = AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value)
        guard status == noErr, let value else { return (nil, status) }
        return (value.takeUnretainedValue() as? CATapDescription, status)
    }

    static func readTapDescription(_ tap: AudioObjectID) -> CATapDescription? {
        let address = HAL.address(kAudioTapPropertyDescription)
        guard HAL.has(tap, address) else { return nil }
        return readTapObject(tap, address).0
    }

    private static func describeCF(_ value: AnyObject, _ type: HALValueType) -> String {
        if let string = value as? String { return string.isEmpty ? "(empty)" : string }
        if let url = value as? URL { return url.isFileURL ? url.path : url.absoluteString }
        if let array = value as? [Any] {
            return array.isEmpty ? "(empty list)" : array.map { "\($0)" }.joined(separator: "\n")
        }
        if let dictionary = value as? NSDictionary { return dictionary.description }
        return String(describing: value)
    }

    static func describe(_ d: CATapDescription) -> String {
        var lines = [
            "Name: \(d.name.isEmpty ? "(none)" : d.name)",
            "UUID: \(d.uuid.uuidString)",
            (d.isExclusive ? "Taps every process except: " : "Taps processes: ")
                + (d.processes.isEmpty ? "none" : d.processes.map { objectLabel($0) }.joined(separator: ", ")),
            "Mixdown: \(d.isMixdown ? (d.isMono ? "mono" : "stereo") : "no")",
            "Private: \(d.isPrivate ? "yes" : "no")",
            "Mute behavior: " + muteBehaviorLabel(d.muteBehavior),
        ]
        if #available(macOS 26.0, *), !d.bundleIDs.isEmpty {
            lines.append("Bundle IDs: " + d.bundleIDs.joined(separator: ", "))
        }
        if let uid = d.deviceUID { lines.append("Device UID: \(uid)") }
        if let stream = d.stream { lines.append("Stream: \(stream)") }
        return lines.joined(separator: "\n")
    }

    static func muteBehaviorLabel(_ behavior: CATapMuteBehavior) -> String {
        switch behavior {
        case .unmuted: "unmuted: the tapped audio still plays"
        case .muted: "muted: the tapped audio doesn't play"
        case .mutedWhenTapped: "muted while something reads the tap"
        @unknown default: "\(behavior.rawValue)"
        }
    }

    private static func load<T>(_ data: Data, _: T.Type) -> T? {
        guard data.count >= MemoryLayout<T>.size else { return nil }
        return data.withUnsafeBytes { $0.loadUnaligned(as: T.self) }
    }

    private static func loadArray<T>(_ data: Data, _: T.Type) -> [T] {
        let count = data.count / MemoryLayout<T>.stride
        return data.withUnsafeBytes { raw in
            (0..<count).map { raw.loadUnaligned(fromByteOffset: $0 * MemoryLayout<T>.stride, as: T.self) }
        }
    }

    static func decode(_ data: Data, _ type: HALValueType) -> String {
        func u32() -> UInt32? { load(data, UInt32.self) }
        let hexDump = data.isEmpty ? "(no data)" : data.map { String(format: "%02x", $0) }.joined(separator: " ")
        switch type {
        case .uint32:
            // Some plain numbers are four-character codes in disguise, such as clock domains.
            return u32().map { value in
                let code = fourCC(value)
                return value > 0xFFFFFF && code != String(value) ? "\(value) ('\(code)')" : "\(value)"
            } ?? hexDump
        case .flag:
            return u32().map { $0 == 0 ? "0 (no)" : "\($0) (yes)" } ?? hexDump
        case .fourCC:
            return u32().map(quotedCode) ?? hexDump
        case .classID:
            return u32().map { code in quotedCode(code) + (HALCatalog.className(code).map { " (\($0))" } ?? "") } ?? hexDump
        case .transport:
            return u32().map { code in
                let transport = Transport(fourCC: fourCC(code))
                return code == 0 ? "0 (unknown)" : quotedCode(code) + (transport == .unknown ? "" : " (\(transport.label))")
            } ?? hexDump
        case .terminalType:
            return u32().map(terminalLabel) ?? hexDump
        case .direction:
            return u32().map { $0 == 0 ? "0 (output)" : $0 == 1 ? "1 (input)" : "\($0)" } ?? hexDump
        case .scope:
            return u32().map { code in quotedCode(code) + (HALScope(raw: code).map { " (\($0.label))" } ?? "") } ?? hexDump
        case .osStatus:
            return load(data, OSStatus.self).map { $0 == 0 ? "0 (no error)" : "\($0) ('\(fourCC(UInt32(bitPattern: $0)))')" } ?? hexDump
        case .pid:
            return load(data, pid_t.self).map(pidLabel) ?? hexDump
        case .objectID:
            return u32().map(objectLabel) ?? hexDump
        case .objectIDList:
            let ids = loadArray(data, AudioObjectID.self)
            return ids.isEmpty ? "(empty list)" : ids.map(objectLabel).joined(separator: "\n")
        case .uint32List:
            let values = loadArray(data, UInt32.self)
            return values.isEmpty ? "(empty list)" : values.map { "\($0)" }.joined(separator: ", ")
        case .fourCCList:
            let values = loadArray(data, UInt32.self)
            return values.isEmpty ? "(empty list)" : values.map(quotedCode).joined(separator: ", ")
        case .float32:
            return load(data, Float32.self).map { "\($0)" } ?? hexDump
        case .float64:
            return load(data, Float64.self).map { "\($0)" } ?? hexDump
        case .valueRange:
            return load(data, AudioValueRange.self).map(rangeLabel) ?? hexDump
        case .valueRangeList:
            let ranges = loadArray(data, AudioValueRange.self)
            return ranges.isEmpty ? "(empty list)" : ranges.map(rangeLabel).joined(separator: ", ")
        case .asbd:
            return load(data, AudioStreamBasicDescription.self).map(formatLabel) ?? hexDump
        case .rangedFormatList:
            let formats = loadArray(data, AudioStreamRangedDescription.self)
            return formats.isEmpty ? "(empty list)" : formats.map { f in
                let rates = f.mSampleRateRange.mMinimum == f.mSampleRateRange.mMaximum
                    ? "" : " (rates \(rangeLabel(f.mSampleRateRange)))"
                return formatLabel(f.mFormat) + rates
            }.joined(separator: "\n")
        case .bufferList:
            // AudioBufferList: a UInt32 count, then that many AudioBuffers after padding.
            guard let count = u32() else { return hexDump }
            let offset = MemoryLayout<AudioBufferList>.offset(of: \AudioBufferList.mBuffers) ?? 8
            var channels: [UInt32] = []
            data.withUnsafeBytes { raw in
                for i in 0..<Int(count) {
                    let at = offset + i * MemoryLayout<AudioBuffer>.stride
                    guard at + MemoryLayout<AudioBuffer>.size <= raw.count else { break }
                    channels.append(raw.loadUnaligned(fromByteOffset: at, as: AudioBuffer.self).mNumberChannels)
                }
            }
            let noun = count == 1 ? "buffer" : "buffers"
            return channels.isEmpty ? "0 buffers" : "\(count) \(noun): " + channels.map { "\($0) ch" }.joined(separator: ", ")
        case .channelLayout:
            guard let tag = u32() else { return hexDump }
            let descriptionCount = data.count >= 12 ? load(data.subdata(in: 8..<12), UInt32.self) ?? 0 : 0
            var labels: [String] = []
            let first = MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions) ?? 12
            data.withUnsafeBytes { raw in
                for i in 0..<Int(descriptionCount) {
                    let at = first + i * MemoryLayout<AudioChannelDescription>.stride
                    guard at + MemoryLayout<AudioChannelDescription>.size <= raw.count else { break }
                    labels.append(channelLabel(raw.loadUnaligned(fromByteOffset: at, as: AudioChannelDescription.self).mChannelLabel))
                }
            }
            let tagText = tag == kAudioChannelLayoutTag_UseChannelDescriptions
                ? "channel descriptions" : String(format: "tag 0x%08X", tag)
            return labels.isEmpty ? tagText : "\(tagText); labels " + labels.joined(separator: ", ")
        case .string, .url, .stringArray, .dictionary, .tapDescription, .needs, .notRead:
            return hexDump
        }
    }

    /// Stream terminal types are four-character codes for Apple's own ('spkr'), and USB
    /// terminal type numbers for USB-style drivers (0x0201 is a microphone).
    static func terminalLabel(_ value: UInt32) -> String {
        let usb: [UInt32: String] = [
            0x0101: "USB streaming", 0x0201: "microphone", 0x0202: "desktop microphone", 0x0204: "omni microphone",
            0x0205: "microphone array", 0x0301: "speaker", 0x0302: "headphones", 0x0304: "desktop speaker",
            0x0402: "headset", 0x0603: "line connector", 0x0605: "S/PDIF", 0x0700: "embedded",
        ]
        if value == 0 { return "0 (unknown)" }
        if let name = usb[value] { return String(format: "%u (0x%04X, USB %@)", value, value, name) }
        return quotedCode(value)
    }

    /// The common AudioChannelLabel values by name, the rest as numbers.
    static func channelLabel(_ label: AudioChannelLabel) -> String {
        let names: [AudioChannelLabel: String] = [
            kAudioChannelLabel_Unknown: "unknown", kAudioChannelLabel_Unused: "unused", kAudioChannelLabel_Left: "left",
            kAudioChannelLabel_Right: "right", kAudioChannelLabel_Center: "center", kAudioChannelLabel_LFEScreen: "LFE",
            kAudioChannelLabel_LeftSurround: "left surround", kAudioChannelLabel_RightSurround: "right surround",
            kAudioChannelLabel_Mono: "mono",
        ]
        if let name = names[label] { return name }
        if label >> 16 == 1 { return "discrete \(label & 0xFFFF)" }
        return "\(label)"
    }

    /// "'bltn'", or the number when the bytes aren't printable.
    static func quotedCode(_ value: UInt32) -> String {
        let text = fourCC(value)
        return text == String(value) ? "\(value)" : "'\(text)'"
    }

    static func objectLabel(_ id: AudioObjectID) -> String {
        if id == kAudioObjectUnknown { return "0 (none)" }
        if id == system { return "1 (system object)" }
        if let name = name(of: id) { return "\(id) · \(name)" }
        if let pid = HAL.value(id, HAL.address(kAudioProcessPropertyPID), pid_t.self) {
            return "\(id) · " + (HAL.string(id, HAL.address(kAudioProcessPropertyBundleID)).flatMap { $0.isEmpty ? nil : $0 }
                ?? executableName(pid) ?? "pid \(pid)")
        }
        return "\(id)"
    }

    static func pidLabel(_ pid: pid_t) -> String {
        if pid == -1 { return "-1 (no one)" }
        if pid == 0 { return "0" }
        if pid == getpid() { return "\(pid) · this process" }
        return executableName(pid).map { "\(pid) · \($0)" } ?? "\(pid)"
    }

    static func rangeLabel(_ r: AudioValueRange) -> String {
        r.mMinimum == r.mMaximum ? "\(number(r.mMinimum))" : "\(number(r.mMinimum)) to \(number(r.mMaximum))"
    }

    private static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e12 ? "\(Int64(value))" : "\(value)"
    }

    /// "48000 Hz · lpcm · Float32 · 2 ch · interleaved".
    static func formatLabel(_ f: AudioStreamBasicDescription) -> String {
        var parts = ["\(number(f.mSampleRate)) Hz", quotedCode(f.mFormatID)]
        if f.mFormatID == kAudioFormatLinearPCM {
            let isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0
            parts.append((isFloat ? "Float" : "Int") + "\(f.mBitsPerChannel)")
        } else if f.mBitsPerChannel > 0 {
            parts.append("\(f.mBitsPerChannel)-bit")
        }
        parts.append("\(f.mChannelsPerFrame) ch")
        if f.mFormatID == kAudioFormatLinearPCM {
            parts.append(f.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? "non-interleaved" : "interleaved")
        }
        if f.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 { parts.append("non-mixable") }
        parts.append(String(format: "flags 0x%X", f.mFormatFlags))
        return parts.joined(separator: " · ")
    }

    private static func shortFormat(_ f: AudioStreamBasicDescription) -> String {
        let isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0
        return "\(isFloat ? "Float" : "Int")\(f.mBitsPerChannel) · \(f.mChannelsPerFrame) ch"
    }
}

// MARK: - Public taps

/// A process tap that other apps can see. Private taps, which is what a default
/// CATapDescription makes, are visible only to the app that made them.
public struct HALTapInfo: Sendable, Hashable, Identifiable {
    public var id: AudioObjectID
    public var uid: String?
    /// Nil when the description can't be read.
    public var name: String?
    /// The tap's format, such as "48000 Hz · 'lpcm' · Float32 · 2 ch".
    public var format: String?
    /// Process object IDs it taps, or with `isExclusive`, the ones it leaves out.
    public var processObjectIDs: [AudioObjectID]
    public var bundleIDs: [String]
    public var isExclusive: Bool
    public var isMono: Bool
    public var isMixdown: Bool
    public var isPrivate: Bool
    public var muteBehavior: String?
    public var deviceUID: String?
    public var hasDescription: Bool
}

extension HALInspector {
    /// The taps in `kAudioHardwarePropertyTapList`, with as much of each description as can be
    /// read. Call it off the main thread.
    public static func publicTaps() -> [HALTapInfo] {
        HAL.array(system, HAL.address(kAudioHardwarePropertyTapList), AudioObjectID.self).map { tap in
            let uid = HAL.string(tap, HAL.address(kAudioTapPropertyUID))
            let format = HAL.value(tap, HAL.address(kAudioTapPropertyFormat), AudioStreamBasicDescription.self).map(formatLabel)
            guard let d = readTapDescription(tap) else {
                return HALTapInfo(id: tap, uid: uid, name: nil, format: format, processObjectIDs: [], bundleIDs: [],
                                  isExclusive: false, isMono: false, isMixdown: false, isPrivate: false,
                                  muteBehavior: nil, deviceUID: nil, hasDescription: false)
            }
            var bundleIDs: [String] = []
            if #available(macOS 26.0, *) { bundleIDs = d.bundleIDs }
            return HALTapInfo(id: tap, uid: uid, name: d.name.isEmpty ? nil : d.name, format: format,
                              processObjectIDs: d.processes, bundleIDs: bundleIDs, isExclusive: d.isExclusive,
                              isMono: d.isMono, isMixdown: d.isMixdown, isPrivate: d.isPrivate,
                              muteBehavior: muteBehaviorLabel(d.muteBehavior), deviceUID: d.deviceUID,
                              hasDescription: true)
        }
    }
}

// MARK: - Watching

/// Calls back when properties of one object change, with the addresses that changed. With the
/// default wildcard address it hears every property of the object. Registering a listener is
/// the only thing the inspector asks of the HAL besides reads.
public final class HALPropertyWatcher: @unchecked Sendable {
    public static let wildcard = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertySelectorWildcard, mScope: kAudioObjectPropertyScopeWildcard,
        mElement: kAudioObjectPropertyElementWildcard)

    private let object: AudioObjectID
    private let address: AudioObjectPropertyAddress
    private let queue = DispatchQueue(label: "local.patchbay.inspector", qos: .userInitiated)
    private var block: AudioObjectPropertyListenerBlock?
    private let lock = NSLock()

    /// Nil when the HAL refused the listener, for example because the object has gone.
    public init?(object: AudioObjectID, address: AudioObjectPropertyAddress = HALPropertyWatcher.wildcard,
                 onChange: @escaping @Sendable ([AudioObjectPropertyAddress]) -> Void) {
        self.object = object
        self.address = address
        let block: AudioObjectPropertyListenerBlock = { count, addresses in
            onChange(Array(UnsafeBufferPointer(start: addresses, count: Int(count))))
        }
        var a = address
        guard AudioObjectAddPropertyListenerBlock(object, &a, queue, block) == noErr else { return nil }
        self.block = block
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard let block else { return }
        var a = address
        _ = AudioObjectRemovePropertyListenerBlock(object, &a, queue, block)
        self.block = nil
    }

    deinit { stop() }
}

// MARK: - Copy as Swift

extension HALInspector {
    /// A self-contained Swift snippet that finds the object the way that survives a reboot (by
    /// UID where there is one; object IDs are reassigned) and reads the row's property with the
    /// type its header gives.
    public static func swiftSnippet(for row: HALPropertyRow, on node: HALNode) -> String {
        let spec = row.spec
        var helpers: [String] = []
        let find = findFunction(node.locator ?? .objectID(node.objectID ?? 0), title: node.title, helpers: &helpers)
        let element = row.element == kAudioObjectPropertyElementMain ? "kAudioObjectPropertyElementMain" : "\(row.element)"
        var lines = [
            "import CoreAudio",
            "import Foundation",
            "",
            "// \(spec.name) ('\(spec.code)'), \(row.scope.label.lowercased()) scope, on \(node.title).",
            "// Read-only: this snippet never sets anything.",
        ]
        for helper in helpers { lines += ["", helper] }
        lines += ["", find, ""]
        if let body = readBody(spec.type, name: spec.name) {
            lines += [
                "if let object = findObject() {",
                "    var address = AudioObjectPropertyAddress(",
                "        mSelector: \(spec.name),",
                "        mScope: \(row.scope.constantName),",
                "        mElement: \(element))",
                body.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n"),
                "} else {",
                "    print(\"Not found\")",
                "}",
            ]
        } else {
            lines += [
                "if let object = findObject() {",
                "    // \(spec.name): \(row.notes.last ?? "not something to read on its own.")",
                "    // See its entry in AudioHardware.h or AudioHardwareBase.h.",
                "    print(object)",
                "}",
            ]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func literal(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static let translateHelper = """
        /// Turns a UID or bundle ID into an object ID. UIDs last; object IDs change across reboots.
        func objectID(for uid: String, translating selector: AudioObjectPropertySelector) -> AudioObjectID? {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var qualifier = uid as CFString
            var id = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = withUnsafePointer(to: &qualifier) {
                AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                           UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
            }
            return status == noErr && id != kAudioObjectUnknown ? id : nil
        }
        """

    private static let listHelper = """
        func objectIDs(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope) -> [AudioObjectID] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return [] }
            var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
            return ids
        }
        """

    private static let uint32Helper = """
        func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
        }
        """

    private static let processHelper = """
        /// A process object by pid. A pid lasts only as long as the process, so look it up again
        /// after the app relaunches.
        func processObject(pid: pid_t) -> AudioObjectID? {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var qualifier = pid
            var id = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                    UInt32(MemoryLayout<pid_t>.size), &qualifier, &size, &id)
            return status == noErr && id != kAudioObjectUnknown ? id : nil
        }
        """

    private static func findFunction(_ locator: HALLocator, title: String, helpers: inout [String]) -> String {
        func translate(_ uid: String, _ selector: String) -> String {
            if !helpers.contains(translateHelper) { helpers.append(translateHelper) }
            return "objectID(for: \(literal(uid)), translating: \(selector))"
        }
        func device(_ uid: String) -> String { translate(uid, "kAudioHardwarePropertyTranslateUIDToDevice") }
        switch locator {
        case .system:
            return "func findObject() -> AudioObjectID? { AudioObjectID(kAudioObjectSystemObject) }"
        case .device(let uid):
            return "func findObject() -> AudioObjectID? { \(device(uid)) }"
        case .clockDevice(let uid):
            return "func findObject() -> AudioObjectID? { \(translate(uid, "kAudioHardwarePropertyTranslateUIDToClockDevice")) }"
        case .tap(let uid):
            return "func findObject() -> AudioObjectID? { \(translate(uid, "kAudioHardwarePropertyTranslateUIDToTap")) }"
        case .box(let uid):
            return "func findObject() -> AudioObjectID? { \(translate(uid, "kAudioHardwarePropertyTranslateUIDToBox")) }"
        case .plugIn(let bundleID):
            return "func findObject() -> AudioObjectID? { \(translate(bundleID, "kAudioHardwarePropertyTranslateBundleIDToPlugIn")) }"
        case .process(let pid):
            helpers.append(processHelper)
            return "func findObject() -> AudioObjectID? { processObject(pid: \(pid)) }"
        case .stream(let uid, let scope, let index):
            let lookup = device(uid)
            helpers.append(listHelper)
            return """
                func findObject() -> AudioObjectID? {
                    guard let device = \(lookup) else { return nil }
                    // Streams have no UID: take the device's \(scope.label.lowercased()) stream by position.
                    let streams = objectIDs(device, kAudioDevicePropertyStreams, \(scope.constantName))
                    return streams.indices.contains(\(index)) ? streams[\(index)] : nil
                }
                """
        case .control(let uid, let classCode, let scope, let element):
            let lookup = device(uid)
            helpers += [listHelper, uint32Helper]
            let className = HALCatalog.classNames[classCode] ?? "0x" + String(fourCharCode(classCode), radix: 16)
            return """
                func findObject() -> AudioObjectID? {
                    guard let device = \(lookup) else { return nil }
                    // Controls have no UID: match the class, scope and element instead.
                    return objectIDs(device, kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal).first { control in
                        uint32(control, kAudioObjectPropertyClass) == \(className)
                            && uint32(control, kAudioControlPropertyScope) == \(scope.constantName)
                            && uint32(control, kAudioControlPropertyElement) == \(element)
                    }
                }
                """
        case .owned(let uid, let classCode, let index):
            let lookup = device(uid)
            helpers += [listHelper, uint32Helper]
            let className = HALCatalog.classNames[classCode] ?? "0x" + String(fourCharCode(classCode), radix: 16)
            return """
                func findObject() -> AudioObjectID? {
                    guard let aggregate = \(lookup) else { return nil }
                    let owned = objectIDs(aggregate, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal)
                        .filter { uint32($0, kAudioObjectPropertyClass) == \(className) }
                    return owned.indices.contains(\(index)) ? owned[\(index)] : nil
                }
                """
        case .objectID(let id):
            return """
                // \(title) has nothing stable to look it up by. This ID lasts until the next reboot.
                func findObject() -> AudioObjectID? { AudioObjectID(\(id)) }
                """
        }
    }

    /// The statements that read and print the value, given `object` and `address`. Nil when the
    /// property isn't read on its own.
    private static func readBody(_ type: HALValueType, name: String) -> String? {
        func fixed(_ swiftType: String, _ initial: String, print: String = "print(value)") -> String {
            """
            var value: \(swiftType) = \(initial)
            var size = UInt32(MemoryLayout<\(swiftType)>.size)
            let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
            if status == noErr {
                \(print.replacingOccurrences(of: "\n", with: "\n    "))
            } else {
                print("Error", status)
            }
            """
        }
        func list(_ element: String, _ initial: String) -> String {
            """
            var size: UInt32 = 0
            var status = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size)
            var value = [\(element)](repeating: \(initial), count: Int(size) / MemoryLayout<\(element)>.stride)
            if status == noErr { status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) }
            if status == noErr { print(value) } else { print("Error", status) }
            """
        }
        func object(_ cfType: String, _ convert: String, comment: String = "// The caller owns the result, so take it retained.",
                    take: String = "takeRetainedValue()") -> String {
            """
            var value: Unmanaged<\(cfType)>?
            var size = UInt32(MemoryLayout<Unmanaged<\(cfType)>?>.size)
            let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
            \(comment)
            if status == noErr, let value { print(value.\(take)\(convert)) } else { print("Error", status) }
            """
        }
        func raw(_ type: String, _ use: String) -> String {
            """
            var size: UInt32 = 0
            var status = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size)
            let raw = UnsafeMutableRawPointer.allocate(byteCount: max(Int(size), MemoryLayout<\(type)>.size),
                                                       alignment: MemoryLayout<\(type)>.alignment)
            defer { raw.deallocate() }
            if status == noErr { status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, raw) }
            if status == noErr {
            \(use)
            } else {
                print("Error", status)
            }
            """
        }
        let printCode = """
            // A four-character code, such as 'bltn'.
            print(String(decoding: withUnsafeBytes(of: value.bigEndian) { Array($0) }, as: UTF8.self))
            """
        switch type {
        case .uint32: return fixed("UInt32", "0")
        case .flag: return fixed("UInt32", "0", print: "print(value != 0)")
        case .fourCC, .classID, .transport, .terminalType, .scope:
            return fixed("UInt32", "0", print: printCode)
        case .direction: return fixed("UInt32", "0", print: "print(value == 0 ? \"output\" : \"input\")")
        case .osStatus: return fixed("OSStatus", "0")
        case .pid: return fixed("pid_t", "0", print: "print(value == -1 ? \"no one\" : \"pid \\(value)\")")
        case .objectID: return fixed("AudioObjectID", "AudioObjectID(kAudioObjectUnknown)")
        case .float32: return fixed("Float32", "0")
        case .float64: return fixed("Float64", "0")
        case .valueRange: return fixed("AudioValueRange", "AudioValueRange()")
        case .asbd: return fixed("AudioStreamBasicDescription", "AudioStreamBasicDescription()")
        case .objectIDList: return list("AudioObjectID", "0")
        case .uint32List, .fourCCList: return list("UInt32", "0")
        case .valueRangeList: return list("AudioValueRange", "AudioValueRange()")
        case .rangedFormatList: return list("AudioStreamRangedDescription", "AudioStreamRangedDescription()")
        case .string: return object("CFString", " as String")
        case .url: return object("CFURL", " as URL")
        case .stringArray: return object("CFArray", " as? [String] ?? []")
        case .dictionary: return object("CFDictionary", " as NSDictionary")
        case .tapDescription:
            return object("CATapDescription", "", comment: """
                // The header doesn't say who releases this object. Taking it unretained risks a
                // small leak rather than a crash.
                """, take: "takeUnretainedValue()")
        case .bufferList:
            return raw("AudioBufferList", """
                    let buffers = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
                    print(buffers.map(\\.mNumberChannels))
                """)
        case .channelLayout:
            return raw("AudioChannelLayout", """
                    let layout = raw.assumingMemoryBound(to: AudioChannelLayout.self).pointee
                    print(layout.mChannelLayoutTag, layout.mNumberChannelDescriptions)
                """)
        case .needs(.uid):
            return """
                // The qualifier is the UID or bundle ID to look up.
                var qualifier = "the-uid-to-look-up" as CFString
                var value = AudioObjectID(kAudioObjectUnknown)
                var size = UInt32(MemoryLayout<AudioObjectID>.size)
                let status = withUnsafePointer(to: &qualifier) {
                    AudioObjectGetPropertyData(object, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &value)
                }
                if status == noErr { print(value) } else { print("Error", status) }
                """
        case .needs(.pid):
            return """
                // The qualifier is the pid to look up; this one is the snippet's own.
                var qualifier = getpid()
                var value = AudioObjectID(kAudioObjectUnknown)
                var size = UInt32(MemoryLayout<AudioObjectID>.size)
                let status = AudioObjectGetPropertyData(object, &address, UInt32(MemoryLayout<pid_t>.size), &qualifier,
                                                        &size, &value)
                if status == noErr { print(value) } else { print("Error", status) }
                """
        case .needs, .notRead:
            return nil
        }
    }
}
