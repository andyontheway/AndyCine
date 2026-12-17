import Foundation
import XCTest
@testable import PTPCore

final class PTPCoreTests: XCTestCase {

    // MARK: - Constants Verification

    func testCanonPTPConstantsHexValues() {
        // Opcodes
        XCTAssertEqual(CanonPTPOpcode.setRemoteMode.rawValue, 0x9114)
        XCTAssertEqual(CanonPTPOpcode.setEventMode.rawValue, 0x9115)
        XCTAssertEqual(CanonPTPOpcode.getEvent.rawValue, 0x9116)
        XCTAssertEqual(CanonPTPOpcode.setDevicePropValueEx.rawValue, 0x9110)
        XCTAssertEqual(CanonPTPOpcode.getPartialObject.rawValue, 0x9107)
        XCTAssertEqual(CanonPTPOpcode.transferComplete.rawValue, 0x9117)
        XCTAssertEqual(CanonPTPOpcode.cancelTransfer.rawValue, 0x9118)
        XCTAssertEqual(CanonPTPOpcode.remoteReleaseOn.rawValue, 0x9128)
        XCTAssertEqual(CanonPTPOpcode.remoteReleaseOff.rawValue, 0x9129)
        XCTAssertEqual(CanonPTPOpcode.getViewFinderData.rawValue, 0x9153)
        XCTAssertEqual(CanonPTPOpcode.doAf.rawValue, 0x9154)
        XCTAssertEqual(CanonPTPOpcode.setTouchAfPosition.rawValue, 0x915B)
        XCTAssertEqual(CanonPTPOpcode.keepDeviceOn.rawValue, 0x911D)
        XCTAssertEqual(CanonPTPOpcode.allCases.count, 13)

        // Device Properties
        XCTAssertEqual(CanonPTPDeviceProperty.aperture.rawValue, 0xD101)
        XCTAssertEqual(CanonPTPDeviceProperty.shutterSpeed.rawValue, 0xD102)
        XCTAssertEqual(CanonPTPDeviceProperty.isoSpeed.rawValue, 0xD103)
        XCTAssertEqual(CanonPTPDeviceProperty.expCompensation.rawValue, 0xD104)
        XCTAssertEqual(CanonPTPDeviceProperty.whiteBalance.rawValue, 0xD109)
        XCTAssertEqual(CanonPTPDeviceProperty.colorTemperature.rawValue, 0xD10A)
        XCTAssertEqual(CanonPTPDeviceProperty.captureDestination.rawValue, 0xD11C)
        XCTAssertEqual(CanonPTPDeviceProperty.evfOutputDevice.rawValue, 0xD1B0)
        XCTAssertEqual(CanonPTPDeviceProperty.evfMode.rawValue, 0xD1B1)
        XCTAssertEqual(CanonPTPDeviceProperty.allCases.count, 9)

        // Event Codes
        XCTAssertEqual(CanonPTPEventCode.objectAddedEx.rawValue, 0xC181)
        XCTAssertEqual(CanonPTPEventCode.requestObjectTransfer.rawValue, 0xC186)
        XCTAssertEqual(CanonPTPEventCode.propValueChanged.rawValue, 0xC189)
        XCTAssertEqual(CanonPTPEventCode.availListChanged.rawValue, 0xC18A)
        XCTAssertEqual(CanonPTPEventCode.objectAddedEx64.rawValue, 0xC1A7)
        XCTAssertEqual(CanonPTPEventCode.allCases.count, 5)

        // Standard PTP Response Codes
        XCTAssertEqual(PTPResponseCode.ok.rawValue, 0x2001)
        XCTAssertEqual(PTPResponseCode.generalError.rawValue, 0x2002)
        XCTAssertEqual(PTPResponseCode.deviceBusy.rawValue, 0x2019)
        XCTAssertEqual(PTPResponseCode.allCases.count, 3)
    }

    // MARK: - Little-Endian Binary Codec Tests

