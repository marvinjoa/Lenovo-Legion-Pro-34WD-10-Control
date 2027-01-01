import ServiceManagement
import SwiftUI

struct RearLightSection: View {
    @ObservedObject var light: RearLight

    private func binding<T>(_ key: WritableKeyPath<LightState, T>) -> Binding<T> {
        Binding(get: { light.state[keyPath: key] }, set: { v in light.update { $0[keyPath: key] = v } })
    }
    private func color(_ key: WritableKeyPath<LightState, RGB>) -> Binding<Color> {
        Binding(get: {
            let c = light.state[keyPath: key]
            return Color(.sRGB, red: Double(c.red) / 255, green: Double(c.green) / 255, blue: Double(c.blue) / 255)
        }, set: { new in
            guard let c = NSColor(new).usingColorSpace(.sRGB) else { return }
            func byte(_ v: CGFloat) -> UInt8 { UInt8((min(max(v, 0), 1) * 255).rounded()) }
            light.update { $0[keyPath: key] = RGB(red: byte(c.redComponent), green: byte(c.greenComponent), blue: byte(c.blueComponent)) }
        })
    }

    private func slider(_ title: String, _ icon: String, _ key: WritableKeyPath<LightState, Int>, from: Double = 0) -> some View {
        let value = light.state[keyPath: key]
        return LabeledContent {
            HStack {
                Slider(value: Binding(get: { Double(value) }, set: { v in light.update { $0[keyPath: key] = Int(v.rounded()) } }),
                       in: from...100) { Text("Light \(title.lowercased())") }
                    .labelsHidden().frame(width: 240)
                Text("\(value)").monospacedDigit().frame(width: 32, alignment: .trailing)
            }
        } label: { RowLabel(title: title, icon: icon) }
    }

    var body: some View {
        Section("Rear light") {
            if let m = light.message { Label(m, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            Group {
                Picker(selection: binding(\.mode)) {
                    Text("Effect").tag(LightMode.effect)
                    Text("Color").tag(LightMode.color)
                    Text("Ambilight").tag(LightMode.ambilight)
                    Text("Off").tag(LightMode.off)
                } label: { RowLabel(title: "Mode", icon: "light.strip.2") }
                    .pickerStyle(.segmented)
                switch light.state.mode {
                case .color:
                    ColorPicker(selection: color(\.color), supportsOpacity: false) { RowLabel(title: "Color", icon: "eyedropper") }
                    slider("Brightness", "sun.max", \.colorBrightness)
                case .effect:
                    Picker(selection: binding(\.effect)) {
                        ForEach(LightEffect.allCases) { Text($0.title).tag($0) }
                    } label: { RowLabel(title: "Effect", icon: "sparkles") }
                    if light.state.effect == .flashing {
                        ColorPicker(selection: color(\.flashColor), supportsOpacity: false) { RowLabel(title: "Color", icon: "eyedropper") }
                    }
                    Picker(selection: binding(\.speed)) {
                        if !light.state.effect.speeds.contains(where: { $0.1 == light.state.speed }) { Text("Other").tag(light.state.speed) }
                        ForEach(light.state.effect.speeds, id: \.1) { Text($0.0).tag($0.1) }
                    } label: { RowLabel(title: "Speed", icon: "speedometer") }
                    slider("Brightness", "sun.max", \.brightness)
                case .ambilight:
                    if light.needsScreenAccess {
                        LabeledContent {
                            Button("Open Settings") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                            }
                        } label: {
                            Text("Allow Legion Control under Screen & System Audio Recording to use Ambilight, then reopen the app.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else if let m = light.ambilightProblem {
                        LabeledContent { Button("Try Again") { light.resumeAmbilight() } } label: { Text(m).font(.caption).foregroundStyle(.orange) }
                    }
                    slider("Area", "rectangle.bottomthird.inset.filled", \.ambiArea, from: 5)
                        .help("How much of the screen counts, in percent from the bottom")
                    slider("Speed", "speedometer", \.ambiSpeed, from: 1)
                    slider("Brightness", "sun.max", \.ambiBrightness)
                case .off: EmptyView()
                }
            }
            .disabled(!light.ready)
        }
    }
}

struct RowLabel: View {
    let title: String, icon: String
    var tint: Color? = nil
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint ?? .primary).frame(width: 20).accessibilityHidden(true)
            Text(title)
        }
    }
}

struct LevelRow: View {
    let setting: Setting, title: String, icon: String
    var tint: Color? = nil
    @ObservedObject var monitor: Monitor

