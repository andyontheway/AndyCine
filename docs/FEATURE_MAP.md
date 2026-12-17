# AndyCine Feature Map (`v0.5 (AndyCine)`)

## Phiên bản hiện tại: `v0.5 (AndyCine)` — Tối ưu dung lượng iPhone (RAW trên thẻ / HEIF 0.85) + 3D LUT Real-Time + Quay Video HEVC

### Tổng quan kiến trúc

```mermaid
flowchart TD
    USB["USBPTPTransport (ImageCaptureCore USB-C)"]
    CORE["PTPCore (PTPBinaryCodec / CanonEventParser / CanonValueTables / LiveViewParser)"]
    SESSION["CanonPTPSession (Half-Duplex Priority Queue + keepRawOnCardOnly=true)"]
    QUEUE["TetherDownloadQueue (JPEG High / CR3 Optional + Auto Styled HEIF)"]
    CARD["CardBrowserService (0x1004 / 0x1007 / 0x1008 / 0x100A — Tải lẻ CR3/JPG)"]
    LUT["CubeLUTParser (.cube 17/33 + Domain Min/Max)"]
    STYLE["StyleColorEngine (Shared Metal CIContext + Built-In Presets + HEIF 0.85 / P3)"]
    REC["LiveViewVideoRecorder (AVAssetWriter HEVC 8-12 Mbps + PixelBufferAdaptor)"]
    DOCS["App Documents Directory (.HEIC / .CR3 / .cube / .mov)"]
    UI_LV["LiveViewScreen (AndyCine MTKView LUT Real-Time + REC 00:00 + Canvas Grids + Touch AF)"]
    UI_TETHER["TetherDebugView — AndyCine Tether (Toggle Keep RAW / Auto HEIF + Preview + Log)"]
    UI_CARD["TetherDebugView — AndyCine Thẻ nhớ (Thumbnail Grid + Download Original)"]
    PHOTOS["Apple Photos (PHPhotoLibrary — HEIF 0.85 & HEVC Video)"]

    USB <-->|"PTP Command / Response"| SESSION
    CORE -->|"Decode Events, Values & 0x9153 LV Segments"| SESSION
    LUT -->|"RGBA Float32 Cube Data"| STYLE
    DOCS -.->|"Load User .cube LUTs"| STYLE
    SESSION -->|"0x9153 LiveViewFrame + 0xC189/0xC18A"| UI_LV
    STYLE -->|"GPU Real-Time applyStyle"| UI_LV
    UI_LV -->|"Styled CIImage + CMTime"| REC
    REC -->|"Save HEVC .mov"| DOCS
    REC -->|"Export HEVC Video"| PHOTOS
    UI_LV -->|"0x9110 Props / 0x915B TouchAF / 0x9154 DoAf / 0x9128-9129 Shutter"| SESSION
    SESSION -->|"keepRawOnCardOnly: Skip CR3 (0x9118 RAM) / Queue JPEG"| QUEUE
    QUEUE -->|"High Priority JPEG"| UI_TETHER
    STYLE -->|"renderCompressedImage (HEIF 0.85 -> JPG 0.88 fallback)"| QUEUE
    QUEUE -->|"Styled .HEIC (+ Optional CR3)"| DOCS
    SESSION <-->|"Half-Duplex PTP Commands"| CARD
    CARD -->|"CardMediaItem + Thumbnail Cache"| UI_CARD
    UI_TETHER -->|"Save Compact HEIF"| PHOTOS
    UI_CARD -->|"On-Demand Download Original CR3/JPG (0x9107)"| PHOTOS
```

### Tiến độ các bước

| Bước | Phiên bản | Nội dung chính | Trạng thái |
| :--- | :--- | :--- | :--- |
| Bước 1 | `v0.1` | `PTPCore`: hằng số Canon EOS PTP, codec Little-Endian, `CanonEventParser`, `PTPTransport` | Hoàn thành |
| Bước 2 | `v0.2` | `USBPTPTransport`, `CanonPTPSession` (half-duplex, retry `0x2019`, event loop 150ms, keep-alive 20s), tải JPEG chunk 1MB, `TetherDebugView` | Hoàn thành |
| Bước 3 | `v0.3` | `TetherDownloadQueue` (JPEG ưu tiên cao / CR3 tải ngầm 1MB + `0x9117`/`0x9118`), 3 chế độ `CaptureDestination 0xD11C`, `CardBrowserService` (`0x1004`/`0x1007`/`0x1008`/`0x100A`), tab `Thẻ nhớ` | Hoàn thành |
| Bước 4 | `v0.4` | `CanonValueTables`, `LiveViewParser` (`0x9153`), luồng Live View ưu tiên thấp, đồng bộ `0xC189`/`0xC18A`, chỉnh thông số (`0x9110`), Touch AF (`0x915B`), DoAf (`0x9154`), chụp từ xa (`0x9128`/`0x9129`), `LiveViewScreen` (Metal + lưới bố cục Canvas) | Hoàn thành |
| Bước 5 | `v0.5 (AndyCine)` | Chiến lược `keepRawOnCardOnly = true` (giữ `.CR3` trên thẻ, chỉ tải JPEG / bản nhẹ về iPhone), xuất nén HEIF `0.85` giữ sRGB/Display P3 (fallback JPEG `0.88`), module `MediaPipeline` (`CubeLUTParser`, `StyleColorEngine` real-time Metal, `LiveViewVideoRecorder` HEVC 8–12 Mbps), UI **AndyCine** kèm nút `REC` `00:00` và 2 công tắc lưu trữ trên tab `Tether` | Hoàn thành |

