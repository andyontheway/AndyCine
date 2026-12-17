# AGENTS.md

- Không tự sinh comment giải thích thừa trong code Swift (trừ tối đa 1 dòng chú thích mã hex Canon PTP khi thực sự cần).
- Đặt tên hàm rõ nghĩa theo mẫu `độngTừ + đốiTượng`.
- Tuyệt đối không dùng Web Search cho giao thức PTP; chỉ dùng `grep` tra cứu trong `docs/reference/`.
- Cuối mỗi phiên thêm tính năng, bắt buộc cập nhật sơ đồ Mermaid và Bảng Function trong `docs/FEATURE_MAP.md`.
- Luôn chạy `swift test` với Xcode toolchain xác nhận PASS trước khi kết thúc phiên.
