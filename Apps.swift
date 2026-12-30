import AppKit
import CoreAudio

/// An app the user can give its own level. Browsers play sound from helper processes, so one app can own several bundle IDs.
struct SoundApp: Identifiable, Equatable { let id: String; var name: String; var bundles: Set<String> }

func bundleID(ofProcess p: AudioObjectID) -> String {
    var a = addr(kAudioProcessPropertyBundleID), v: Unmanaged<CFString>?, n = UInt32(MemoryLayout<CFString?>.size)
    guard AudioObjectGetPropertyData(p, &a, 0, nil, &n, &v) == noErr, let v else { return "" }
    return v.takeRetainedValue() as String
}
private func parent(of pid: pid_t) -> pid_t {
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    return sysctl(&mib, 4, &info, &size, nil, 0) == 0 && size > 0 ? info.kp_eproc.e_ppid : 0
}
/// The visible app behind an audio process, or nil for system sounds and command-line tools.
func soundApp(forProcess p: AudioObjectID) -> SoundApp? {
    let bundle = bundleID(ofProcess: p); guard !bundle.isEmpty else { return nil }
    // Safari's sound comes from a shared web process that macOS starts itself, so its parent does not name the app.
    if bundle.hasPrefix("com.apple.WebKit") { return SoundApp(id: "com.apple.Safari", name: "Safari and web views", bundles: ["com.apple.Safari", bundle]) }
    var pid = (try? read(p, addr(kAudioProcessPropertyPID), pid_t(0))) ?? 0
    for _ in 0..<6 where pid > 1 {
        if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular, let id = app.bundleIdentifier {
            return SoundApp(id: id, name: app.localizedName ?? id, bundles: [id, bundle])
        }
        pid = parent(of: pid)
    }
    return nil
}
/// macOS services hold output open without playing. CoreSpeech does so whenever a microphone opens.
func isSystemService(_ p: AudioObjectID) -> Bool { bundleID(ofProcess: p).hasPrefix("com.apple.") && soundApp(forProcess: p) == nil }
