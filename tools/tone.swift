import AVFoundation
// Tiny player used by the per-app test. Argument: amplitude.
let amp = Float(CommandLine.arguments[1])!, engine = AVAudioEngine(); var phase = Float(0)
let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
let node = AVAudioSourceNode(format: format) { _, _, n, list in
    for i in 0..<Int(n) { phase += 2 * .pi * 500 / 48000; if phase > 2 * .pi { phase -= 2 * .pi }
        for b in UnsafeMutableAudioBufferListPointer(list) { b.mData!.assumingMemoryBound(to: Float.self)[i] = amp * sin(phase) } }
    return noErr
}
engine.attach(node); engine.connect(node, to: engine.mainMixerNode, format: format); try engine.start(); RunLoop.main.run()
