import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

/// Everything the panel shows. Main thread only; the supervisor does the work.
final class Model: ObservableObject {
    @Published var state = Supervisor.State()
    @Published var on = false
    @Published var boost: Float = 12
    @Published var tone = Tone.auto
    @Published var level = 0.0       // how far the sound swings right now, 0 to 1
    @Published var open = false
    @Published var inSettings = false
    @Published var login = SMAppService.Status.notRegistered
    @Published var loginError = ""
    @Published var gain: Float?
    @Published var fitNote = ""
    @Published var calibrating = false
    @Published var wantsKeys = false
    @Published var keysWork = false
    let supervisor: Supervisor
    private var store: UserDefaults? { supervisor.remember ? .standard : nil }
    var changed: () -> Void = {}              // menu bar icon
    var flash: (String, Float) -> Void = { _, _ in }  // on-screen boost display: text and fill
    private(set) var hotkeys: HotKeys?
    private var keys: VolumeKeys?, meterTimer: Timer?, permissionTimer: Timer?, device = ""

    init(_ s: Supervisor) { supervisor = s; s.onChange = { [weak self] in self?.adopt($0) } }
    var limit: Float { Boost.limit(speaker: state.isSpeaker || device.isEmpty) }
    var comparing: Bool { state.compare != .off }

    func launch() {
        hotkeys = HotKeys { [weak self] key in
            guard let self else { return }
            switch key {
            case .toggle: self.set(on: !self.on); self.flash(self.on ? "Redline on" : "Redline off", self.on ? self.boost / self.limit : 0)
            case .up: self.nudge(Boost.step)
            case .down: self.nudge(-Boost.step)
            }
        }
        guard let d = store else { return }
        if d.bool(forKey: "volumeKeys") { wantsKeys = true; startKeys() }
        if d.bool(forKey: "on") { set(on: true) }
    }
    private func adopt(_ new: Supervisor.State) {
        if new.device.isEmpty && !device.isEmpty { state.message = new.message; return }  // only a notice, not a new device
        if new.device != device { device = new.device; boost = new.boost }  // follow the safe level chosen for a new device
        tone = new.tone; state = new; if !new.running { gain = nil; level = 0 }; changed()
    }
    func set(on v: Bool) {
        on = v; store?.set(v, forKey: "on")
        if v { supervisor.start() } else { supervisor.stop() }
        changed()
    }
    func set(boost v: Float) { boost = min(max(v, 0), limit); supervisor.set(mode: Int32(RL_SPEAKER), boost: boost) }
    func nudge(_ by: Float) {
        guard on else { return flash("Redline is off", 0) }
        set(boost: boost + by); showBoost()
    }
    private func showBoost() { flash(String(format: "Boost %.0f%%", boost / limit * 100) + (boost >= limit ? ", maximum" : ""), boost / limit) }

    // Volume keys
    func set(keys v: Bool) {
        wantsKeys = v; store?.set(v, forKey: "volumeKeys")
        guard v else { keys = nil; keysWork = false; permissionTimer?.invalidate(); return }
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        startKeys()
    }
    private func startKeys() {
        permissionTimer?.invalidate()
        if AXIsProcessTrusted() {
            keys = VolumeKeys { [weak self] up, fine in
                guard let self else { return false }
                let v = outputVolume(defaultOutput())
                guard let b = Boost.volumeKey(up: up, fine: fine, volume: v.level, muted: v.muted, on: self.on && self.state.running, boost: self.boost, limit: self.limit) else { return false }
                self.set(boost: b); self.showBoost(); return true
            }
        }
        keysWork = keys != nil
        if !keysWork { permissionTimer = .scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in self?.startKeys() } }  // until the user allows it
    }

    // Start at login. macOS keeps this setting; the user can also change it in System Settings.
    func set(login v: Bool) {
        loginError = ""
        do { if v { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { loginError = error.localizedDescription }
        login = SMAppService.mainApp.status
    }

    // Meters run only while the panel is open.
    func panel(open: Bool) {
        meterTimer?.invalidate(); meterTimer = nil
        guard open else { if comparing { supervisor.set(compare: .off) }; return }  // never leave the quieter comparison running
        login = SMAppService.mainApp.status
        meterTimer = .scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.supervisor.meter { self?.show($0) } }
    }
    private func show(_ s: RLStats?) {
        guard on, let s else { return }
        // Against the last 3 seconds, so the wave moves with the beat even when the engine holds the peaks level.
        level = s.lufsNow < -60 ? 0 : min(max(0.65 + Double(s.lufsNow - s.lufsOut) / 12, 0.1), 1)
        if !comparing { gain = s.lufsIn > -60 && s.lufsOut > -60 ? s.lufsOut - s.lufsIn : nil }
    }
    func calibrate() {
        calibrating = true
        Thread.detachNewThread { [self] in
            let note: String
            do { let spread = try supervisor.calibrate { p in DispatchQueue.main.async { self.fitNote = p } }; note = String(format: "Done. Readings agreed within %.1f dB.", spread) } catch { note = "\(error)" }
            DispatchQueue.main.async { self.fitNote = note; self.calibrating = false }
        }
    }
}

