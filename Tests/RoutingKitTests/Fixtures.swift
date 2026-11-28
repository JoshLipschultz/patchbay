import Foundation
@testable import RoutingKit

/// Fixtures modelled on a real Mac: built-in speakers and mic, plus optional USB and Bluetooth.
enum Fixture {
    static let speakers = DeviceID(72)
    static let mic = DeviceID(79)
    static let dac = DeviceID(90)
    static let airPods = DeviceID(95)
    static let ownPID: Int32 = 500

    static func device(_ id: DeviceID, _ name: String, _ transport: Transport, out: Int, in inputs: Int,
                       rate: Double = 48_000, hog: Int32? = nil) -> AudioDevice {
        AudioDevice(id: id, uid: "uid-\(id)", name: name, transport: transport, outputChannels: out,
                    inputChannels: inputs, nominalRate: rate, availableRates: [44_100, 48_000, 88_200, 96_000],
                    hogPID: hog)
    }

    static func process(_ objectID: UInt32, pid: Int32, bundleID: String?, path: String?,
                        appName: String? = nil, appBundleID: String? = nil, output: [DeviceID] = [],
                        input: [DeviceID] = [], playing: Bool = false, recording: Bool = false) -> AudioProcess {
        AudioProcess(objectID: objectID, pid: pid, bundleID: bundleID, executablePath: path,
                     appBundlePath: path.flatMap(AppGrouping.outermostAppBundle), appName: appName,
                     appBundleID: appBundleID, isRunningInput: recording, isRunningOutput: playing,
                     inputDevices: input, outputDevices: output)
    }

    static let rox = process(1, pid: 10013, bundleID: "com.zealsprince.rox",
                             path: "/Applications/rox.app/Contents/MacOS/rox", appName: "rox",
                             output: [speakers], playing: true)
    static let coreSpeech = process(2, pid: 1312, bundleID: "com.apple.CoreSpeech",
                                    path: "/System/Library/PrivateFrameworks/CoreSpeech.framework/corespeechd",
                                    recording: true)
    static let chrome = process(3, pid: 53237, bundleID: "com.google.Chrome",
                                path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                                appName: "Google Chrome")
    static let chromeHelper = process(
        4, pid: 53322, bundleID: "com.google.Chrome.helper",
        path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/"
            + "Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
        appName: "Google Chrome")
    static let webKitA = process(5, pid: 3571, bundleID: "com.apple.WebKit.GPU",
                                 path: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/"
                                     + "com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU")
    static let webKitB = process(6, pid: 15729, bundleID: "com.apple.WebKit.GPU",
                                 path: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/"
                                     + "com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU")
    static let controlCenter = process(7, pid: 1322, bundleID: "com.apple.controlcenter",
                                       path: "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter",
                                       appName: "Control Center")
    static let midiSetup = process(8, pid: 10038, bundleID: "com.apple.audio.AudioMIDISetup",
                                   path: "/System/Applications/Utilities/Audio MIDI Setup.app/Contents/MacOS/Audio MIDI Setup",
                                   appName: "Audio MIDI Setup")
    static let tool = process(9, pid: 39362, bundleID: nil, path: "/opt/homebrew/bin/sox")

    /// The state seen on the real machine: rox holds the speakers, CoreSpeech records unlisted.
    static func mac(speakersHog: Int32? = 10013, extraDevices: [AudioDevice] = [],
                    processes: [AudioProcess]? = nil, defaultOutput: DeviceID? = speakers,
                    at time: Date = Date(timeIntervalSince1970: 1_000)) -> RoutingSnapshot {
        RoutingSnapshot(
            devices: [device(speakers, "MacBook Pro Speakers", .builtIn, out: 2, in: 0, rate: 44_100, hog: speakersHog),
                      device(mic, "MacBook Pro Microphone", .builtIn, out: 0, in: 1)] + extraDevices,
            processes: processes ?? [rox, coreSpeech, chrome, chromeHelper, webKitA, webKitB, controlCenter, midiSetup, tool],
            defaultOutput: defaultOutput, defaultInput: mic, defaultSystemOutput: defaultOutput,
            ownPID: ownPID, takenAt: time)
    }
}
