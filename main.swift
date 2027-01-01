import Foundation

// Factory resets, settings store, menu lock, and power: never sent by this tool.
let blocked: Set<UInt8> = [0x04, 0x05, 0x06, 0x08, 0x0A, 0xB0, 0xCA, 0xD6]
let vendorCodes: [UInt8] = [0xA5, 0xCC, 0xDC] + Array(0xE0...0xFD).filter { ![0xF3, 0xF7, 0xF8].contains($0) }

let lightColors: [(String, UInt32)] = [("white", 0xFFFFFF), ("warm", 0xFFC8A0), ("red", 0xFF0000), ("orange", 0xFF6A00),
    ("green", 0x00FF00), ("cyan", 0x00FFFF), ("blue", 0x0000FF), ("purple", 0xAA00FF)]
func slug(_ e: LightEffect) -> String { e.title.lowercased().replacingOccurrences(of: " ", with: "-") }

let usage = """
legionctl - control the Lenovo Legion Pro 34WD-10 over DDC/CI

  legionctl status                  show all known settings
  legionctl get <setting>           read one setting
  legionctl set <setting> <value>   change one; levels also accept +5 or -5
  legionctl watch                   print codes that change while you use the
                                    monitor's own menu (Ctrl-C to stop)
  legionctl compare                 scan everything, let you change one setting, and
                                    show what changed (about two minutes per scan)
  legionctl raw <hex>               read any code, e.g. raw EA
  legionctl raw <hex> <n> --force   write any code except resets, menu lock and power
  legionctl light                   show the rear light's built-in effect
  legionctl light color <color> [0-100]
                                    fixed color: a name or a code like ff8800
  legionctl light effect <effect> [fast|medium|slow] [0-100]
  legionctl light effect flashing <fast|slow> <0-100> <color>
  legionctl light off
  legionctl caps                    print the monitor's capability string

Settings:
\(settings.map { "  " + $0.name.padding(toLength: 18, withPad: " ", startingAt: 0) + optionsText($0) }.joined(separator: "\n"))

Light colors:  \(lightColors.map(\.0).joined(separator: ", "))
Light effects: \(LightEffect.allCases.map(slug).joined(separator: ", "))
"""

func optionsText(_ s: Setting) -> String {
    switch s.kind {
    case .choice(let c), .state(let c): return s.help + ": " + c.map(\.0).joined(separator: ", ")
    default: return s.help
    }
}

func find(_ name: String) throws -> Setting {
    guard let s = settings.first(where: { $0.name == name.lowercased() })
    else { throw DDCError("Unknown setting '\(name)'. Options: " + settings.map(\.name).joined(separator: ", ")) }
    return s
}

func set(_ d: DDC, _ s: Setting, _ text: String) throws {
    if case .state = s.kind { throw DDCError("\(s.name) is read-only.") }
    let old = try readRequired(d, s)
    let target: Int
    switch s.kind {
    case .level:
        guard let n = Int(text) else { throw DDCError("\(s.name) needs a number, such as 50, +5 or -5.") }
        if text.hasPrefix("+") || text.hasPrefix("-") {
            target = min(max(old.current + n, 0), old.maximum)
        } else {
            guard (0...old.maximum).contains(n) else { throw DDCError("\(s.name) must be 0-\(old.maximum).") }
            target = n
        }
    case .choice(let c):
        guard let m = c.first(where: { $0.0 == text.lowercased() })
        else { throw DDCError("\(s.name) must be one of: " + c.map(\.0).joined(separator: ", ")) }
        target = m.1
    case .gamma:
        guard let m = gammas.first(where: { $0.0 == text })
        else { throw DDCError("gamma must be one of: " + gammas.map(\.0).joined(separator: ", ")) }
        target = m.1 << 8
    case .state:
        return
    }
    try d.write(s.code, target)
    if s.name == "input" { print("Asked the monitor to switch to \(text.lowercased())."); return }

    let now = try readRequired(d, s)
    let wanted = VCPValue(current: target, maximum: old.maximum, momentary: false)
    guard display(s, now) == display(s, wanted)
    else { throw DDCError("The monitor did not accept the change; \(s.name) is \(display(s, now)). The current picture mode or HDR may lock it.") }
    print("\(s.name): \(display(s, old)) -> \(display(s, now))")
}

func color(_ text: String) throws -> RGB {
    let hex = text.hasPrefix("#") ? String(text.dropFirst()) : text
    if let c = lightColors.first(where: { $0.0 == text })?.1 { return RGB(code: Int(c)) }
    guard hex.count == 6, hex.allSatisfy(\.isHexDigit), let c = Int(hex, radix: 16)
    else { throw DDCError("Use a color name (see help) or a code like ff8800.") }
    return RGB(code: c)
}

