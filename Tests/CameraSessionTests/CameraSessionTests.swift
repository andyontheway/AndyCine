import CoreImage
import Foundation
import MediaPipeline
import os
import XCTest
@testable import CameraSession
@testable import PTPCore

final class CameraSessionTests: XCTestCase {

    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonTetherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    func testParsePTPResponseValidWithParamsAndData() throws {
        var writer = PTPBinaryWriter()
        writer.write(UInt32(20))
        writer.write(UInt16(3))
        writer.write(PTPResponseCode.ok.rawValue)
        writer.write(UInt32(7))
        writer.write(UInt32(0x1122_3344))
        writer.write(UInt32(0x5566_7788))

        let payload = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let parsed = try USBPTPTransport.parsePTPResponse(responseBlock: writer.data, inData: payload)

        XCTAssertEqual(parsed.responseCode, PTPResponseCode.ok.rawValue)
        XCTAssertEqual(parsed.params, [0x1122_3344, 0x5566_7788])
        XCTAssertEqual(parsed.data, payload)
    }

    func testParsePTPResponseRejectsTooShortBuffer() {
        XCTAssertThrowsError(try USBPTPTransport.parsePTPResponse(responseBlock: Data([0x08, 0x00]), inData: nil))
        XCTAssertThrowsError(try USBPTPTransport.parsePTPResponse(responseBlock: nil, inData: nil))
    }

    func testConnectAndHandshakeSequence() async throws {
        let mock = MockPTPTransport()
        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)

        try await session.connectAndHandshake(destination: .both)

        let recorded = mock.recordedCommands
        XCTAssertEqual(recorded.count, 3)

        XCTAssertEqual(recorded[0].opcode, CanonPTPOpcode.setRemoteMode.rawValue)
        XCTAssertEqual(recorded[0].params, [1])
        XCTAssertNil(recorded[0].outData)

        XCTAssertEqual(recorded[1].opcode, CanonPTPOpcode.setEventMode.rawValue)
        XCTAssertEqual(recorded[1].params, [1])
        XCTAssertNil(recorded[1].outData)