// MARK: Building blocks

/// The main control: a glass knob on a red track. Drag anywhere, or use the arrow keys.
struct BoostSlider: View {
    let value: Float, limit: Float, live: Bool, gain: Float?, set: (Float) -> Void
    @Environment(\.accessibilityReduceMotion) private var still
    @FocusState private var focused: Bool
    @State private var held = false
    @State private var byKeyboard = false
    private let size = 40.0
    private var part: Double { Double(value / limit) }
    var body: some View {
        GeometryReader { g in
            let travel = g.size.width - size, x = travel * part, zone = Double(Boost.redline)
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.09))
                Capsule().fill(LinearGradient(colors: [.redline.opacity(0.55), .redline], startPoint: .leading, endPoint: .trailing)).frame(width: x + size)
                // The red zone starts here.
                Capsule().fill(part > zone ? .white.opacity(0.7) : .primary.opacity(0.3)).frame(width: 2, height: 12).offset(x: travel * zone + size / 2)
                Circle().fill(.white.opacity(0.85)).padding(4).frame(width: size, height: size).glassEffect(.regular.interactive(), in: .circle)
                    .shadow(color: .black.opacity(0.2), radius: held ? 8 : 4, y: 2).scaleEffect(held && !still ? 1.12 : 1).offset(x: x)
            }
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0).onChanged { d in held = true; go(Float(min(max((d.location.x - size / 2) / travel, 0), 1)) * limit) }.onEnded { _ in held = false })
        }
        .frame(height: size)
        .animation(still ? nil : .snappy(duration: 0.2), value: value).animation(still ? nil : .snappy(duration: 0.2), value: held)
        .overlay { if focused && byKeyboard { Capsule().stroke(Color.primary.opacity(0.35), lineWidth: 1.5).padding(-3) } }
        .focusable().focused($focused).focusEffectDisabled()
        .onChange(of: focused) { byKeyboard = focused && NSApp.currentEvent?.type == .keyDown }
        .onMoveCommand { d in byKeyboard = true; switch d { case .up, .right: go(value + Boost.step); case .down, .left: go(value - Boost.step); @unknown default: break } }
        .accessibilityElement().accessibilityLabel("Boost").accessibilityValue(live ? "\(Int((part * 100).rounded())) percent" + (gain.map { String(format: ", %.0f decibels louder", $0) } ?? "") : "Off")
        .accessibilityAdjustableAction { go(value + ($0 == .increment ? Boost.step : -Boost.step)) }
        .opacity(live ? 1 : 0.4).disabled(!live)
    }
    /// A light tap in the trackpad on entering the red zone and at the end.
    private func go(_ v: Float) {
        let v = min(max(v, 0), limit), was = value / limit, now = v / limit
        if (was < Boost.redline) != (now < Boost.redline) || (now == 1 && was < 1) { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
        set(v)
    }
}
/// Buttons in a row with a highlight that slides to the chosen one.
struct Choices<T: Hashable>: View {
    let label: String, options: [(T, String)], chosen: T, pick: (T) -> Void
    @Namespace private var space
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.0) { option, name in
                Button { pick(option) } label: { Text(name).fontWeight(option == chosen ? .semibold : .regular).frame(maxWidth: .infinity).frame(height: 30).contentShape(Capsule()) }
                    .buttonStyle(.plain).accessibilityAddTraits(option == chosen ? .isSelected : [])
                    .background { if option == chosen { Capsule().fill(.background.opacity(0.75)).shadow(color: .black.opacity(0.15), radius: 3, y: 1).matchedGeometryEffect(id: "pill", in: space) } }
            }
        }
        .padding(3).background(.primary.opacity(0.09), in: Capsule())
        .animation(still ? nil : .snappy(duration: 0.28), value: chosen)
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}
/// The system glass button fades out whenever the panel is not the active window; this one stays readable.
private struct Frost: ButtonStyle {
    var tall = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.fontWeight(.medium).padding(.horizontal, 14).frame(height: tall ? 36 : 28)
            .background(.primary.opacity(c.isPressed ? 0.2 : 0.1), in: Capsule()).overlay { Capsule().strokeBorder(.white.opacity(0.18)) }
            .contentShape(Capsule()).scaleEffect(c.isPressed ? 0.97 : 1).opacity(enabled ? 1 : 0.4).animation(.snappy(duration: 0.15), value: c.isPressed)
    }
}
private struct Glass: ViewModifier {
    let radius: Double
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.clipShape(shape).glassEffect(.regular, in: shape)
            .overlay { shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1).allowsHitTesting(false) }
    }
}