func light(_ args: [String]) throws {
    switch (args.first, args.count) {
    case (nil, _):
        let s = try DDC(vendor: legionVendor, product: legionProduct).lightEffect()
        print("lamps       \((try? LampStrip().lampCount()).map(String.init) ?? "not connected; the light is off in the monitor")")
        print("effect      \(s.effect.map(slug) ?? "off or unknown")")
        print("speed       \(s.effect?.speeds.first { $0.1 == s.speed }?.0.lowercased() ?? "\(s.speed)")")
        print("brightness  \(s.brightness) / 100")
        print("A fixed color, if one is set, covers this effect and can't be read back.")
    case ("off", 1):
        try LampStrip().paint(RGB(red: 0, green: 0, blue: 0))
        print("light: off")
    case ("color", 2...3):
        let text = args[1].lowercased(), c = try color(text)
        let brightness = args.count > 2 ? Int(args[2]) ?? -1 : 100
        guard (0...100).contains(brightness) else { throw DDCError("Light brightness must be 0-100.") }
        try LampStrip.whenAwake(DDC(vendor: legionVendor, product: legionProduct)) { try $0.paint(c.dimmed(to: brightness)) }
        print("light: \(text), \(brightness)")
    case ("effect", 2...5):
        guard let e = LightEffect.allCases.first(where: { slug($0) == args[1].lowercased() })
        else { throw DDCError("Effect must be one of: " + LightEffect.allCases.map(slug).joined(separator: ", ")) }
        let d = try DDC(vendor: legionVendor, product: legionProduct)
        var speed = e.speeds[e.speeds.count / 2], brightness = 100
        if args.count > 2 {
            guard let s = e.speeds.first(where: { $0.0.lowercased() == args[2].lowercased() })
            else { throw DDCError("Speed for \(slug(e)) must be one of: " + e.speeds.map { $0.0.lowercased() }.joined(separator: ", ")) }
            speed = s
        }
        if args.count > 3 {
            guard let b = Int(args[3]), (0...100).contains(b) else { throw DDCError("Light brightness must be 0-100.") }
            brightness = b
        }
        guard args.count < 5 || e == .flashing else { throw DDCError("Only flashing uses a color.") }
        let flash = args.count > 4 ? try color(args[4].lowercased()) : .white
        try LampStrip.startEffect(d, e, speed: speed.1, brightness: brightness, flashColor: flash)
        print("light: \(slug(e)), \(speed.0.lowercased()), \(brightness)" + (args.count > 4 ? ", \(args[4].lowercased())" : ""))
    default: throw DDCError("Invalid light command. Run 'legionctl help'.")
    }
}

/// Reads every code that answers, without changing any setting. Keys at or above 0x10000 are indexed features.
func scan(_ m: DDC, _ marker: Int) -> [Int: Int] {
    let skip: Set<Int> = [0x60, 0xCA, 0xF3, 0xF7, 0xF8]  // input marker, menu state, protocol codes
    var keys = (0...0xFF).filter { !skip.contains($0) }
    keys += (0...0x4F).map { 0x10000 | $0 }
    for sub in 1...4 { keys += (0x07...0x30).map { 0x10000 | sub << 8 | $0 } }
    var out: [Int: Int] = [:]
    for (i, k) in keys.enumerated() {
        out[k] = readKey(m, k, marker)
        if i % 10 == 0 { FileHandle.standardError.write(Data("\rScanning \(i * 100 / keys.count)% ".utf8)) }
    }
    FileHandle.standardError.write(Data("\rScanning done\n".utf8))
    return out
}
func readKey(_ m: DDC, _ k: Int, _ marker: Int) -> Int? {
    k < 0x10000 ? m.readReal(code: UInt8(k), marker: marker) : m.readReal(feature: k & 0xFFFF, marker: marker)
}

