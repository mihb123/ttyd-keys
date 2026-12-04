import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'ttyd_client.dart';

class _Utf8ToTerminal implements Sink<String> {
  _Utf8ToTerminal(this.onText);
  final void Function(String) onText;
  @override
  void add(String data) => onText(data);
  @override
  void close() {}
}

final _urlPattern = RegExp(r'''https?://[^\s<>"']+''');

String? firstUrl(String text) => _urlPattern.firstMatch(text)?.group(0);

class SshConnection implements ShellConnection {
  SshConnection._(this._client, this._session, void Function(String) onText) {
    _stdoutDecoder = const Utf8Decoder(allowMalformed: true).startChunkedConversion(_Utf8ToTerminal(onText));
    _stderrDecoder = const Utf8Decoder(allowMalformed: true).startChunkedConversion(_Utf8ToTerminal(onText));
    _stdoutSub = _session.stdout.listen(_onStdout, onError: (_) => _finish());
    _stderrSub = _session.stderr.listen(_onStderr, onError: (_) => _finish());
    _session.done.then((_) => _finish(), onError: (_) => _finish());
    _client.done.then((_) => _finish(), onError: (_) => _finish());
  }

  final SSHClient _client;
  final SSHSession _session;
  late final ByteConversionSink _stdoutDecoder;
  late final ByteConversionSink _stderrDecoder;
  StreamSubscription<Uint8List>? _stdoutSub;
  StreamSubscription<Uint8List>? _stderrSub;
  final _closed = Completer<void>();
  final _firstOutput = Completer<void>();

  @override
  Future<void> get firstOutput => _firstOutput.future;

  @override
  Future<void> get done => _closed.future;

  @override
  bool get isOpen => !_closed.isCompleted && !_client.isClosed;

  static Future<List<SSHKeyPair>> _parseEncryptedKey(String pem, String passphrase) =>
      Isolate.run(() => SSHKeyPair.fromPem(pem, passphrase));

