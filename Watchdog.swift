// Decides when a running tap has silently died. Pure logic, tested in watchdog_test.swift.
struct Watchdog {
    enum Verdict: Equatable { case fine, stalled, zeros }
    static let stallAfter = 2.0, firstZeroWait = 3.0, longestZeroWait = 60.0
    private var frames: UInt64 = 0, nonzero: UInt64 = 0, players: Set<UInt32> = []
    private var framesAt = 0.0, nonzeroAt = 0.0, zeroWait = firstZeroWait, triedWhileOthersPlay = false

    /// Call after every rebuild: counters may restart and the new tap deserves a fresh chance.
    mutating func rebuilt(now: Double) { framesAt = now; nonzeroAt = now; frames = 0; nonzero = 0 }

    /// `players`: other processes that currently hold audio output open. They may legitimately be playing silence,
    /// which looks identical to a dead tap. Rebuilding during true silence is inaudible, so do it, but ever less often.
    mutating func tick(now: Double, frames f: UInt64, nonzero n: UInt64, players p: Set<UInt32>, othersAudible: Bool = false) -> Verdict {
        if !p.isSubset(of: players) { triedWhileOthersPlay = false; zeroWait = Self.firstZeroWait; framesAt = now; nonzeroAt = now }  // someone new started
        players = p
        if f != frames { frames = f; framesAt = now }
        if n != nonzero { nonzero = n; nonzeroAt = now; zeroWait = Self.firstZeroWait; triedWhileOthersPlay = false }
        if p.isEmpty { framesAt = now; nonzeroAt = now; return .fine }
        if now - framesAt >= Self.stallAfter { framesAt = now; return .stalled }
        // A rebuild interrupts every source. While another one is audible, try once after a long wait, then leave it alone.
        if othersAudible {
            guard !triedWhileOthersPlay, now - nonzeroAt >= Self.longestZeroWait else { return .fine }
            triedWhileOthersPlay = true; nonzeroAt = now; return .zeros
        }
        if now - nonzeroAt >= zeroWait { nonzeroAt = now; zeroWait = min(zeroWait * 2, Self.longestZeroWait); return .zeros }
        return .fine
    }
}