// MARK: Panel

struct Panel: View {
    @ObservedObject var m: Model
    @Environment(\.accessibilityReduceMotion) private var still
    static let width = 340.0, margin = 24.0
    private var live: Bool { m.on && m.state.running }
    private var part: Double { Double(m.boost / m.limit) }
    private var status: String {
        if !m.on { return "Normal Mac sound. macOS asks once to allow System Audio Recording; nothing is saved." }
        if !m.state.running { return m.state.message == "Off" ? "Starting" : m.state.message }
        if m.state.noInput { return "No sound reaches Redline. If something is playing, allow Redline under Screen & System Audio Recording." }
        if m.comparing { return "Both play at the original's loudness, so you compare sound, not volume." }
        if !m.state.isSpeaker { return "Headphone Guard: starts at 0 on this device, limited to +\(Int(Boost.guardLimit)) dB." }
        return part > Double(Boost.redline) ? "Red zone: quiet sound still gains, loud music mostly gets denser." : m.tone.help
    }
    var body: some View {
        VStack {
            if m.open {
                ZStack(alignment: .top) {
                    if m.inSettings { settings.transition(still ? .opacity : .move(edge: .trailing).combined(with: .opacity)) }
                    else { main.transition(still ? .opacity : .move(edge: .leading).combined(with: .opacity)) }
                }
                .frame(width: Panel.width).modifier(Glass(radius: 30)).padding(.top, 6)
                .transition(still ? .opacity : .move(edge: .top).combined(with: .opacity))  // slides out of the menu bar
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(still ? nil : .snappy(duration: 0.35), value: m.inSettings).animation(still ? nil : .snappy(duration: 0.3), value: m.state.apps)
        .animation(still ? nil : .snappy(duration: 0.3), value: m.comparing).animation(still ? nil : .snappy(duration: 0.3), value: live)
    }
    private var main: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                Text("Redline").font(.title3.weight(.semibold)).fontWidth(.expanded); Spacer()
                Button { m.inSettings = true } label: { Image(systemName: "gearshape").frame(width: 28, height: 28).contentShape(Circle()) }.buttonStyle(.plain).accessibilityLabel("Settings")
                Toggle("Redline", isOn: Binding(get: { m.on }, set: { m.set(on: $0) })).toggleStyle(.switch).tint(.redline).labelsHidden().help("Control-Option-Command-B")
            }.padding(.horizontal, 20)
            // Off is a flat red line. Boost and sound swing it out into the logo.
            Wave(swing: live ? (0.3 + 0.7 * part) * (0.4 + 0.6 * m.level) : 0)
                .stroke(Color.redline.opacity(live ? 1 : 0.6), style: StrokeStyle(lineWidth: Panel.width * 22 / 792, lineJoin: .round)).frame(width: Panel.width, height: 136)
                .animation(still ? nil : .easeOut(duration: 0.14), value: m.level).animation(still ? nil : .spring(duration: 0.55, bounce: 0.45), value: live).animation(still ? nil : .snappy(duration: 0.2), value: m.boost)
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                Text(live ? "\(Int((part * 100).rounded()))%" : "Off").font(.system(size: 58, weight: .bold)).fontWidth(.expanded).monospacedDigit()
                    .foregroundStyle(live && part > Double(Boost.redline) ? Color.redline : .primary).contentTransition(still ? .identity : .numericText(value: part))
                Text(!live ? " " : m.comparing ? "same loudness" : m.gain.map { String(format: "%+.1f dB louder", $0) } ?? "nothing playing").font(.title3).monospacedDigit().foregroundStyle(.secondary)
                    .contentTransition(still ? .identity : .numericText(value: Double(m.gain ?? 0)))
                    .help("Measured difference between the original and what Redline sends to the speaker. The speaker itself delivers less on loud music.")
            }
            .animation(still ? nil : .snappy(duration: 0.25), value: m.boost).animation(still ? nil : .snappy(duration: 0.3), value: m.gain).accessibilityHidden(true)
            VStack(spacing: 14) {
                BoostSlider(value: m.boost, limit: m.limit, live: live, gain: m.gain) { m.set(boost: $0) }
                Choices(label: "Sound", options: Tone.allCases.map { ($0, $0.rawValue) }, chosen: m.tone) { m.tone = $0; m.supervisor.set(tone: $0) }.opacity(live ? 1 : 0.4).disabled(!live)
                Text(status).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 34)
                if m.state.noInput { Button("Open Privacy settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }.buttonStyle(Frost()) }
                if live { compare; if !m.state.apps.isEmpty { apps } }
            }.padding(.horizontal, 20)
        }.padding(.vertical, 18)
    }
    @ViewBuilder private var compare: some View {
        if m.comparing {
            HStack {
                Choices(label: "Compare", options: [(true, "Original"), (false, "Redline")], chosen: m.state.compare == .original) { m.state.compare = $0 ? .original : .redline(m.gain ?? 0); m.supervisor.set(compare: m.state.compare) }
                Button("Done") { m.supervisor.set(compare: .off) }.buttonStyle(Frost(tall: true))
            }
        } else {
            Button { m.supervisor.set(compare: .original) } label: { Text("Compare with original").frame(maxWidth: .infinity) }.buttonStyle(Frost(tall: true)).disabled(m.gain == nil).help("Plays both at the same loudness")
        }
    }
    private var apps: some View {
        VStack(spacing: 8) {
            ForEach(m.state.apps) { app in
                let level = m.state.offsets[app.id] ?? 0
                HStack(spacing: 10) {
                    Text(app.name).lineLimit(1).frame(width: 104, alignment: .leading).help(app.name)
                    Slider(value: Binding(get: { Double(level) }, set: { m.state.offsets[app.id] = Float($0.rounded()); m.supervisor.set(app: app, offset: Float($0.rounded())) }), in: -24...12) { Text("\(app.name) level") }.labelsHidden().tint(.redline).accessibilityValue(String(format: "%+.0f decibels", level))
                    Text(level == 0 ? "0 dB" : String(format: "%+.0f dB", level)).monospacedDigit().contentTransition(still ? .identity : .numericText(value: Double(level))).animation(still ? nil : .snappy(duration: 0.2), value: level).frame(width: 54, alignment: .trailing)
                }
            }
        }.padding(12).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
    private var settings: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                Button { m.inSettings = false } label: { Image(systemName: "chevron.left").frame(width: 28, height: 28).contentShape(Circle()) }.buttonStyle(.plain).accessibilityLabel("Back")
                Text("Settings").font(.title3.weight(.semibold)).fontWidth(.expanded)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Speaker Fit").fontWeight(.medium); Spacer()
                    if m.state.calibrated { Button("Reset") { m.supervisor.forgetCalibration(); m.fitNote = "" }.buttonStyle(Frost()) }
                    Button(m.state.calibrated ? "Redo" : "Calibrate") { m.calibrate() }.buttonStyle(Frost()).disabled(m.calibrating || !live || !m.state.isSpeaker)
                }
                note(!m.fitNote.isEmpty ? m.fitNote : m.state.calibrated ? "Tuned to your speaker." : live ? "Tunes Redline to your speaker. Plays three short sweeps out loud, about 12 seconds." : "Turn Redline on to tune it to your speaker.")
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(get: { m.wantsKeys }, set: { m.set(keys: $0) })) { Text("Volume keys go past 100%").fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading) }.toggleStyle(.switch).tint(.redline)
                note(m.wantsKeys && !m.keysWork ? "Waiting: allow Redline under Privacy & Security, Accessibility." : "At full volume, volume up raises the boost.")
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(get: { m.login == .enabled || m.login == .requiresApproval }, set: { m.set(login: $0) })) { Text("Start at login").fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading) }.toggleStyle(.switch).tint(.redline)
                note(m.login == .requiresApproval ? "Waiting: allow Redline under General, Login Items." : !m.loginError.isEmpty ? m.loginError : "Opens quietly, on or off as you left it.")
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Shortcuts").fontWeight(.medium)
                shortcut("On or off", "⌃⌥⌘ B", "Control Option Command B"); shortcut("Boost up", "⌃⌥⌘ ↑", "Control Option Command Up"); shortcut("Boost down", "⌃⌥⌘ ↓", "Control Option Command Down")
            }
            Button { NSApp.terminate(nil) } label: { Text("Quit Redline").frame(maxWidth: .infinity) }.buttonStyle(Frost(tall: true)).keyboardShortcut("q")
        }.padding(20)
    }
    private func note(_ s: String) -> some View { Text(s).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    private func shortcut(_ what: String, _ keys: String, _ spoken: String) -> some View { HStack { Text(what).foregroundStyle(.secondary); Spacer(); Text(keys).accessibilityLabel(spoken) } }
}