func compare() throws {
    let m = try DDC(vendor: legionVendor, product: legionProduct)
    guard let marker = try m.read(0x60)?.current else { throw DDCError("Couldn't read the monitor.") }
    print("Close the monitor's menu and stop 'watch' first. Scanning the current state...")
    let before = scan(m, marker)
    print("\(before.count) values read. Now change ONE setting in the monitor's menu, close the menu, then press Return.")
    _ = readLine()
    let after = scan(m, marker)
    var found = 0
    for k in Set(before.keys).union(after.keys).sorted() where before[k] != after[k] {
        // Confirm with fresh reads, so a garbled reply isn't reported as a change.
        let now = readKey(m, k, marker)
        guard now == after[k], now != before[k], readKey(m, k, marker) == now else { continue }
        found += 1
        let show = { (v: Int?) in v.map(String.init) ?? "none" }
        let name = k >= 0x10000 ? String(format: "feature 0x%02X", k & 0xFFFF) : settings.first { Int($0.code) == k }?.name ?? String(format: "0x%02X", k)
        print("\(name): \(show(before[k])) -> \(show(now))")
    }
    if found == 0 { print("Nothing changed that the monitor reports.") }
}

func run(_ args: [String]) throws {
    guard let cmd = args.first, !["help", "-h", "--help"].contains(cmd) else { print(usage); return }
    let d = { try DDC(vendor: legionVendor, product: legionProduct) }

    switch (cmd, args.count) {
    case ("status", 1):
        let m = try d()
        for s in settings {
            let text: String
            do { text = try m.read(s.code).map { display(s, $0) } ?? "not supported" } catch { text = "error: \(error)" }
            print(s.name.padding(toLength: 18, withPad: " ", startingAt: 0) + text)
        }
    case ("get", 2):
        let s = try find(args[1])
        print(display(s, try readRequired(d(), s)))
    case ("set", 3):
        let s = try find(args[1])
        try set(d(), s, args[2])
    case ("light", _):
        try light(Array(args.dropFirst()))
    case ("caps", 1):
        print(try d().capabilities())
    case ("raw", 2...4):
        let hex = args[1].lowercased().hasPrefix("0x") ? String(args[1].dropFirst(2)) : args[1]
        guard let code = UInt8(hex, radix: 16) else { throw DDCError("'\(args[1])' is not a hex code from 00 to FF.") }
        if args.count > 2 {
            guard let n = Int(args[2]), (0...0xFFFF).contains(n) else { throw DDCError("The value must be 0-65535.") }
            guard !blocked.contains(code) else { throw DDCError("This code can reset the monitor, lock its menu or control its power, so legionctl will not write it.") }
            guard args.count == 4, args[3] == "--force" else { throw DDCError("Raw writes can have unknown effects. Add --force to send it.") }
            let m = try d()
            try m.write(code, n)
            print(try m.read(code).map { "now \($0.current) (max \($0.maximum))" } ?? "sent; code is not readable")
        } else if let v = try d().read(code) {
            print(String(format: "0x%02X: current %d (0x%04X), max %d (0x%04X)", code, v.current, v.current, v.maximum, v.maximum))
        } else { print("not supported") }
    case ("compare", 1):
        try compare()
    case ("watch", 1):
        let m = try d()
        let codes = settings.map(\.code) + vendorCodes
        var seen: [UInt8: Int] = [:]
        for c in Set(codes).sorted() { if let v = try? m.read(c) { seen[c] = v.current } }
        // Lenovo's indexed features, limited to those in the monitor's capability string.
        var features: [Int: Int] = [:]
        let marker = try m.read(0x60)?.current ?? 0
        for f in [0x0B, 0x0D, 0x13, 0x15, 0x1A, 0x1D, 0x21] { features[f] = m.readReal(feature: f, marker: marker) }
        print("Watching \(seen.count + features.count) codes. Change something in the monitor's menu. Ctrl-C stops.")
        while true {
            for c in seen.keys.sorted() where seen[c] != nil {
                usleep(150_000)  // leave the monitor's controller time to run its own menu
                guard let old = seen[c], let v = try? m.read(c), v.current != old else { continue }
                if let s = settings.first(where: { $0.code == c }) {
                    let before = VCPValue(current: old, maximum: v.maximum, momentary: false)
                    print("\(s.name): \(display(s, before)) -> \(display(s, v))")
                } else {
                    print(String(format: "0x%02X undocumented: %d -> %d", c, old, v.current))
                }
                seen[c] = v.current
            }
            for f in features.keys.sorted() {
                usleep(150_000)
                guard let v = m.readReal(feature: f, marker: marker), v != features[f] else { continue }
                print(String(format: "feature 0x%02X%@: %d -> %d", f, f == 0x1D ? " (rear light effect)" : "", features[f]!, v))
                features[f] = v
            }
        }
    default:
        throw DDCError("Invalid command. Run 'legionctl help'.")
    }
}

setvbuf(stdout, nil, _IOLBF, 0)
do { try run(Array(CommandLine.arguments.dropFirst())) }
catch { FileHandle.standardError.write(Data("legionctl: \(error)\n".utf8)); exit(1) }