    func testLittleEndianReadWriteRoundTrip() throws {
        var writer = PTPBinaryWriter()
        writer.write(UInt16(0x1234))
        writer.write(UInt32(0x89AB_CDEF))
        writer.write(UInt64(0x0123_4567_89AB_CDEF))
        writer.writeNullTerminatedString("IMG_0001.CR3")
        writer.writeNullTerminatedString("Canon_R6_III_✓")

        let expectedBytes: [UInt8] = [
            0x34, 0x12,
            0xEF, 0xCD, 0xAB, 0x89,
            0xEF, 0xCD, 0xAB, 0x89, 0x67, 0x45, 0x23, 0x01
        ]
        XCTAssertEqual(Array(writer.data.prefix(expectedBytes.count)), expectedBytes)

        var reader = PTPBinaryReader(data: writer.data)
        XCTAssertEqual(try reader.readUInt16(), 0x1234)
        XCTAssertEqual(try reader.readUInt32(), 0x89AB_CDEF)
        XCTAssertEqual(try reader.readUInt64(), 0x0123_4567_89AB_CDEF)
        XCTAssertEqual(try reader.readNullTerminatedString(), "IMG_0001.CR3")
        XCTAssertEqual(try reader.readNullTerminatedString(), "Canon_R6_III_✓")
        XCTAssertTrue(reader.isAtEnd)
        XCTAssertEqual(reader.remainingCount, 0)
    }

    func testBinaryReaderHandlesNonZeroSliceStartIndex() throws {
        var prefixData = Data([0xAA, 0xBB, 0xCC])
        var writer = PTPBinaryWriter()
        writer.write(UInt16(0x9116))
        writer.write(UInt32(0xD103))
        writer.write(UInt64(0x0000_0001_0000_0042))
        writer.writeNullTerminatedString("TEST.JPG")
        prefixData.append(writer.data)

        // Slice starting at index 3 (non-zero startIndex)
        let slice = prefixData[3...]
        XCTAssertEqual(slice.startIndex, 3)

        var reader = PTPBinaryReader(data: slice)
        XCTAssertEqual(try reader.readUInt16(), 0x9116)
        XCTAssertEqual(try reader.readUInt32(), 0xD103)
        XCTAssertEqual(try reader.readUInt64(), 0x0000_0001_0000_0042)
        XCTAssertEqual(try reader.readNullTerminatedString(), "TEST.JPG")
        XCTAssertTrue(reader.isAtEnd)
    }

    func testBinaryReaderBoundsChecksNeverCrash() {
        var short1 = PTPBinaryReader(data: Data([0x01]))
        XCTAssertThrowsError(try short1.readUInt16()) { error in
            XCTAssertEqual(error as? PTPBinaryCodecError, .outOfBounds(offset: 0, needed: 2, totalLength: 1))
        }

        var short3 = PTPBinaryReader(data: Data([0x01, 0x02, 0x03]))
        XCTAssertThrowsError(try short3.readUInt32()) { error in
            XCTAssertEqual(error as? PTPBinaryCodecError, .outOfBounds(offset: 0, needed: 4, totalLength: 3))
        }

        var short7 = PTPBinaryReader(data: Data(repeating: 0x01, count: 7))
        XCTAssertThrowsError(try short7.readUInt64()) { error in
            XCTAssertEqual(error as? PTPBinaryCodecError, .outOfBounds(offset: 0, needed: 8, totalLength: 7))
        }

        var missingNull = PTPBinaryReader(data: Data("NO_NULL".utf8))
        XCTAssertThrowsError(try missingNull.readNullTerminatedString()) { error in
            XCTAssertEqual(error as? PTPBinaryCodecError, .missingNullTerminator)
        }

        var emptyReader = PTPBinaryReader(data: Data())
        XCTAssertThrowsError(try emptyReader.readNullTerminatedString()) { error in
            XCTAssertEqual(error as? PTPBinaryCodecError, .unexpectedEndOfData(needed: 1, remaining: 0))
        }

        var invalidUTF8 = PTPBinaryReader(data: Data([0xFF, 0xFE, 0x00]))
        XCTAssertThrowsError(try invalidUTF8.readNullTerminatedString()) { error in
            XCTAssertEqual(error as? PTPBinaryCodecError, .invalidUTF8String)
        }
    }

