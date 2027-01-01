// From https://github.com/ondrejbohac/mac-dynamic-lighting (MIT, see LICENSE in this folder).
// Changed for Legion Control: also finds the report that sets lamps individually.

/// Report IDs of the LampArray feature reports this app uses, read from the HID report descriptor.
struct LampArrayReports {
    let attributes: UInt8 // LampArrayAttributesReport (usage 0x02)
    let multiUpdate: UInt8? // LampMultiUpdateReport (usage 0x50)
    let rangeUpdate: UInt8 // LampRangeUpdateReport (usage 0x60)
    let control: UInt8 // LampArrayControlReport (usage 0x70)

    private static let page: UInt32 = 0x59

    init?(descriptor: [UInt8]) {
        var usagePage: UInt32 = 0
        var reportID: UInt8 = 0
        var globals: [(UInt32, UInt8)] = []
        var localUsages: [(page: UInt32, usage: UInt32)] = []
        var collections: [(page: UInt32, usage: UInt32)?] = []
        var isLampArray = false
        var ids: [UInt32: UInt8] = [:]

        var i = 0
        while i < descriptor.count {
            let prefix = descriptor[i]
            if prefix == 0xFE { // long item
                guard i + 1 < descriptor.count else { break }
                i += 3 + Int(descriptor[i + 1])
                continue
            }
            let size = [0, 1, 2, 4][Int(prefix & 0x03)]
            guard i + size < descriptor.count else { break }
            var value: UInt32 = 0
            for b in 0..<size { value |= UInt32(descriptor[i + 1 + b]) << (8 * b) }
            i += 1 + size

            switch prefix & 0xFC {
            case 0x04: usagePage = value
            case 0x84: reportID = UInt8(truncatingIfNeeded: value)
            case 0xA4: globals.append((usagePage, reportID)) // push
            case 0xB4: if let g = globals.popLast() { (usagePage, reportID) = g } // pop
            case 0x08: localUsages.append(size == 4 ? (value >> 16, value & 0xFFFF) : (usagePage, value))
            case 0xA0: // collection
                let usage = localUsages.first
                if collections.isEmpty, usage?.page == Self.page, usage?.usage == 0x01 { isLampArray = true }
                collections.append(usage)
                localUsages = []
            case 0xC0: _ = collections.popLast()
            case 0xB0: // feature
                for case let c? in collections where c.page == Self.page && [0x02, 0x50, 0x60, 0x70].contains(c.usage) && ids[c.usage] == nil {
                    ids[c.usage] = reportID
                }
                localUsages = []
            case 0x80, 0x90: localUsages = [] // input, output
            default: break
            }
        }

        guard isLampArray, let a = ids[0x02], let r = ids[0x60], let c = ids[0x70] else { return nil }
        attributes = a
        multiUpdate = ids[0x50]
        rangeUpdate = r
        control = c
    }
}