  static Future<SshConnection> open({
    required String host,
    required int port,
    required String username,
    String password = '',
    String privateKey = '',
    String passphrase = '',
    required String knownHostKey,
    required void Function(String hostKey) onNewHostKey,
    required int columns,
    required int rows,
    required void Function(String) onText,
    void Function(String banner)? onBanner,
  }) async {
    final List<SSHIdentity>? identities;
    final trimmedKey = privateKey.trim();
    if (trimmedKey.isEmpty) {
      identities = null;
    } else {
      try {
        final encrypted = SSHKeyPair.isEncryptedPem(trimmedKey);
        if (encrypted && passphrase.isEmpty) {
          throw AuthException('Private key có passphrase, hãy nhập passphrase.', wrongCredentials: true);
        }
        try {
          identities = encrypted
              ? await _parseEncryptedKey(trimmedKey, passphrase)
              : SSHKeyPair.fromPem(trimmedKey);
        } on SSHKeyDecryptError {
          throw AuthException('Sai passphrase của private key.', wrongCredentials: true);
        } on SSHKeyDecodeError {
          if (encrypted) {
            throw AuthException('Sai passphrase của private key.', wrongCredentials: true);
          }
          rethrow;
        }
      } on AuthException {
        rethrow;
      } on Object {
        throw AuthException('Private key không đọc được (hỗ trợ OpenSSH/PEM: ed25519, RSA, ECDSA).');
      }
    }

    SSHSocket? socket;
    SSHClient? client;
    var cancelled = false;
    var hostKeyRejected = false;
    var banner = '';

    void cleanup() {
      if (client != null) {
        unawaited(client!.close().catchError((Object _) {}));
      } else if (socket != null) {
        unawaited(socket!.close().catchError((Object _) {}));
      }
    }

    final result = Completer<SshConnection>();
    Timer? timer;

    void arm(Duration timeout) {
      timer?.cancel();
      timer = Timer(timeout, () {
        if (result.isCompleted) return;
        cancelled = true;
        cleanup();
        result.completeError(AuthException('Hết thời gian chờ server.'));
      });
    }

    AuthException rejected() => banner.trim().isNotEmpty
        ? AuthException('Server từ chối: ${banner.trim()}', wrongCredentials: true)
        : AuthException('Sai username, mật khẩu hoặc private key.', wrongCredentials: true);

    Future<SshConnection> connect() async {
      socket = await SSHSocket.connect(host, port, timeout: const Duration(seconds: 15));
      if (cancelled) {
        cleanup();
        throw AuthException('Hết thời gian chờ server.');
      }

      client = SSHClient(
        socket!,
        username: username,
        identities: identities,
        onPasswordRequest: password.isEmpty ? null : () => password,
        onVerifyHostKey: (type, fingerprint) {
          final fp = '$type ${utf8.decode(fingerprint, allowMalformed: true)}';
          if (knownHostKey.isEmpty) {
            if (!cancelled) onNewHostKey(fp);
            return true;
          }
          if (fp == knownHostKey) return true;
          hostKeyRejected = true;
          return false;
        },
        keepAliveInterval: const Duration(seconds: 10),
        onUserauthBanner: (message) {
          if (cancelled) return;
          banner = message;
          if (firstUrl(message) != null) arm(const Duration(minutes: 5));
          onBanner?.call(message);
        },
      );

      final session = await client!.shell(
        pty: SSHPtyConfig(
          type: 'xterm-256color',
          width: columns > 0 ? columns : 80,
          height: rows > 0 ? rows : 24,
        ),
      );

      if (cancelled) {
        try {
          session.close();
        } catch (_) {}
        cleanup();
        throw AuthException('Hết thời gian chờ server.');
      }

      return SshConnection._(client!, session, onText);
    }

    try {
      arm(const Duration(seconds: 30));
      connect().then(
        (conn) {
          timer?.cancel();
          if (result.isCompleted) {
            unawaited(conn.close().catchError((Object _) {}));
          } else {
            result.complete(conn);
          }
        },
        onError: (Object e, StackTrace st) {
          timer?.cancel();
          if (!result.isCompleted) result.completeError(e, st);
        },
      );
      return await result.future;
    } on AuthException {
      cleanup();
      rethrow;
    } on TimeoutException {
      cleanup();
      throw AuthException('Hết thời gian chờ server.');
    } on SocketException catch (e) {
      cleanup();
      throw AuthException('Không kết nối được $host:$port: ${e.message}');
    } on SSHHostkeyError catch (e) {
      cleanup();
      if (hostKeyRejected) {
        throw AuthException(
          'Host key của server đã đổi. Nếu bạn vừa cài lại server, mở Sửa server và lưu lại để nhận key mới.',
        );
      }
      throw AuthException('Lỗi xác thực host key: ${e.message}');
    } on SSHAuthFailError {
      cleanup();
      throw rejected();
    } on SSHAuthAbortError catch (e) {
      cleanup();
      if (hostKeyRejected) {
        throw AuthException(
          'Host key của server đã đổi. Nếu bạn vừa cài lại server, mở Sửa server và lưu lại để nhận key mới.',
        );
      }
      final reason = e.reason;
      if (reason is SSHHostkeyError) {
        throw AuthException('Lỗi xác thực host key: ${reason.message}');
      }
      if (reason is SSHSocketError) {
        final inner = reason.error;
        if (inner is SocketException) {
          throw AuthException('Không kết nối được $host:$port: ${inner.message}');
        }
        throw AuthException('Không kết nối được $host:$port: $inner');
      }
      if (reason is SSHHandshakeError) {
        throw AuthException('Lỗi bắt tay SSH: ${reason.message}');
      }
      throw rejected();
    } on SSHHandshakeError catch (e) {
      cleanup();
      throw AuthException('Lỗi bắt tay SSH: ${e.message}');
    } on SSHDisconnectError catch (e) {
      cleanup();
      if (banner.trim().isNotEmpty) throw rejected();
      throw AuthException('Server ngắt kết nối: ${e.message}');
    } on SSHChannelOpenError catch (e) {
      cleanup();
      throw AuthException('Không mở được phiên shell: ${e.description}');
    } on SSHChannelRequestError catch (e) {
      cleanup();
      throw AuthException('Không mở được phiên shell: ${e.message}');
    } on SSHSocketError catch (e) {
      cleanup();
      final inner = e.error;
      if (inner is SocketException) {
        throw AuthException('Không kết nối được $host:$port: ${inner.message}');
      }
      throw AuthException('Không kết nối được $host:$port: $inner');
    } on Object catch (e) {
      cleanup();
      throw AuthException('Không kết nối được SSH: $e');
    }
  }

  void _onStdout(Uint8List bytes) {
    if (bytes.isEmpty) return;
    _stdoutDecoder.add(bytes);
    if (!_firstOutput.isCompleted) _firstOutput.complete();
  }

  void _onStderr(Uint8List bytes) {
    if (bytes.isEmpty) return;
    _stderrDecoder.add(bytes);
    if (!_firstOutput.isCompleted) _firstOutput.complete();
  }

  void _finish() {
    if (_closed.isCompleted) return;
    _closed.complete();
    if (!_client.isClosed) {
      unawaited(_client.close().catchError((Object _) {}));
    }
  }

  @override
  void input(String data) {
    if (!isOpen) return;
    _session.write(utf8.encode(data));
  }

  @override
  void resize(int columns, int rows) {
    if (!isOpen || columns <= 0 || rows <= 0) return;
    _session.resizeTerminal(columns, rows);
  }

  @override
  void pause() {
    _stdoutSub?.pause();
    _stderrSub?.pause();
  }

  @override
  void resume() {
    _stdoutSub?.resume();
    _stderrSub?.resume();
  }

  @override
  Future<void> close() async {
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    try {
      _session.close();
    } catch (_) {}
    try {
      await _client.close();
    } catch (_) {}
    _finish();
  }
}
