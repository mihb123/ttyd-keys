import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'server_backup_ui.dart';
import 'settings.dart';
import 'ssh_client.dart';
import 'terminal_screen.dart';
import 'ttyd_client.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = await Settings.load();
  runApp(TtydKeysApp(settings: settings));
}

class TtydKeysApp extends StatelessWidget {
  const TtydKeysApp({super.key, required this.settings});

  final Settings settings;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TapShell',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: const Color(0xFF3B82F6), brightness: Brightness.dark),
      home: settings.hasAnyPassword
          ? TerminalScreen(settings: settings, lockOnStart: true)
          : LoginScreen(settings: settings, server: settings.activeServer),
    );
  }
}

class LoginResult {
  const LoginResult({required this.profile, this.session});

  final ServerProfile profile;
  final TtydSession? session;
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({
    super.key,
    required this.settings,
    this.server,
    this.error,
    this.isRoot = true,
  });

  final Settings settings;
  final ServerProfile? server;
  final String? error;
  final bool isRoot;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  static const _maxPrivateKeyBytes = 64 * 1024;

  late ServerKind _kind = widget.server?.kind ?? ServerKind.ttyd;
  late final _name = TextEditingController(text: widget.server?.name ?? '');
  late final _host = TextEditingController(
    text: widget.server?.host ?? (widget.settings.servers.isEmpty ? defaultHost : ''),
  );
  late final _port = TextEditingController(text: '${widget.server?.port ?? 22}');
  late final _user = TextEditingController(text: widget.server?.username ?? '');
  late final _pass = TextEditingController(text: widget.server?.password ?? '');
  late final _privateKey = TextEditingController(text: widget.server?.privateKey ?? '');
  late final _passphrase = TextEditingController(text: widget.server?.passphrase ?? '');
  late final _startup = TextEditingController(text: widget.server?.startupCommand ?? defaultStartupCommand);
  late String? _error = widget.error;
  String? _banner;
  bool _busy = false;

  void _onKindChanged(ServerKind next) {
    if (next == _kind) return;
    setState(() {
      _kind = next;
      _error = null;
      if (next == ServerKind.ssh && _host.text.trim() == defaultHost) {
        _host.clear();
      }
    });
  }

  (String, String) _splitHostPort(String rawHost, String rawPort) {
    var h = normalizeHost(rawHost);
    var p = rawPort.trim();
    if (h.startsWith('[')) {
      final end = h.indexOf(']');
      if (end > 0) {
        final after = h.substring(end + 1);
        h = h.substring(1, end);
        if (after.startsWith(':') && after.length > 1) {
          p = after.substring(1);
        }
      }
    } else {
      final firstColon = h.indexOf(':');
      if (firstColon > 0 && firstColon == h.lastIndexOf(':')) {
        final maybePort = h.substring(firstColon + 1);
        if (maybePort.isNotEmpty) p = maybePort;
        h = h.substring(0, firstColon);
      }
    }
    return (h, p);
  }

  Future<void> _pickPrivateKeyFile() async {
    try {
      final file = await FilePicker.pickFile(type: FileType.any);
      if (file == null || !mounted) return;
      final knownLength = file.lengthSync() ?? await file.length();
      if (knownLength != null && knownLength > _maxPrivateKeyBytes) {
        setState(() => _error = 'File không phải private key.');
        return;
      }
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      if (bytes.length > _maxPrivateKeyBytes) {
        setState(() => _error = 'File không phải private key.');
        return;
      }
      final String content;
      try {
        content = utf8.decode(bytes);
      } on FormatException {
        setState(() => _error = 'File không phải private key.');
        return;
      }
      if (!content.contains('PRIVATE KEY')) {
        setState(() => _error = 'File không phải private key.');
        return;
      }
      _privateKey.text = content.trim();
      setState(() => _error = null);
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Không đọc được file: $e');
    }
  }

  Future<void> _submit() async {
    if (_kind == ServerKind.ssh) {
      await _submitSsh();
    } else {
      await _submitTtyd();
    }
  }

