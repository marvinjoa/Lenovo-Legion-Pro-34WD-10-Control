import Foundation

enum Kind {
    case level                       // 0...maximum
    case choice([(String, Int)])     // named values
    case gamma
    case state([(String, Int)])      // read-only
}
struct Setting: Identifiable {
    let name: String; let code: UInt8; let kind: Kind; let help: String
    var id: UInt8 { code }
}

// Values come from the monitor's own capability string; names follow the MCCS 2.2 standard.
let settings: [Setting] = [
    .init(name: "brightness", code: 0x10, kind: .level, help: "0-100"),
    .init(name: "contrast", code: 0x12, kind: .level, help: "0-100"),
    .init(name: "volume", code: 0x62, kind: .level, help: "0-100"),
    .init(name: "color", code: 0x14, kind: .choice([("srgb", 1), ("dci-p3", 15), ("6500k", 5), ("7500k", 6), ("9300k", 8), ("user", 11)]), help: "color preset"),
    .init(name: "red", code: 0x16, kind: .level, help: "gain, 0-100"),
    .init(name: "green", code: 0x18, kind: .level, help: "gain, 0-100"),
    .init(name: "blue", code: 0x1A, kind: .level, help: "gain, 0-100"),
    .init(name: "gamma", code: 0x72, kind: .gamma, help: "1.8, 2.0, 2.2, 2.4 or 2.6"),
    // Meanings from the feature list in Lenovo's display manager, limited to values this monitor reports.
    .init(name: "hdr", code: 0xEF, kind: .choice([("off", 0), ("auto", 1), ("game", 7), ("movie", 8), ("photo", 9)]), help: "HDR mode"),
    .init(name: "game-mode", code: 0xF9, kind: .choice([("off", 0), ("fps1", 1), ("fps2", 2), ("racing", 3), ("rts", 4), ("game1", 5), ("game2", 6)]), help: "game picture mode"),
    .init(name: "dynamic-contrast", code: 0xEA, kind: .choice([("off", 0), ("on", 1)]), help: "dynamic contrast"),
    .init(name: "aspect", code: 0x86, kind: .choice([("full", 2), ("original", 5)]), help: "scaling of other picture shapes"),
    .init(name: "input", code: 0x60, kind: .choice([("hdmi1", 0x11), ("hdmi2", 0x12), ("dp", 0x0F), ("usbc", 0x31)]), help: "video input"),
    .init(name: "menu", code: 0xCA, kind: .state([("closed", 1), ("open", 2)]), help: "read-only"),
]
let gammas: [(String, Int)] = [("1.8", 0x50), ("2.0", 0x64), ("2.2", 0x78), ("2.4", 0x8C), ("2.6", 0xA0)]

func display(_ s: Setting, _ v: VCPValue) -> String {
    switch s.kind {
    case .level: return "\(v.current) / \(v.maximum)"
    case .choice(let c), .state(let c):
        let low = v.current & 0xFF
        return c.first { $0.1 == low }?.0 ?? String(format: "unknown (0x%02X)", low)
    case .gamma:
        let g = v.current >> 8
        return gammas.first { $0.1 == g }?.0 ?? String(format: "unknown (0x%04X)", v.current)
    }
}

func readRequired(_ d: DDC, _ s: Setting) throws -> VCPValue {
    guard let v = try d.read(s.code) else { throw DDCError("The monitor does not support \(s.name) right now.") }
    return v
}

let legionVendor: [UInt8] = [0x30, 0xAE], legionProduct: [UInt8] = [0xC9, 0x67]
