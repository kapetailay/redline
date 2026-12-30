import AppKit
import CoreAudio

/// Keeps the graph alive through device changes, rate changes, sleep, tap failures and audio-service restarts.
/// Everything happens on `queue`; callers may use any thread.
final class Supervisor {
    struct State { var running = false, message = "Off", device = "", isSpeaker = false, boost: Float = 0, rebuilds = 0; var stats: RLStats?, output: RLStats?; var apps: [SoundApp] = [], offsets: [String: Float] = [:], calibrated = false, tone = Tone.auto, compare = Compare.off, noInput = false }
    /// Fair A/B: both sides play at the original's loudness. `redline` carries the measured gain to take off again.
    enum Compare: Equatable { case off, original, redline(Float) }
    var onChange: ((State) -> Void)?       // called on the main queue
    var log: (String) -> Void = { _ in }
    var output: () -> AudioObjectID = defaultOutput  // replaceable in tests
    var silent = false                                // test hook: process but do not play

    private let queue = DispatchQueue(label: "redline.supervisor", qos: .userInitiated)
    private var fit: [Float]
    private let standardFit: [Float]
    let remember: Bool
    private var graph: Graph?, state = State(), watchdogs: [Watchdog] = []
    private var wanted = false, asleep = false, ticket = 0, failures = 0, mode = Int32(RL_SPEAKER)
    private var speakerBoost: Float = 12, lastUID = ""
    private var custom: [SoundApp] = [], speakerOffsets: [String: Float] = [:], suspended = false, autoGain: [String: Float] = [:], built: [String] = [], heard = false
    private var timer: DispatchSourceTimer?, systemListeners: [Listener] = [], deviceListeners: [Listener] = []
    private var sleepObservers: [NSObjectProtocol] = []

    /// Removes itself when released.
    private final class Listener {
        let id: AudioObjectID; var a: AudioObjectPropertyAddress; let q: DispatchQueue, block: AudioObjectPropertyListenerBlock
        init(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ q: DispatchQueue, _ f: @escaping () -> Void) {
            self.id = id; self.a = a; self.q = q; block = { _, _ in f() }
            AudioObjectAddPropertyListenerBlock(id, &self.a, q, block)
        }
        deinit { AudioObjectRemovePropertyListenerBlock(id, &a, q, block) }
    }

