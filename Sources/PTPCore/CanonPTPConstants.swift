import Foundation

/// Canon EOS vendor-specific PTP operation codes.
public enum CanonPTPOpcode: UInt16, Sendable, Equatable, Hashable, CaseIterable {
    case setRemoteMode = 0x9114
    case setEventMode = 0x9115
    case getEvent = 0x9116
    case setDevicePropValueEx = 0x9110
    case getPartialObject = 0x9107
    case transferComplete = 0x9117
    case cancelTransfer = 0x9118
    case remoteReleaseOn = 0x9128
    case remoteReleaseOff = 0x9129
    case getViewFinderData = 0x9153
    case doAf = 0x9154
    case setTouchAfPosition = 0x915B
    case keepDeviceOn = 0x911D
}

/// Canon EOS vendor-specific PTP device property codes.
public enum CanonPTPDeviceProperty: UInt32, Sendable, Equatable, Hashable, CaseIterable {
    case aperture = 0xD101
    case shutterSpeed = 0xD102
    case isoSpeed = 0xD103
    case expCompensation = 0xD104
    case whiteBalance = 0xD109
    case colorTemperature = 0xD10A
    case captureDestination = 0xD11C
    case evfOutputDevice = 0xD1B0
    case evfMode = 0xD1B1
}

/// Canon EOS vendor-specific PTP event codes returned by `GetEvent (0x9116)`.
public enum CanonPTPEventCode: UInt32, Sendable, Equatable, Hashable, CaseIterable {
    case objectAddedEx = 0xC181
    case requestObjectTransfer = 0xC186
    case propValueChanged = 0xC189
    case availListChanged = 0xC18A
    case objectAddedEx64 = 0xC1A7
}

/// Standard PTP response codes.
public enum PTPResponseCode: UInt16, Sendable, Equatable, Hashable, CaseIterable {
    case ok = 0x2001
    case generalError = 0x2002
    case deviceBusy = 0x2019
}
