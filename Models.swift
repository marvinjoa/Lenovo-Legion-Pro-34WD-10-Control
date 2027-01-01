import SwiftUI

/// Owns the monitor connection. All traffic runs on one serial queue, and slider
/// drags are merged so the monitor only gets the newest value.
final class Monitor: ObservableObject {
    @Published private(set) var values: [UInt8: VCPValue] = [:]
    @Published private(set) var message: String?
    @Published private(set) var loading = false

    private let queue = DispatchQueue(label: "legion.ddc", qos: .userInitiated)
    private var ddc: DDC?                         // queue only
    private var pending: [UInt8: Int] = [:]       // main only
    private var edits: [UInt8: Int] = [:]         // main only; detects edits made during a read
    private var sending = false                   // main only
    private var synced: [UInt8: Date] = [:]       // main only; when each value was last known to be right
    private var waiting: [UInt8: [(VCPValue) -> Void]] = [:]  // main only

    private func connection() throws -> DDC {
        if let d = ddc { return d }
        let d = try DDC(vendor: legionVendor, product: legionProduct)
        ddc = d
        return d
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        let before = edits
        queue.async {
            var read: [UInt8: VCPValue] = [:]
            var failure: String?
            self.ddc = nil                        // reconnect, in case the cable or input changed
            do {
                let d = try self.connection()
                for s in settings where s.name != "menu" {
                    do { read[s.code] = try d.read(s.code) } catch { failure = "Couldn't read \(s.name). \(error)" }
                }
            } catch { failure = "\(error)" }
            DispatchQueue.main.async {
                self.loading = false
                for s in settings where self.edits[s.code] == before[s.code] { self.values[s.code] = read[s.code]; self.synced[s.code] = Date() }
                self.message = failure
            }
        }
    }

    func set(_ s: Setting, _ value: Int) {
        guard let old = values[s.code], old.current != value else { return }
        values[s.code] = VCPValue(current: value, maximum: old.maximum, momentary: false)
        edits[s.code, default: 0] += 1
        synced[s.code] = Date()
        pending[s.code] = value
        if !sending { sendNext() }
    }

    /// Runs the action with a current value. The monitor's own menu may have changed it, so
    /// anything older than a few seconds is read again first.
    private func withCurrent(_ s: Setting, _ action: @escaping (VCPValue) -> Void) {
        if waiting[s.code] == nil, let v = values[s.code], let t = synced[s.code], Date().timeIntervalSince(t) < 5 { return action(v) }
        waiting[s.code, default: []].append(action)
        guard waiting[s.code]!.count == 1 else { return }
        queue.async {
            var value: VCPValue?, failure: String?
            for _ in 0..<2 where value == nil {   // the second try reconnects
                do { value = try self.connection().read(s.code) } catch { self.ddc = nil; failure = "\(error)" }
            }
            DispatchQueue.main.async {
                let actions = self.waiting.removeValue(forKey: s.code) ?? []
                guard let v = value else { self.message = failure ?? "Couldn't read \(s.name)."; return }
                self.values[s.code] = v
                self.synced[s.code] = Date()
                for a in actions { a(self.values[s.code] ?? v) }
            }
        }
    }

    func nudge(_ name: String, by delta: Int, done: @escaping (Setting, VCPValue) -> Void) {
        let s = settings.first { $0.name == name }!
        withCurrent(s) { v in
            let n = min(max(v.current + delta, 0), v.maximum)
            self.set(s, n)
            done(s, VCPValue(current: n, maximum: v.maximum, momentary: false))
        }
    }

    /// The monitor has no mute command, so this remembers the volume and sets it to 0.
    func toggleMute(done: @escaping (Setting, VCPValue) -> Void) {
        let s = settings.first { $0.name == "volume" }!
        withCurrent(s) { v in
            if v.current > 0 { UserDefaults.standard.set(v.current, forKey: "mutedVolume") }
            let saved = UserDefaults.standard.integer(forKey: "mutedVolume")
            let n = v.current > 0 ? 0 : min(saved > 0 ? saved : 10, v.maximum)
            self.set(s, n)
            done(s, VCPValue(current: n, maximum: v.maximum, momentary: false))
        }
    }

