import Foundation

public enum CanonValueTables: Sendable {
    // Canon EOS PTP Aperture (0xD101)
    private static let apertureTable: [UInt8: String] = [
        0x00: "Auto",
        0x08: "f/1.0", 0x0B: "f/1.1", 0x0C: "f/1.2", 0x0D: "f/1.2",
        0x10: "f/1.4", 0x13: "f/1.6", 0x14: "f/1.8", 0x15: "f/1.8",
        0x18: "f/2.0", 0x1B: "f/2.2", 0x1C: "f/2.5", 0x1D: "f/2.5",
        0x20: "f/2.8", 0x23: "f/3.2", 0x24: "f/3.5", 0x25: "f/3.5",
        0x28: "f/4.0", 0x2B: "f/4.5", 0x2C: "f/4.5", 0x2D: "f/5.0",
        0x30: "f/5.6", 0x33: "f/6.3", 0x34: "f/6.7", 0x35: "f/7.1",
        0x38: "f/8.0", 0x3B: "f/9.0", 0x3C: "f/9.5", 0x3D: "f/10",
        0x40: "f/11",  0x43: "f/13",  0x44: "f/13",  0x45: "f/14",
        0x48: "f/16",  0x4B: "f/18",  0x4C: "f/19",  0x4D: "f/20",
        0x50: "f/22",  0x53: "f/25",  0x54: "f/27",  0x55: "f/29",
        0x58: "f/32",  0x5B: "f/36",  0x5C: "f/38",  0x5D: "f/40",
        0x60: "f/45",  0x63: "f/51",  0x64: "f/54",  0x65: "f/57",
        0x68: "f/64",  0x6B: "f/72",  0x6C: "f/76",  0x6D: "f/80",
        0x70: "f/91",
        0xFF: "Auto"
    ]

    // Canon EOS PTP ShutterSpeed (0xD102)
    private static let shutterSpeedTable: [UInt8: String] = [
        0x00: "Auto",
        0x0C: "Bulb",
        0x10: "30\"",  0x13: "25\"",  0x14: "20\"",  0x15: "20\"",
        0x18: "15\"",  0x1B: "13\"",  0x1C: "10\"",  0x1D: "10\"",
        0x20: "8\"",   0x23: "6\"",   0x24: "6\"",   0x25: "5\"",
        0x28: "4\"",   0x2B: "3.2\"", 0x2C: "3\"",   0x2D: "2.5\"",
        0x30: "2\"",   0x33: "1.6\"", 0x34: "1.5\"", 0x35: "1.3\"",
        0x38: "1\"",   0x3B: "0.8\"", 0x3C: "0.7\"", 0x3D: "0.6\"",
        0x40: "0.5\"", 0x43: "0.4\"", 0x44: "0.3\"", 0x45: "0.3\"",
        0x48: "1/4",   0x4B: "1/5",   0x4C: "1/6",   0x4D: "1/6",
        0x50: "1/8",   0x53: "1/10",  0x54: "1/10",  0x55: "1/13",
        0x58: "1/15",  0x5B: "1/20",  0x5C: "1/20",  0x5D: "1/25",
        0x60: "1/30",  0x63: "1/40",  0x64: "1/45",  0x65: "1/50",
        0x68: "1/60",  0x6B: "1/80",  0x6C: "1/90",  0x6D: "1/100",
        0x70: "1/125", 0x73: "1/160", 0x74: "1/180", 0x75: "1/200",
        0x78: "1/250", 0x7B: "1/320", 0x7C: "1/350", 0x7D: "1/400",
        0x80: "1/500", 0x83: "1/640", 0x84: "1/750", 0x85: "1/800",
        0x88: "1/1000", 0x8B: "1/1250", 0x8C: "1/1500", 0x8D: "1/1600",
        0x90: "1/2000", 0x93: "1/2500", 0x94: "1/3000", 0x95: "1/3200",
        0x98: "1/4000", 0x9B: "1/5000", 0x9C: "1/6000", 0x9D: "1/6400",
        0xA0: "1/8000", 0xA3: "1/10000", 0xA5: "1/12800", 0xA8: "1/16000"
    ]