  Future<void> _submitTtyd() async {
    final s = widget.settings;
    final editing = widget.server;
    final name = _name.text.trim();
    final host = normalizeHost(_host.text);
    final username = _user.text.trim();
    final password = _pass.text;
    final startupCommand = _startup.text;

    if (host.isEmpty || username.isEmpty || password.isEmpty) {
      setState(() => _error = 'Nhập đủ host, username, mật khẩu.');
      return;
    }

    final duplicate = s.servers.any(
      (item) =>
          item.id != editing?.id &&
          item.kind == ServerKind.ttyd &&
          item.host.toLowerCase() == host.toLowerCase() &&
          item.username == username,
    );
    if (duplicate) {
      setState(() => _error = 'Server này đã có trong danh sách.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session = await login(host, username, password);
      final ServerProfile profile;
      if (editing != null) {
        editing
          ..kind = ServerKind.ttyd
          ..name = name
          ..host = host
          ..port = 22
          ..username = username
          ..password = password
          ..privateKey = ''
          ..passphrase = ''
          ..hostKey = ''
          ..startupCommand = startupCommand;
        profile = editing;
      } else {
        profile = ServerProfile(
          id: Settings.newServerId(),
          kind: ServerKind.ttyd,
          name: name,
          host: host,
          username: username,
          password: password,
          startupCommand: startupCommand,
        );
        s.servers.add(profile);
      }
      s.activeServerId = profile.id;
      await s.save();
      if (!mounted) return;
      if (widget.isRoot) {
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => TerminalScreen(settings: s, initialSession: session)),
        );
      } else {
        Navigator.of(context).pop(LoginResult(profile: profile, session: session));
      }
    } on AuthException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Lỗi: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submitSsh() async {
    final s = widget.settings;
    final editing = widget.server;
    final name = _name.text.trim();
    final (host, portText) = _splitHostPort(_host.text, _port.text);
    final port = int.tryParse(portText);
    final username = _user.text.trim();
    final password = _pass.text;
    final privateKey = _privateKey.text.trim();
    final passphrase = _passphrase.text;
    final startupCommand = _startup.text;

    if (host.isEmpty || username.isEmpty) {
      setState(() => _error = 'Nhập đủ host và username.');
      return;
    }
    if (port == null || port < 1 || port > 65535) {
      setState(() => _error = 'Port phải từ 1 đến 65535.');
      return;
    }
    final duplicate = s.servers.any(
      (item) =>
          item.id != editing?.id &&
          item.kind == ServerKind.ssh &&
          item.host.toLowerCase() == host.toLowerCase() &&
          item.port == port &&
          item.username == username,
    );
    if (duplicate) {
      setState(() => _error = 'Server này đã có trong danh sách.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _banner = null;
    });
    try {
      var hostKey = '';
      final testConn = await SshConnection.open(
        host: host,
        port: port,
        username: username,
        password: password,
        privateKey: privateKey,
        passphrase: passphrase,
        knownHostKey: '',
        onNewHostKey: (fp) => hostKey = fp,
        columns: 80,
        rows: 24,
        onText: (_) {},
        onBanner: (text) {
          if (mounted) setState(() => _banner = text.trim());
        },
      );
      await testConn.close();

      final ServerProfile profile;
      if (editing != null) {
        editing
          ..kind = ServerKind.ssh
          ..name = name
          ..host = host
          ..port = port
          ..username = username
          ..password = password
          ..privateKey = privateKey
          ..passphrase = passphrase
          ..hostKey = hostKey
          ..startupCommand = startupCommand;
        profile = editing;
      } else {
        profile = ServerProfile(
          id: Settings.newServerId(),
          kind: ServerKind.ssh,
          name: name,
          host: host,
          port: port,
          username: username,
          password: password,
          privateKey: privateKey,
          passphrase: passphrase,
          hostKey: hostKey,
          startupCommand: startupCommand,
        );
        s.servers.add(profile);
      }
      s.activeServerId = profile.id;
      await s.save();
      if (!mounted) return;
      if (widget.isRoot) {
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => TerminalScreen(settings: s)),
        );
      } else {
        Navigator.of(context).pop(LoginResult(profile: profile));
      }
    } on AuthException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Lỗi: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _host.dispose();
    _port.dispose();
    _user.dispose();
    _pass.dispose();
    _privateKey.dispose();
    _passphrase.dispose();
    _startup.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.server != null;
    final isSsh = _kind == ServerKind.ssh;
    final submitLabel = isEdit && widget.server!.hasCredentials ? 'Lưu' : (isSsh ? 'Kết nối' : 'Đăng nhập');
    final form = _scrollPage(
              AutofillGroup(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.isRoot) ...[
                      Text(
                        isEdit ? (isSsh ? 'Kết nối' : 'Đăng nhập') : 'Terminal',
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 16),
                    ],
                    SegmentedButton<ServerKind>(
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(value: ServerKind.ttyd, label: Text('ttyd')),
                        ButtonSegment(value: ServerKind.ssh, label: Text('SSH')),
                      ],
                      selected: {_kind},
                      onSelectionChanged: _busy ? null : (selected) => _onKindChanged(selected.first),
                    ),
                    const SizedBox(height: 12),
                    if (_error != null) ...[
                      Text(_error!, style: const TextStyle(color: Color(0xFFF87171))),
                      const SizedBox(height: 12),
                    ],
                    TextField(
                      controller: _name,
                      decoration: const InputDecoration(
                        labelText: 'Tên hiển thị (tuỳ chọn)',
                        hintText: 'vd: VPS công ty',
                        floatingLabelBehavior: FloatingLabelBehavior.always,
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _host,
                      decoration: InputDecoration(
                        labelText: isSsh ? 'Host / IP' : 'Host',
                        hintText: isSsh ? 'vd: 203.0.113.10' : 'vd: ttyd.example.com',
                        helperText: isSsh
                            ? 'IP hoặc tên miền máy chủ SSH'
                            : 'Tên miền trang ttyd, dán cả link https://… cũng được',
                        floatingLabelBehavior: FloatingLabelBehavior.always,
                        border: const OutlineInputBorder(),
                      ),
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                    ),
                    if (isSsh) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: _port,
                        decoration: const InputDecoration(
                          labelText: 'Port',
                          hintText: 'vd: 22',
                          floatingLabelBehavior: FloatingLabelBehavior.always,
                          border: OutlineInputBorder(),
                        ),
                        keyboardType: TextInputType.number,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      controller: _user,
                      decoration: InputDecoration(
                        labelText: 'Username',
                        hintText: isSsh ? 'vd: root' : 'vd: admin',
                        floatingLabelBehavior: FloatingLabelBehavior.always,
                        border: const OutlineInputBorder(),
                      ),
                      autofillHints: const [AutofillHints.username],
                      autocorrect: false,
                      textCapitalization: TextCapitalization.none,
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _pass,
                      decoration: InputDecoration(
                        labelText: isSsh ? 'Mật khẩu (tuỳ chọn)' : 'Mật khẩu',
                        hintText: isSsh ? 'Bỏ trống nếu dùng private key hoặc Tailscale' : 'Mật khẩu đăng nhập ttyd',
                        floatingLabelBehavior: FloatingLabelBehavior.always,
                        border: const OutlineInputBorder(),
                      ),
                      autofillHints: const [AutofillHints.password],
                      obscureText: true,
                      onSubmitted: isSsh ? null : (_) => _submit(),
                    ),
                    if (isSsh) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: _privateKey,
                        minLines: 3,
                        maxLines: 6,
                        style: const TextStyle(fontFamily: terminalFontFamily, fontSize: 12),
                        autocorrect: false,
                        enableSuggestions: false,
                        decoration: const InputDecoration(
                          labelText: 'Private key (tuỳ chọn)',
                          hintText: '-----BEGIN OPENSSH PRIVATE KEY-----…',
                          helperText: 'Dán nội dung key hoặc bấm Chọn file. Tailscale SSH thì để trống mật khẩu và key.',
                          helperMaxLines: 2,
                          floatingLabelBehavior: FloatingLabelBehavior.always,
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 8),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _privateKey,
                        builder: (context, value, _) => Row(
                          children: [
                            OutlinedButton.icon(
                              onPressed: _busy ? null : _pickPrivateKeyFile,
                              icon: const Icon(Icons.upload_file, size: 18),
                              label: const Text('Chọn file'),
                            ),
                            if (value.text.isNotEmpty) ...[
                              const SizedBox(width: 8),
                              TextButton(
                                onPressed: _busy ? null : _privateKey.clear,
                                child: const Text('Xoá'),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _passphrase,
                        decoration: const InputDecoration(
                          labelText: 'Passphrase của key (tuỳ chọn)',
                          hintText: 'Bỏ trống nếu key không có passphrase',
                          floatingLabelBehavior: FloatingLabelBehavior.always,
                          border: OutlineInputBorder(),
                        ),
                        obscureText: true,
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      controller: _startup,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: 'Lệnh tự chạy khi kết nối',
                        hintText: 'vd: tmux new -A -s main',
                        floatingLabelBehavior: FloatingLabelBehavior.always,
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: (_) => _submit(),
                    ),
                    if (isSsh && _banner != null && _banner!.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      _AuthBannerBox(text: _banner!),
                    ],
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: _busy ? null : _submit,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: _busy
                            ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                            : Text(submitLabel),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Builder(
                      builder: (buttonContext) => TextButton.icon(
                        onPressed: _busy ? null : () => _exportForm(buttonContext),
                        icon: const Icon(Icons.ios_share, size: 18),
                        label: const Text('Export thông tin server này'),
                      ),
                    ),
                  ],
                ),
              ),
    );
    if (isEdit) {
      return Scaffold(
        appBar: widget.isRoot ? null : AppBar(title: const Text('Sửa server')),
        body: SafeArea(child: form),
      );
    }
    const tabs = TabBar(tabs: [Tab(text: 'Nhập tay'), Tab(text: 'Import')]);
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: widget.isRoot ? null : AppBar(title: const Text('Thêm server'), bottom: tabs),
        body: SafeArea(
          child: Column(
            children: [
              if (widget.isRoot) tabs,
              Expanded(
                child: TabBarView(
                  children: [
                    form,
                    _scrollPage(ImportServersTab(settings: widget.settings, onImported: _onImported)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _scrollPage(Widget child) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 360), child: child),
        ),
      );

  void _onImported(List<ServerProfile> imported) {
    if (widget.isRoot) {
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => TerminalScreen(settings: widget.settings)),
      );
    } else {
      Navigator.of(context).pop(LoginResult(profile: imported.first));
    }
  }

  Future<void> _exportForm(BuildContext buttonContext) async {
    final editing = widget.server;
    final isSsh = _kind == ServerKind.ssh;
    final String host;
    var port = 22;
    if (isSsh) {
      final (h, p) = _splitHostPort(_host.text, _port.text);
      host = h;
      port = int.tryParse(p) ?? 22;
    } else {
      host = normalizeHost(_host.text);
    }
    final username = _user.text.trim();
    if (host.isEmpty || username.isEmpty) {
      setState(() => _error = 'Nhập host và username trước khi export.');
      return;
    }
    setState(() => _error = null);
    final sameTarget = editing != null &&
        editing.kind == _kind &&
        editing.host.toLowerCase() == host.toLowerCase() &&
        editing.port == port;
    await exportServers(buttonContext, [
      ServerProfile(
        id: editing?.id ?? Settings.newServerId(),
        kind: _kind,
        name: _name.text.trim(),
        host: host,
        port: port,
        username: username,
        password: _pass.text,
        privateKey: isSsh ? _privateKey.text.trim() : '',
        hostKey: isSsh && sameTarget ? editing.hostKey : '',
        startupCommand: _startup.text,
      ),
    ]);
  }
}

