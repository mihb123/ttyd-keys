import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

const defaultStartupCommand = 'tmux new -A -s mobile';
const defaultHost = 'remote-ocl.mihb.site';

enum ServerSwitcher { sidebar, tabs }

enum ServerKind { ttyd, ssh }

class ServerProfile {
  ServerProfile({
    required this.id,
    this.kind = ServerKind.ttyd,
    this.name = '',
    required this.host,
    this.port = 22,
    required this.username,
    this.password = '',
    this.privateKey = '',
    this.passphrase = '',
    this.hostKey = '',
    this.startupCommand = defaultStartupCommand,
  });

  final String id;
  ServerKind kind;
  String name;
  String host;
  int port;
  String username;
  String password;
  String privateKey;
  String passphrase;
  String hostKey;
  String startupCommand;

  String get label => name.trim().isNotEmpty ? name.trim() : host;

  String get address => kind == ServerKind.ssh && port != 22 ? '$username@$host:$port' : '$username@$host';

  bool get hasCredentials => switch (kind) {
        ServerKind.ttyd => password.isNotEmpty,
        ServerKind.ssh => password.isNotEmpty || privateKey.trim().isNotEmpty,
      };

  Map<String, Object?> toJson() => {
        'id': id,
        'kind': kind.name,
        'name': name,
        'host': host,
        'port': port,
        'username': username,
        'hostKey': hostKey,
        'startupCommand': startupCommand,
      };

  static ServerProfile? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final host = json['host'];
    final username = json['username'];
    if (id is! String || id.isEmpty || host is! String || username is! String) return null;
    final kind = ServerKind.values.asNameMap()[json['kind']] ?? ServerKind.ttyd;
    final rawPort = json['port'];
    final port = rawPort is int && rawPort >= 1 && rawPort <= 65535 ? rawPort : 22;
    final name = json['name'];
    final hostKey = json['hostKey'];
    final startup = json['startupCommand'];
    return ServerProfile(
      id: id,
      kind: kind,
      name: name is String ? name : '',
      host: host,
      port: port,
      username: username,
      hostKey: hostKey is String ? hostKey : '',
      startupCommand: startup is String ? startup : defaultStartupCommand,
    );
  }
}

class Settings {
  Settings({
    this.fontSize = 14,
    this.serverSwitcher = ServerSwitcher.sidebar,
    this.showSecondKeyRow = true,
    Set<String>? hiddenKeyBarKeys,
    List<ServerProfile>? servers,
    this.activeServerId,
  })  : hiddenKeyBarKeys = Set<String>.from(hiddenKeyBarKeys ?? const <String>{}),
        servers = servers ?? <ServerProfile>[];

  double fontSize;
  ServerSwitcher serverSwitcher;
  bool showSecondKeyRow;
  Set<String> hiddenKeyBarKeys;
  List<ServerProfile> servers;
  String? activeServerId;

  static const _secure = FlutterSecureStorage();

  static String _passwordKey(String id) => 'password.$id';
  static String _privateKeyKey(String id) => 'privateKey.$id';
  static String _passphraseKey(String id) => 'passphrase.$id';

  static String newServerId() => DateTime.now().microsecondsSinceEpoch.toRadixString(36);

  ServerProfile? serverById(String? id) {
    if (id == null) return null;
    for (final s in servers) {
      if (s.id == id) return s;
    }
    return null;
  }

  ServerProfile? get activeServer => serverById(activeServerId) ?? servers.firstOrNull;

  bool get hasAnyPassword => servers.any((s) => s.hasCredentials);

  static Future<String> _readSecure(String key) async {
    try {
      return await _secure.read(key: key) ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<void> _writeOrDeleteSecure(String key, String value) async {
    try {
      if (value.isNotEmpty) {
        await _secure.write(key: key, value: value);
      } else {
        await _secure.delete(key: key);
      }
    } catch (_) {}
  }

  static Future<void> _deleteSecure(String key) async {
    try {
      await _secure.delete(key: key);
    } catch (_) {}
  }

  static Future<Settings> load() async {
    final p = await SharedPreferences.getInstance();
    final s = Settings(
      fontSize: p.getDouble('fontSize') ?? 14,
      serverSwitcher: ServerSwitcher.values.asNameMap()[p.getString('serverSwitcher')] ?? ServerSwitcher.sidebar,
      showSecondKeyRow: p.getBool('showSecondKeyRow') ?? p.getBool('showKeyBar') ?? true,
      hiddenKeyBarKeys: (p.getStringList('hiddenKeyBarKeys') ?? const <String>[]).toSet(),
      activeServerId: p.getString('activeServerId'),
    );
    final raw = p.getString('servers');
    if (raw != null) {
      try {
        final list = jsonDecode(raw);
        if (list is List) {
          for (final item in list) {
            final server = ServerProfile.fromJson(item);
            if (server != null) s.servers.add(server);
          }
        }
      } catch (_) {}
      for (final server in s.servers) {
        server.password = await _readSecure(_passwordKey(server.id));
        server.privateKey = await _readSecure(_privateKeyKey(server.id));
        server.passphrase = await _readSecure(_passphraseKey(server.id));
      }
    } else {
      await s._migrateSingleHost(p);
    }
    return s;
  }

  Future<void> _migrateSingleHost(SharedPreferences p) async {
    final username = p.getString('username') ?? '';
    if (username.isNotEmpty) {
      final server = ServerProfile(
        id: newServerId(),
        host: p.getString('host') ?? defaultHost,
        username: username,
        password: (p.getBool('rememberPassword') ?? false) ? await _readSecure('password') : '',
        startupCommand: p.getString('startupCommand') ?? defaultStartupCommand,
      );
      servers.add(server);
      activeServerId = server.id;
    }
    await save();
    for (final key in const ['host', 'username', 'rememberPassword', 'startupCommand']) {
      await p.remove(key);
    }
    await _deleteSecure('password');
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setDouble('fontSize', fontSize);
    await p.setString('serverSwitcher', serverSwitcher.name);
    await p.setBool('showSecondKeyRow', showSecondKeyRow);
    await p.remove('showKeyBar');
    await p.setStringList('hiddenKeyBarKeys', hiddenKeyBarKeys.toList()..sort());
    await p.setString('servers', jsonEncode([for (final s in servers) s.toJson()]));
    final active = activeServerId;
    if (active != null && serverById(active) != null) {
      await p.setString('activeServerId', active);
    } else {
      await p.remove('activeServerId');
    }
    for (final s in servers) {
      await _writeOrDeleteSecure(_passwordKey(s.id), s.password);
      await _writeOrDeleteSecure(_privateKeyKey(s.id), s.privateKey);
      await _writeOrDeleteSecure(_passphraseKey(s.id), s.passphrase);
    }
  }

  Future<void> removeServer(String id) async {
    servers.removeWhere((s) => s.id == id);
    if (activeServerId == id) activeServerId = servers.firstOrNull?.id;
    await _deleteSecure(_passwordKey(id));
    await _deleteSecure(_privateKeyKey(id));
    await _deleteSecure(_passphraseKey(id));
    await save();
  }

  Future<void> forgetPassword(ServerProfile server) async {
    server.password = '';
    server.privateKey = '';
    server.passphrase = '';
    await _deleteSecure(_passwordKey(server.id));
    await _deleteSecure(_privateKeyKey(server.id));
    await _deleteSecure(_passphraseKey(server.id));
  }

  Future<void> forgetAllPasswords() async {
    for (final s in servers) {
      await forgetPassword(s);
    }
  }
}