    // MARK: - Packet Builders

    func testBuildPTPCommandPacketWithoutParams() {
        let packet = buildPTPCommandPacket(
            opcode: CanonPTPOpcode.getEvent.rawValue,
            params: []
        )

        let expected: [UInt8] = [
            0x0C, 0x00, 0x00, 0x00, // length = 12
            0x01, 0x00,             // type = 1 (Command Block)
            0x16, 0x91,             // opcode = 0x9116 (GetEvent)
            0x00, 0x00, 0x00, 0x00  // transactionID = 0
        ]
        XCTAssertEqual(Array(packet), expected)
    }

    func testBuildPTPCommandPacketWithParamsAndTransactionID() {
        let packet = buildPTPCommandPacket(
            opcode: CanonPTPOpcode.remoteReleaseOn.rawValue,
            params: [0x0000_0002, 0x0000_0000],
            transactionID: 0x0000_002A
        )

        let expected: [UInt8] = [
            0x14, 0x00, 0x00, 0x00, // length = 20 (12 + 2 * 4)
            0x01, 0x00,             // type = 1
            0x28, 0x91,             // opcode = 0x9128 (RemoteReleaseOn)
            0x2A, 0x00, 0x00, 0x00, // transactionID = 42
            0x02, 0x00, 0x00, 0x00, // param1 = 2 (full press)
            0x00, 0x00, 0x00, 0x00  // param2 = 0
        ]
        XCTAssertEqual(Array(packet), expected)
    }

    func testBuildSetPropExPayload() {
        let payload = buildSetPropExPayload(
            propCode: CanonPTPDeviceProperty.captureDestination.rawValue,
            value: 0x0000_0004
        )

        XCTAssertEqual(payload.count, 12)
        let expected: [UInt8] = [
            0x0C, 0x00, 0x00, 0x00, // length = 12
            0x1C, 0xD1, 0x00, 0x00, // propCode = 0xD11C
            0x04, 0x00, 0x00, 0x00  // value = 4 (Host)
        ]
        XCTAssertEqual(Array(payload), expected)
    }

    // MARK: - CanonEventParser Valid Buffers

    func testParseAllValidCanonEventsChainedWithZeroTerminator() {
        var buffer = Data()
        buffer.append(makeRequestObjectTransferBlock(
            objectID: 0xA100_0001,
            formatCode: 0x0000_B108,
            size: 28_500_000,
            filename: "IMG_1001.CR3"
        ))
        buffer.append(makeObjectAddedExBlock(
            objectID: 0xA100_0002,
            formatCode: 0x0000_3801,
            size: 6_400_000,
            filename: "IMG_1002.JPG"
        ))
        buffer.append(makeObjectAddedEx64Block(
            objectID: 0xA100_0003,
            formatCode: 0x0000_B108,
            size: 5_000_000_000, // > 4 GiB to verify 64-bit decoding
            filename: "CLIP_0003.MP4"
        ))
        buffer.append(makePropValueChangedBlock(
            propCode: CanonPTPDeviceProperty.isoSpeed.rawValue,
            value: 0x0000_0048
        ))
        buffer.append(makeAvailListChangedBlock(
            propCode: CanonPTPDeviceProperty.aperture.rawValue,
            values: [0x18, 0x20, 0x28, 0x30]
        ))
        buffer.append(makeUnknownBlock(eventCode: 0xC1FF, payloadSize: 8))

        // Terminate with size == 0, followed by garbage bytes that must be ignored
        var trailer = PTPBinaryWriter()
        trailer.write(UInt32(0))
        trailer.write(UInt32(0xDEAD_BEEF))
        buffer.append(trailer.data)

        let events = CanonEventParser.parse(buffer)

        XCTAssertEqual(events, [
            .requestObjectTransfer(
                objectID: 0xA100_0001,
                formatCode: 0x0000_B108,
                size: 28_500_000,
                filename: "IMG_1001.CR3"
            ),
            .objectAdded(
                objectID: 0xA100_0002,
                formatCode: 0x0000_3801,
                size: 6_400_000,
                filename: "IMG_1002.JPG"
            ),
            .objectAdded(
                objectID: 0xA100_0003,
                formatCode: 0x0000_B108,
                size: 5_000_000_000,
                filename: "CLIP_0003.MP4"
            ),
            .propValueChanged(
                propCode: CanonPTPDeviceProperty.isoSpeed.rawValue,
                value: 0x0000_0048
            ),
            .availListChanged(
                propCode: CanonPTPDeviceProperty.aperture.rawValue,
                values: [0x18, 0x20, 0x28, 0x30]
            ),
            .unknown(code: 0xC1FF, rawLength: 16)
        ])
    }