---

## Bảng Function (`v0.5 (AndyCine)`)

### Module `PTPCore`

| File | Type / Function | Mô tả | Opcode / Property |
| :--- | :--- | :--- | :--- |
| `CanonPTPConstants.swift` | `CanonPTPOpcode`, `CanonPTPDeviceProperty`, `CanonPTPEventCode`, `PTPResponseCode` | Hằng số opcode, property, event và response code Canon EOS PTP | `0x9107`–`0x915B`, `0xD101`–`0xD1B1`, `0xC181`–`0xC1A7`, `0x2001`–`0x2019` |
| `PTPBinaryCodec.swift` | `PTPBinaryReader`, `PTPBinaryWriter`, `buildPTPCommandPacket`, `buildSetPropExPayload` | Đọc/ghi Little-Endian an toàn biên và đóng gói lệnh PTP / payload `SetDevicePropValueEx` | Container `0x0001`, `0x9110` |
| `CanonEventParser.swift` | `CanonEventParser.parse(_:)` | Giải mã chuỗi sự kiện liên tiếp từ `GetEvent`, xử lý an toàn buffer cụt | `0x9116` |
| `CanonValueTables.swift` | `CanonValueTables.formatAperture` / `formatShutterSpeed` / `formatISO` / `formatExposureCompensation` / `formatWhiteBalance` / `formatPropertyValue` | Ánh xạ mã byte Canon PTP sang chuỗi hiển thị thông số phơi sáng và cân bằng trắng | `0xD101`, `0xD102`, `0xD103`, `0xD104`, `0xD109` |
| `LiveViewParser.swift` | `LiveViewParser.parseFrame(_:)`, `LiveViewFrame`, `LiveViewAFRect` | Parse segment payload `GetViewFinderData` (JPEG, zoom, coordinate size, AF frame) kèm fallback raw JPEG | `0x9153` |
| `PTPTransportProtocol.swift` | `PTPTransport`, `PTPResponse` | Giao diện truyền tải PTP độc lập phần cứng (USB-C / PTP-IP) | — |

### Module `MediaPipeline`

| File | Type / Function | Mô tả | Opcode / Property |
| :--- | :--- | :--- | :--- |
| `CubeLUTParser.swift` | `CubeLUTParser.parseCubeText(_:)` / `parseCubeData(_:)` / `parseCubeFile(at:)` | Parse tệp 3D LUT `.cube` chuẩn (hỗ trợ size 17 & 33, `DOMAIN_MIN`/`DOMAIN_MAX`) sang buffer RGBA Float32 cho `CIColorCubeWithColorSpace` | — |
| `StyleColorEngine.swift` | `ColorStyle`, `BuiltInColorPreset`, `StyleColorEngine.loadAvailableStyles(bundle:documentsDirectory:)` | Quản lý thư viện Style: 5 preset tích hợp (*Film Classic*, *Teal & Orange*, *B&W Contrast*, *Warm F&B*, *Clean Portrait*) + nạp `.cube` từ Bundle & Documents/`LUTs` | — |
| `StyleColorEngine.swift` | `StyleColorEngine.applyStyle(to:style:intensity:)` | Áp 3D LUT hoặc preset Core Image trên GPU (dùng chung Metal `CIContext`) với cường độ `0.0...1.0` | — |
| `StyleColorEngine.swift` | `StyleColorEngine.renderStyledHEIF(from:style:intensity:quality:)` | Xuất ảnh HEIF/HEIC chất lượng `0.85` giữ đúng ColorSpace sRGB / Display P3 | — |
| `StyleColorEngine.swift` | `StyleColorEngine.renderStyledJPEG(from:style:intensity:compressionQuality:)` | Xuất ảnh JPEG (mặc định `0.88`) giữ đúng ColorSpace sRGB / Display P3 | — |
| `StyleColorEngine.swift` | `StyleColorEngine.renderCompressedImage(from:style:intensity:heifQuality:jpegFallbackQuality:)` | Xuất nén thông minh ưu tiên HEIF `0.85` và tự động fallback sang JPEG `0.88` | — |
| `LiveViewVideoRecorder.swift` | `LiveViewVideoRecorder.startRecording(to:codec:averageBitRate:expectsRealTime:)` | Khởi tạo quay video Live View mặc định codec **HEVC (`AVVideoCodecType.hevc`)** | — |
| `LiveViewVideoRecorder.swift` | `LiveViewVideoRecorder.recommendedBitrate(width:height:)` | Tính bitrate tối ưu cho HEVC (~10 Mbps cho 1080p, giới hạn 2.5–12 Mbps) | — |
| `LiveViewVideoRecorder.swift` | `LiveViewVideoRecorder.appendFrame(_:at:)` / `stopRecording()` / `cancelRecording()` | Ghi trực tiếp từng frame `CIImage` (đã áp Style) vào `AVAssetWriterInputPixelBufferAdaptor` theo `CMTime` thực tế và xuất file `.mov`/`.mp4` | — |

