import AppKit
import AVFoundation
import CoreAudio
import ServiceManagement
import SwiftUI

func say(_ s: String) { print(s); fflush(stdout) }
func loadFit(_ path: String?) -> [Float] {
    guard let path, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    return text.split(whereSeparator: \.isWhitespace).compactMap { Float($0) }
}

final class Mic {
    let rec = mic_create(48000 * 60), rate: Double
    private var dev = AudioObjectID(0), proc: AudioDeviceIOProcID?
    init() throws {
        dev = try read(system, addr(kAudioHardwarePropertyDefaultInputDevice), AudioObjectID(0))
        rate = try read(dev, addr(kAudioDevicePropertyNominalSampleRate), Float64(0))
        try check(AudioDeviceCreateIOProcID(dev, mic_ioproc, UnsafeMutableRawPointer(rec), &proc), "create mic callback")
        try check(AudioDeviceStart(dev, proc), "start mic")
    }
    func save(_ path: String) throws -> Int {
        var p: UnsafePointer<Float>?
        let n = Int(mic_stop(rec, &p))
        try Data(bytes: p!, count: n * 4).write(to: URL(fileURLWithPath: path))
        return n
    }
    func close() { if let proc { AudioDeviceStop(dev, proc); AudioDeviceDestroyIOProcID(dev, proc) }; proc = nil }
}