    func testParseStopsAtCanonEndMarkerSize8Code0() {
        var buffer = Data()
        buffer.append(makePropValueChangedBlock(
            propCode: CanonPTPDeviceProperty.shutterSpeed.rawValue,
            value: 0x0000_0070
        ))

        // Standard Canon EOS end marker: size = 8, eventCode = 0
        var endMarker = PTPBinaryWriter()
        endMarker.write(UInt32(8))
        endMarker.write(UInt32(0))
        buffer.append(endMarker.data)

        // Trailing block after end marker must not be parsed
        buffer.append(makePropValueChangedBlock(
            propCode: CanonPTPDeviceProperty.isoSpeed.rawValue,
            value: 0x0000_0050
        ))

        let events = CanonEventParser.parse(buffer)
        XCTAssertEqual(events, [
            .propValueChanged(
                propCode: CanonPTPDeviceProperty.shutterSpeed.rawValue,
                value: 0x0000_0070
            )
        ])
    }

    func testParseAvailListChangedEmptyList() {
        let block = makeAvailListChangedBlock(
            propCode: CanonPTPDeviceProperty.whiteBalance.rawValue,
            values: []
        )
        let events = CanonEventParser.parse(block)
        XCTAssertEqual(events, [
            .availListChanged(
                propCode: CanonPTPDeviceProperty.whiteBalance.rawValue,
                values: []
            )
        ])
    }

    // MARK: - CanonEventParser Truncated & Malformed Buffers

    func testParseEmptyAndTruncatedHeadersDoNotCrash() {
        XCTAssertEqual(CanonEventParser.parse(Data()), [])
        XCTAssertEqual(CanonEventParser.parse(Data([0x10, 0x00])), [])
        XCTAssertEqual(CanonEventParser.parse(Data([0x10, 0x00, 0x00, 0x00, 0x89])), [])

        // Invalid block size < 8 (size == 4) must stop immediately without infinite loop
        var invalidSize = PTPBinaryWriter()
        invalidSize.write(UInt32(4))
        invalidSize.write(CanonPTPEventCode.propValueChanged.rawValue)
        XCTAssertEqual(CanonEventParser.parse(invalidSize.data), [])
    }

    func testParseTruncatedTrailingBlockPreservesPrecedingValidEvents() {
        let validEvent = makePropValueChangedBlock(
            propCode: CanonPTPDeviceProperty.aperture.rawValue,
            value: 0x0000_0028
        )
        let fullTransfer = makeRequestObjectTransferBlock(
            objectID: 0x0000_0099,
            formatCode: 0x0000_B108,
            size: 12_345_678,
            filename: "IMG_9999.CR3"
        )

        // Truncate the second block mid-payload
        var truncatedBuffer = Data()
        truncatedBuffer.append(validEvent)
        truncatedBuffer.append(fullTransfer.prefix(fullTransfer.count - 5))

        let events = CanonEventParser.parse(truncatedBuffer)
        XCTAssertEqual(events, [
            .propValueChanged(
                propCode: CanonPTPDeviceProperty.aperture.rawValue,
                value: 0x0000_0028
            )
        ])
    }