        XCTAssertEqual(recorded[2].opcode, CanonPTPOpcode.setDevicePropValueEx.rawValue)
        XCTAssertEqual(recorded[2].params, [])
        XCTAssertEqual(
            recorded[2].outData,
            buildSetPropExPayload(propCode: CanonPTPDeviceProperty.captureDestination.rawValue, value: 0x06)
        )
    }

    func testCaptureDestinationSwitchesAllThreeModesAndSyncsFromEvent() async throws {
        let mock = MockPTPTransport()
        let propEvent = makePropValueChangedEvent(
            propCode: CanonPTPDeviceProperty.captureDestination.rawValue,
            value: CanonCaptureDestination.host.rawValue
        )
        mock.handler = { opcode, _, _ in
            if opcode == CanonPTPOpcode.getEvent.rawValue {
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: propEvent)
            }
            return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
        }

        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)

        try await session.setCaptureDestination(.card)
        let afterCard = await session.currentCaptureDestination
        XCTAssertEqual(afterCard, .card)
        XCTAssertFalse(afterCard.isCardlessMode)

        try await session.setCaptureDestination(.host)
        let afterHost = await session.currentCaptureDestination
        XCTAssertEqual(afterHost, .host)
        XCTAssertTrue(afterHost.isCardlessMode)

        try await session.setCaptureDestination(.both)
        let afterBoth = await session.currentCaptureDestination
        XCTAssertEqual(afterBoth, .both)

        try await session.pollEventsOnce()
        let synced = await session.currentCaptureDestination
        XCTAssertEqual(synced, .host)

        let propCommands = mock.recordedCommands.filter { $0.opcode == CanonPTPOpcode.setDevicePropValueEx.rawValue }
        XCTAssertEqual(propCommands.map(\.outData), [
            buildSetPropExPayload(propCode: 0xD11C, value: 0x02),
            buildSetPropExPayload(propCode: 0xD11C, value: 0x04),
            buildSetPropExPayload(propCode: 0xD11C, value: 0x06)
        ])
    }

    func testDeviceBusyRetriesUpToThreeTimesAndSucceeds() async throws {
        let mock = MockPTPTransport()
        mock.enqueueResponses([
            PTPResponse(responseCode: PTPResponseCode.deviceBusy.rawValue),
            PTPResponse(responseCode: PTPResponseCode.deviceBusy.rawValue),
            PTPResponse(responseCode: PTPResponseCode.deviceBusy.rawValue),
            PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: Data([0xAA]))
        ])

        let session = CanonPTPSession(
            transport: mock,
            maxBusyRetries: 3,
            busyRetryDelayNanoseconds: 1_000_000,
            rawStorageDirectory: tempDirectory
        )

        let response = try await session.sendPTPCommand(opcode: CanonPTPOpcode.getEvent.rawValue)
        XCTAssertTrue(response.isOK)
        XCTAssertEqual(response.data, Data([0xAA]))
        XCTAssertEqual(mock.recordedCommands.count, 4)
    }

    func testDeviceBusyThrowsAfterExhaustingThreeRetries() async {
        let mock = MockPTPTransport()
        mock.enqueueResponses([
            PTPResponse(responseCode: PTPResponseCode.deviceBusy.rawValue),
            PTPResponse(responseCode: PTPResponseCode.deviceBusy.rawValue),
            PTPResponse(responseCode: PTPResponseCode.deviceBusy.rawValue),
            PTPResponse(responseCode: PTPResponseCode.deviceBusy.rawValue)
        ])

        let session = CanonPTPSession(
            transport: mock,
            maxBusyRetries: 3,
            busyRetryDelayNanoseconds: 1_000_000,
            rawStorageDirectory: tempDirectory
        )

        do {
            _ = try await session.sendPTPCommand(opcode: CanonPTPOpcode.setRemoteMode.rawValue, params: [1])
            XCTFail("Expected deviceBusyExhausted error")
        } catch let error as CanonPTPSessionError {
            XCTAssertEqual(error, .deviceBusyExhausted(opcode: CanonPTPOpcode.setRemoteMode.rawValue))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(mock.recordedCommands.count, 4)
    }

    func testStrictHalfDuplexSerializationAcrossConcurrentCalls() async throws {
        let mock = MockPTPTransport(artificialDelayNanoseconds: 10_000_000)
        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<5 {
                group.addTask {
                    _ = try await session.sendPTPCommand(
                        opcode: CanonPTPOpcode.keepDeviceOn.rawValue,
                        params: [UInt32(i)]
                    )
                }
            }
            try await group.waitForAll()
        }

        XCTAssertEqual(mock.maxConcurrentInFlight, 1)
        XCTAssertEqual(mock.recordedCommands.count, 5)
    }

    func testRequestObjectTransferDownloads1MBChunksAndCallsTransferComplete() async throws {
        let objectID: UInt32 = 0x0000_4242
        let totalSize = 1_048_576 + 512_000
        var mutableJPEG = Data(repeating: 0x5A, count: totalSize)
        mutableJPEG[0] = 0xFF
        mutableJPEG[1] = 0xD8
        mutableJPEG[totalSize - 2] = 0xFF
        mutableJPEG[totalSize - 1] = 0xD9
        let fakeJPEG = mutableJPEG

        let eventBuffer = wrapEventBlocks([
            makeRequestObjectTransferBlock(
                objectID: objectID,
                formatCode: 0x3801,
                size: UInt32(totalSize),
                filename: "IMG_0001.JPG"
            )
        ])

        let mock = MockPTPTransport()
        mock.handler = { opcode, params, _ in
            switch opcode {
            case CanonPTPOpcode.getEvent.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: eventBuffer)

            case CanonPTPOpcode.getPartialObject.rawValue:
                let offset = Int(params[1])
                let length = Int(params[2])
                XCTAssertEqual(params[0], objectID)
                let slice = fakeJPEG[offset..<(offset + length)]
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: Data(slice))

            case CanonPTPOpcode.transferComplete.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)

            default:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
            }
        }

        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)

        let imageTask = Task<CapturedJPEG?, Never> {
            for await image in session.capturedImages {
                return image
            }
            return nil
        }

        try await session.pollEventsOnce()
        let received = await imageTask.value

        XCTAssertEqual(received?.objectID, objectID)
        XCTAssertEqual(received?.filename, "IMG_0001.JPG")
        XCTAssertEqual(received?.data, fakeJPEG)

        let commands = mock.recordedCommands
        XCTAssertEqual(commands.map(\.opcode), [
            CanonPTPOpcode.getEvent.rawValue,
            CanonPTPOpcode.getPartialObject.rawValue,
            CanonPTPOpcode.getPartialObject.rawValue,
            CanonPTPOpcode.transferComplete.rawValue
        ])
        XCTAssertEqual(commands[1].params, [objectID, 0, 1_048_576])
        XCTAssertEqual(commands[2].params, [objectID, 1_048_576, 512_000])
        XCTAssertEqual(commands[3].params, [objectID])
    }

    func testPriorityQueueDownloadsAllJPEGsBeforeCR3sAndSavesCR3In1MBChunks() async throws {
        let cr3ID1: UInt32 = 0x1001
        let jpgID1: UInt32 = 0x1002
        let cr3ID2: UInt32 = 0x1003
        let jpgID2: UInt32 = 0x1004

        let cr3Data1 = Data(repeating: 0xC3, count: 1_048_576 + 262_144)
        let jpgData1 = Data([0xFF, 0xD8, 0x11, 0x22, 0xFF, 0xD9])
        let cr3Data2 = Data(repeating: 0xD4, count: 65_536)
        let jpgData2 = Data([0xFF, 0xD8, 0x33, 0x44, 0xFF, 0xD9])

        let payloads: [UInt32: Data] = [
            cr3ID1: cr3Data1,
            jpgID1: jpgData1,
            cr3ID2: cr3Data2,
            jpgID2: jpgData2
        ]

        let eventBuffer = wrapEventBlocks([
            makeRequestObjectTransferBlock(objectID: cr3ID1, formatCode: 0xB108, size: UInt32(cr3Data1.count), filename: "IMG_0001.CR3"),
            makeRequestObjectTransferBlock(objectID: jpgID1, formatCode: 0x3801, size: UInt32(jpgData1.count), filename: "IMG_0001.JPG"),
            makeRequestObjectTransferBlock(objectID: cr3ID2, formatCode: 0xB108, size: UInt32(cr3Data2.count), filename: "IMG_0002.CR3"),
            makeRequestObjectTransferBlock(objectID: jpgID2, formatCode: 0x3801, size: UInt32(jpgData2.count), filename: "IMG_0002.JPG")
        ])

        let mock = MockPTPTransport()
        mock.handler = { opcode, params, _ in
            switch opcode {
            case CanonPTPOpcode.getEvent.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: eventBuffer)

            case CanonPTPOpcode.getPartialObject.rawValue:
                let id = params[0]
                let offset = Int(params[1])
                let length = Int(params[2])
                let source = payloads[id] ?? Data()
                let end = min(source.count, offset + length)
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: Data(source[offset..<end]))

            default:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
            }
        }

        let session = CanonPTPSession(
            transport: mock,
            keepRawOnCardOnly: false,
            rawStorageDirectory: tempDirectory
        )

        let jpegsTask = Task<[CapturedJPEG], Never> {
            var collected: [CapturedJPEG] = []
            for await image in session.capturedImages {
                collected.append(image)
                if collected.count == 2 { break }
            }
            return collected
        }

        let rawsTask = Task<[DownloadedRAWFile], Never> {
            var collected: [DownloadedRAWFile] = []
            for await raw in session.downloadedRAWFiles {
                collected.append(raw)
                if collected.count == 2 { break }
            }
            return collected
        }

        try await session.pollEventsOnce()
        let jpegs = await jpegsTask.value
        let raws = await rawsTask.value

        XCTAssertEqual(jpegs.map(\.objectID), [jpgID1, jpgID2])
        XCTAssertEqual(raws.map(\.objectID), [cr3ID1, cr3ID2])

        let savedCR3Data1 = try Data(contentsOf: raws[0].fileURL)
        let savedCR3Data2 = try Data(contentsOf: raws[1].fileURL)
        XCTAssertEqual(savedCR3Data1, cr3Data1)
        XCTAssertEqual(savedCR3Data2, cr3Data2)

        let partialOrder = mock.recordedCommands
            .filter { $0.opcode == CanonPTPOpcode.getPartialObject.rawValue }
            .map { $0.params[0] }
        XCTAssertEqual(partialOrder, [jpgID1, jpgID2, cr3ID1, cr3ID1, cr3ID2])

        let transferCompleteOrder = mock.recordedCommands
            .filter { $0.opcode == CanonPTPOpcode.transferComplete.rawValue }
            .map { $0.params[0] }
        XCTAssertEqual(transferCompleteOrder, [jpgID1, jpgID2, cr3ID1, cr3ID2])

        let finalProgress = await session.downloadQueue.currentProgress
        XCTAssertEqual(finalProgress.completedRAWCount, 2)
        XCTAssertEqual(finalProgress.totalRAWCount, 2)
        XCTAssertFalse(finalProgress.isDownloadingRAW)
    }

    func testObjectAddedPrioritizesJPEGOverCR3WithoutCallingTransferComplete() async throws {
        let cr3ID: UInt32 = 0x2001
        let jpgID: UInt32 = 0x2002
        let cr3Data = Data(repeating: 0xAA, count: 4096)
        let jpgData = Data([0xFF, 0xD8, 0xFF, 0xD9])

        let eventBuffer = wrapEventBlocks([
            makeObjectAddedEx64Block(objectID: cr3ID, formatCode: 0xB108, size: UInt64(cr3Data.count), filename: "CARD_0001.CR3"),
            makeObjectAddedExBlock(objectID: jpgID, formatCode: 0x3801, size: UInt32(jpgData.count), filename: "CARD_0001.JPG")
        ])

        let mock = MockPTPTransport()
        mock.handler = { opcode, params, _ in
            switch opcode {
            case CanonPTPOpcode.getEvent.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: eventBuffer)
            case CanonPTPOpcode.getPartialObject.rawValue:
                let source = params[0] == jpgID ? jpgData : cr3Data
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: source)
            default:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
            }
        }

        let session = CanonPTPSession(
            transport: mock,
            keepRawOnCardOnly: false,
            rawStorageDirectory: tempDirectory
        )
        try await session.pollEventsOnce()

        let partialOrder = mock.recordedCommands
            .filter { $0.opcode == CanonPTPOpcode.getPartialObject.rawValue }
            .map { $0.params[0] }
        XCTAssertEqual(partialOrder, [jpgID, cr3ID])

        let transferCompletes = mock.recordedCommands.filter { $0.opcode == CanonPTPOpcode.transferComplete.rawValue }
        XCTAssertTrue(transferCompletes.isEmpty)
    }

    func testRequestObjectTransferFailureCallsCancelTransfer() async throws {
        let objectID: UInt32 = 0x0000_9999
        let eventBuffer = wrapEventBlocks([
            makeRequestObjectTransferBlock(
                objectID: objectID,
                formatCode: 0x3801,
                size: 2048,
                filename: "IMG_FAIL.JPG"
            )
        ])

        let mock = MockPTPTransport()
        mock.handler = { opcode, _, _ in
            switch opcode {
            case CanonPTPOpcode.getEvent.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: eventBuffer)
            case CanonPTPOpcode.getPartialObject.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.generalError.rawValue)
            default:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
            }
        }

        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)
        try await session.pollEventsOnce()

        let commands = mock.recordedCommands
        XCTAssertEqual(commands.map(\.opcode), [
            CanonPTPOpcode.getEvent.rawValue,
            CanonPTPOpcode.getPartialObject.rawValue,
            CanonPTPOpcode.cancelTransfer.rawValue
        ])
        XCTAssertEqual(commands[2].params, [objectID])
    }

    func testCR3DownloadFailureCallsCancelTransferAndCleansTempFile() async throws {
        let objectID: UInt32 = 0x0000_7777
        let eventBuffer = wrapEventBlocks([
            makeRequestObjectTransferBlock(
                objectID: objectID,
                formatCode: 0xB108,
                size: 2_097_152,
                filename: "IMG_FAIL.CR3"
            )
        ])

        let mock = MockPTPTransport()
        mock.handler = { opcode, params, _ in
            switch opcode {
            case CanonPTPOpcode.getEvent.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: eventBuffer)
            case CanonPTPOpcode.getPartialObject.rawValue:
                if params[1] == 0 {
                    return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: Data(repeating: 0x11, count: 1_048_576))
                }
                return PTPResponse(responseCode: PTPResponseCode.generalError.rawValue)
            default:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
            }
        }

        let session = CanonPTPSession(
            transport: mock,
            keepRawOnCardOnly: false,
            rawStorageDirectory: tempDirectory
        )
        try await session.pollEventsOnce()

        let commands = mock.recordedCommands
        XCTAssertEqual(commands.map(\.opcode), [
            CanonPTPOpcode.getEvent.rawValue,
            CanonPTPOpcode.getPartialObject.rawValue,
            CanonPTPOpcode.getPartialObject.rawValue,
            CanonPTPOpcode.cancelTransfer.rawValue
        ])
        XCTAssertEqual(commands[3].params, [objectID])

        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: tempDirectory.path)
        XCTAssertTrue(remainingFiles.isEmpty)
    }

    func testUnsupportedFormatOnRequestObjectTransferCallsCancelTransferOnly() async throws {
        let objectID: UInt32 = 0x0000_8888
        let eventBuffer = wrapEventBlocks([
            makeRequestObjectTransferBlock(
                objectID: objectID,
                formatCode: 0xB982,
                size: 50_000_000,
                filename: "MVI_0001.MP4"
            )
        ])

        let mock = MockPTPTransport()
        mock.handler = { opcode, _, _ in
            if opcode == CanonPTPOpcode.getEvent.rawValue {
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: eventBuffer)
            }
            return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
        }

        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)
        try await session.pollEventsOnce()

        let commands = mock.recordedCommands
        XCTAssertEqual(commands.map(\.opcode), [
            CanonPTPOpcode.getEvent.rawValue,
            CanonPTPOpcode.cancelTransfer.rawValue
        ])
        XCTAssertEqual(commands[1].params, [objectID])
    }

    func testEventLoopPollsGetEventAndKeepDeviceOn() async throws {
        let mock = MockPTPTransport()
        let session = CanonPTPSession(
            transport: mock,
            eventPollIntervalNanoseconds: 10_000_000,
            keepAliveIntervalSeconds: 0.025,
            rawStorageDirectory: tempDirectory
        )

        await session.startEventLoop()
        try await Task.sleep(nanoseconds: 70_000_000)
        await session.stopEventLoop()

        let opcodes = mock.recordedCommands.map(\.opcode)
        XCTAssertTrue(opcodes.contains(CanonPTPOpcode.getEvent.rawValue))
        XCTAssertTrue(opcodes.contains(CanonPTPOpcode.keepDeviceOn.rawValue))
    }

    func testCardBrowserUnpackObjectInfoAndArrays() throws {
        let storageData = makeUInt32Array([0x0001_0001, 0x0002_0001])
        XCTAssertEqual(try CardBrowserService.unpackUInt32Array(storageData), [0x0001_0001, 0x0002_0001])
        XCTAssertEqual(try CardBrowserService.unpackUInt32Array(Data()), [])
        XCTAssertThrowsError(try CardBrowserService.unpackUInt32Array(Data([0x05, 0x00, 0x00, 0x00, 0x01, 0x00])))

        let oiData = makeObjectInfoData(
            storageID: 0x0001_0001,
            objectFormat: PTPObjectFormat.canonCR3.rawValue,
            objectSize: 34_567_890,
            imageWidth: 6000,
            imageHeight: 4000,
            filename: "IMG_4321.CR3",
            captureDate: "20261217T134500"
        )
        let info = try CardBrowserService.unpackObjectInfo(oiData)
        XCTAssertEqual(info.storageID, 0x0001_0001)
        XCTAssertEqual(info.objectFormat, PTPObjectFormat.canonCR3.rawValue)
        XCTAssertEqual(info.objectSize, 34_567_890)
        XCTAssertEqual(info.imageWidth, 6000)
        XCTAssertEqual(info.imageHeight, 4000)
        XCTAssertEqual(info.filename, "IMG_4321.CR3")
        XCTAssertEqual(info.captureDate, "20261217T134500")
        XCTAssertFalse(info.isFolder)

        XCTAssertThrowsError(try CardBrowserService.unpackObjectInfo(Data(repeating: 0, count: 20)))
    }

    func testCardBrowserListsPhotosFiltersFoldersCachesThumbsAndDownloadsOriginal() async throws {
        let storageID: UInt32 = 0x0001_0001
        let folderHandle: UInt32 = 0x0000_0001
        let jpgHandle: UInt32 = 0x0000_0002
        let cr3Handle: UInt32 = 0x0000_0003
        let thumbBytes = Data([0xFF, 0xD8, 0xAA, 0xBB, 0xFF, 0xD9])
        let fullJPEG = Data(repeating: 0x77, count: 1_048_576 + 1024)

        let infoMap: [UInt32: Data] = [
            folderHandle: makeObjectInfoData(
                storageID: storageID,
                objectFormat: PTPObjectFormat.association.rawValue,
                objectSize: 0,
                imageWidth: 0,
                imageHeight: 0,
                filename: "100CANON",
                captureDate: ""
            ),
            jpgHandle: makeObjectInfoData(
                storageID: storageID,
                objectFormat: PTPObjectFormat.exifJPEG.rawValue,
                objectSize: UInt32(fullJPEG.count),
                imageWidth: 6000,
                imageHeight: 4000,
                filename: "IMG_0010.JPG",
                captureDate: "20261217T100000"
            ),
            cr3Handle: makeObjectInfoData(
                storageID: storageID,
                objectFormat: PTPObjectFormat.canonCR3.rawValue,
                objectSize: 30_000_000,
                imageWidth: 6000,
                imageHeight: 4000,
                filename: "IMG_0011.CR3",
                captureDate: "20261217T110000"
            )
        ]

        let mock = MockPTPTransport()
        mock.handler = { [self] opcode, params, _ in
            switch opcode {
            case StandardPTPOpcode.getStorageIDs.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: makeUInt32Array([storageID]))

            case StandardPTPOpcode.getObjectHandles.rawValue:
                XCTAssertEqual(params, [storageID, PTPGetObjectHandlesParam.allFormats, PTPGetObjectHandlesParam.allAssociations])
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: makeUInt32Array([folderHandle, jpgHandle, cr3Handle]))

            case StandardPTPOpcode.getObjectInfo.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: infoMap[params[0]] ?? Data())

            case StandardPTPOpcode.getThumb.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: thumbBytes)

            case CanonPTPOpcode.getPartialObject.rawValue:
                let offset = Int(params[1])
                let length = Int(params[2])
                let end = min(fullJPEG.count, offset + length)
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: Data(fullJPEG[offset..<end]))

            default:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
            }
        }

        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)
        let browser = CardBrowserService(session: session)

        let items = try await browser.fetchMediaItems()
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].objectHandle, cr3Handle)
        XCTAssertEqual(items[0].filename, "IMG_0011.CR3")
        XCTAssertTrue(items[0].isRAW)
        XCTAssertEqual(items[1].objectHandle, jpgHandle)
        XCTAssertEqual(items[1].filename, "IMG_0010.JPG")
        XCTAssertTrue(items[1].isJPEG)

        let firstThumb = try await browser.fetchThumbnail(for: jpgHandle)
        let cachedThumb = try await browser.fetchThumbnail(for: jpgHandle)
        XCTAssertEqual(firstThumb, thumbBytes)
        XCTAssertEqual(cachedThumb, thumbBytes)
        let getThumbCalls = mock.recordedCommands.filter { $0.opcode == StandardPTPOpcode.getThumb.rawValue }
        XCTAssertEqual(getThumbCalls.count, 1)

        let downloaded = try await browser.downloadOriginalData(for: items[1])
        XCTAssertEqual(downloaded, fullJPEG)

        let savedURL = try await browser.downloadOriginalToFile(for: items[1], directory: tempDirectory)
        XCTAssertEqual(try Data(contentsOf: savedURL), fullJPEG)
    }

    func testLiveViewStartFetchStopAndObjectNotReadyHandling() async throws {
        let fakeJPEG = Data([0xFF, 0xD8, 0x42, 0x43, 0xFF, 0xD9])
        var lvPayload = PTPBinaryWriter()
        lvPayload.write(UInt32(8 + fakeJPEG.count))
        lvPayload.write(UInt32(1))
        lvPayload.write(fakeJPEG)
        let lvData = lvPayload.data

        let fetchCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let mock = MockPTPTransport()
        mock.handler = { opcode, _, _ in
            if opcode == CanonPTPOpcode.getViewFinderData.rawValue {
                let call = fetchCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    return PTPResponse(responseCode: CanonPTPSession.objectNotReadyResponseCode)
                }
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: lvData)
            }
            return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
        }

        let session = CanonPTPSession(
            transport: mock,
            liveViewIntervalNanoseconds: 5_000_000,
            rawStorageDirectory: tempDirectory
        )

        let firstFrameTask = Task<Data?, Never> {
            for await data in session.liveViewImageData {
                return data
            }
            return nil
        }

        try await session.startLiveView(outputDevice: .pc)
        let receivedJPEG = await firstFrameTask.value
        try await session.stopLiveView()

        XCTAssertEqual(receivedJPEG, fakeJPEG)

        let propPayloads = mock.recordedCommands
            .filter { $0.opcode == CanonPTPOpcode.setDevicePropValueEx.rawValue }
            .compactMap(\.outData)
        XCTAssertEqual(propPayloads, [
            buildSetPropExPayload(propCode: CanonPTPDeviceProperty.evfMode.rawValue, value: 1),
            buildSetPropExPayload(propCode: CanonPTPDeviceProperty.evfOutputDevice.rawValue, value: 2),
            buildSetPropExPayload(propCode: CanonPTPDeviceProperty.evfOutputDevice.rawValue, value: 0),
            buildSetPropExPayload(propCode: CanonPTPDeviceProperty.evfMode.rawValue, value: 0)
        ])
    }

    func testPropertySyncTouchAFDoAfAndRemoteShutterSequence() async throws {
        var availBlock = PTPBinaryWriter()
        availBlock.write(UInt32(32))
        availBlock.write(CanonPTPEventCode.availListChanged.rawValue)
        availBlock.write(CanonPTPDeviceProperty.aperture.rawValue)
        availBlock.write(UInt32(3))
        availBlock.write(UInt32(3))
        availBlock.write(UInt32(0x18))
        availBlock.write(UInt32(0x20))
        availBlock.write(UInt32(0x28))

        let eventBuffer = wrapEventBlocks([
            availBlock.data,
            makePropValueChangedBlock(propCode: CanonPTPDeviceProperty.aperture.rawValue, value: 0x20),
            makePropValueChangedBlock(propCode: CanonPTPDeviceProperty.isoSpeed.rawValue, value: 0x58)
        ])

        let mock = MockPTPTransport()
        mock.handler = { opcode, _, _ in
            if opcode == CanonPTPOpcode.getEvent.rawValue {
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: eventBuffer)
            }
            return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
        }

        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)
        try await session.pollEventsOnce()

        let state = await session.propertyState
        XCTAssertEqual(state.currentValue(for: .aperture), 0x20)
        XCTAssertEqual(state.currentValue(for: .isoSpeed), 0x58)
        XCTAssertEqual(state.availableOptions(for: .aperture), [0x18, 0x20, 0x28])

        try await session.setDeviceProperty(.shutterSpeed, value: 0x70)
        try await session.setTouchAFPosition(x: 3000, y: 2000)
        try await session.triggerAutoFocus()
        try await session.triggerRemoteShutter(pressDelayNanoseconds: 0)

        let commands = mock.recordedCommands
        let nonEventCommands = commands.filter { $0.opcode != CanonPTPOpcode.getEvent.rawValue }
        XCTAssertEqual(nonEventCommands.map(\.opcode), [
            CanonPTPOpcode.setDevicePropValueEx.rawValue,
            CanonPTPOpcode.setTouchAfPosition.rawValue,
            CanonPTPOpcode.doAf.rawValue,
            CanonPTPOpcode.remoteReleaseOn.rawValue,
            CanonPTPOpcode.remoteReleaseOn.rawValue,
            CanonPTPOpcode.remoteReleaseOff.rawValue,
            CanonPTPOpcode.remoteReleaseOff.rawValue
        ])
        XCTAssertEqual(
            nonEventCommands[0].outData,
            buildSetPropExPayload(propCode: CanonPTPDeviceProperty.shutterSpeed.rawValue, value: 0x70)
        )
        XCTAssertEqual(nonEventCommands[1].params, [3, 3000, 2000])
        XCTAssertEqual(nonEventCommands[2].params, [])
        XCTAssertEqual(nonEventCommands[3].params, [1, 0])
        XCTAssertEqual(nonEventCommands[4].params, [2, 0])
        XCTAssertEqual(nonEventCommands[5].params, [2])
        XCTAssertEqual(nonEventCommands[6].params, [1])
    }

    func testNormalPriorityCommandPreemptsQueuedLowPriorityLiveView() async throws {
        let mock = MockPTPTransport(artificialDelayNanoseconds: 25_000_000)
        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)

        let first = Task {
            _ = try await session.sendPTPCommand(
                opcode: CanonPTPOpcode.keepDeviceOn.rawValue,
                priority: .normal
            )
        }
        try await Task.sleep(nanoseconds: 5_000_000)

        let lowQueued = Task {
            _ = try await session.sendPTPCommand(
                opcode: CanonPTPOpcode.getViewFinderData.rawValue,
                params: [CanonPTPSession.liveViewMaxBufferSize],
                priority: .low
            )
        }
        try await Task.sleep(nanoseconds: 2_000_000)

        let highQueued = Task {
            _ = try await session.sendPTPCommand(
                opcode: CanonPTPOpcode.doAf.rawValue,
                priority: .normal
            )
        }

        try await first.value
        try await lowQueued.value
        try await highQueued.value

        XCTAssertEqual(mock.maxConcurrentInFlight, 1)
        XCTAssertEqual(mock.recordedCommands.map(\.opcode), [
            CanonPTPOpcode.keepDeviceOn.rawValue,
            CanonPTPOpcode.doAf.rawValue,
            CanonPTPOpcode.getViewFinderData.rawValue
        ])
    }

    func testAutoSaveStyledCopyPreservesOriginalAndWritesStyledJPEG() async throws {
        let styleEngine = StyleColorEngine()
        let sampleImage = CIImage(color: CIColor(red: 0.65, green: 0.42, blue: 0.28))
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let validJPEG = try XCTUnwrap(
            styleEngine.ciContext.jpegRepresentation(of: sampleImage, colorSpace: colorSpace, options: [:])
        )

        let objectID: UInt32 = 0x5555
        let eventBuffer = wrapEventBlocks([
            makeRequestObjectTransferBlock(
                objectID: objectID,
                formatCode: 0x3801,
                size: UInt32(validJPEG.count),
                filename: "IMG_8888.JPG"
            )
        ])

        let mock = MockPTPTransport()
        mock.handler = { opcode, _, _ in
            switch opcode {
            case CanonPTPOpcode.getEvent.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: eventBuffer)
            case CanonPTPOpcode.getPartialObject.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: validJPEG)
            default:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
            }
        }

        let session = CanonPTPSession(
            transport: mock,
            rawStorageDirectory: tempDirectory,
            styleEngine: styleEngine
        )
        let filmStyle = try XCTUnwrap(ColorStyle.makeBuiltInStyles().first { $0.name == "Film Classic" })
        await session.configureStyledCopy(autoSave: true, style: filmStyle, intensity: 0.85)

        let originalTask = Task<CapturedJPEG?, Never> {
            for await image in session.capturedImages {
                return image
            }
            return nil
        }
        let styledTask = Task<SavedStyledJPEG?, Never> {
            for await copy in session.savedStyledCopies {
                return copy
            }
            return nil
        }

        try await session.pollEventsOnce()
        let original = await originalTask.value
        let styledCopy = await styledTask.value

        XCTAssertEqual(original?.data, validJPEG)
        let saved = try XCTUnwrap(styledCopy)
        XCTAssertEqual(saved.originalFilename, "IMG_8888.JPG")
        XCTAssertTrue(saved.styledFilename == "IMG_8888_FilmClassic.HEIC" || saved.styledFilename == "IMG_8888_FilmClassic.JPG")
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.fileURL.path))
        let diskBytes = try Data(contentsOf: saved.fileURL)
        XCTAssertGreaterThan(diskBytes.count, 100)
        if saved.isHEIF {
            XCTAssertEqual(String(data: diskBytes[4..<8], encoding: .ascii), "ftyp")
        } else {
            XCTAssertEqual(diskBytes[0], 0xFF)
            XCTAssertEqual(diskBytes[1], 0xD8)
        }
    }

    func testKeepRawOnCardOnlyDefaultSkipsCR3AndFreesCameraRAM() async throws {
        let cr3RamID: UInt32 = 0x6001
        let jpgRamID: UInt32 = 0x6002
        let cr3CardID: UInt32 = 0x6003
        let fakeJPEG = Data([0xFF, 0xD8, 0x12, 0x34, 0xFF, 0xD9])

        let eventBuffer = wrapEventBlocks([
            makeRequestObjectTransferBlock(objectID: cr3RamID, formatCode: 0xB108, size: 35_000_000, filename: "IMG_9001.CR3"),
            makeRequestObjectTransferBlock(objectID: jpgRamID, formatCode: 0x3801, size: UInt32(fakeJPEG.count), filename: "IMG_9001.JPG"),
            makeObjectAddedEx64Block(objectID: cr3CardID, formatCode: 0xB108, size: 35_000_000, filename: "IMG_9002.CR3")
        ])

        let mock = MockPTPTransport()
        mock.handler = { opcode, params, _ in
            switch opcode {
            case CanonPTPOpcode.getEvent.rawValue:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: eventBuffer)
            case CanonPTPOpcode.getPartialObject.rawValue:
                XCTAssertEqual(params[0], jpgRamID)
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue, data: fakeJPEG)
            default:
                return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
            }
        }

        let session = CanonPTPSession(transport: mock, rawStorageDirectory: tempDirectory)
        let defaultKeepRaw = await session.keepRawOnCardOnly
        XCTAssertTrue(defaultKeepRaw)

        try await session.pollEventsOnce()

        let partialIDs = mock.recordedCommands
            .filter { $0.opcode == CanonPTPOpcode.getPartialObject.rawValue }
            .map { $0.params[0] }
        XCTAssertEqual(partialIDs, [jpgRamID])

        let cancelledIDs = mock.recordedCommands
            .filter { $0.opcode == CanonPTPOpcode.cancelTransfer.rawValue }
            .map { $0.params[0] }
        XCTAssertEqual(cancelledIDs, [cr3RamID])

        let completedIDs = mock.recordedCommands
            .filter { $0.opcode == CanonPTPOpcode.transferComplete.rawValue }
            .map { $0.params[0] }
        XCTAssertEqual(completedIDs, [jpgRamID])
    }

    private func makePropValueChangedBlock(propCode: UInt32, value: UInt32) -> Data {
        var body = PTPBinaryWriter()
        body.write(propCode)
        body.write(value)

        var block = PTPBinaryWriter()
        block.write(UInt32(8 + body.data.count))
        block.write(CanonPTPEventCode.propValueChanged.rawValue)
        block.write(body.data)
        return block.data
    }

    private func wrapEventBlocks(_ blocks: [Data]) -> Data {
        var buffer = Data()
        for block in blocks {
            buffer.append(block)
        }
        var end = PTPBinaryWriter()
        end.write(UInt32(8))
        end.write(UInt32(0))
        buffer.append(end.data)
        return buffer
    }

    private func makeRequestObjectTransferBlock(
        objectID: UInt32,
        formatCode: UInt32,
        size: UInt32,
        filename: String
    ) -> Data {
        var body = PTPBinaryWriter()
        body.write(objectID)
        body.write(formatCode)
        body.write(UInt32(0))
        body.write(size)
        body.write(UInt32(0))
        body.writeNullTerminatedString(filename)

        var block = PTPBinaryWriter()
        block.write(UInt32(8 + body.data.count))
        block.write(CanonPTPEventCode.requestObjectTransfer.rawValue)
        block.write(body.data)
        return block.data
    }

    private func makeObjectAddedExBlock(
        objectID: UInt32,
        formatCode: UInt32,
        size: UInt32,
        filename: String
    ) -> Data {
        var body = PTPBinaryWriter()
        body.write(objectID)
        body.write(UInt32(0x0001_0001))
        body.write(formatCode)
        body.write(UInt32(0))
        body.write(UInt32(0))
        body.write(size)
        body.write(UInt32(0x9000_0000))
        body.write(UInt32(0))
        body.writeNullTerminatedString(filename)

        var block = PTPBinaryWriter()
        block.write(UInt32(8 + body.data.count))
        block.write(CanonPTPEventCode.objectAddedEx.rawValue)
        block.write(body.data)
        return block.data
    }

    private func makeObjectAddedEx64Block(
        objectID: UInt32,
        formatCode: UInt32,
        size: UInt64,
        filename: String
    ) -> Data {
        var body = PTPBinaryWriter()
        body.write(objectID)
        body.write(UInt32(0x0001_0001))
        body.write(formatCode)
        body.write(UInt32(0))
        body.write(UInt32(0))
        body.write(size)
        body.write(UInt32(0x9000_0000))
        body.write(UInt32(0x9000_0001))
        body.writeNullTerminatedString(filename)

        var block = PTPBinaryWriter()
        block.write(UInt32(8 + body.data.count))
        block.write(CanonPTPEventCode.objectAddedEx64.rawValue)
        block.write(body.data)
        return block.data
    }

    private func makePropValueChangedEvent(propCode: UInt32, value: UInt32) -> Data {
        var body = PTPBinaryWriter()
        body.write(propCode)
        body.write(value)

        var block = PTPBinaryWriter()
        block.write(UInt32(8 + body.data.count))
        block.write(CanonPTPEventCode.propValueChanged.rawValue)
        block.write(body.data)
        return wrapEventBlocks([block.data])
    }

    private func makeUInt32Array(_ values: [UInt32]) -> Data {
        var writer = PTPBinaryWriter(capacity: (values.count + 1) * 4)
        writer.write(UInt32(values.count))
        for value in values {
            writer.write(value)
        }
        return writer.data
    }

    private func makePTPString(_ string: String) -> Data {
        if string.isEmpty {
            return Data([0x00])
        }
        let units = Array(string.utf16) + [0x0000]
        var writer = PTPBinaryWriter(capacity: 1 + units.count * 2)
        writer.write(Data([UInt8(units.count)]))
        for unit in units {
            writer.write(unit)
        }
        return writer.data
    }

    private func makeObjectInfoData(
        storageID: UInt32,
        objectFormat: UInt16,
        objectSize: UInt32,
        imageWidth: UInt32,
        imageHeight: UInt32,
        filename: String,
        captureDate: String
    ) -> Data {
        var writer = PTPBinaryWriter()
        writer.write(storageID)
        writer.write(objectFormat)
        writer.write(UInt16(0))
        writer.write(objectSize)
        writer.write(UInt16(0x3801))
        writer.write(UInt32(8192))
        writer.write(UInt32(160))
        writer.write(UInt32(120))
        writer.write(imageWidth)
        writer.write(imageHeight)
        writer.write(UInt32(24))
        writer.write(UInt32(0x0000_0001))
        writer.write(UInt16(0))
        writer.write(UInt32(0))
        writer.write(UInt32(0))
        writer.write(makePTPString(filename))
        writer.write(makePTPString(captureDate))
        writer.write(makePTPString(captureDate))
        return writer.data
    }
}

