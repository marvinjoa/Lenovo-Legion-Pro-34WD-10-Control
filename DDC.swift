import Foundation
import IOKit

/// DDC/CI over the DisplayPort AUX channel, using the private IOAVService
/// functions in IOKit (Apple Silicon only).
struct DDCError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

struct VCPValue { let current: Int; let maximum: Int; let momentary: Bool }

final class DDC {
    private typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias IOFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias EDIDFn = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn

    private let service: CFTypeRef
    private let readI2C: IOFn
    private let writeI2C: IOFn
    private let lockFD: Int32

    /// Finds the external display whose EDID matches the vendor and product.
    init(vendor: [UInt8], product: [UInt8]) throws {
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let c = dlsym(lib, "IOAVServiceCreateWithService"),
              let r = dlsym(lib, "IOAVServiceReadI2C"),
              let w = dlsym(lib, "IOAVServiceWriteI2C"),
              let e = dlsym(lib, "IOAVServiceCopyEDID")
        else { throw DDCError("This macOS version does not provide the IOAVService functions.") }
        let create = unsafeBitCast(c, to: CreateFn.self)
        readI2C = unsafeBitCast(r, to: IOFn.self)
        writeI2C = unsafeBitCast(w, to: IOFn.self)
        let copyEDID = unsafeBitCast(e, to: EDIDFn.self)

        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS
        else { throw DDCError("Could not search for displays.") }
        defer { IOObjectRelease(iter) }
        var found: CFTypeRef?
        while case let s = IOIteratorNext(iter), s != 0 {
            defer { IOObjectRelease(s) }
            guard found == nil, let av = create(kCFAllocatorDefault, s)?.takeRetainedValue() else { continue }
            var data: Unmanaged<CFData>?
            guard copyEDID(av, &data) == KERN_SUCCESS, let d = data?.takeRetainedValue() as Data?, d.count >= 128 else { continue }
            let b = [UInt8](d)
            if Array(b[8..<10]) == vendor && Array(b[10..<12]) == product { found = av }
        }
        guard let f = found else { throw DDCError("Legion Pro 34WD-10 not found. Is it connected and awake?") }
        service = f
        lockFD = open(NSTemporaryDirectory() + "legionctl.lock", O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { throw DDCError("Could not open the lock file.") }
    }

    deinit { close(lockFD) }

    /// Keeps other legionctl processes off the bus for a whole exchange;
    /// overlapping requests corrupt each other's replies.
    private func exclusively<T>(_ body: () throws -> T) throws -> T {
        while flock(lockFD, LOCK_EX) != 0 {
            guard errno == EINTR else { throw DDCError("Could not lock the monitor connection.") }
        }
        defer { flock(lockFD, LOCK_UN); usleep(5_000) }
        return try body()
    }

    private func send(_ payload: [UInt8]) throws {
        var p = [UInt8(0x80 | payload.count)] + payload
        p.append(p.reduce(0x6E ^ 0x51, ^))
        let r = writeI2C(service, 0x37, 0x51, &p, UInt32(p.count))
        guard r == KERN_SUCCESS else { throw DDCError(String(format: "I2C write failed (0x%08x)", UInt32(bitPattern: r))) }
    }

    /// Sends a request and returns the checksum-verified reply payload.
    private func request(_ payload: [UInt8], replySize: Int, delay: UInt32 = 50_000,
                         prepare: () throws -> Void = {}, accept: ([UInt8]) -> Bool) throws -> [UInt8] {
        var last = DDCError("No valid reply from the monitor.")
        for _ in 0..<5 {
            do { return try exclusively {
                try prepare()
                try send(payload)
                usleep(delay)
                var b = [UInt8](repeating: 0, count: replySize)
                let r = readI2C(service, 0x37, 0x51, &b, UInt32(replySize))
                guard r == KERN_SUCCESS else { throw DDCError(String(format: "I2C read failed (0x%08x)", UInt32(bitPattern: r))) }
                let n = Int(b[1] & 0x7F)
                guard b[0] == 0x6E, b[1] & 0x80 != 0, n + 3 <= replySize,
                      b[0..<(n + 2)].reduce(0x50, ^) == b[n + 2] else { throw DDCError("Corrupt reply from the monitor.") }
                let body = Array(b[2..<(n + 2)])
                guard accept(body) else { throw DDCError("Unexpected reply from the monitor.") }
                return body
            } } catch let e as DDCError { last = e; usleep(60_000) }
        }
        throw last
    }

    /// Returns nil when the monitor says it does not support the code.
    func read(_ code: UInt8) throws -> VCPValue? {
        let b = try request([0x01, code], replySize: 11) { $0.count == 8 && $0[0] == 0x02 && $0[2] == code }
        guard b[1] == 0 else { return nil }
        return VCPValue(current: Int(b[6]) << 8 | Int(b[7]), maximum: Int(b[4]) << 8 | Int(b[5]), momentary: b[3] == 1)
    }

    func write(_ code: UInt8, _ value: Int) throws {
        try exclusively {
            try send([0x03, code, UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
            usleep(100_000)
        }
    }

    // Lenovo's indexed pair: 0xF8 selects a feature, 0xF7 then holds its value. Both steps
    // share one lock so another process cannot change the selection in between.
    // Protocol from https://github.com/ondrejbohac/mac-dynamic-lighting
    private func select(_ feature: Int) throws {
        for _ in 0..<2 {  // single writes are occasionally dropped
            try send([0x03, 0xF8, UInt8(feature >> 8), UInt8(feature & 0xFF)])
            usleep(10_000)
        }
        usleep(50_000)
    }

    func readFeature(_ feature: Int) throws -> Int {
        let b = try request([0x01, 0xF7], replySize: 11, prepare: { try select(feature) }) {
            $0.count == 8 && $0[0] == 0x02 && $0[1] == 0 && $0[2] == 0xF7
        }
        return Int(b[6]) << 8 | Int(b[7])
    }

    /// The monitor answers for codes it lacks by repeating its previous reply. Reading the input
    /// code first, under the same lock, makes that repeat recognisable. Returns nil for such codes.
    func readReal(code: UInt8? = nil, feature: Int? = nil, marker: Int) -> Int? {
        let wanted = code ?? 0xF7
        let value = try? request([0x01, wanted], replySize: 11, prepare: {
            try send([0x01, 0x60])
            usleep(50_000)
            var old = [UInt8](repeating: 0, count: 11)
            _ = readI2C(service, 0x37, 0x51, &old, 11)
            usleep(10_000)
            if let f = feature { try select(f) }
        }) { $0.count == 8 && $0[0] == 0x02 && $0[2] == wanted }
        guard let b = value, b[1] == 0 else { return nil }
        let v = Int(b[6]) << 8 | Int(b[7])
        return v == marker ? nil : v
    }

    func writeFeature(_ feature: Int, _ value: Int) throws {
        try exclusively {
            try select(feature)
            for _ in 0..<2 {
                try send([0x03, 0xF7, UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
                usleep(10_000)
            }
            usleep(100_000)
        }
    }

    func capabilities() throws -> String {
        var out: [UInt8] = []
        while out.count < 8192 {
            let hi = UInt8(out.count >> 8), lo = UInt8(out.count & 0xFF)
            let b = try request([0xF3, hi, lo], replySize: 38, delay: 70_000) {
                $0.count >= 3 && $0[0] == 0xE3 && $0[1] == hi && $0[2] == lo
            }
            if b.count == 3 { break }
            out += b[3...]
            usleep(50_000)
        }
        return String(decoding: out.filter { $0 != 0 }, as: UTF8.self)
    }
}