    func testParseTruncatedEveryPrefixLengthNeverCrashes() {
        var fullBuffer = Data()
        fullBuffer.append(makeRequestObjectTransferBlock(
            objectID: 1,
            formatCode: 0x3801,
            size: 1024,
            filename: "A.JPG"
        ))
        fullBuffer.append(makeObjectAddedExBlock(
            objectID: 2,
            formatCode: 0x3801,
            size: 2048,
            filename: "B.JPG"
        ))
        fullBuffer.append(makeObjectAddedEx64Block(
            objectID: 3,
            formatCode: 0xB108,
            size: 0x1_0000_0001,
            filename: "C.CR3"
        ))
        fullBuffer.append(makeAvailListChangedBlock(
            propCode: CanonPTPDeviceProperty.isoSpeed.rawValue,
            values: [0x48, 0x50]
        ))

        for length in 0...fullBuffer.count {
            let truncated = fullBuffer.prefix(length)
            _ = CanonEventParser.parse(truncated)
        }
    }

    func testParseKnownEventWithShortDeclaredBlockSizeFallsBackToUnknownAndContinues() {
        // PropValueChanged (0xC189) requires 16 bytes, declare only 12 bytes
        var shortProp = PTPBinaryWriter()
        shortProp.write(UInt32(12))
        shortProp.write(CanonPTPEventCode.propValueChanged.rawValue)
        shortProp.write(CanonPTPDeviceProperty.isoSpeed.rawValue)

        // Followed by a valid PropValueChanged
        let validProp = makePropValueChangedBlock(
            propCode: CanonPTPDeviceProperty.evfMode.rawValue,
            value: 1
        )

        var buffer = Data()
        buffer.append(shortProp.data)
        buffer.append(validProp)

        let events = CanonEventParser.parse(buffer)
        XCTAssertEqual(events, [
            .unknown(code: CanonPTPEventCode.propValueChanged.rawValue, rawLength: 12),
            .propValueChanged(propCode: CanonPTPDeviceProperty.evfMode.rawValue, value: 1)
        ])
    }

    func testParseAvailListChangedWithCorruptHugeCountDoesNotCrashOrAllocate() {
        var corruptAvail = PTPBinaryWriter()
        corruptAvail.write(UInt32(24)) // total block size = 24 (only 4 bytes of data after header)
        corruptAvail.write(CanonPTPEventCode.availListChanged.rawValue)
        corruptAvail.write(CanonPTPDeviceProperty.aperture.rawValue)
        corruptAvail.write(UInt32(3))            // dataType
        corruptAvail.write(UInt32(0xFFFF_FFFF))  // malicious/corrupt count
        corruptAvail.write(UInt32(0x0000_0020))  // only 1 actual value

        let events = CanonEventParser.parse(corruptAvail.data)
        XCTAssertEqual(events, [
            .unknown(code: CanonPTPEventCode.availListChanged.rawValue, rawLength: 24)
        ])
    }

    // MARK: - PTPTransport Protocol Conformance

    func testPTPTransportMockConformance() async throws {
        struct MockTransport: PTPTransport {
            func sendCommand(opcode: UInt16, params: [UInt32], outData: Data?) async throws -> PTPResponse {
                XCTAssertEqual(opcode, CanonPTPOpcode.setDevicePropValueEx.rawValue)
                XCTAssertEqual(params, [])
                XCTAssertEqual(outData?.count, 12)
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
            }
        }

        let transport: any PTPTransport = MockTransport()
        let payload = buildSetPropExPayload(
            propCode: CanonPTPDeviceProperty.isoSpeed.rawValue,
            value: 0x48
        )
        let response = try await transport.sendCommand(
            opcode: CanonPTPOpcode.setDevicePropValueEx.rawValue,
            params: [],
            outData: payload
        )

        XCTAssertTrue(response.isOK)
        XCTAssertEqual(response.standardResponseCode, .ok)
    }

