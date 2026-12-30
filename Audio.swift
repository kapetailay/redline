import CoreAudio
import Foundation

struct Fail: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }
func check(_ s: OSStatus, _ what: String) throws { if s != noErr { throw Fail("\(what) failed: \(s)") } }

func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    .init(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
func read<T: BitwiseCopyable>(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ initial: T) throws -> T {
    var a = a, v = initial, n = UInt32(MemoryLayout<T>.size)
    try check(withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id, &a, 0, nil, &n, $0) }, "read property \(a.mSelector)")
    return v
}
func readList(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress) -> [AudioObjectID] {
    var a = a, n = UInt32(0)
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
    var v = [AudioObjectID](repeating: 0, count: Int(n) / 4)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr else { return [] }
    return Array(v.prefix(Int(n) / 4))
}
func uid(_ id: AudioObjectID) throws -> String {
    var a = addr(kAudioDevicePropertyDeviceUID), v: Unmanaged<CFString>?, n = UInt32(MemoryLayout<CFString?>.size)
    try check(AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v), "read UID")
    guard let v else { throw Fail("device has no UID") }
    return v.takeRetainedValue() as String
}
let system = AudioObjectID(kAudioObjectSystemObject)

func defaultOutput() -> AudioObjectID { (try? read(system, addr(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0))) ?? 0 }

func ownProcess() throws -> AudioObjectID {
    var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject), pid = getpid(), me = AudioObjectID(0), n = UInt32(4)
    try check(AudioObjectGetPropertyData(system, &a, 4, &pid, &n, &me), "find own process")
    guard me != kAudioObjectUnknown else { throw Fail("own audio process not registered") }
    return me
}
/// Other processes that hold audio output open right now.
func otherPlayers() -> Set<AudioObjectID> {
    let me = (try? ownProcess()) ?? 0
    return Set(readList(system, addr(kAudioHardwarePropertyProcessObjectList)).filter {
        $0 != me && ((try? read($0, addr(kAudioProcessPropertyIsRunningOutput), UInt32(0))) ?? 0) != 0
    })
}
/// Only the Mac's own speakers get speaker processing and a remembered boost.
func isBuiltInSpeaker(_ id: AudioObjectID) -> Bool {
    guard (try? read(id, addr(kAudioDevicePropertyTransportType), UInt32(0))) == kAudioDeviceTransportTypeBuiltIn else { return false }
    if let source = try? read(id, addr(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput), UInt32(0)) { return source == 0x6973_706B }  // 'ispk'
    return (try? uid(id)) == "BuiltInSpeakerDevice"
}

/// One tap per source, one private aggregate device and one callback, tied to one output device.
/// Source 0 is everything except `apps`; each app gets a source of its own.
final class Graph {
    let mixer: OpaquePointer, sources: Int, output: AudioObjectID, sampleRate: Double
    private var taps: [AudioObjectID] = [], agg = AudioObjectID(0), proc: AudioDeviceIOProcID?

    init(output: AudioObjectID, fit: [Float], apps: [Set<String>] = [], prepare: (Graph) -> Void = { _ in }) throws {
        self.output = output
        sampleRate = try read(output, addr(kAudioDevicePropertyNominalSampleRate), Float64(0))
        guard sampleRate >= 8000 else { throw Fail("output device reports \(sampleRate) Hz") }
        sources = apps.count + 1
        mixer = rl_mixer_create(sampleRate, Int32(apps.count + 1))
        if let low = fit.first {
            let r = stride(from: 1, to: fit.count - 2, by: 3).map { (fit[$0], fit[$0 + 1], fit[$0 + 2]) }
            for i in 0...apps.count { rl_set_fit(engine(i), low, r.map(\.0), r.map(\.1), r.map(\.2), Int32(r.count)) }
        }
        prepare(self)  // audio is not running yet
        do { try start(apps) } catch { teardown(); rl_mixer_destroy(mixer); throw error }
    }
    func engine(_ i: Int) -> OpaquePointer { rl_mixer_engine(mixer, Int32(i)) }
    private func start(_ apps: [Set<String>]) throws {
        let outUID = try uid(output)
        // Exclude ourselves, or our own output would feed back into the tap.
        let rest = CATapDescription(stereoGlobalTapButExcludeProcesses: [try ownProcess()])
        rest.bundleIDs = apps.flatMap { $0 }
        let descriptions = [rest] + apps.map { ids in
            let d = CATapDescription(stereoMixdownOfProcesses: []); d.bundleIDs = Array(ids)
            d.isProcessRestoreEnabled = true  // keeps working when the app quits and reopens
            return d
        }
        for d in descriptions {
            d.muteBehavior = .mutedWhenTapped  // if we crash, macOS lets the original sound through again
            d.isPrivate = true
            var tap = AudioObjectID(0); try check(AudioHardwareCreateProcessTap(d, &tap), "create tap"); taps.append(tap)
            let format = try read(tap, addr(kAudioTapPropertyFormat), AudioStreamBasicDescription())
            guard format.mBitsPerChannel == 32, format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mChannelsPerFrame == 2 else { throw Fail("unexpected tap format") }
        }
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Redline", kAudioAggregateDeviceUIDKey: "local.redline." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,  // true makes starting wait until something plays
            // No input channels: a headset's microphone must not be switched on by us.
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID, kAudioSubDeviceInputChannelsKey: 0]],
            kAudioAggregateDeviceTapListKey: descriptions.map { [kAudioSubTapUIDKey: $0.uuid.uuidString, kAudioSubTapDriftCompensationKey: true] },
        ]
        try check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg), "create aggregate device")
        let rate = try read(agg, addr(kAudioDevicePropertyNominalSampleRate), Float64(0))
        guard rate == sampleRate else { throw Fail("rates differ: \(rate) and \(sampleRate)") }
        // Smaller buffers than the default 512 save 11 ms. Best effort: some devices only allow their own size.
        var size = addr(kAudioDevicePropertyBufferFrameSize), frames = UInt32(rate > 96000 ? 1024 : rate > 48000 ? 512 : 256)
        AudioObjectSetPropertyData(agg, &size, 0, nil, 4, &frames)
        try check(AudioDeviceCreateIOProcID(agg, rl_ioproc, UnsafeMutableRawPointer(mixer), &proc), "create callback")
        try check(AudioDeviceStart(agg, proc), "start audio")
    }
    /// Test fault: stop callbacks behind the supervisor's back.
    func injectStall() { if let proc { AudioDeviceStop(agg, proc) } }
    private func teardown() {
        if let proc { AudioDeviceStop(agg, proc); AudioDeviceDestroyIOProcID(agg, proc) }
        if agg != 0 { AudioHardwareDestroyAggregateDevice(agg) }
        for tap in taps { AudioHardwareDestroyProcessTap(tap) }
        proc = nil; agg = 0; taps = []
    }
    deinit { teardown(); rl_mixer_destroy(mixer) }
}