/// Shown briefly when a key changes the boost, since macOS shows nothing past 100%.
final class FlashState: ObservableObject { @Published var text = ""; @Published var fill: Float = 0; @Published var shown = false }
struct Flash: View {
    @ObservedObject var f: FlashState
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        VStack {
            if f.shown {
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        Wave(swing: Double(f.fill), peaks: Wave.small).stroke(Color.redline, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)).frame(width: 30, height: 30)
                        Text(f.text).font(.headline).monospacedDigit().contentTransition(still ? .identity : .numericText(value: Double(f.fill))); Spacer()
                    }
                    GeometryReader { g in Capsule().fill(.primary.opacity(0.12)).overlay(alignment: .leading) { Capsule().fill(Color.redline).frame(width: g.size.width * CGFloat(f.fill)) } }.frame(height: 6)
                }
                .padding(16).frame(width: 240).modifier(Glass(radius: 22)).padding(.top, 10)
                .transition(still ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).animation(still ? nil : .snappy(duration: 0.25), value: f.fill)
    }
}

// MARK: Windows

/// A see-through window: the glass inside is all there is to see.
final class ClearPanel: NSPanel {
    var cancelled: () -> Void = {}
    init(_ size: NSSize, _ view: some View, takesKeys: Bool) {
        self.takesKeys = takesKeys
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = false; level = .statusBar; isReleasedWhenClosed = false; hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; ignoresMouseEvents = !takesKeys
        let host = NSHostingView(rootView: view); host.sizingOptions = []; contentView = host
    }
    private let takesKeys: Bool
    override var canBecomeKey: Bool { takesKeys }
    override func cancelOperation(_: Any?) { cancelled() }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model: Model, flashState = FlashState()
    private var item: NSStatusItem!, hide: DispatchWorkItem?, closedAt = Date.distantPast
    private(set) lazy var panel = ClearPanel(NSSize(width: Panel.width + 2 * Panel.margin, height: 860), Panel(m: model), takesKeys: true)
    private(set) lazy var flashPanel = ClearPanel(NSSize(width: 300, height: 130), Flash(f: flashState), takesKeys: false)
    init(_ m: Model) { model = m }