    func testCanonValueTablesFormatting() {
        XCTAssertEqual(CanonValueTables.formatAperture(0x00), "Auto")
        XCTAssertEqual(CanonValueTables.formatAperture(0x10), "f/1.4")
        XCTAssertEqual(CanonValueTables.formatAperture(0x20), "f/2.8")
        XCTAssertEqual(CanonValueTables.formatAperture(0x38), "f/8.0")
        XCTAssertEqual(CanonValueTables.formatAperture(0x50), "f/22")
        XCTAssertEqual(CanonValueTables.formatAperture(0x99), "0x99")

        XCTAssertEqual(CanonValueTables.formatShutterSpeed(0x0C), "Bulb")
        XCTAssertEqual(CanonValueTables.formatShutterSpeed(0x10), "30\"")
        XCTAssertEqual(CanonValueTables.formatShutterSpeed(0x38), "1\"")
        XCTAssertEqual(CanonValueTables.formatShutterSpeed(0x70), "1/125")
        XCTAssertEqual(CanonValueTables.formatShutterSpeed(0x88), "1/1000")
        XCTAssertEqual(CanonValueTables.formatShutterSpeed(0xA0), "1/8000")

        XCTAssertEqual(CanonValueTables.formatISO(0x00), "Auto")
        XCTAssertEqual(CanonValueTables.formatISO(0x48), "100")
        XCTAssertEqual(CanonValueTables.formatISO(0x58), "400")
        XCTAssertEqual(CanonValueTables.formatISO(0x70), "3200")
        XCTAssertEqual(CanonValueTables.formatISO(0x80), "12800")

        XCTAssertEqual(CanonValueTables.formatExposureCompensation(0x00), "0")
        XCTAssertEqual(CanonValueTables.formatExposureCompensation(0x03), "+1/3")
        XCTAssertEqual(CanonValueTables.formatExposureCompensation(0x08), "+1")
        XCTAssertEqual(CanonValueTables.formatExposureCompensation(0xFD), "-1/3")
        XCTAssertEqual(CanonValueTables.formatExposureCompensation(0xFFFF_FFF8), "-1")

        XCTAssertEqual(CanonValueTables.formatWhiteBalance(0), "AWB")
        XCTAssertEqual(CanonValueTables.formatWhiteBalance(1), "Daylight")
        XCTAssertEqual(CanonValueTables.formatWhiteBalance(9), "Kelvin")
        XCTAssertEqual(CanonValueTables.formatWhiteBalance(23), "AWB White")

        XCTAssertEqual(
            CanonValueTables.formatPropertyValue(property: .aperture, rawValue: 0x20),
            "f/2.8"
        )
        XCTAssertEqual(
            CanonValueTables.formatPropertyValue(property: .colorTemperature, rawValue: 5600),
            "5600K"
        )
    }

