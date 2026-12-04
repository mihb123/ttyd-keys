import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import 'server_backup.dart';
import 'settings.dart';
import 'terminal_screen.dart' show terminalFontFamily;

const _errorColor = Color(0xFFF87171);
const _maxBackupBytes = 1024 * 1024;

String _safeFileName(String name) {
  final cleaned = name.replaceAll(RegExp(r'[^a-zA-Z0-9._-]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
  return cleaned.isEmpty ? 'server' : cleaned;
}

String _backupFileName(List<ServerProfile> servers) {
  if (servers.length == 1) return 'tapshell-${_safeFileName(servers.first.label)}.tapshell.json';
  final now = DateTime.now();
  final date = '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}';
  return 'tapshell-servers-$date.tapshell.json';
}

bool isSameServer(ServerProfile a, ServerProfile b) =>
    a.kind == b.kind &&
    a.host.toLowerCase() == b.host.toLowerCase() &&
    (a.kind == ServerKind.ttyd || a.port == b.port) &&
    a.username == b.username;

Future<void> exportServers(BuildContext context, List<ServerProfile> servers) async {
  if (servers.isEmpty) return;
  final box = context.findRenderObject() as RenderBox?;
  final origin = box != null && box.hasSize ? box.localToGlobal(Offset.zero) & box.size : null;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final password = await showDialog<String>(
    context: context,
    builder: (_) => _ExportPasswordDialog(count: servers.length),
  );
  if (password == null) return;
  Directory? dir;
  try {
    final text = await encryptServers(servers, password);
    dir = await Directory.systemTemp.createTemp('tapshell-export');
    final file = File('${dir.path}/${_backupFileName(servers)}');
    await file.writeAsString(text, flush: true);
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: 'application/json')],
        subject: 'TapShell: ${servers.length == 1 ? servers.first.label : '${servers.length} server'}',
        sharePositionOrigin: origin,
      ),
    );
  } on Object catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text('Không export được: $e')));
  } finally {
    if (dir != null) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  }
}

class _ExportPasswordDialog extends StatefulWidget {
  const _ExportPasswordDialog({required this.count});

  final int count;

  @override
  State<_ExportPasswordDialog> createState() => _ExportPasswordDialogState();
}

class _ExportPasswordDialogState extends State<_ExportPasswordDialog> {
  final _pass = TextEditingController();
  final _confirm = TextEditingController();
  String? _error;

  void _submit() {
    if (_pass.text.length < minBackupPasswordLength) {
      setState(() => _error = 'Mật khẩu file tối thiểu $minBackupPasswordLength ký tự.');
      return;
    }
    if (_pass.text != _confirm.text) {
      setState(() => _error = 'Hai lần nhập mật khẩu không khớp.');
      return;
    }
    Navigator.of(context).pop(_pass.text);
  }

  @override
  void dispose() {
    _pass.dispose();
    _confirm.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.count == 1 ? 'Export server' : 'Export ${widget.count} server'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'File chứa mật khẩu và private key (không gồm passphrase), được mã hoá bằng mật khẩu này. '
              'Quên mật khẩu thì không mở được file.',
            ),
            const SizedBox(height: 12),
            if (_error != null) ...[
              Text(_error!, style: const TextStyle(color: _errorColor)),
              const SizedBox(height: 8),
            ],
            TextField(
              controller: _pass,
              autofocus: true,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Mật khẩu file',
                hintText: 'Tối thiểu $minBackupPasswordLength ký tự',
                floatingLabelBehavior: FloatingLabelBehavior.always,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _confirm,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Nhập lại mật khẩu file',
                floatingLabelBehavior: FloatingLabelBehavior.always,
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Huỷ')),
        FilledButton(onPressed: _submit, child: const Text('Export')),
      ],
    );
  }
}

class ImportServersTab extends StatefulWidget {
  const ImportServersTab({super.key, required this.settings, required this.onImported});

  final Settings settings;
  final void Function(List<ServerProfile> imported) onImported;

  @override
  State<ImportServersTab> createState() => _ImportServersTabState();
}

class _ImportServersTabState extends State<ImportServersTab> {
  final _content = TextEditingController();
  final _pass = TextEditingController();
  String? _fileName;
  String? _fileText;
  String? _error;
  bool _busy = false;
  List<ServerProfile>? _found;
  final Set<int> _selected = {};

  bool _exists(ServerProfile server) => widget.settings.servers.any((s) => isSameServer(s, server));

