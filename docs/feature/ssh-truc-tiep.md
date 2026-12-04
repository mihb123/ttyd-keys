# SSH trực tiếp

## Mục tiêu

Nối thẳng tới máy chủ SSH (IP/host, port, username, mật khẩu hoặc private key, hoặc không cần gì với Tailscale SSH) mà không cần dựng ttyd + ttyd-auth. Mọi tính năng khác (nhiều server, thanh phím, lệnh tự chạy, khoá app, tự nối lại) dùng chung với server ttyd.

## Phạm vi hiện tại

- Form server có nút chọn loại `ttyd` / `SSH` (`SegmentedButton<ServerKind>`). Khi sửa server thì nút chọn sẵn loại hiện tại; thêm mới thì mặc định `ttyd`. Đổi loại vẫn giữ những gì đã gõ.
- Các ô của SSH:
  - Host / IP (gõ `host:port` hoặc `[IPv6]:port` thì app tự tách port).
  - Port (mặc định 22).
  - Username.
  - Mật khẩu (tuỳ chọn).
  - Private key: dán vào ô hoặc bấm "Chọn file"; nút "Xoá" xoá nội dung ô.
  - Passphrase của key (tuỳ chọn).
  - Lệnh tự chạy.
- Mật khẩu và key đều tuỳ chọn. App thử lần lượt key, mật khẩu, rồi kiểu xác thực `none` (thứ tự của `dartssh2`). Để trống cả hai thì chỉ dùng `none`, đúng kiểu Tailscale SSH: nó xác thực bằng danh tính tailnet.
- Tailscale SSH chế độ check: server gửi banner chứa link `https://login.tailscale.com/a/…` rồi giữ kết nối chờ duyệt.
  - Form hiện khung "Tin nhắn từ server" với nút Mở link / Sao chép.
  - Màn terminal hiện banner "Server cần xác thực…" với nút Mở link / Sao chép; nội dung banner cũng được in vào terminal.
  - Duyệt xong thì app tự vào shell. Thời gian chờ được nới lên 5 phút.
- Server từ chối và có gửi banner (vd tailnet policy không cho phép) thì lỗi hiện "Server từ chối: <banner>".
- Bấm "Kết nối"/"Lưu" thì app thử kết nối SSH thật. Thành công mới lưu server, sau đó đóng kết nối thử và nối lại bằng `ServerSession`.
- Key hỗ trợ: OpenSSH và PEM (ed25519, RSA, ECDSA), có hoặc không có passphrase (theo `dartssh2`).
- Kiểm host key theo kiểu TOFU: lần đầu nhận key của server và lưu lại. Lần sau key khác thì từ chối và báo "Host key của server đã đổi…".
- Không cho trùng server có cùng loại, host (không phân biệt hoa thường), port và username.
- Sidebar và thanh tab hiện `username@host`; port khác 22 thì thêm `:port` (`ServerProfile.address`).
- Chưa có: SFTP/chuyển file, port forwarding, ssh-agent, xác thực keyboard-interactive/OTP, jump host, sinh key trong app, xem fingerprint trước khi chấp nhận.

## Code map

- `lib/ssh_client.dart` — `SshConnection implements ShellConnection`: `open` (parse key, `SSHSocket.connect`, `SSHClient`, `shell` với PTY `xterm-256color`, TOFU host key, nhận banner (`onBanner`) và nới timeout khi banner có link, map lỗi sang `AuthException`), `firstUrl`, `_parseEncryptedKey` (giải mã key trong `Isolate.run`), `input`, `resize`, `pause`/`resume`, `close`.
- `lib/ttyd_client.dart` — `ShellConnection` (interface chung cho `TtydConnection` và `SshConnection`).
- `lib/settings.dart` — `ServerKind { ttyd, ssh }`; `ServerProfile`: `kind`, `port`, `privateKey`, `passphrase`, `hostKey`, `address`, `hasCredentials`; `Settings`: key `privateKey.<id>`, `passphrase.<id>`.
- `lib/server_session.dart` — `ServerSession.connect`: nhánh `ServerKind.ssh` gọi `SshConnection.open`, phần sau khi mở dùng chung với ttyd; `_onBanner` in banner vào terminal và đặt `authUrl` (xoá khi `connect` kết thúc).
- `lib/main.dart` — `_LoginScreenState`: `_onKindChanged`, `_splitHostPort`, `_pickPrivateKeyFile`, `_submitSsh`, `_AuthBannerBox`; `openLink` (mở link bằng `url_launcher`, lỗi thì sao chép), `copyLink`.
- `lib/terminal_screen.dart` — banner "Server cần xác thực" khi `ServerSession.authUrl` khác null.