    func applicationDidFinishLaunching(_: Notification) {
        item = NSStatusBar.system.statusItem(withLength: 30)
        item.button?.target = self; item.button?.action = #selector(toggle)
        panel.delegate = self; panel.cancelled = { [weak self] in self?.close() }
        model.changed = { [weak self] in self?.icon() }; model.flash = { [weak self] in self?.flash($0, $1) }
        icon(); model.launch()
        // Opened by the user: show where the app lives. Opened by macOS at login: stay out of the way.
        let e = NSAppleEventManager.shared().currentAppleEvent
        if e?.eventID != AEEventID(kAEOpenApplication) || e?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue != OSType(keyAELaunchedAsLogInItem) { openWhenPlaced() }
    }
    /// macOS places the menu bar item a moment after launch; a panel opened before that lands in the wrong place.
    private func openWhenPlaced(tries: Int = 30) {
        if let f = item.button?.window?.frame, f.height > 0, f.minY > 0 { open() }
        else if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.openWhenPlaced(tries: tries - 1) } }
    }
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool { open(); return false }
    private func icon() {
        let on = model.on
        let image = NSImage(size: NSSize(width: 22, height: 18), flipped: true) { r in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.addPath(Wave(swing: on ? 0.55 : 0.2, peaks: Wave.small).path(in: r.insetBy(dx: 1, dy: 0)).cgPath); c.setLineWidth(1.8); c.setLineCap(.round); c.setLineJoin(.round); c.strokePath(); return true
        }
        image.isTemplate = true; image.accessibilityDescription = on ? "Redline, on" : "Redline, off"
        item.button?.image = image; item.button?.appearsDisabled = !on
    }
    // Clicking the icon first takes focus from the panel, which closes it. Do not open it again in the same click.
    @objc func toggle() { if model.open { close() } else if Date().timeIntervalSince(closedAt) > 0.25 { open() } }
    private func open() {
        guard !model.open, let anchor = item.button?.window, let screen = anchor.screen ?? .main else { return }
        let area = screen.visibleFrame, s = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: min(max(anchor.frame.midX - s.width / 2, area.minX), area.maxX - s.width), y: area.maxY - s.height))
        NSApp.activate(); panel.makeKeyAndOrderFront(nil); model.inSettings = false; model.panel(open: true)
        withAnimation(.spring(duration: 0.4, bounce: 0.18)) { model.open = true }
    }
    func close() {
        guard model.open else { return }
        closedAt = Date(); model.panel(open: false); withAnimation(.snappy(duration: 0.22)) { model.open = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if !self.model.open { self.panel.orderOut(nil) } }
    }
    func windowDidResignKey(_: Notification) { close() }
    private func flash(_ text: String, _ fill: Float) {
        guard !model.open, let screen = NSScreen.main else { return }  // the open panel already shows it
        let area = screen.visibleFrame, s = flashPanel.frame.size
        flashPanel.setFrameOrigin(NSPoint(x: area.midX - s.width / 2, y: area.maxY - s.height)); flashPanel.orderFrontRegardless()
        withAnimation(.snappy(duration: 0.25)) { flashState.text = text; flashState.fill = fill; flashState.shown = true }
        hide?.cancel(); let w = DispatchWorkItem { [self] in
            withAnimation(.snappy(duration: 0.25)) { flashState.shown = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if !self.flashState.shown { self.flashPanel.orderOut(nil) } }
        }; hide = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }
}