private final class MockPTPTransport: PTPTransport, @unchecked Sendable {
    struct RecordedCommand: Sendable {
        let opcode: UInt16
        let params: [UInt32]
        let outData: Data?
    }

    private struct State {
        var commands: [RecordedCommand] = []
        var queuedResponses: [PTPResponse] = []
        var currentInFlight: Int = 0
        var maxInFlight: Int = 0
        var handler: (@Sendable (UInt16, [UInt32], Data?) throws -> PTPResponse)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let artificialDelayNanoseconds: UInt64

    init(artificialDelayNanoseconds: UInt64 = 0) {
        self.artificialDelayNanoseconds = artificialDelayNanoseconds
    }

    var recordedCommands: [RecordedCommand] {
        state.withLock { $0.commands }
    }

    var maxConcurrentInFlight: Int {
        state.withLock { $0.maxInFlight }
    }

    var handler: (@Sendable (UInt16, [UInt32], Data?) throws -> PTPResponse)? {
        get { state.withLock { $0.handler } }
        set { state.withLock { $0.handler = newValue } }
    }

    func enqueueResponses(_ responses: [PTPResponse]) {
        state.withLock { $0.queuedResponses.append(contentsOf: responses) }
    }

    func sendCommand(opcode: UInt16, params: [UInt32], outData: Data?) async throws -> PTPResponse {
        state.withLock { state in
            state.currentInFlight += 1
            state.maxInFlight = max(state.maxInFlight, state.currentInFlight)
            state.commands.append(RecordedCommand(opcode: opcode, params: params, outData: outData))
        }

        defer {
            state.withLock { $0.currentInFlight -= 1 }
        }

        if artificialDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: artificialDelayNanoseconds)
        }

        let nextAction = state.withLock { state -> (PTPResponse?, (@Sendable (UInt16, [UInt32], Data?) throws -> PTPResponse)?) in
            if !state.queuedResponses.isEmpty {
                return (state.queuedResponses.removeFirst(), nil)
            }
            return (nil, state.handler)
        }

        if let queued = nextAction.0 {
            return queued
        }
        if let customHandler = nextAction.1 {
            return try customHandler(opcode, params, outData)
        }
        return PTPResponse(responseCode: PTPResponseCode.ok.rawValue)
    }
}
