import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'settings.dart';

const backupFormat = 'tapshell-servers';
const backupVersion = 1;
const backupIterations = 210000;
const minBackupPasswordLength = 6;

class BackupException implements Exception {
  BackupException(this.message);
  final String message;
  @override
  String toString() => message;
}

final _aad = Uint8List.fromList(utf8.encode('$backupFormat:$backupVersion'));

Uint8List _deriveKey(String password, Uint8List salt, int iterations) {
  final kdf = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))..init(Pbkdf2Parameters(salt, iterations, 32));
  return kdf.process(Uint8List.fromList(utf8.encode(password)));
}

Uint8List _gcm(bool encrypt, Uint8List key, Uint8List nonce, Uint8List input) {
  final cipher = GCMBlockCipher(AESEngine())..init(encrypt, AEADParameters(KeyParameter(key), 128, nonce, _aad));
  return cipher.process(input);
}

Uint8List _randomBytes(int length) {
  final random = Random.secure();
  return Uint8List.fromList(List<int>.generate(length, (_) => random.nextInt(256)));
}

Uint8List _encrypt(String password, Uint8List salt, Uint8List nonce, int iterations, Uint8List plain) =>
    _gcm(true, _deriveKey(password, salt, iterations), nonce, plain);

Uint8List? _decrypt(String password, Uint8List salt, Uint8List nonce, int iterations, Uint8List data) {
  try {
    return _gcm(false, _deriveKey(password, salt, iterations), nonce, data);
  } on InvalidCipherTextException {
    return null;
  } on ArgumentError {
    return null;
  }
}

Map<String, Object?> _serverToJson(ServerProfile s) => {
      'kind': s.kind.name,
      'name': s.name,
      'host': s.host,
      'port': s.port,
      'username': s.username,
      'password': s.password,
      'privateKey': s.privateKey,
      'hostKey': s.hostKey,
      'startupCommand': s.startupCommand,
    };

ServerProfile? _serverFromJson(Object? json) {
  if (json is! Map) return null;
  final server = ServerProfile.fromJson({...json, 'id': Settings.newServerId()});
  if (server == null || server.host.trim().isEmpty || server.username.trim().isEmpty) return null;
  final password = json['password'];
  final privateKey = json['privateKey'];
  server
    ..password = password is String ? password : ''
    ..privateKey = privateKey is String ? privateKey : ''
    ..passphrase = '';
  return server;
}

Future<String> encryptServers(List<ServerProfile> servers, String password) async {
  final plain = Uint8List.fromList(utf8.encode(jsonEncode({
    'servers': [for (final s in servers) _serverToJson(s)],
  })));
  final salt = _randomBytes(16);
  final nonce = _randomBytes(12);
  final data = await Isolate.run(() => _encrypt(password, salt, nonce, backupIterations, plain));
  return const JsonEncoder.withIndent('  ').convert({
    'format': backupFormat,
    'version': backupVersion,
    'kdf': 'pbkdf2-sha256',
    'iterations': backupIterations,
    'salt': base64Encode(salt),
    'nonce': base64Encode(nonce),
    'data': base64Encode(data),
  });
}

Future<List<ServerProfile>> decryptServers(String fileText, String password) async {
  final notBackup = BackupException('File không phải bản export của TapShell.');
  final Uint8List salt;
  final Uint8List nonce;
  final Uint8List data;
  final int iterations;
  try {
    final json = jsonDecode(fileText.trim());
    if (json is! Map || json['format'] != backupFormat || json['kdf'] != 'pbkdf2-sha256') throw notBackup;
    if (json['version'] != backupVersion) {
      throw BackupException('File export từ phiên bản TapShell khác, chưa đọc được.');
    }
    final iter = json['iterations'];
    if (iter is! int || iter < 10000 || iter > 5000000) throw notBackup;
    iterations = iter;
    salt = base64Decode(json['salt'] as String);
    nonce = base64Decode(json['nonce'] as String);
    data = base64Decode(json['data'] as String);
    if (salt.length < 8 || nonce.length != 12 || data.length < 16) throw notBackup;
  } on BackupException {
    rethrow;
  } on Object {
    throw notBackup;
  }
  final plain = await Isolate.run(() => _decrypt(password, salt, nonce, iterations, data));
  if (plain == null) throw BackupException('Sai mật khẩu file hoặc file bị hỏng.');
  try {
    final json = jsonDecode(utf8.decode(plain));
    final list = (json as Map)['servers'] as List;
    final servers = [
      for (final item in list) ?_serverFromJson(item),
    ];
    if (servers.isEmpty) throw BackupException('File không có server nào.');
    return servers;
  } on BackupException {
    rethrow;
  } on Object {
    throw notBackup;
  }
}