// MARK: Test aids

/// Shows the panel in its main states over a colourful backdrop and photographs each. No sound, no settings changed.
@MainActor func drawPanels(to dir: String, only: [String] = []) {
    func model(_ change: (Model) -> Void) -> Model { let m = Model(Supervisor(fit: [], remember: false)); m.on = true; m.open = true; m.level = 0.8; m.state.running = true; m.state.isSpeaker = true; m.state.message = "On"; change(m); return m }
    let apps = ["Safari and web views", "zoom.us", "Music"].map { SoundApp(id: $0, name: $0, bundles: [$0]) }
    let cases: [(String, Model)] = [
        ("off", model { $0.on = false; $0.state = .init() }),
        ("normal", model { $0.boost = 12; $0.gain = 9.4; $0.state.apps = apps; $0.state.offsets = ["zoom.us": 6, "Music": -4] }),
        ("red", model { $0.boost = 22.5; $0.gain = 14.2; $0.level = 1 }),
        ("compare", model { $0.boost = 12; $0.gain = 9.4; $0.state.compare = .original }),
        ("denied", model { $0.state.noInput = true; $0.level = 0 }),
        ("settings", model { $0.inSettings = true; $0.wantsKeys = true })]
    guard let screen = NSScreen.main else { return }
    let size = NSSize(width: Panel.width + 2 * Panel.margin, height: 700), at = NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.maxY - size.height)
    for (name, m) in cases where only.isEmpty || only.contains(name) { for dark in [false, true] {
        let colors: [Color] = dark ? [.indigo, .black, .purple] : [.orange, .white, .teal]
        let w = ClearPanel(size, Panel(m: m), takesKeys: true), back = ClearPanel(size, LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing), takesKeys: false)
        for x in [back, w] { x.appearance = NSAppearance(named: dark ? .darkAqua : .aqua); x.setFrameOrigin(at); x.orderFrontRegardless() }
        RunLoop.main.run(until: Date() + 0.8)
        let shot = try? Process.run(URL(fileURLWithPath: "/usr/sbin/screencapture"), arguments: ["-x", "-R", "\(Int(at.x)),\(Int(screen.frame.maxY - at.y - size.height)),\(Int(size.width)),\(Int(size.height))", "\(dir)/\(name)-\(dark ? "dark" : "light").png"])
        shot?.waitUntilExit(); w.orderOut(nil); back.orderOut(nil)
    } }
}

