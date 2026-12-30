@main struct WatchdogTest {
    static func main() {
        // Runs one-second ticks; returns the times at which a rebuild was asked for.
        func sim(_ secs: Int, _ w: inout Watchdog, from: Int = 0, frames: (Int) -> UInt64, nonzero: (Int) -> UInt64, players: (Int) -> Set<UInt32>) -> [(Int, Watchdog.Verdict)] {
            var r: [(Int, Watchdog.Verdict)] = []
            for t in from..<(from + secs) { let v = w.tick(now: Double(t), frames: frames(t), nonzero: nonzero(t), players: players(t)); if v != .fine { r.append((t, v)); w.rebuilt(now: Double(t)) } }
            return r
        }
        func fps(_ t: Int) -> UInt64 { UInt64(t + 1) * 48000 }
        var w = Watchdog()
        precondition(sim(3600, &w, frames: fps, nonzero: fps, players: { _ in [7] }).isEmpty, "healthy playback must never rebuild")
        w = Watchdog()
        precondition(sim(3600, &w, frames: { _ in 0 }, nonzero: { _ in 0 }, players: { _ in [] }).isEmpty, "nothing playing must never rebuild")
        w = Watchdog()
        let stall = sim(30, &w, frames: { fps(min($0, 10)) }, nonzero: { fps(min($0, 10)) }, players: { _ in [7] })
        precondition(stall.first! == (12, .stalled), "stall noticed at \(stall)")
        w = Watchdog()
        let dead = sim(30, &w, frames: fps, nonzero: { fps(min($0, 10)) }, players: { _ in [7] })
        precondition(dead.first! == (13, .zeros), "dead tap noticed at \(dead)")
        w = Watchdog()
        let quiet = sim(3600, &w, frames: fps, nonzero: { _ in 0 }, players: { _ in [7] })
        precondition(quiet.count < 70, "long silence caused \(quiet.count) rebuilds")
        let woke = sim(20, &w, from: 3600, frames: fps, nonzero: { _ in 0 }, players: { $0 >= 3605 ? [7, 8] : [7] })
        precondition(woke.contains { $0.0 >= 3605 && $0.0 <= 3608 }, "a new player must restart quick checks: \(woke)")
        w = Watchdog(); var interruptions = 0
        for t in 0..<3600 where w.tick(now: Double(t), frames: fps(t), nonzero: 0, players: [7], othersAudible: true) != .fine { interruptions += 1; w.rebuilt(now: Double(t)) }
        precondition(interruptions == 1, "a silent app interrupted the others \(interruptions) times")
        print("ok    watchdog")
        func key(_ up: Bool, _ boost: Float, volume: Float = 1, muted: Bool = false, on: Bool = true, fine: Bool = false, limit: Float = 24) -> Float? { Boost.volumeKey(up: up, fine: fine, volume: volume, muted: muted, on: on, boost: boost, limit: limit) }
        precondition(key(true, 0) == 1.5 && key(true, 6, fine: true) == 6.375 && key(false, 6) == 4.5)
        precondition(key(true, 24) == 24 && key(true, 11, limit: 12) == 12 && key(false, 1) == 0, "limits")
        precondition(key(false, 0) == nil && key(true, 6, volume: 0.94) == nil && key(false, 6, volume: 0.94) == nil, "macOS keeps the key")
        precondition(key(true, 6, muted: true) == nil && key(true, 6, on: false) == nil, "macOS keeps the key")
        print("ok    volume keys")
    }
}
