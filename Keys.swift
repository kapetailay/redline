import AppKit
import AudioToolbox
import Carbon.HIToolbox
import CoreAudio

/// The Mac's volume for an output, 1 when the device has no volume control of its own (HDMI).
func outputVolume(_ d: AudioObjectID) -> (level: Float, muted: Bool) {
    let o = kAudioObjectPropertyScopeOutput
    let v = (try? read(d, addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, o), Float32(1))) ?? (try? read(d, addr(kAudioDevicePropertyVolumeScalar, o), Float32(1))) ?? 1
    return (v, (try? read(d, addr(kAudioDevicePropertyMute, o), UInt32(0))) == 1)
}

/// Sees the volume keys before macOS does. Needs the Accessibility permission. Runs on the main thread.
final class VolumeKeys {
    /// Returns true when the press was used and macOS should not see it.
    private let press: (_ up: Bool, _ fine: Bool) -> Bool
    private var tap: CFMachPort?, source: CFRunLoopSource?, swallowed: Set<Int> = []

    init?(press: @escaping (Bool, Bool) -> Bool) {
        self.press = press
        let me = Unmanaged.passUnretained(self).toOpaque(), systemDefined = CGEventMask(1) << NSEvent.EventType.systemDefined.rawValue
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: systemDefined, callback: { _, type, event, me in
            Unmanaged<VolumeKeys>.fromOpaque(me!).takeUnretainedValue().handle(type, event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: me)
        guard let tap else { return nil }
        source = CFMachPortCreateRunLoopSource(nil, tap, 0); CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
    }
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let tap { CGEvent.tapEnable(tap: tap, enable: true) }; return false }
        guard type.rawValue == NSEvent.EventType.systemDefined.rawValue, let e = NSEvent(cgEvent: event), e.subtype.rawValue == 8 else { return false }
        let key = (e.data1 >> 16) & 0xFFFF, down = (e.data1 >> 8) & 0xFF == 0xA
        guard key == Int(NX_KEYTYPE_SOUND_UP) || key == Int(NX_KEYTYPE_SOUND_DOWN) else { return false }
        guard down else { return swallowed.remove(key) != nil }  // a release goes wherever its press went
        let option = e.modifierFlags.contains(.option), shift = e.modifierFlags.contains(.shift)
        if !(option && !shift), press(key == Int(NX_KEYTYPE_SOUND_UP), option && shift) { swallowed.insert(key); return true }  // Option alone opens Sound settings
        swallowed.remove(key); return false
    }
}

/// Global shortcuts: Control-Option-Command with B (on or off), Up and Down (boost). They need no permission.
final class HotKeys {
    enum Key: UInt32, CaseIterable { case toggle = 1, up, down; var code: Int { switch self { case .toggle: kVK_ANSI_B; case .up: kVK_UpArrow; case .down: kVK_DownArrow } } }
    private let action: (Key) -> Void
    private(set) var registered = 0
    /// Test aid: delivers a shortcut the way macOS does.
    static func simulate(_ k: Key) {
        var e: EventRef?, id = EventHotKeyID(signature: 0x524C_494E, id: k.rawValue)
        CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &e)
        SetEventParameter(e, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id); SendEventToEventTarget(e, GetApplicationEventTarget())
    }
    init(_ action: @escaping (Key) -> Void) {  // lives as long as the app, so nothing is unregistered
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, me in
            var id = EventHotKeyID(); GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            if let key = Key(rawValue: id.id) { Unmanaged<HotKeys>.fromOpaque(me!).takeUnretainedValue().action(key) }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        for k in Key.allCases {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(k.code), UInt32(controlKey | optionKey | cmdKey), EventHotKeyID(signature: 0x524C_494E, id: k.rawValue), GetApplicationEventTarget(), 0, &ref)
            if status == noErr { registered += 1 }
        }
    }
}