    private func sendNext() {
        guard let (code, value) = pending.first, let s = settings.first(where: { $0.code == code })
        else { sending = false; return }
        sending = true
        pending[code] = nil
        let edit = edits[code]
        queue.async {
            var failure: String?
            var actual: VCPValue?
            do {
                let d = try self.connection()
                try d.write(code, value)
                if s.name != "input" { actual = try d.read(code) }
            } catch { failure = "Couldn't change \(s.name). \(error)"; self.ddc = nil }
            DispatchQueue.main.async {
                // Ignore the read-back if the user has moved the control since.
                if self.edits[code] == edit {
                    if let a = actual {
                        let wanted = VCPValue(current: value, maximum: a.maximum, momentary: false)
                        if display(s, a) != display(s, wanted) {
                            failure = "The monitor didn't accept the \(s.name) change. Its picture mode or HDR may lock it."
                        }
                        self.values[code] = a
                    }
                    self.message = failure
                    if failure != nil && actual == nil { self.values[code] = nil }
                }
                self.sendNext()
                // These modes can change other picture values.
                if ["color", "hdr", "game-mode", "dynamic-contrast"].contains(s.name) && failure == nil { self.refresh() }
            }
        }
    }
}

enum LightMode: String { case effect, color, ambilight, off }

struct LightState: Equatable {
    var mode = LightMode.effect
    var color = RGB.white
    var flashColor = RGB.white
    var ambiArea = 25, ambiSpeed = 25, ambiBrightness = 100
    var ambilight: AmbilightSettings { .init(area: ambiArea, speed: ambiSpeed, brightness: ambiBrightness) }
    var colorBrightness = 100
    var effect = LightEffect.starrySky
    var speed = 2
    var brightness = 100
}

/// Controls the rear light. Only the newest state is sent while the user drags. The monitor can't
/// report a fixed color, so the last mode and color are remembered here.
final class RearLight: ObservableObject {
    @Published private(set) var state: LightState
    @Published private(set) var message: String?
    @Published private(set) var ready = false
    @Published private(set) var ambilightProblem: String?
    @Published private(set) var needsScreenAccess = false

    private let ambilight = Ambilight()
    private let queue = DispatchQueue(label: "legion.light", qos: .userInitiated)
    private var applied: LightState?      // queue only
    private var sending = false           // main only
    private var edit = 0                  // main only
    private var effectKnown = false       // main only; false until an effect was saved or read once

    init() {
        var s = LightState()
        let d = UserDefaults.standard
        if let m = LightMode(rawValue: d.string(forKey: "lightMode") ?? "") { s.mode = m }
        if let c = d.object(forKey: "lightColor") as? Int { s.color = RGB(code: c) }
        if let c = d.object(forKey: "lightFlashColor") as? Int { s.flashColor = RGB(code: c) }
        if let b = d.object(forKey: "lightColorBrightness") as? Int { s.colorBrightness = min(max(b, 0), 100) }
        if let e = LightEffect(rawValue: d.integer(forKey: "lightEffect")) {
            s.effect = e
            s.speed = d.integer(forKey: "lightSpeed")
            s.brightness = min(max(d.integer(forKey: "lightBrightness"), 0), 100)
            effectKnown = true
        }
        func percent(_ key: String, _ standard: Int, from: Int) -> Int { min(max(d.object(forKey: key) as? Int ?? standard, from), 100) }
        s.ambiArea = percent("ambilightArea", 25, from: 5)
        s.ambiSpeed = percent("ambilightSpeed", 25, from: 1)
        s.ambiBrightness = percent("ambilightBrightness", 100, from: 0)
        state = s
        ambilight.report = { [weak self] m in DispatchQueue.main.async { self?.ambilightProblem = m } }
    }

    private func save() {
        let d = UserDefaults.standard, s = state
        d.set(s.mode.rawValue, forKey: "lightMode")
        d.set(s.color.code, forKey: "lightColor")
        d.set(s.flashColor.code, forKey: "lightFlashColor")
        d.set(s.colorBrightness, forKey: "lightColorBrightness")
        d.set(s.ambiArea, forKey: "ambilightArea")
        d.set(s.ambiSpeed, forKey: "ambilightSpeed")
        d.set(s.ambiBrightness, forKey: "ambilightBrightness")
        guard effectKnown else { return }
        d.set(s.effect.rawValue, forKey: "lightEffect")
        d.set(s.speed, forKey: "lightSpeed")
        d.set(s.brightness, forKey: "lightBrightness")
    }

