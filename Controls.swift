// What the dial, tone buttons and volume keys mean. Pure logic, tested in watchdog_test.swift.
enum Tone: String, CaseIterable {
    case auto = "Auto", voice = "Voice", music = "Music"
    /// Level per compressor band (split at 300, 1200 and 4500 Hz) in dB, on top of the engine's own tuning.
    /// The speaker tuning already trades bass for upper mids; Music takes that back.
    func bands(speaker: Bool) -> [Float] {
        switch self {
        case .auto: [0, 0, 0, 0]
        case .voice: [-3, 0, 2, 0]
        case .music: speaker ? [2, 0, -1.5, 0] : [0, 0, 0, 0]
        }
    }
    /// Less drive leaves drums and dynamics more room.
    var drive: Float { self == .music ? 0.5 : 1 }
    var help: String {
        switch self {
        case .auto: "Loudest balanced sound"
        case .voice: "Clearer speech, less rumble"
        case .music: "Fuller bass and a bit more punch, slightly quieter"
        }
    }
}
enum Boost {
    static let speakerLimit: Float = 24, guardLimit: Float = 12, step: Float = 1.5, redline: Float = 0.75  // redline: fraction of the dial
    static func limit(speaker: Bool) -> Float { speaker ? speakerLimit : guardLimit }

    /// The new boost for a volume key press, or nil when macOS should handle the key as usual.
    /// Boost only takes over at full volume; turning down goes through the boost first.
    static func volumeKey(up: Bool, fine: Bool, volume: Float, muted: Bool, on: Bool, boost: Float, limit: Float) -> Float? {
        guard on, !muted, volume >= 0.999, up || boost > 0 else { return nil }
        return min(max(boost + (up ? 1 : -1) * (fine ? step / 4 : step), 0), limit)
    }
}