/// Drives the real menu bar item, panel and shortcuts. Silent output, saves no settings.
func checkUI(_ d: AppDelegate, _ m: Model, clip: String) {
    var bad = 0; func expect(_ ok: Bool, _ what: String) { say((ok ? "ok    " : "FAIL  ") + what); if !ok { bad += 1 } }
    func wait(_ s: Double) { RunLoop.main.run(until: Date() + s) }
    let player = try? Process.run(URL(fileURLWithPath: "/usr/bin/afplay"), arguments: [clip]); wait(1)
    let w = d.panel
    expect(m.open && w.isVisible && w.screen.map { abs($0.visibleFrame.maxY - w.frame.maxY) < 1 } == true && w.frame.minX > 0, "panel opens under the menu bar at \(w.frame)")
    expect(m.hotkeys?.registered == 3, "all 3 shortcuts registered"); expect(!m.on, "starts off")
    HotKeys.simulate(.toggle); wait(4); expect(m.on && m.state.running, "shortcut turns it on")
    var levels = Set<Double>(); for _ in 0..<15 { wait(0.1); levels.insert(m.level) }
    expect((m.gain ?? 0) > 3, "loudness readout \(m.gain ?? -1) dB"); expect(levels.count > 5, "wave follows the sound: \(levels.min() ?? 0) to \(levels.max() ?? 0)"); let b = m.boost
    HotKeys.simulate(.up); HotKeys.simulate(.up); HotKeys.simulate(.down); wait(0.3); expect(m.boost == b + Boost.step, "up, up, down: boost \(b) to \(m.boost)")
    m.supervisor.set(tone: .voice); wait(0.3); expect(m.tone == .voice, "tone button follows the engine")
    m.supervisor.set(compare: .redline(m.gain ?? 0)); wait(0.3); expect(m.comparing, "comparison starts")
    d.close(); wait(0.8); expect(!m.comparing && !w.isVisible, "closing the panel ends the comparison")
    HotKeys.simulate(.up); wait(0.3); expect(d.flashPanel.isVisible, "boost display appears"); wait(2); expect(!d.flashPanel.isVisible, "and goes away")
    d.toggle(); wait(0.6); expect(m.open && w.isVisible, "menu bar item opens the panel again")
    HotKeys.simulate(.toggle); wait(1); expect(!m.on && !m.state.running, "shortcut turns it off")
    player?.terminate(); say(bad == 0 ? "DONE" : "ERROR \(bad) checks failed"); exit(bad == 0 ? 0 : 1)
}
