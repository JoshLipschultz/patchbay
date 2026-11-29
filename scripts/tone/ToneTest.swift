import AVFoundation
import CoreAudio
import Foundation

// An app with its own bundle ID that plays a sine tone to the default output (or to
// `-outputUID`), for testing taps
// without anything anyone can hear: at the default amplitude (1e-4, -80 dBFS) the tone is far
// below hearing, yet every sample is non-zero, so a tap that can hear it says so.
//
//   open -n build/ToneTest.app --args -amplitude 0.0001 -seconds 30 -frequency 440 [-outputUID <uid>]
//
// Quits by itself after `seconds`. Bundle ID local.patchbay.tonetest.

let args = UserDefaults.standard
let amplitude = min(0.01, max(0, args.object(forKey: "amplitude") == nil ? 1e-4 : args.double(forKey: "amplitude")))
let seconds = args.object(forKey: "seconds") == nil ? 30 : max(1, args.double(forKey: "seconds"))
let frequency = args.object(forKey: "frequency") == nil ? 440 : max(20, args.double(forKey: "frequency"))

let engine = AVAudioEngine()
// Another output than the default: set on the output unit before anything reads its format.
if let uid = args.string(forKey: "outputUID"), !uid.isEmpty {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cfUID = uid as CFString
    var device = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let found = withUnsafeMutablePointer(to: &cfUID) {
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
    }
    guard found == noErr, device != kAudioObjectUnknown, let unit = engine.outputNode.audioUnit else {
        FileHandle.standardError.write("ToneTest: no output device \(uid)\n".data(using: .utf8)!)
        exit(1)
    }
    let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                      &device, UInt32(MemoryLayout<AudioObjectID>.size))
    guard status == noErr else {
        FileHandle.standardError.write("ToneTest: couldn't play to \(uid): \(status)\n".data(using: .utf8)!)
        exit(1)
    }
}
let format = engine.outputNode.inputFormat(forBus: 0)
let rate = format.sampleRate
var phase = 0.0
let step = 2 * Double.pi * frequency / rate

let source = AVAudioSourceNode { _, _, frameCount, bufferList -> OSStatus in
    let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
    for frame in 0..<Int(frameCount) {
        // Offset so no sample is exactly zero.
        let value = Float(amplitude * (0.5 + 0.5 * sin(phase)) + amplitude * 0.01)
        phase += step
        if phase > 2 * Double.pi { phase -= 2 * Double.pi }
        for buffer in buffers {
            buffer.mData?.assumingMemoryBound(to: Float.self)[frame] = value
        }
    }
    return noErr
}

engine.attach(source)
do {
    try engine.connectNode(source, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
    try engine.start()
} catch {
    FileHandle.standardError.write("ToneTest: couldn't start: \(error)\n".data(using: .utf8)!)
    exit(1)
}
print("ToneTest: playing \(frequency) Hz at amplitude \(amplitude) for \(seconds) s at \(rate) Hz")
DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
    engine.stop()
    exit(0)
}
dispatchMain()
