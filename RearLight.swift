import Foundation
import IOKit

/// The monitor's rear light strip, driven over USB with the standard HID LampArray protocol.
/// Based on https://github.com/ondrejbohac/mac-dynamic-lighting (MIT, see ThirdParty).
final class LampStrip {
    private let location: UInt32
    private let interface: UInt16
    private let reports: LampArrayReports

    /// Only looks at the Legion monitor (17ef:a5b5); no other USB device is contacted.
    init() throws {
        var iter = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iter) == KERN_SUCCESS
        else { throw DDCError("Could not search USB devices.") }
        defer { IOObjectRelease(iter) }
        var match: (UInt32, UInt16, LampArrayReports)?
        while case let intf = IOIteratorNext(iter), intf != 0 {
            defer { IOObjectRelease(intf) }
            func number(_ key: String) -> Int? {
                IORegistryEntrySearchCFProperty(intf, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? Int
            }
            guard match == nil, number("idVendor") == 0x17EF, number("idProduct") == 0xA5B5,
                  number("bInterfaceClass") == 3, let n = number("bInterfaceNumber"), let loc = number("locationID") else { continue }
            let l = UInt32(truncatingIfNeeded: loc), i = UInt16(n)
            if let d = try? Self.transfer(l, 0x81, 0x06, 0x2200, i, [UInt8](repeating: 0, count: 4096)),
               let r = LampArrayReports(descriptor: d) { match = (l, i, r) }
        }
        guard let m = match else { throw DDCError("Rear light not found over USB. It may be switched off in the monitor's menu.") }
        (location, interface, reports) = m
    }

    private static func transfer(_ location: UInt32, _ type: UInt8, _ request: UInt8, _ value: UInt16,
                                 _ interface: UInt16, _ data: [UInt8]) throws -> [UInt8] {
        var buf = data, done: UInt32 = 0
        let kr = buf.withUnsafeMutableBytes {
            usb_control_transfer(location, type, request, value, interface, $0.baseAddress, UInt16($0.count), 1000, &done)
        }
        guard kr == 0 else { throw DDCError(String(format: "Rear light USB error (0x%08x)", UInt32(bitPattern: kr))) }
        return Array(buf.prefix(Int(done)))
    }

    private func get(_ id: UInt8) throws -> [UInt8] {
        try Self.transfer(location, 0xA1, 0x01, 0x0300 | UInt16(id), interface, [UInt8](repeating: 0, count: 64))
    }
    private func set(_ id: UInt8, _ payload: [UInt8]) throws {
        _ = try Self.transfer(location, 0x21, 0x09, 0x0300 | UInt16(id), interface, [id] + payload)
    }

    func lampCount() throws -> Int {
        let r = try get(reports.attributes)
        guard r.count >= 3, r[1] != 0 || r[2] != 0 else { throw DDCError("Unexpected reply from the rear light.") }
        return Int(r[1]) | Int(r[2]) << 8
    }

    /// Takes the lamps over from the monitor and paints them one color.
    func paint(_ c: RGB) throws {
        let last = try lampCount() - 1
        try takeControl()
        try set(reports.rangeUpdate, [1, 0, 0, UInt8(last & 0xFF), UInt8(last >> 8), c.red, c.green, c.blue, 0xFF])
        usleep(20_000)  // the strip drops updates that follow each other faster than this
    }

    func takeControl() throws { try set(reports.control, [0]) }

    /// Sets all 8 lamps, left to right, in one update. Call `takeControl` once before.
    func paint(each colors: [RGB]) throws {
        guard let report = reports.multiUpdate, colors.count == 8 else { throw DDCError("The rear light can't set single lamps.") }
        try set(report, [8, 1] + (0..<8).flatMap { [UInt8($0), 0] } + colors.flatMap { [$0.red, $0.green, $0.blue, 0xFF] })
    }

    /// Hands the lamps back to the monitor's built-in effects.
    func release() throws { try set(reports.control, [1]) }
}

struct RGB: Equatable {
    var red: UInt8, green: UInt8, blue: UInt8
    static let white = RGB(red: 255, green: 255, blue: 255)

    /// As one number, 0xRRGGBB.
    var code: Int { Int(red) << 16 | Int(green) << 8 | Int(blue) }
    init(red: UInt8, green: UInt8, blue: UInt8) { (self.red, self.green, self.blue) = (red, green, blue) }
    init(code: Int) { self.init(red: UInt8(code >> 16 & 0xFF), green: UInt8(code >> 8 & 0xFF), blue: UInt8(code & 0xFF)) }

    /// The color at a brightness of 0-100. Above 0, every channel in use stays lit, so dim colors don't vanish.
    func dimmed(to percent: Int) -> RGB {
        func scale(_ v: UInt8) -> UInt8 {
            guard v > 0, percent > 0 else { return 0 }
            return UInt8(max(1, (Int(v) * min(percent, 100) + 50) / 100))
        }
        return RGB(red: scale(red), green: scale(green), blue: scale(blue))
    }
}