    // Canon EOS PTP ISOSpeed (0xD103)
    private static let isoTable: [UInt8: String] = [
        0x00: "Auto",
        0x28: "6",      0x30: "12",     0x38: "25",     0x40: "50",
        0x48: "100",    0x4B: "125",    0x4D: "160",
        0x50: "200",    0x53: "250",    0x55: "320",
        0x58: "400",    0x5B: "500",    0x5D: "640",
        0x60: "800",    0x63: "1000",   0x65: "1250",
        0x68: "1600",   0x6B: "2000",   0x6D: "2500",
        0x70: "3200",   0x73: "4000",   0x75: "5000",
        0x78: "6400",   0x7B: "8000",   0x7D: "10000",
        0x80: "12800",  0x83: "16000",  0x85: "20000",
        0x88: "25600",  0x8B: "32000",  0x8D: "40000",
        0x90: "51200",  0x93: "64000",  0x95: "80000",
        0x98: "102400", 0xA0: "204800", 0xA8: "409600"
    ]

    // Canon EOS PTP ExpCompensation (0xD104) signed 8-bit 1/8-EV steps
    private static let exposureCompensationTable: [UInt8: String] = [
        0x28: "+5",     0x25: "+4 2/3", 0x24: "+4 1/2", 0x23: "+4 1/3",
        0x20: "+4",     0x1D: "+3 2/3", 0x1C: "+3 1/2", 0x1B: "+3 1/3",
        0x18: "+3",     0x15: "+2 2/3", 0x14: "+2 1/2", 0x13: "+2 1/3",
        0x10: "+2",     0x0D: "+1 2/3", 0x0C: "+1 1/2", 0x0B: "+1 1/3",
        0x08: "+1",     0x05: "+2/3",   0x04: "+1/2",   0x03: "+1/3",
        0x00: "0",
        0xFD: "-1/3",   0xFC: "-1/2",   0xFB: "-2/3",   0xF8: "-1",
        0xF5: "-1 1/3", 0xF4: "-1 1/2", 0xF3: "-1 2/3", 0xF0: "-2",
        0xED: "-2 1/3", 0xEC: "-2 1/2", 0xEB: "-2 2/3", 0xE8: "-3",
        0xE5: "-3 1/3", 0xE4: "-3 1/2", 0xE3: "-3 2/3", 0xE0: "-4",
        0xDD: "-4 1/3", 0xDC: "-4 1/2", 0xDB: "-4 2/3", 0xD8: "-5"
    ]

    // Canon EOS PTP WhiteBalance (0xD109)
    private static let whiteBalanceTable: [UInt32: String] = [
        0: "AWB",
        1: "Daylight",
        2: "Cloudy",
        3: "Tungsten",
        4: "Fluorescent",
        5: "Flash",
        6: "Custom",
        8: "Shade",
        9: "Kelvin",
        15: "Custom 1",
        16: "Custom 2",
        17: "Custom 3",
        18: "Custom 4",
        19: "Custom 5",
        20: "PC-1",
        21: "PC-2",
        22: "PC-3",
        23: "AWB White"
    ]

    public static func formatAperture(_ rawValue: UInt32) -> String {
        let code = UInt8(truncatingIfNeeded: rawValue)
        return apertureTable[code] ?? String(format: "0x%02X", rawValue)
    }

    public static func formatShutterSpeed(_ rawValue: UInt32) -> String {
        let code = UInt8(truncatingIfNeeded: rawValue)
        return shutterSpeedTable[code] ?? String(format: "0x%02X", rawValue)
    }

    public static func formatISO(_ rawValue: UInt32) -> String {
        let code = UInt8(truncatingIfNeeded: rawValue)
        return isoTable[code] ?? String(format: "0x%02X", rawValue)
    }

    public static func formatExposureCompensation(_ rawValue: UInt32) -> String {
        let code = UInt8(truncatingIfNeeded: rawValue)
        return exposureCompensationTable[code] ?? String(format: "0x%02X", rawValue)
    }

    public static func formatWhiteBalance(_ rawValue: UInt32) -> String {
        whiteBalanceTable[rawValue] ?? String(format: "0x%02X", rawValue)
    }

    public static func formatPropertyValue(
        property: CanonPTPDeviceProperty,
        rawValue: UInt32
    ) -> String {
        switch property {
        case .aperture:
            return formatAperture(rawValue)
        case .shutterSpeed:
            return formatShutterSpeed(rawValue)
        case .isoSpeed:
            return formatISO(rawValue)
        case .expCompensation:
            return formatExposureCompensation(rawValue)
        case .whiteBalance:
            return formatWhiteBalance(rawValue)
        case .colorTemperature:
            return "\(rawValue)K"
        case .captureDestination, .evfOutputDevice, .evfMode:
            return String(format: "0x%02X", rawValue)
        }
    }
}