Future<void> openLink(BuildContext context, String url) async {
  final messenger = ScaffoldMessenger.of(context);
  var opened = false;
  try {
    opened = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  } catch (_) {}
  if (opened) return;
  await Clipboard.setData(ClipboardData(text: url));
  messenger.showSnackBar(const SnackBar(content: Text('Không mở được link, đã sao chép vào clipboard.')));
}

Future<void> copyLink(BuildContext context, String url) async {
  final messenger = ScaffoldMessenger.of(context);
  await Clipboard.setData(ClipboardData(text: url));
  messenger.showSnackBar(const SnackBar(content: Text('Đã sao chép link.')));
}

void showLogin(BuildContext context, Settings settings, {ServerProfile? server, String? error}) {
  SystemChannels.textInput.invokeMethod('TextInput.hide');
  Navigator.of(context).pushReplacement(
    MaterialPageRoute(builder: (_) => LoginScreen(settings: settings, server: server, error: error)),
  );
}

class _AuthBannerBox extends StatelessWidget {
  const _AuthBannerBox({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final url = firstUrl(text);
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Tin nhắn từ server', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 4),
          SelectableText(text, style: TextStyle(color: scheme.onSecondaryContainer)),
          if (url != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton.tonalIcon(
                  onPressed: () => openLink(context, url),
                  icon: const Icon(Icons.open_in_new, size: 18),
                  label: const Text('Mở link'),
                ),
                const SizedBox(width: 8),
                TextButton(onPressed: () => copyLink(context, url), child: const Text('Sao chép')),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