// Plan file lines: name  off|0|1|2|3|4  boostDB  audioFile|-  seconds  [band1,band2,band3,band4,output]
// "off" removes the tap: plain macOS. The last field is a tone shape in dB.
func measure(plan: String, dir: String, fit: String?) throws {
    let ok = DispatchSemaphore(value: 0); var granted = false
    AVCaptureDevice.requestAccess(for: .audio) { granted = $0; ok.signal() }
    ok.wait()
    guard granted else { throw Fail("microphone permission not granted") }
    let out = try read(system, addr(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0))
    say("output \(try uid(out)) volume \(try read(out, addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput), Float32(0)))")
    let mic = try Mic(); say("mic rate \(mic.rate)")
    defer { mic.close() }
    var booster: Graph?
    // A volume or mic-gain change invalidates the run, and may mean the listener wants quiet: stop at once.
    var player: Process?
    let inDev = try read(system, addr(kAudioHardwarePropertyDefaultInputDevice), AudioObjectID(0)), t0 = Date()
    Thread.detachNewThread {
        var last = ""
        while true {
            let o = kAudioObjectPropertyScopeOutput
            let v = (try? read(out, addr(kAudioDevicePropertyVolumeScalar, o), Float32(-1))) ?? -1, m = (try? read(out, addr(kAudioDevicePropertyMute, o), UInt32(9))) ?? 9
            let g = (try? read(inDev, addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput), Float32(-1))) ?? -1
            let now = "volume \(v) mute \(m) micGain \(g)"
            if !last.isEmpty && now != last { say("ERROR volume changed during test (\(now)), run stopped"); player?.terminate(); exit(2) }
            if now != last { say(String(format: "  [%.1fs] ", Date().timeIntervalSince(t0)) + now); last = now }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    for line in try String(contentsOfFile: plan, encoding: .utf8).split(separator: "\n") {
        let f = line.split(separator: " ").map(String.init)
        guard f.count == 5 || f.count == 6, let boost = Float(f[2]), let secs = Double(f[4]) else { throw Fail("bad plan line: \(line)") }
        if f[1] == "off" { booster = nil } else {
            if booster == nil { booster = try Graph(output: out, fit: loadFit(fit)) }
            rl_mixer_set(booster!.mixer, 0, Int32(f[1])!, boost, 0)
            let shape = f.count == 6 ? f[5].split(separator: ",").compactMap { Float($0) } : [0, 0, 0, 0, 0]
            guard shape.count == 5 else { throw Fail("bad shape: \(line)") }
            rl_set_shape(booster!.engine(0), shape, shape[4])
        }
        player = nil
        if f[3] != "-" { player = try Process.run(URL(fileURLWithPath: "/usr/bin/afplay"), arguments: [f[3]]) }
        Thread.sleep(forTimeInterval: 0.8)  // let playback, gain and compressors settle
        if let b = booster { _ = rl_stats(b.engine(0)) }
        mic_arm(mic.rec)
        Thread.sleep(forTimeInterval: secs)
        let n = try mic.save("\(dir)/\(f[0]).f32")
        let st = booster.map { (rl_stats($0.engine(0)), rl_mixer_stats($0.mixer)) }
        player?.terminate(); player?.waitUntilExit()
        say("step \(f[0]) micFrames \(n) " + (st.map { "callbacks \($0.1.callbacks) nonzero \($0.0.nonzeroFrames)/\($0.0.frames) bad \($0.1.badLayout) in \($0.0.inPeak) out \($0.0.outPeak)" } ?? "tap off"))
        Thread.sleep(forTimeInterval: 0.3)
    }
}

/// Live recovery test. Plays a very quiet clip, processes it, sends silence to the speakers, and breaks things on purpose.
func stress(clip: String, soakMinutes: Double, fit: String?) throws {
    var bad = 0
    func expect(_ ok: Bool, _ what: String) { say((ok ? "ok    " : "FAIL  ") + what); if !ok { bad += 1 } }
    func players() throws -> Process { try Process.run(URL(fileURLWithPath: "/usr/bin/afplay"), arguments: [clip]) }
    var player = try players(); defer { player.terminate() }
    let lock = NSLock(); var device: () -> AudioObjectID = defaultOutput
    let sup = Supervisor(fit: loadFit(fit), remember: false); sup.silent = true
    sup.output = { lock.withLock { device }() }
    sup.log = { say("        " + $0) }
    /// Seconds until sound flows again, or nil.
    func recovery(within limit: Double) -> Double? {
        let t0 = Date()
        while Date().timeIntervalSince(t0) < limit {
            Thread.sleep(forTimeInterval: 0.05)
            if !player.isRunning { player = try! players() }
            let a = sup.snapshot(); guard a.state.running, let x = a.stats else { continue }
            Thread.sleep(forTimeInterval: 0.1)
            let b = sup.snapshot(); if let y = b.stats, b.state.rebuilds == a.state.rebuilds, y.nonzeroFrames > x.nonzeroFrames { return Date().timeIntervalSince(t0) }
        }
        return nil
    }
    func leftovers() -> Int { readList(system, addr(kAudioHardwarePropertyTapList)).count + readList(system, addr(kAudioHardwarePropertyDevices)).count }
    let before = leftovers()
    sup.set(mode: Int32(RL_SPEAKER), boost: 24); sup.start()
    let first = recovery(within: 10); expect(first != nil, "starts (\(first ?? -1) s)")
    guard first != nil else { throw Fail("never started") }
    expect(sup.snapshot().state.isSpeaker, "recognises built-in speakers")
    Thread.sleep(forTimeInterval: 2); say(String(format: "        added delay reported by macOS, engine included: %.1f ms", sup.snapshot().output!.pathDelayMs))

    func fault(_ name: String, limit: Double, _ f: () -> Void) {
        let n = sup.snapshot().state.rebuilds; f(); let t0 = Date()
        while sup.snapshot().state.rebuilds == n && Date().timeIntervalSince(t0) < limit { Thread.sleep(forTimeInterval: 0.05) }
        let rebuilt = sup.snapshot().state.rebuilds > n, r = recovery(within: 5)
        expect(rebuilt && r != nil, String(format: "%@: sound back after %.1f s", name, Date().timeIntervalSince(t0)))
    }
    fault("callbacks stop", limit: 6) { sup.inject(.stall) }
    fault("tap delivers only zeros", limit: 8) { sup.inject(.zeros) }
    fault("device settings change", limit: 4) { sup.inject(.settingsChanged) }
    fault("sleep and wake", limit: 6) { sup.willSleep(); Thread.sleep(forTimeInterval: 2); sup.didWake() }
    fault("output device disappears for 3 s", limit: 15) { lock.withLock { device = { 0 } }; sup.inject(.settingsChanged); Thread.sleep(forTimeInterval: 3); lock.withLock { device = defaultOutput } }
    let n = sup.snapshot().state.rebuilds; for _ in 0..<20 { sup.inject(.settingsChanged); Thread.sleep(forTimeInterval: 0.02) }
    Thread.sleep(forTimeInterval: 2); let burst = sup.snapshot().state.rebuilds - n; expect(burst == 1, "20 rapid changes cause \(burst) rebuild")
    sup.log = { _ in }
    var slow = 0.0; for _ in 0..<50 { sup.inject(.settingsChanged); Thread.sleep(forTimeInterval: 0.35); slow = max(slow, recovery(within: 5) ?? 99) }
    expect(slow < 5, String(format: "50 rebuilds in a row, slowest %.2f s", slow))
    sup.log = { say("        " + $0) }

    say("soak: \(soakMinutes) min"); let end = Date().addingTimeInterval(soakMinutes * 60), rebuildsBefore = sup.snapshot().state.rebuilds
    var last = sup.snapshot().stats!, lastAt = Date(), worstGap = 0.0, badBefore = sup.snapshot().output!.badLayout; let dropsBefore = sup.snapshot().output!.dropouts
    while Date() < end {
        Thread.sleep(forTimeInterval: 0.25)
        if !player.isRunning { player = try players(); Thread.sleep(forTimeInterval: 1); lastAt = Date() }
        let now = sup.snapshot(); guard let s = now.stats, let o = now.output else { continue }
        if s.nonzeroFrames != last.nonzeroFrames { lastAt = Date() }
        worstGap = max(worstGap, Date().timeIntervalSince(lastAt)); if o.badLayout < badBefore { badBefore = 0 }
        last = s
    }
    let final = sup.snapshot()
    expect(worstGap < 1, String(format: "soak: longest gap without sound %.2f s", worstGap))
    expect(final.output!.badLayout == badBefore, "soak: no bad callbacks"); expect(final.output!.outPeak <= 1, "soak: output in range")
    expect(final.output!.dropouts <= dropsBefore, "soak: \(final.output!.dropouts - min(dropsBefore, final.output!.dropouts)) dropouts in \(final.output!.callbacks) callbacks")
    say("        unplanned rebuilds during soak: \(final.state.rebuilds - rebuildsBefore)")
    let done = DispatchSemaphore(value: 0); sup.stop { done.signal() }; done.wait(); Thread.sleep(forTimeInterval: 0.5)
    expect(leftovers() == before, "nothing left behind in macOS (\(before) audio objects before, \(leftovers()) after)")
    if bad > 0 { throw Fail("\(bad) checks failed") }
}

/// Live per-app test with two tiny player apps and one command-line player, very quiet and with silent output.
func appsTest(dir: String, clip: String) throws {
    var bad = 0; func expect(_ ok: Bool, _ what: String) { say((ok ? "ok    " : "FAIL  ") + what); if !ok { bad += 1 } }
    func tone(_ n: String, _ amp: String) throws -> Process { try Process.run(URL(fileURLWithPath: "\(dir)/Tone\(n).app/Contents/MacOS/Tone\(n)"), arguments: [amp]) }
    var a = try tone("A", "0.001"); let b = try tone("B", "0.003"), c = try Process.run(URL(fileURLWithPath: "/usr/bin/afplay"), arguments: [clip])
    defer { a.terminate(); b.terminate(); c.terminate() }
    let sup = Supervisor(fit: loadFit(fitPath), remember: false); sup.silent = true; sup.log = { say("        " + $0) }
    let A = SoundApp(id: "local.redline.tonea", name: "A", bundles: ["local.redline.tonea"]), B = SoundApp(id: "local.redline.toneb", name: "B", bundles: ["local.redline.toneb"])
    sup.set(mode: Int32(RL_SPEAKER), boost: 0); sup.start(); Thread.sleep(forTimeInterval: 2)
    say("        bundle IDs seen: \(otherPlayers().map { bundleID(ofProcess: $0) }.sorted())")
    /// Peak of one source over half a second: input and output.
    func peak(_ i: Int) -> (Float, Float) { _ = sup.snapshot(source: i); Thread.sleep(forTimeInterval: 0.5); let s = sup.snapshot(source: i).stats; return (s?.inPeak ?? -1, s?.outPeak ?? -1) }
    func near(_ x: Float, _ y: Float) -> Bool { abs(x - y) < 0.12 * y }
    c.terminate(); c.waitUntilExit(); Thread.sleep(forTimeInterval: 0.3)
    let both = peak(0).0; expect(both > 0.0019 && both < 0.0041, "without app levels, both apps arrive together (\(both))")  // same pitch, any phase
    sup.set(app: A, offset: 6); Thread.sleep(forTimeInterval: 1.5)
    expect(near(peak(1).0, 0.001) && near(peak(0).0, 0.003), "A split out: A \(peak(1).0), rest \(peak(0).0)")
    sup.set(app: B, offset: -12); Thread.sleep(forTimeInterval: 1.5)
    expect(near(peak(1).0, 0.001) && near(peak(2).0, 0.003) && peak(0).0 == 0, "A and B split out: A \(peak(1).0), B \(peak(2).0), rest \(peak(0).0)")
    Thread.sleep(forTimeInterval: 4); let before = peak(2).1, aLow = peak(1).1; sup.set(app: A, offset: 12); Thread.sleep(forTimeInterval: 4)
    expect(peak(1).1 > aLow * 1.3 && near(peak(2).1, before), "raising A leaves B alone: A \(aLow) to \(peak(1).1), B \(before) to \(peak(2).1)")
    let n = sup.snapshot().state.rebuilds; a.terminate(); a.waitUntilExit(); Thread.sleep(forTimeInterval: 1); a = try tone("A", "0.001"); Thread.sleep(forTimeInterval: 3)
    expect(near(peak(1).0, 0.001) && peak(0).0 == 0, "A quits and reopens, still on its own level: A \(peak(1).0), rest \(peak(0).0), rebuilds \(sup.snapshot().state.rebuilds - n)")
    let o = sup.snapshot(); say(String(format: "        added delay with 3 sources: %.1f ms, bad callbacks %d", o.output!.pathDelayMs, Int(o.output!.badLayout)))
    // Fair A/B: both sides must land on the original's loudness.
    func gain() -> Float { Thread.sleep(forTimeInterval: 5); let o = sup.snapshot().output!; return o.lufsOut - o.lufsIn }
    sup.set(app: A, offset: 0); sup.set(app: B, offset: 0); sup.set(mode: Int32(RL_SPEAKER), boost: 12); let g = gain()
    sup.set(compare: .redline(g)); let matched = gain(); sup.set(compare: .original); let original = gain(); sup.set(compare: .off); let after = gain()
    expect(g > 6 && abs(matched) < 0.5 && abs(original) < 0.1 && abs(after - g) < 0.5, "fair A/B: gain \(g), matched \(matched), original \(original), afterwards \(after) dB")
    let done = DispatchSemaphore(value: 0); sup.stop { done.signal() }; done.wait(); if bad > 0 { throw Fail("\(bad) checks failed") }
}

let args = CommandLine.arguments
let app = NSApplication.shared
let fitPath = Bundle.main.path(forResource: "fit", ofType: "txt")
var delegate: AppDelegate?  // NSApplication does not keep its delegate alive
if args.count >= 4, args[1] == "measure" {
    Thread.detachNewThread {
        do { try measure(plan: args[2], dir: args[3], fit: args.count > 4 ? args[4] : fitPath); say("DONE"); exit(0) }
        catch { say("ERROR \(error)"); exit(1) }
    }
} else if args.count >= 2, args[1] == "calibrate" {
    Thread.detachNewThread {  // twice, to see whether the readings repeat; changes no settings
        do {
            let a = try calibrateSpeaker { say($0) }, b = try calibrateSpeaker { say($0) }
            say("tuning 1: \(a.fit)  spread \(a.spread) dB"); say("tuning 2: \(b.fit)  spread \(b.spread) dB")
            say("response, 315 Hz to 5 kHz: " + a.response[5...17].map { String(format: "%.1f", $0) }.joined(separator: " "))
            let d = (5...17).map { abs(a.response[$0] - b.response[$0]) }.max()!; say(String(format: "largest difference between calibrations: %.1f dB (limit 2)", d)); say("DONE"); exit(0)
        } catch { say("ERROR \(error)"); exit(1) }
    }
} else if args.count >= 4, args[1] == "apps" {
    Thread.detachNewThread { do { try appsTest(dir: args[2], clip: args[3]); say("DONE"); exit(0) } catch { say("ERROR \(error)"); exit(1) } }
} else if args.count >= 4, args[1] == "stress" {
    Thread.detachNewThread {
        do { try stress(clip: args[2], soakMinutes: Double(args[3]) ?? 1, fit: fitPath); say("DONE"); exit(0) }
        catch { say("ERROR \(error)"); exit(1) }
    }
} else if args.count >= 3, args[1] == "panel" {
    MainActor.assumeIsolated { drawPanels(to: args[2], only: Array(args.dropFirst(3))) }; exit(0)
} else if args.count >= 3, args[1] == "icon" {
    MainActor.assumeIsolated { drawIcon(to: args[2]) }; exit(0)
} else if args.count >= 3, args[1] == "uicheck" {
    let sup = Supervisor(fit: loadFit(fitPath), remember: false); sup.silent = true
    let m = Model(sup), d = AppDelegate(m); delegate = d; app.delegate = d
    Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { _ in checkUI(d, m, clip: args[2]) }  // not a main-queue block: that would hold up every update
} else if args.count >= 2, args[1] == "logincheck" {  // turns start at login on and off again
    let s = SMAppService.mainApp, before = s.status; say("before: \(before.rawValue)")
    do { try s.register(); say("registered: \(s.status.rawValue) (1 is on)"); if before != .enabled { try s.unregister(); say("unregistered: \(s.status.rawValue)") }; exit(0) } catch { say("ERROR \(error)"); exit(1) }
} else if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").contains(where: { $0 != .current }) {
    exit(0)  // two copies would boost each other
} else {
    delegate = AppDelegate(Model(Supervisor(fit: loadFit(fitPath)))); app.delegate = delegate
}
app.run()