### Module `CameraSession`

| File | Type / Function | Mô tả | Opcode / Property |
| :--- | :--- | :--- | :--- |
| `USBPTPTransport.swift` | `USBPTPTransport.startBrowsing()` / `stopBrowsing()` / `openSession()` / `closeSession()` / `sendCommand(...)` / `parsePTPResponse(...)` | Vận chuyển USB-C qua `ImageCaptureCore`, giải phóng continuation an toàn khi rút cáp | Container `0x0003` |
| `TetherDownloadQueue.swift` | `TetherDownloadQueue.enqueue(_:)` / `processJPEGItem(_:)` / `processRAWItem(_:)` / `updateStyledCopyConfig(...)` / `waitUntilIdle()` / `cancelAll()` | Hàng đợi 2 mức (JPEG trước / CR3 1MB sau), luôn gửi `0x9117`/`0x9118` cho `0xC186`, tự lưu thêm bản áp màu HEIF `0.85` (fallback JPEG `0.88`) khi bật `autoSaveStyledCopy` | `0x9107`, `0x9117`, `0x9118`, `0xC186`, `0xC181`, `0xC1A7` |
| `CanonPTPSession.swift` | `CanonPTPSession.setKeepRawOnCardOnly(_:)` / `configureStyledCopy(...)` / `connectAndHandshake` / `setCaptureDestination` / `setDeviceProperty` | Mặc định `keepRawOnCardOnly = true` (giữ `.CR3` trên thẻ, hủy RAM `0x9118` khi gặp `.CR3` trên `0xC186`), chỉnh `0xD11C` và thông số `0x9110` | `0x9114`, `0x9115`, `0x9110`, `0x9118`, `0xD11C` |
| `CanonPTPSession.swift` | `CanonPTPSession.startLiveView` / `stopLiveView` / `fetchLiveViewFrame` / `setTouchAFPosition` / `triggerAutoFocus` / `triggerRemoteShutter` | Bật/tắt EVF (`0xD1B1`, `0xD1B0`), kéo Live View ưu tiên thấp (`0x9153`, bỏ qua `0xA102`), Touch AF `0x915B`, DoAf `0x9154`, chụp từ xa `0x9128`/`0x9129` | `0xD1B1`, `0xD1B0`, `0x9153`, `0xA102`, `0x915B`, `0x9154`, `0x9128`, `0x9129` |
| `CanonPTPSession.swift` | `CanonPTPSession.startEventLoop` / `stopEventLoop` / `pollEventsOnce` / `sendPTPCommand` / `downloadPartialObject` / `downloadPartialObjectToFile` | Vòng lặp nền `GetEvent` 150ms + `KeepDeviceOn` 20s, đồng bộ `0xC189`/`0xC18A`, kênh half-duplex ưu tiên (`normal > low`) và retry `0x2019` | `0x9116`, `0x911D`, `0x2019`, `0x9107` |
| `CardBrowserService.swift` | `CardBrowserService.fetchStorageIDs` / `fetchObjectHandles` / `fetchObjectInfo` / `fetchMediaItems` / `fetchThumbnail` / `downloadOriginalData` / `downloadOriginalToFile` | Duyệt thẻ nhớ PTP chuẩn, lọc thư mục (`0x3001`), cache thumbnail và cho phép tải lẻ từng `.CR3`/`.JPG` gốc theo yêu cầu | `0x1004`, `0x1007`, `0x1008`, `0x100A`, `0x9107` |
| `LiveViewScreen.swift` | `LiveViewMetalRenderer`, `MetalLiveViewSurface`, `LiveViewScreen` | Giao diện **AndyCine Live View**: render GPU real-time qua `MTKView` + `StyleColorEngine`, chọn Style + cường độ 0–100%, nút `REC` `00:00` quay HEVC + lưu Photos, lưới bố cục `Canvas`, Touch AF và thanh thông số | `0x9153`, `0x915B`, `0x9154`, `0x9110`, `0x9128`, `0x9129` |
| `TetherDebugView.swift` | `TetherDebugViewModel`, `TetherDebugView` | Giao diện **AndyCine** 3 tab (`Live View`, `Tether`, `Thẻ nhớ`), 2 công tắc `Giữ RAW trên thẻ (chỉ lưu bản nhẹ)` (mặc định BẬT) & `Tự lưu bản áp màu HEIF`, xuất Photos dạng HEIF `0.85` | — |