    /// `remember: false` keeps tests away from the user's saved settings.
    init(fit: [Float], remember: Bool = true) {
        standardFit = fit; self.remember = remember
        let saved = remember ? UserDefaults.standard.array(forKey: "speakerFit") as? [Float] : nil
        self.fit = saved ?? fit; state.calibrated = saved != nil
        if remember {
            let d = UserDefaults.standard
            if let b = d.object(forKey: "boost") as? Float { speakerBoost = min(max(b, 0), Boost.speakerLimit) }
            state.tone = d.string(forKey: "tone").flatMap(Tone.init) ?? .auto; heard = d.bool(forKey: "heard")
        }
        state.boost = speakerBoost
        let n = NSWorkspace.shared.notificationCenter
        sleepObservers = [n.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in self?.willSleep() },
                          n.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in self?.didWake() }]
    }

    func start() { queue.async { [self] in
        guard !wanted else { return }
        wanted = true; failures = 0
        systemListeners = [Listener(system, addr(kAudioHardwarePropertyDefaultOutputDevice), queue) { [weak self] in self?.rebuild("output device changed", after: 0.3) },
                           Listener(system, addr(kAudioHardwarePropertyServiceRestarted), queue) { [weak self] in self?.rebuild("audio service restarted", after: 1) }]
        let t = DispatchSource.makeTimerSource(queue: queue); t.schedule(deadline: .now() + 1, repeating: 1); t.setEventHandler { [weak self] in self?.tick() }; t.resume(); timer = t
        rebuild("start", after: 0)
    } }
    func stop(then: @escaping () -> Void = {}) { queue.async { [self] in
        wanted = false; ticket += 1; timer?.cancel(); timer = nil; systemListeners = []; deviceListeners = []; graph = nil
        state.running = false; state.message = "Off"; state.compare = .off; publish(); then()
    } }
    func set(mode m: Int32, boost: Float) { queue.async { [self] in
        mode = m; state.boost = min(max(boost, 0), Boost.limit(speaker: state.isSpeaker || lastUID.isEmpty)); state.compare = .off
        if state.isSpeaker { speakerBoost = state.boost; if remember { UserDefaults.standard.set(speakerBoost, forKey: "boost") } }
        apply()
    } }
    func set(tone: Tone) { queue.async { [self] in state.tone = tone; state.compare = .off; if remember { UserDefaults.standard.set(tone.rawValue, forKey: "tone") }; apply() } }
    func set(compare: Compare) { queue.async { [self] in state.compare = compare; apply() } }
    /// Live levels of the whole mix, for the meters.
    func meter(_ f: @escaping (RLStats?) -> Void) { queue.async { [self] in let s = graph.map { rl_mixer_stats($0.mixer) }; DispatchQueue.main.async { f(s) } } }
    /// Offset of one app against the main boost, -24 to +12 dB.
    func set(app: SoundApp, offset: Float) { queue.async { [self] in
        let v = min(max(offset, -24), 12); state.offsets[app.id] = v
        if state.isSpeaker { speakerOffsets[app.id] = v }
        if let i = custom.firstIndex(where: { $0.id == app.id }) {
            if app.bundles.isSubset(of: custom[i].bundles) { return apply() }
            custom[i].bundles.formUnion(app.bundles)
        } else {
            guard v != 0 else { return publish() }
            guard custom.count < Int(RL_SOURCES) - 1 else { state.offsets[app.id] = nil; log("too many apps with their own level"); return publish() }
            custom.append(app)
        }
        rebuild("app levels changed", after: 0.1); publish()
    } }
    /// Blocks its caller for about 12 seconds. Redline is paused meanwhile, so the sweep reaches the speaker unprocessed.
    func calibrate(progress: @escaping (String) -> Void) throws -> Float {
        queue.sync { suspended = true; ticket += 1; deviceListeners = []; graph = nil }
        defer { queue.async { [self] in suspended = false; rebuild("calibration finished", after: 0) } }
        let r = try calibrateSpeaker(progress: progress)
        queue.sync { fit = r.fit; state.calibrated = true; if remember { UserDefaults.standard.set(r.fit, forKey: "speakerFit") } }
        return r.spread
    }
    func forgetCalibration() { queue.async { [self] in fit = standardFit; state.calibrated = false; if remember { UserDefaults.standard.removeObject(forKey: "speakerFit") }; rebuild("calibration removed", after: 0); publish() } }
    func willSleep() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in if wanted { log("sleep"); asleep = true; ticket += 1; deviceListeners = []; graph = nil }; done.signal() }
        _ = done.wait(timeout: .now() + 2)  // never hold up the Mac going to sleep
    }
    func didWake() { queue.async { [self] in guard asleep else { return }; asleep = false; failures = 0; rebuild("woke up", after: 1) } }

    /// Requests that arrive close together become one rebuild.
    private func rebuild(_ why: String, after delay: Double) {
        guard wanted, !asleep, !suspended else { return }
        ticket += 1; let mine = ticket
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in guard let self, mine == self.ticket, self.wanted, !self.asleep, !self.suspended else { return }; self.build(why) }
    }
    private func build(_ why: String) {
        // Remember the automatic gain, so a rebuild does not make the sound sag and climb back.
        if let graph { for i in 0..<graph.sources { autoGain[i == 0 ? "" : built[i - 1]] = rl_stats(graph.engine(i)).autoGainDB } }
        deviceListeners = []; graph = nil
        let device = output()
        // Starting can hang while another tap-based app holds the device. Say so instead of looking frozen.
        let hung = DispatchWorkItem { [weak self] in DispatchQueue.main.async { self?.onChange?(State(message: "Waiting: another audio app may be blocking")) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: hung)
        defer { hung.cancel() }
        do {
            guard device != 0 else { throw Fail("no output device") }
            let id = try uid(device), speaker = isBuiltInSpeaker(device)
            let g = try Graph(output: device, fit: fit, apps: custom.map(\.bundles)) { g in
                guard id == lastUID else { return }  // never carry gain from the speakers into headphones
                for i in 0..<g.sources { rl_set_autogain(g.engine(i), autoGain[i == 0 ? "" : custom[i - 1].id] ?? autoGain[""] ?? 0) }
            }
            if id != lastUID {
                // Hearing safety: headphones and other devices always start without boost.
                state.boost = speaker ? speakerBoost : 0; lastUID = id; state.compare = .off
                state.offsets = speaker ? speakerOffsets : speakerOffsets.mapValues { min($0, 0) }
            }
            built = custom.map(\.id)
            graph = g; state.isSpeaker = speaker; state.device = id; state.running = true; state.message = "On"; state.rebuilds += 1; failures = 0
            rl_test_hooks(g.mixer, silent, false); apply()
            for p in [addr(kAudioDevicePropertyNominalSampleRate), addr(kAudioDevicePropertyDeviceIsAlive), addr(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput), addr(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)] {
                deviceListeners.append(Listener(device, p, queue) { [weak self] in self?.rebuild("device settings changed", after: 0.3) })
            }
            log("built (\(why)) on \(id) at \(Int(g.sampleRate)) Hz")
        } catch {
            failures += 1; state.running = false; state.message = "Retrying: \(error)"
            log("build failed (\(why)): \(error)")
            rebuild("retry", after: min(0.25 * pow(2, Double(min(failures, 6))), 10))
        }
        watchdogs = Array(repeating: Watchdog(), count: custom.count + 1); for i in watchdogs.indices { watchdogs[i].rebuilt(now: now()) }
        publish()
    }
    private func apply() {
        guard let graph else { return publish() }
        // Speaker stages are measured for the built-in speakers and would only thin out anything else.
        let m = mode == Int32(RL_SPEAKER) && !state.isSpeaker ? Int32(RL_FULL) : mode
        let boost = state.boost * state.tone.drive, room = Boost.limit(speaker: state.isSpeaker) - boost, bands = state.tone.bands(speaker: state.isSpeaker)
        var trim = Float(0), playing = m
        switch state.compare { case .off: break; case .original: playing = Int32(RL_PASS); case .redline(let gain): trim = -max(gain, 0) }
        for i in 0..<graph.sources {
            // Headphone Guard covers apps too: outside the built-in speakers, boost plus app level stays under the limit.
            let offset = i == 0 ? 0 : state.offsets[custom[i - 1].id] ?? 0
            rl_set_shape(graph.engine(i), bands, trim)
            rl_mixer_set(graph.mixer, Int32(i), playing, boost, state.isSpeaker ? offset : min(offset, room))
        }
        publish()
    }
    private func tick() {
        guard let graph, !asleep else { return }
        state.output = rl_mixer_stats(graph.mixer)
        // Sort the playing processes by source, and collect the apps to offer in the list.
        var players = Array(repeating: Set<UInt32>(), count: watchdogs.count), found = custom
        for p in otherPlayers() {
            let b = bundleID(ofProcess: p), visible = soundApp(forProcess: p)
            if isSystemService(p) { continue }
            players[(custom.firstIndex { $0.bundles.contains(b) } ?? -1) + 1].insert(p)
            guard let app = visible else { continue }
            if let i = found.firstIndex(where: { $0.id == app.id }) { found[i].bundles.formUnion(app.bundles) } else { found.append(app) }
        }
        state.apps = found.sorted { $0.name < $1.name }
        // A customised app may start playing from a helper we had not seen before.
        for i in custom.indices where found[i].bundles != custom[i].bundles { custom[i].bundles = found[i].bundles; return rebuild("\(custom[i].name) uses a new helper", after: 0) }
        let stats = watchdogs.indices.map { rl_stats(graph.engine($0)) }
        let audible = stats.indices.filter { stats[$0].inPeak > 0 }
        for i in watchdogs.indices {
            let s = stats[i]; if i == 0 { state.stats = s }
            if s.nonzeroFrames > 0 { state.noInput = false; if !heard { heard = true; if remember { UserDefaults.standard.set(true, forKey: "heard") } } }
            switch watchdogs[i].tick(now: now(), frames: s.frames, nonzero: s.nonzeroFrames, players: players[i], othersAudible: audible.contains { $0 != i }) {
            case .fine: continue
            case .stalled: return rebuild("callbacks stopped", after: 0)
            case .zeros:
                if !heard { state.noInput = true }  // never any sound so far: most likely the permission is missing
                return rebuild("only zeros while \(i == 0 ? "an app" : custom[i - 1].name) plays", after: 0)
            }
        }
        publish()
    }
    private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    private func publish() { let s = state; DispatchQueue.main.async { [weak self] in self?.onChange?(s) } }

    // Test faults and inspection.
    enum Fault { case stall, zeros, settingsChanged }
    func inject(_ f: Fault) { queue.sync { switch f { case .stall: graph?.injectStall(); case .zeros: if let graph { rl_test_hooks(graph.mixer, silent, true) }; case .settingsChanged: rebuild("injected change", after: 0.3) } } }
    func snapshot(source i: Int = 0) -> (state: State, stats: RLStats?, output: RLStats?) { queue.sync { (state, graph.flatMap { i <= custom.count ? rl_stats($0.engine(i)) : nil }, graph.map { rl_mixer_stats($0.mixer) }) } }
}