  Future<void> _pickFile() async {
    try {
      final file = await FilePicker.pickFile(type: FileType.any);
      if (file == null || !mounted) return;
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      if (bytes.length > _maxBackupBytes) {
        setState(() => _error = 'File quá lớn, không phải bản export của TapShell.');
        return;
      }
      setState(() {
        _fileName = file.name;
        _fileText = utf8.decode(bytes, allowMalformed: true);
        _content.clear();
        _found = null;
        _error = null;
      });
    } on Object catch (e) {
      if (mounted) setState(() => _error = 'Không đọc được file: $e');
    }
  }

  Future<void> _decrypt() async {
    final text = _fileText ?? _content.text;
    if (text.trim().isEmpty) {
      setState(() => _error = 'Chọn file export hoặc dán nội dung file.');
      return;
    }
    if (_pass.text.isEmpty) {
      setState(() => _error = 'Nhập mật khẩu file.');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
      _found = null;
    });
    try {
      final servers = await decryptServers(text, _pass.text);
      if (!mounted) return;
      final seen = <ServerProfile>[];
      setState(() {
        _found = servers;
        _selected.clear();
        for (var i = 0; i < servers.length; i++) {
          final duplicate = _exists(servers[i]) || seen.any((s) => isSameServer(s, servers[i]));
          seen.add(servers[i]);
          if (!duplicate) _selected.add(i);
        }
      });
    } on BackupException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _error = 'Lỗi: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final found = _found;
    if (found == null || _selected.isEmpty) return;
    final s = widget.settings;
    final imported = [
      for (var i = 0; i < found.length; i++)
        if (_selected.contains(i)) found[i],
    ];
    setState(() => _busy = true);
    s.servers.addAll(imported);
    s.activeServerId = imported.first.id;
    await s.save();
    if (!mounted) return;
    setState(() => _busy = false);
    widget.onImported(imported);
  }

  @override
  void dispose() {
    _content.dispose();
    _pass.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final found = _found;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_error != null) ...[
          Text(_error!, style: const TextStyle(color: _errorColor)),
          const SizedBox(height: 12),
        ],
        OutlinedButton.icon(
          onPressed: _busy ? null : _pickFile,
          icon: const Icon(Icons.upload_file, size: 18),
          label: Text(_fileName == null ? 'Chọn file export' : 'Đã chọn: $_fileName'),
        ),
        if (_fileName == null) ...[
          const SizedBox(height: 12),
          TextField(
            controller: _content,
            minLines: 3,
            maxLines: 6,
            style: const TextStyle(fontFamily: terminalFontFamily, fontSize: 12),
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              labelText: '…hoặc dán nội dung file',
              hintText: '{"format":"tapshell-servers", …}',
              floatingLabelBehavior: FloatingLabelBehavior.always,
              border: OutlineInputBorder(),
            ),
            onChanged: (_) {
              if (_found != null) setState(() => _found = null);
            },
          ),
        ] else
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                        _fileName = null;
                        _fileText = null;
                        _found = null;
                      }),
              child: const Text('Bỏ file, dán nội dung thay thế'),
            ),
          ),
        const SizedBox(height: 12),
        TextField(
          controller: _pass,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: 'Mật khẩu file',
            hintText: 'Mật khẩu đã đặt khi export',
            floatingLabelBehavior: FloatingLabelBehavior.always,
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => _decrypt(),
        ),
        const SizedBox(height: 16),
        if (found == null)
          FilledButton(
            onPressed: _busy ? null : _decrypt,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: _busy
                  ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('Giải mã'),
            ),
          )
        else ...[
          Text('Tìm thấy ${found.length} server', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 4),
          for (var i = 0; i < found.length; i++)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _selected.contains(i),
              onChanged: _busy
                  ? null
                  : (v) => setState(() => v == true ? _selected.add(i) : _selected.remove(i)),
              title: Text(found[i].label, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                '${found[i].kind == ServerKind.ssh ? 'SSH' : 'ttyd'} · ${found[i].address}'
                '${_exists(found[i]) ? ' · đã có' : ''}',
                overflow: TextOverflow.ellipsis,
              ),
            ),
          const SizedBox(height: 4),
          Text(
            'Key có passphrase thì cần nhập lại passphrase (Sửa server) sau khi import.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy || _selected.isEmpty ? null : _import,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Text('Import (${_selected.length})'),
            ),
          ),
        ],
      ],
    );
  }
}