/// Effects built into the monitor. Raw values are what it expects for feature 0x1D.
enum LightEffect: Int, CaseIterable, Identifiable {
    case breathing = 1, flashing = 2, marquee = 3, rainbowWave = 4, starrySky = 6
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .breathing: return "Breathing"
        case .flashing: return "Flashing"
        case .marquee: return "Marquee"
        case .rainbowWave: return "Rainbow Wave"
        case .starrySky: return "Starry Sky"
        }
    }
    /// Breathing takes seconds per cycle; the others take steps. The direction differs per effect and was
    /// checked by eye: for Marquee and Flashing a larger step is faster, for the others it is slower.
    /// Step 0 leaves Flashing and Starry Sky dark, so it is not offered for them.
    var speeds: [(String, Int)] {
        switch self {
        case .breathing: return [("Fast", 3), ("Medium", 10), ("Slow", 20)]
        case .marquee: return [("Fast", 2), ("Medium", 1), ("Slow", 0)]
        case .rainbowWave: return [("Fast", 1), ("Medium", 2), ("Slow", 3)]  // measured; 0 is raised to 1
        case .flashing: return [("Fast", 2), ("Slow", 1)]
        case .starrySky: return [("Fast", 1), ("Slow", 2)]
        }
    }
}

extension LampStrip {
    /// Runs `body` once the light's USB controller answers. The monitor disconnects the controller while
    /// its own light setting is off, and briefly after every effect change. If the light is off, `wake`
    /// is started to bring the controller back; an effect that is already running is never replaced.
    static func whenAwake(_ d: DDC, wake: (effect: LightEffect, speed: Int, brightness: Int) = (.breathing, 10, 100),
                          _ body: (LampStrip) throws -> Void) throws {
        if let s = try? LampStrip(), (try? body(s)) != nil { return }
        if try d.readFeature(0x1D) == 0 { try d.setLightEffect(wake.effect, speed: wake.speed, brightness: wake.brightness) }
        var last: Error = DDCError("The rear light did not wake up. Check the monitor's USB connection.")
        for _ in 0..<16 {
            usleep(500_000)
            do { try body(LampStrip()); return } catch { last = error }
        }
        throw last
    }

    /// Ends a fixed color and starts an effect. Once released, the strip flashes white even though the
    /// monitor still reports the old effect, so the effect must be set again after the release. Passing
    /// through another effect makes sure the monitor sees a change.
    static func startEffect(_ d: DDC, _ e: LightEffect, speed: Int, brightness: Int, flashColor: RGB = .white) throws {
        if try d.readFeature(0x1D) != 0 {
            try whenAwake(d) { try $0.release() }
            usleep(300_000)
            try d.writeFeature(0x1D, (e == .breathing ? LightEffect.marquee : .breathing).rawValue)
            usleep(300_000)
        }
        try d.setLightEffect(e, speed: speed, brightness: brightness, flashColor: flashColor)
    }
}

extension DDC {
    private enum Feature { static let effect = 0x1D, red = 0x11D, green = 0x21D, blue = 0x31D, colorMode = 0x41D, speed = 0x51D, brightness = 0x61D }

    /// The stored effect, or nil when the built-in effect is off or unknown.
    func lightEffect() throws -> (effect: LightEffect?, speed: Int, brightness: Int) {
        (LightEffect(rawValue: try readFeature(Feature.effect)), try readFeature(Feature.speed), try readFeature(Feature.brightness))
    }

    /// The color of Flashing, the only effect that uses one. The monitor expects each channel in the
    /// high byte, and shows a new color at once. It can't be read back reliably.
    func setFlashColor(_ c: RGB) throws {
        for (feature, v) in [(Feature.red, c.red), (Feature.green, c.green), (Feature.blue, c.blue)] { try writeFeature(feature, Int(v) << 8) }
    }

    func setLightEffect(_ e: LightEffect, speed: Int, brightness: Int, flashColor: RGB = .white) throws {
        if e == .flashing {  // stays dark unless its color is initialised this way
            try writeFeature(Feature.colorMode, 1)  // a specified color
            try setFlashColor(flashColor)
            try writeFeature(Feature.effect, LightEffect.breathing.rawValue)
        }
        // Checked on video: Starry Sky only appears when it follows Breathing. Started from off the strip
        // stays dark, and after other effects it keeps showing the old one, though 6 is reported each time.
        // It also reads its speed only when it starts, so the speed goes first and a new speed restarts it.
        if e == .starrySky {
            let old = try lightEffect()
            if old.effect != e || old.speed != speed {
                try writeFeature(Feature.effect, LightEffect.breathing.rawValue)
                try writeFeature(Feature.speed, speed)
                try setLightBrightness(brightness)
                usleep(old.effect == nil ? 3_000_000 : 500_000)  // from off, the strip needs time to start
            }
        }
        // Other apps that control the light don't share our lock, so a command can get lost.
        for _ in 0..<3 {
            try writeFeature(Feature.effect, e.rawValue)
            try writeFeature(Feature.speed, speed)
            try setLightBrightness(brightness)
            if try lightEffect() == (e, speed, brightness) { return }
            usleep(500_000)
        }
        throw DDCError("The monitor did not accept the light effect. Quit other apps that control the light and try again.")
    }

    func setLightBrightness(_ n: Int) throws { try writeFeature(Feature.brightness, n) }
}