    func testLiveViewParserExtractsJPEGAndAFRectFromSegments() throws {
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22, 0x33, 0xFF, 0xD9])

        var payload = Data()
        payload.append(makeLVSegment(type: 1, body: fakeJPEG))

        var zoomBody = PTPBinaryWriter()
        zoomBody.write(UInt32(5))
        payload.append(makeLVSegment(type: 4, body: zoomBody.data))

        var zoomPosBody = PTPBinaryWriter()
        zoomPosBody.write(UInt32(1200))
        zoomPosBody.write(UInt32(800))
        payload.append(makeLVSegment(type: 5, body: zoomPosBody.data))

        var coordBody = PTPBinaryWriter()
        coordBody.write(UInt32(6000))
        coordBody.write(UInt32(4000))
        payload.append(makeLVSegment(type: 7, body: coordBody.data))

        var afBody = PTPBinaryWriter()
        afBody.write(UInt32(1500))
        afBody.write(UInt32(1000))
        afBody.write(UInt32(600))
        afBody.write(UInt32(400))
        payload.append(makeLVSegment(type: 8, body: afBody.data))

        let frame = try LiveViewParser.parseFrame(payload)
        XCTAssertEqual(frame.jpegData, fakeJPEG)
        XCTAssertEqual(frame.zoomFactor, 5)
        XCTAssertEqual(frame.zoomPosition, LiveViewPoint(x: 1200, y: 800))
        XCTAssertEqual(frame.coordinateSize, LiveViewSize(width: 6000, height: 4000))
        XCTAssertEqual(
            frame.afRect,
            LiveViewAFRect(x: 1500, y: 1000, width: 600, height: 400, coordinateWidth: 6000, coordinateHeight: 4000)
        )
        XCTAssertEqual(
            frame.afRect?.normalizedRect,
            LiveViewNormalizedRect(x: 0.25, y: 0.25, width: 0.1, height: 0.1)
        )
    }

    func testLiveViewParserHandlesZeroAFRectRawJPEGFallbackAndMissingJPEG() throws {
        let fakeJPEG = Data([0xFF, 0xD8, 0xAA, 0xBB, 0xFF, 0xD9])
        let rawFrame = try LiveViewParser.parseFrame(fakeJPEG)
        XCTAssertEqual(rawFrame.jpegData, fakeJPEG)
        XCTAssertNil(rawFrame.afRect)

        var zeroAFPayload = Data()
        zeroAFPayload.append(makeLVSegment(type: 1, body: fakeJPEG))
        var zeroAFBody = PTPBinaryWriter()
        zeroAFBody.write(UInt32(0))
        zeroAFBody.write(UInt32(0))
        zeroAFBody.write(UInt32(0))
        zeroAFBody.write(UInt32(0))
        zeroAFPayload.append(makeLVSegment(type: 8, body: zeroAFBody.data))
        zeroAFPayload.append(Data([0x20, 0x00, 0x00, 0x00, 0x11, 0x00]))

        let parsed = try LiveViewParser.parseFrame(zeroAFPayload)
        XCTAssertEqual(parsed.jpegData, fakeJPEG)
        XCTAssertNil(parsed.afRect)

        XCTAssertThrowsError(try LiveViewParser.parseFrame(Data())) { error in
            XCTAssertEqual(error as? LiveViewParserError, .missingJPEGData)
        }
        XCTAssertThrowsError(try LiveViewParser.parseFrame(makeLVSegment(type: 4, body: Data([0x01, 0x00, 0x00, 0x00])))) { error in
            XCTAssertEqual(error as? LiveViewParserError, .missingJPEGData)
        }
    }

    private func makeLVSegment(type: UInt32, body: Data) -> Data {
        var writer = PTPBinaryWriter(capacity: 8 + body.count)
        writer.write(UInt32(8 + body.count))
        writer.write(type)
        writer.write(body)
        return writer.data
    }

    // MARK: - Mock Event Block Helpers

    private func makeRequestObjectTransferBlock(
        objectID: UInt32,
        formatCode: UInt32,
        size: UInt32,
        filename: String
    ) -> Data {
        // Offsets per ptp-pack.c (PTP_cee_OI_*):
        // 0x00 size, 0x04 code, 0x08 handle, 0x0C ofc, 0x10 unk, 0x14 objSize, 0x18 unk, 0x1C name
        var body = PTPBinaryWriter()
        body.write(objectID)    // 0x08
        body.write(formatCode)  // 0x0C
        body.write(UInt32(0))   // 0x10
        body.write(size)        // 0x14
        body.write(UInt32(0))   // 0x18
        body.writeNullTerminatedString(filename) // 0x1C

        return wrapEventBlock(code: CanonPTPEventCode.requestObjectTransfer.rawValue, payload: body.data)
    }

    private func makeObjectAddedExBlock(
        objectID: UInt32,
        formatCode: UInt32,
        size: UInt32,
        filename: String
    ) -> Data {
        // Offsets per ptp-pack.c (PTP_cee_OA_*):
        // 0x00 size, 0x04 code, 0x08 handle, 0x0C storageID, 0x10 ofc,
        // 0x14 unk, 0x18 unk, 0x1C objSize (32-bit), 0x20 parent, 0x24 unk, 0x28 name
        var body = PTPBinaryWriter()
        body.write(objectID)             // 0x08
        body.write(UInt32(0x0002_0001))  // 0x0C storageID
        body.write(formatCode)           // 0x10 ofc
        body.write(UInt32(0))            // 0x14
        body.write(UInt32(0))            // 0x18
        body.write(size)                 // 0x1C objSize
        body.write(UInt32(0x9000_0000))  // 0x20 parent
        body.write(UInt32(0))            // 0x24
        body.writeNullTerminatedString(filename) // 0x28

        return wrapEventBlock(code: CanonPTPEventCode.objectAddedEx.rawValue, payload: body.data)
    }

    private func makeObjectAddedEx64Block(
        objectID: UInt32,
        formatCode: UInt32,
        size: UInt64,
        filename: String
    ) -> Data {
        // Offsets per ptp-pack.c (PTP_cee_OA64_*):
        // 0x00 size, 0x04 code, 0x08 handle, 0x0C storageID, 0x10 ofc,
        // 0x14 unk, 0x18 unk, 0x1C objSize (64-bit), 0x24 parent, 0x28 2ndOID, 0x2C name
        var body = PTPBinaryWriter()
        body.write(objectID)             // 0x08
        body.write(UInt32(0x0002_0001))  // 0x0C storageID
        body.write(formatCode)           // 0x10 ofc
        body.write(UInt32(0))            // 0x14
        body.write(UInt32(0))            // 0x18
        body.write(size)                 // 0x1C objSize (8 bytes -> 0x24)
        body.write(UInt32(0x9000_0000))  // 0x24 parent
        body.write(UInt32(0x9000_0001))  // 0x28 2ndOID
        body.writeNullTerminatedString(filename) // 0x2C

        return wrapEventBlock(code: CanonPTPEventCode.objectAddedEx64.rawValue, payload: body.data)
    }

    private func makePropValueChangedBlock(propCode: UInt32, value: UInt32) -> Data {
        // Offsets per ptp-pack.c: 0x08 dpc, 0x0C value
        var body = PTPBinaryWriter()
        body.write(propCode)
        body.write(value)
        return wrapEventBlock(code: CanonPTPEventCode.propValueChanged.rawValue, payload: body.data)
    }

    private func makeAvailListChangedBlock(propCode: UInt32, values: [UInt32]) -> Data {
        // Offsets per ptp-pack.c: 0x08 dpc, 0x0C type(3), 0x10 count, 0x14 values...
        var body = PTPBinaryWriter()
        body.write(propCode)
        body.write(UInt32(3))
        body.write(UInt32(values.count))
        for value in values {
            body.write(value)
        }
        return wrapEventBlock(code: CanonPTPEventCode.availListChanged.rawValue, payload: body.data)
    }

    private func makeUnknownBlock(eventCode: UInt32, payloadSize: Int) -> Data {
        wrapEventBlock(code: eventCode, payload: Data(repeating: 0xAA, count: payloadSize))
    }

    private func wrapEventBlock(code: UInt32, payload: Data) -> Data {
        let totalSize = UInt32(8 + payload.count)
        var writer = PTPBinaryWriter(capacity: Int(totalSize))
        writer.write(totalSize)
        writer.write(code)
        writer.write(payload)
        return writer.data
    }
}
