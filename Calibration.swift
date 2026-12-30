import AVFoundation
import CoreAudio

/// Plays three short sweeps through the built-in speakers and listens with the default microphone.
/// Returns the tuning for the engine: low cut, then frequency, gain and width of one bell.
func calibrateSpeaker(progress: (String) -> Void) throws -> (fit: [Float], response: [Float], spread: Float) {
    let out = defaultOutput(), volume = addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput), mute = addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
    guard isBuiltInSpeaker(out) else { throw Fail("Speaker Fit is for the built-in speakers") }
    func level() -> Float { (try? read(out, mute, UInt32(0))) == 1 ? 0 : (try? read(out, volume, Float32(0))) ?? 0 }
    let start = level(); guard start >= 0.5 else { throw Fail("Set the volume to at least 50% first") }
    guard otherPlayers().allSatisfy(isSystemService) else { throw Fail("Pause other sound first") }
    let ok = DispatchSemaphore(value: 0); var granted = false
    AVCaptureDevice.requestAccess(for: .audio) { granted = $0; ok.signal() }; ok.wait()
    guard granted else { throw Fail("Speaker Fit needs the microphone") }
    let mic = try Mic(); defer { mic.close() }
    let rate = try read(out, addr(kAudioDevicePropertyNominalSampleRate), Float64(0))
    guard rate == mic.rate else { throw Fail("microphone and speaker run at different rates") }
    let n = Int(rate * 3); var sweep = [Float](repeating: 0, count: n); cal_sweep(&sweep, Int32(n), rate)
    var runs: [[Float]] = []
    for i in 1...3 {
        progress("Listening, \(i) of 3")
        mic_arm(mic.rec); Thread.sleep(forTimeInterval: 0.3)
        let player = sweep_create(sweep, Int32(n), 0.12); var proc: AudioDeviceIOProcID?
        defer { sweep_destroy(player) }
        try check(AudioDeviceCreateIOProcID(out, sweep_ioproc, UnsafeMutableRawPointer(player), &proc), "create sweep player")
        defer { AudioDeviceStop(out, proc); AudioDeviceDestroyIOProcID(out, proc!) }
        try check(AudioDeviceStart(out, proc), "play sweep")
        for _ in 0..<36 { Thread.sleep(forTimeInterval: 0.1); if level() != start { throw Fail("Stopped: volume changed") } }
        var samples: UnsafePointer<Float>?, db = [Float](repeating: 0, count: Int(CAL_BANDS)), snr = db
        let got = mic_stop(mic.rec, &samples)
        guard let samples, cal_analyze(samples, got, sweep, Int32(n), rate, &db, &snr) else { throw Fail("The microphone heard nothing") }
        guard snr[5...17].min()! >= 10 else { throw Fail("Too noisy here, try somewhere quieter") }
        runs.append(db)
    }
    let mean = (0..<Int(CAL_BANDS)).map { b in runs.map { $0[b] }.reduce(0, +) / 3 }
    let spread = (5...17).map { b in runs.map { $0[b] }.max()! - runs.map { $0[b] }.min()! }.max()!
    guard spread <= 2 else { throw Fail(String(format: "Readings differed by %.1f dB, keep still and try again", spread)) }
    var low = Float(0), hz = Float(0); cal_derive(mean, &low, &hz)
    return ([low, hz, 3, 0.8], mean, spread)
}