    var body: some View {
        let v = monitor.values[setting.code]
        LabeledContent {
            HStack {
                Slider(value: Binding(get: { Double(v?.current ?? 0) },
                                      set: { monitor.set(setting, Int($0.rounded())) }),
                       in: 0...Double(max(v?.maximum ?? 100, 1))) { Text(title) }
                    .labelsHidden().tint(tint).frame(width: 240)
                Text(v.map { "\($0.current)" } ?? "–").monospacedDigit().frame(width: 32, alignment: .trailing)
            }
        } label: { RowLabel(title: title, icon: icon, tint: tint) }
        .disabled(v == nil)
    }
}

struct ChoiceRow: View {
    let setting: Setting, title: String, icon: String
    let options: [(String, Int)]                  // label, value
    let current: Int?
    let choose: (Int) -> Void

    var body: some View {
        Picker(selection: Binding(get: { current ?? -1 }, set: { if $0 >= 0 { choose($0) } })) {
            if !options.contains(where: { $0.1 == current }) { Text(current == nil ? "–" : "Other").tag(current ?? -1) }
            ForEach(options, id: \.1) { Text($0.0).tag($0.1) }
        } label: { RowLabel(title: title, icon: icon) }
        .disabled(current == nil)
    }
}

struct ContentView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var light: RearLight
    @ObservedObject var keys: KeyControl
    @State private var newInput: Int?

    private func setting(_ n: String) -> Setting { settings.first { $0.name == n }! }
    private func current(_ n: String) -> Int? { monitor.values[setting(n).code]?.current }
    private func level(_ n: String, _ icon: String, _ tint: Color? = nil) -> some View {
        LevelRow(setting: setting(n), title: n.capitalized, icon: icon, tint: tint, monitor: monitor)
    }
    private func choice(_ n: String, _ title: String, _ icon: String, _ options: [(String, Int)]) -> some View {
        ChoiceRow(setting: setting(n), title: title, icon: icon, options: options,
                  current: current(n).map { $0 & 0xFF }) { monitor.set(setting(n), $0) }
    }
    private let inputs = [("HDMI 1", 0x11), ("HDMI 2", 0x12), ("DisplayPort", 0x0F), ("USB-C", 0x31)]
    private let presets = [("sRGB", 1), ("DCI-P3", 15), ("6500 K", 5), ("7500 K", 6), ("9300 K", 8), ("Custom", 11)]

    var body: some View {
        Form {
            if let m = monitor.message {
                Label(m, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Section("Picture") {
                level("brightness", "sun.max")
                level("contrast", "circle.lefthalf.filled")
                ChoiceRow(setting: setting("gamma"), title: "Gamma", icon: "point.topleft.down.to.point.bottomright.curvepath",
                          options: gammas, current: current("gamma").map { $0 >> 8 }) { monitor.set(setting("gamma"), $0 << 8) }
            }
            Section("Modes") {
                choice("hdr", "HDR", "sun.max.trianglebadge.exclamationmark", [("Off", 0), ("Auto", 1), ("Game", 7), ("Movie", 8), ("Photo", 9)])
                choice("game-mode", "Game mode", "gamecontroller", [("Off", 0), ("FPS 1", 1), ("FPS 2", 2), ("Racing", 3), ("RTS", 4), ("Game 1", 5), ("Game 2", 6)])
                choice("dynamic-contrast", "Dynamic contrast", "circle.righthalf.filled", [("Off", 0), ("On", 1)])
                choice("aspect", "Aspect ratio", "aspectratio", [("Fill screen", 2), ("Original", 5)])
            }
            Section("Sound") { level("volume", "speaker.wave.2") }
            Section("Color") {
                ChoiceRow(setting: setting("color"), title: "Preset", icon: "paintpalette",
                          options: presets, current: current("color").map { $0 & 0xFF }) { monitor.set(setting("color"), $0) }
                level("red", "circle.fill", .red)
                level("green", "circle.fill", .green)
                level("blue", "circle.fill", .blue)
            }
            RearLightSection(light: light)
            Section("Connection") {
                ChoiceRow(setting: setting("input"), title: "Input", icon: "cable.connector",
                          options: inputs, current: current("input").map { $0 & 0xFF }) { newInput = $0 }
            }
            AppSection(keys: keys)
        }
        .formStyle(.grouped)
        .frame(width: 460).frame(minHeight: 500, maxHeight: .infinity)
        .toolbar {
            Button { monitor.refresh(); light.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(monitor.loading).keyboardShortcut("r").help("Read the settings from the monitor again")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in monitor.refresh(); light.refresh() }
        .onAppear { monitor.refresh(); light.refresh() }
        .alert("Switch to \(inputs.first { $0.1 == newInput }?.0 ?? "this input")?",
               isPresented: Binding(get: { newInput != nil }, set: { if !$0 { newInput = nil } }), presenting: newInput) { v in
            Button("Switch") { monitor.set(setting("input"), v) }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { _ in
            Text("This Mac's picture will disappear from the monitor. You may need the monitor's own buttons to switch back.")
        }
    }
}

struct AppSection: View {
    @ObservedObject var keys: KeyControl
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @State private var loginMessage: String?

    var body: some View {
        Section("App") {
            Toggle(isOn: Binding(get: { keys.enabled }, set: { keys.setEnabled($0) })) {
                RowLabel(title: "Use volume and brightness keys", icon: "keyboard")
            }
            if keys.needsPermission {
                LabeledContent {
                    Button("Open Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                } label: { Text("Allow Legion Control under Accessibility to use the keys.").font(.callout).foregroundStyle(.secondary) }
            }
            Toggle(isOn: Binding(get: { atLogin }, set: setLogin)) { RowLabel(title: "Open at login", icon: "power") }
            if let m = loginMessage { Text(m).font(.callout).foregroundStyle(.orange) }
        }
    }

    private func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginMessage = SMAppService.mainApp.status == .requiresApproval ? "Allow Legion Control in System Settings > General > Login Items." : nil
        } catch { loginMessage = "Couldn't change this. \(error.localizedDescription)" }
        atLogin = SMAppService.mainApp.status == .enabled
    }
}

/// The quick controls behind the menu bar icon.
struct MenuPanel: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var light: RearLight
    let openWindow: () -> Void

    private func slider(_ name: String, _ icon: String) -> some View {
        let s = settings.first { $0.name == name }!, v = monitor.values[s.code]
        return HStack {
            Image(systemName: icon).frame(width: 20).accessibilityHidden(true)
            Slider(value: Binding(get: { Double(v?.current ?? 0) }, set: { monitor.set(s, Int($0.rounded())) }),
                   in: 0...Double(max(v?.maximum ?? 100, 1))) { Text(name.capitalized) }.labelsHidden()
            Text(v.map { "\($0.current)" } ?? "–").monospacedDigit().frame(width: 30, alignment: .trailing)
        }
        .disabled(v == nil).help(name.capitalized)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            slider("brightness", "sun.max")
            slider("volume", "speaker.wave.2")
            HStack {
                Image(systemName: "light.strip.2").frame(width: 20).accessibilityHidden(true)
                Picker("Rear light", selection: Binding(get: { light.state.mode }, set: { m in light.update { $0.mode = m } })) {
                    Text("Effect").tag(LightMode.effect)
                    Text("Color").tag(LightMode.color)
                    Text("Ambilight").tag(LightMode.ambilight)
                    Text("Off").tag(LightMode.off)
                }.pickerStyle(.segmented).labelsHidden().disabled(!light.ready)
            }
            .help("Rear light")
            if let m = monitor.message ?? light.message { Text(m).font(.caption).foregroundStyle(.orange) }
            Divider()
            HStack {
                Button("All Settings…", action: openWindow)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(16).frame(width: 300)
        .onAppear { monitor.refresh(); light.refresh() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let monitor = Monitor(), light = RearLight()
    lazy var keys = KeyControl(monitor: monitor)
    private var showAtLaunch = false
    private var opener: (() -> Void)?

    func applicationDidFinishLaunching(_ n: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        if atLogin { light.restore() } else { light.resumeAmbilight(); showAtLaunch = true; showIfReady() }
        keys.start()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [light] _ in
            light.pause()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [light] _ in
            light.restore()
        }
    }

    func applicationWillTerminate(_ n: Notification) { light.shutDown() }

    /// SwiftUI only hands out its window opener inside a view, which may appear before or after launch ends.
    func setOpener(_ f: @escaping () -> Void) { opener = f; showIfReady() }
    private func showIfReady() {
        guard showAtLaunch, opener != nil else { return }
        showAtLaunch = false
        DispatchQueue.main.async { self.showWindow() }
    }
    func showWindow() { opener?(); NSApp.activate(ignoringOtherApps: true) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { showWindow(); return false }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct MenuIcon: View {
    @Environment(\.openWindow) private var openWindow
    let delegate: AppDelegate
    var body: some View {
        Image(systemName: "display").accessibilityLabel("Legion Control")
            .onAppear { delegate.setOpener { openWindow(id: "main") } }
    }
}

@main
struct LegionControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        MenuBarExtra {
            MenuPanel(monitor: delegate.monitor, light: delegate.light) { delegate.showWindow() }
        } label: { MenuIcon(delegate: delegate) }
            .menuBarExtraStyle(.window)
        Window("Legion Control", id: "main") {
            ContentView(monitor: delegate.monitor, light: delegate.light, keys: delegate.keys)
        }
        .windowResizability(.contentSize).defaultSize(width: 460, height: 980).defaultLaunchBehavior(.suppressed)
    }
}