## Luồng xử lý

1. Form (`_submitSsh`): validate rồi gọi `SshConnection.open(knownHostKey: '')`. Thành công thì lưu `hostKey` vừa nhận cùng profile, `save()`, pop `LoginResult(profile)` (`session` = null).
2. `ServerSession.connect` với server SSH:
   - Gọi `SshConnection.open` với `knownHostKey: profile.hostKey`. Nếu `hostKey` đang rỗng thì `onNewHostKey` ghi key nhận được rồi `save()`.
   - Có banner chứa link: in banner vào terminal, đặt `authUrl` để hiện nút Mở link; timeout nới thành 5 phút.
3. Sau khi mở, mọi bước dùng chung với ttyd: `output.resetFlow`, trạng thái xanh, lệnh tự chạy sau output đầu (chờ tối đa 3 s), tự nối lại khi rớt ([ket-noi-ttyd.md](ket-noi-ttyd.md)).
4. Sai xác thực SSH: không xoá credential đã lưu (ttyd thì xoá mật khẩu). Đặt `needsPassword`, mở form kèm lỗi.
5. Host key đổi: báo lỗi và không nối. Người dùng mở Sửa server rồi lưu lại; form kiểm với `knownHostKey` rỗng nên nhận key mới.

## Dữ liệu & giao thức

- Lưu trữ: `servers` thêm `kind`, `port`, `hostKey`. Private key, passphrase và mật khẩu nằm trong Keychain/Keystore (`privateKey.<id>`, `passphrase.<id>`, `password.<id>`). Chi tiết: [cai-dat.md](cai-dat.md).
- Giao thức: SSH qua `dartssh2`. Timeout, keepalive và cách đọc fingerprint: [api_specifications.md](../api_specifications.md#3-ssh-trực-tiếp).

## Quy tắc & lưu ý

- `ssh_client.dart` chỉ dùng `dart:*` + `dartssh2`, không import Flutter.
- `ServerProfile.hasCredentials` của server SSH luôn là `true` (không mật khẩu vẫn nối được bằng `none`). Vì vậy có server SSH thì mở app luôn qua màn khoá rồi tự nối ([khoa-app.md](khoa-app.md)).
- Timeout mở: 30 s, hẹn giờ lại 5 phút khi nhận banner có link (`arm` trong `SshConnection.open`); Tailscale tự giữ chờ duyệt khoảng 120 s + thời gian gia hạn của nó.
- Giải mã key có passphrase (bcrypt KDF) mất khoảng 2 s trên server ARM, nên chạy trong `Isolate.run` để không đơ UI. Key không có passphrase thì parse ngay.
- Key có passphrase mà ô passphrase trống: báo "Private key có passphrase, hãy nhập passphrase." trước khi mở socket.
- Chọn file: tối đa 64 KB (`_maxPrivateKeyBytes`), phải là UTF-8 và chứa `PRIVATE KEY`, nếu không thì báo "File không phải private key.".
- Đăng xuất (`forgetAllPasswords` → `forgetPassword`) xoá cả mật khẩu, private key và passphrase của mọi server.
- `pause`/`resume` (từ `OutputThrottle`) dừng/đọc tiếp stream stdout/stderr. `dartssh2` khi đó ngừng gửi window adjust nên server ngừng gửi, tức là chặn luồng thật. Keepalive 10 s vẫn chạy, không bị đóng như ping WebSocket khi dừng đọc lâu.
- Thêm hoặc sửa server SSH phải bắt tay hai lần: một lần ở form để thử, một lần ở `ServerSession`.

## Còn để lại

- Đã chạy với SSH server giả lập Tailscale (Go `x/crypto/ssh`, `NoClientAuth` + banner): từ chối thì hiện banner; chế độ check giữ 35 s thì vẫn vào được shell nhờ nới timeout. Chưa thử với Tailscale thật.
- `dartssh2` có thể ném `SocketException: Broken pipe` không bắt được (ngoài `Future` của `open`) khi server đóng TCP ngay lúc bắt tay. Flutter chỉ log lỗi, app không thoát; `open` vẫn trả lỗi bình thường.
- Chưa kiểm chứng trên máy thật: chọn file key (iOS Files, Android `content://`), đăng nhập thành công vào shell, resize, tmux, nối lại khi đổi mạng. Đã chạy `SshConnection.open` với sshd localhost để kiểm các nhánh lỗi: sai mật khẩu/key, thiếu hoặc sai passphrase, key rác, host key đổi, port đóng.
- Không có tiêu đề cửa sổ (`title`) cho SSH vì giao thức không có kênh riêng như khung `1` của ttyd.