    func refresh() {
        let before = edit
        queue.async {
            let result = Result { () throws -> (effect: LightEffect?, speed: Int, brightness: Int) in
                return try DDC(vendor: legionVendor, product: legionProduct).lightEffect()
            }
            DispatchQueue.main.async {
                guard self.edit == before else { return }
                switch result {
                case .success(let r):
                    // While a color or off covers the effect, keep the one chosen here.
                    if let e = r.effect, self.state.mode == .effect || !self.effectKnown {
                        self.state.effect = e
                        self.state.speed = r.speed
                        self.state.brightness = min(r.brightness, 100)
                        self.effectKnown = true
                        self.save()
                    } else if r.effect == nil {
                        self.state.mode = .off
                        self.queue.async { self.ambilight.stop(); self.applied = nil }
                    }
                    self.ready = true
                    self.message = nil
                case .failure(let e): self.ready = false; self.message = "\(e)"
                }
            }
        }
    }

    func update(_ change: (inout LightState) -> Void) {
        var s = state
        change(&s)
        // The same number can mean fast for one effect and slow for another, so keep the speed by name.
        if s.effect != state.effect, let name = state.effect.speeds.first(where: { $0.1 == state.speed })?.0,
           let same = s.effect.speeds.first(where: { $0.0 == name }) { s.speed = same.1 }
        if !s.effect.speeds.contains(where: { $0.1 == s.speed }) { s.speed = s.effect.speeds[s.effect.speeds.count / 2].1 }
        guard s != state else { return }
        if s.mode == .ambilight, state.mode != .ambilight, !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        state = s
        edit += 1
        if ready { effectKnown = true }
        save()
        if !sending { send() }
    }

    /// The light falls back to its effect when the monitor sleeps; restore a fixed color or off.
    func restore() {
        guard state.mode != .effect else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            self.queue.async { self.applied = nil }
            if !self.sending && self.state.mode != .effect { self.send() }
        }
    }

    /// Starts Ambilight if it is chosen but not running: after launch, or once access was given.
    func resumeAmbilight() {
        guard state.mode == .ambilight, !sending, !ambilight.isRunning else { return }
        send()
    }

    /// Stops reading the screen while the display sleeps; `restore` starts it again.
    func pause() { queue.async { self.ambilight.stop(); self.applied = nil } }

    /// Ambilight needs the app, so don't leave its last colors behind when quitting.
    func shutDown() {
        queue.sync {
            guard ambilight.isRunning else { return }
            ambilight.stop()
            try? LampStrip().paint(RGB(code: 0))
        }
    }

    private func send() {
        sending = true
        let s = state
        queue.async {
            var failure: String?
            do { try self.apply(s); self.applied = s } catch { failure = "\(error)"; self.applied = nil }
            DispatchQueue.main.async {
                self.sending = false
                self.message = failure
                if self.state != s { self.send() }
            }
        }
    }

    private func apply(_ s: LightState) throws {
        if s.mode == .ambilight {
            if ambilight.isRunning { return ambilight.update(s.ambilight) }
            let allowed = CGPreflightScreenCaptureAccess()
            DispatchQueue.main.async { self.needsScreenAccess = !allowed; self.ambilightProblem = nil }
            guard allowed else { return }
            let d = try DDC(vendor: legionVendor, product: legionProduct)
            try LampStrip.whenAwake(d, wake: (s.effect, s.speed, s.brightness)) { try $0.takeControl() }
            return ambilight.start(s.ambilight)
        }
        ambilight.stop()
        DispatchQueue.main.async { self.needsScreenAccess = false; self.ambilightProblem = nil }
        let d = try DDC(vendor: legionVendor, product: legionProduct)
        switch s.mode {
        case .color:
            try LampStrip.whenAwake(d, wake: (s.effect, s.speed, s.brightness)) { try $0.paint(s.color.dimmed(to: s.colorBrightness)) }
        case .off:
            if let strip = try? LampStrip() { try strip.paint(RGB(red: 0, green: 0, blue: 0)) }
            else if try d.lightEffect().effect != nil { _ = try LampStrip() }  // on but unreachable: report it
        case .ambilight: break  // handled above
        case .effect:
            if let a = applied, a.mode == .effect, a.effect == s.effect, a.speed == s.speed {
                if s.effect == .flashing, a.flashColor != s.flashColor { try d.setFlashColor(s.flashColor) }
                if a.brightness != s.brightness { try d.setLightBrightness(s.brightness) }
            } else if applied?.mode == .effect {
                try d.setLightEffect(s.effect, speed: s.speed, brightness: s.brightness, flashColor: s.flashColor)
            } else {
                try LampStrip.startEffect(d, s.effect, speed: s.speed, brightness: s.brightness, flashColor: s.flashColor)
            }
        }
    }
}
