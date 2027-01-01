import CoreAudio
import SwiftUI

enum MediaKey: Equatable {
    case volumeUp, volumeDown, mute, brightnessUp, brightnessDown

    /// Volume and most brightness keys arrive as "system defined" events. Apple keyboards send
    /// brightness as key codes 144 and 145. Every other key is ignored.
    static func decode(_ type: CGEventType, _ event: CGEvent) -> (key: MediaKey, down: Bool)? {
        if type == .keyDown || type == .keyUp {
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 144: return (.brightnessUp, type == .keyDown)
            case 145: return (.brightnessDown, type == .keyDown)
            default: return nil
            }
        }
        guard type.rawValue == 14, let e = NSEvent(cgEvent: event), e.subtype.rawValue == 8 else { return nil }
        let down = (e.data1 >> 8) & 0xFF == 0x0A
        switch (e.data1 >> 16) & 0xFFFF {
        case 0: return (.volumeUp, down)
        case 1: return (.volumeDown, down)
        case 2: return (.brightnessUp, down)
        case 3: return (.brightnessDown, down)
        case 7: return (.mute, down)
        default: return nil
        }
    }
}

/// Lets the keyboard's volume and brightness keys control the monitor.
final class KeyControl: ObservableObject {
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "useKeys")
    @Published private(set) var needsPermission = false

    private let monitor: Monitor
    private let indicator = Indicator()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retry: Timer?

    init(monitor: Monitor) { self.monitor = monitor }

    func setEnabled(_ on: Bool) {
        enabled = on
        UserDefaults.standard.set(on, forKey: "useKeys")
        if on {
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        }
        start()
    }

    /// Starts listening, or waits quietly until macOS grants the Accessibility permission.
    func start() {
        retry?.invalidate(); retry = nil
        guard enabled else { stop(); needsPermission = false; return }
        guard tap == nil else { return }
        if AXIsProcessTrusted() && listen() { needsPermission = false; return }
        needsPermission = true
        retry = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in self?.start() }
    }

    private func listen() -> Bool {
        let mask: CGEventMask = 1 << 14 | 1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue
        let callback: CGEventTapCallBack = { _, type, event, info in
            let me = Unmanaged<KeyControl>.fromOpaque(info!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            guard let (key, down) = MediaKey.decode(type, event), me.applies(key) else { return Unmanaged.passUnretained(event) }
            let fine = event.flags.contains(.maskShift) && event.flags.contains(.maskAlternate)
            if down { DispatchQueue.main.async { me.press(key, fine: fine) } }
            return nil
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return true
    }

    private func stop() {
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        if let t = tap { CFMachPortInvalidate(t) }
        source = nil; tap = nil
    }

    /// Volume keys only act when sound goes to the monitor, and brightness keys only when the
    /// pointer is on it. Otherwise macOS handles the key as usual.
    func applies(_ key: MediaKey) -> Bool {
        switch key {
        case .volumeUp, .volumeDown, .mute: return Self.outputName()?.contains("34WD-10") == true
        case .brightnessUp, .brightnessDown: return Self.screen(at: NSEvent.mouseLocation)?.localizedName.contains("34WD-10") == true
        }
    }

    func press(_ key: MediaKey, fine: Bool = false) {
        let step = fine ? 1 : 5
        let show: (Setting, VCPValue) -> Void = { [indicator] s, v in indicator.show(s.name, v) }
        switch key {
        case .volumeUp: monitor.nudge("volume", by: step, done: show)
        case .volumeDown: monitor.nudge("volume", by: -step, done: show)
        case .brightnessUp: monitor.nudge("brightness", by: step, done: show)
        case .brightnessDown: monitor.nudge("brightness", by: -step, done: show)
        case .mute: monitor.toggleMute(done: show)
        }
    }

    static func screen(at p: NSPoint) -> NSScreen? { NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } }

    static func outputName() -> String? {
        var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return nil }
        address.mSelector = kAudioObjectPropertyName
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }
}

/// A small level display, since macOS shows none for this monitor.
final class Indicator {
    private var panel: NSPanel?
    private var hide: DispatchWorkItem?

    func show(_ name: String, _ v: VCPValue) {
        let icon = name == "brightness" ? "sun.max.fill" : v.current == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill"
        let p = panel ?? make()
        panel = p
        p.contentView = NSHostingView(rootView: IndicatorView(icon: icon, value: v.current, maximum: max(v.maximum, 1)))
        let screen = NSScreen.screens.first { $0.localizedName.contains("34WD-10") } ?? NSScreen.main
        if let f = screen?.visibleFrame { p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.minY + 80)) }
        p.orderFrontRegardless()
        hide?.cancel()
        let work = DispatchWorkItem { [weak p] in p?.orderOut(nil) }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: work)
    }

    private func make() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 280, height: 52), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return p
    }
}

private struct IndicatorView: View {
    let icon: String, value: Int, maximum: Int
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 22)
            ProgressView(value: Double(min(value, maximum)), total: Double(maximum)).tint(.primary)
            Text("\(value)").monospacedDigit().frame(width: 30, alignment: .trailing)
        }
        .padding(.horizontal, 18).frame(width: 280, height: 52)
        .background(.regularMaterial, in: Capsule())
    }
}
