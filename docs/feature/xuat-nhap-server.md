# Export / Import server

## Mục tiêu

Lưu thông tin đăng nhập server ra một file mã hoá (gửi Telegram, lưu Files…), sau này import lại hoặc chuyển sang máy khác mà không phải gõ lại host, username, mật khẩu, private key.

## Phạm vi hiện tại

- Export từ 4 chỗ, chỗ nào cũng hỏi mật khẩu file (2 ô, tối thiểu 6 ký tự) rồi mở sheet chia sẻ của iOS/Android:
  - Form server, nút "Export thông tin server này": xuất đúng thông tin đang gõ, không cần lưu hay kết nối thử. Chỉ cần có host và username.
  - Nhấn giữ server (sidebar, thanh tab) → "Export server".
  - Menu ⋮ → "Export server" (server đang xem).
  - Cài đặt → "Export tất cả server".
- File chứa: loại, tên, host, port, username, mật khẩu, private key, host key, lệnh tự chạy. Không chứa passphrase của private key, không chứa id.
- Tên file: `tapshell-<tên server>.tapshell.json` (một server) hoặc `tapshell-servers-YYYYMMDD.tapshell.json` (nhiều server).
- Import: màn Thêm server có 2 tab `Nhập tay` | `Import` (màn sửa server không có tab).
  - Chọn file export (tối đa 1 MB) hoặc dán nội dung file.
  - Nhập mật khẩu file → "Giải mã" → danh sách server tìm được, có ô tick. Server đã có (cùng loại, host, port với SSH, username) bị bỏ tick sẵn và ghi "đã có".
  - "Import (n)": thêm các server đã tick, chuyển sang server đầu tiên, không kết nối thử.
- Key có passphrase: sau khi import, lần kết nối đầu báo "Private key có passphrase, hãy nhập passphrase." rồi mở form Sửa server để nhập.
- Chưa có: chọn từng server khi "Export tất cả", ghi đè server đã có khi import, export không mã hoá.

## Code map

- `lib/server_backup.dart` — mã hoá/giải mã, không import widget: `encryptServers`, `decryptServers`, `BackupException`, hằng `backupFormat`, `backupVersion`, `backupIterations`, `minBackupPasswordLength`.
- `lib/server_backup_ui.dart` — `exportServers` (hộp thoại mật khẩu `_ExportPasswordDialog`, ghi file tạm, `SharePlus.share`), `ImportServersTab`, `isSameServer`.
- `lib/main.dart` — `LoginScreen`: `DefaultTabController` 2 tab khi thêm server, `_scrollPage`, `_onImported`, `_exportForm`.
- `lib/server_drawer.dart` — `showServerActions`: mục "Export server".
- `lib/terminal_screen.dart` — menu ⋮ mục `export`; `_SettingsSheet`: "Export tất cả server".

## Luồng xử lý

1. Export (`exportServers`): hỏi mật khẩu → `encryptServers` → ghi `Directory.systemTemp/tapshell-export*/<tên file>` → `SharePlus.instance.share` (có `sharePositionOrigin` cho iPad) → xoá thư mục tạm khi sheet chia sẻ đóng.
2. Import (`ImportServersTab`): đọc file hoặc lấy nội dung đã dán → `decryptServers` → hiện danh sách → thêm vào `settings.servers`, đặt `activeServerId`, `save()` → `onImported`.
3. Sau `onImported`:
   - Màn gốc: `pushReplacement` `TerminalScreen`.
   - Từ terminal: pop `LoginResult(profile: imported.first)` (không kèm session). `_applyServerFormResult(isNew: true)` tạo `ServerSession` rồi chuyển sang server đó; server ttyd tự đăng nhập bằng mật khẩu trong file.

## Dữ liệu & giao thức

File JSON (UTF-8):

| Trường | Giá trị |
|---|---|
| `format` | `tapshell-servers` |
| `version` | `1` |
| `kdf` | `pbkdf2-sha256` |
| `iterations` | `210000` (`backupIterations`); import nhận 10000–5000000 |
| `salt` | base64, 16 byte ngẫu nhiên (`Random.secure`) |
| `nonce` | base64, 12 byte ngẫu nhiên |
| `data` | base64 của ciphertext + tag 16 byte |

- Khoá = PBKDF2-HMAC-SHA256(mật khẩu file, salt, iterations, 32 byte). Mã hoá AES-256-GCM, AAD = `tapshell-servers:1` (`pointycastle`).
- Bản rõ: `{"servers":[{"kind","name","host","port","username","password","privateKey","hostKey","startupCommand"}]}`.
- Lưu trữ sau import: như server thêm tay ([cai-dat.md](cai-dat.md)); passphrase để trống.

## Quy tắc & lưu ý

- PBKDF2 + AES chạy trong `Isolate.run`. Trên server ARM, mã hoá hoặc giải mã mất khoảng 1,3 s; trên điện thoại có thể lâu hơn nhưng UI không đơ.
- Sai mật khẩu hoặc file bị sửa (tag GCM sai): "Sai mật khẩu file hoặc file bị hỏng.". Không phải file export: "File không phải bản export của TapShell.". `version` khác: "File export từ phiên bản TapShell khác, chưa đọc được.".
- Đã kiểm định dạng bằng cách giải mã file độc lập bằng Python `cryptography` (PBKDF2HMAC + AESGCM).
- File chứa mật khẩu và private key: mật khẩu file yếu thì an toàn của server cũng yếu theo.

## Còn để lại

- Chưa thử trên máy thật: sheet chia sẻ (iOS Files, Telegram, Android), chọn file `.tapshell.json` từ Files/Drive, popover trên iPad.
- File tạm bị xoá ngay khi sheet chia sẻ đóng. Nếu app nhận file (vd lưu vào Files) chép chậm sau khi sheet đóng thì có thể lỗi; chưa gặp.
