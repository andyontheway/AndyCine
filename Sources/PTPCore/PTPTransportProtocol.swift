import Foundation

/// Response returned by a `PTPTransport` transaction.
public struct PTPResponse: Sendable, Equatable, Hashable {
    public let responseCode: UInt16
    public let params: [UInt32]
    public let data: Data

    public init(responseCode: UInt16, params: [UInt32] = [], data: Data = Data()) {
        self.responseCode = responseCode
        self.params = params
        self.data = data
    }

    /// Typed standard PTP response code, if recognized.
    public var standardResponseCode: PTPResponseCode? {
        PTPResponseCode(rawValue: responseCode)
    }

    /// Convenience check for `PTPResponseCode.ok (0x2001)`.
    public var isOK: Bool {
        responseCode == PTPResponseCode.ok.rawValue
    }
}

/// Transport-agnostic PTP command channel shared by USB-C (`ImageCaptureCore`) and Wi-Fi (PTP/IP).
public protocol PTPTransport: Sendable {
    func sendCommand(opcode: UInt16, params: [UInt32], outData: Data?) async throws -> PTPResponse
}
