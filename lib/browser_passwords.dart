import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'browser_password_csv.dart';
import 'native_dialog.dart';

typedef BrowserLogin = ({String id, String site, String username});

const _credentials = MethodChannel('clear_download/browser_passwords');

Future<List<BrowserLogin>> loadBrowserLogins() async {
  final records = await _credentials.invokeListMethod<Map>('list') ?? [];
  return [
    for (final record in records)
      (
        id: record['id'] as String,
        site: record['site'] as String,
        username: record['username'] as String,
      ),
  ]..sort((a, b) {
    final siteOrder = a.site.compareTo(b.site);
    return siteOrder == 0 ? a.username.compareTo(b.username) : siteOrder;
  });
}

/// Stores a site login in the platform credential store.
Future<void> saveBrowserLogin({
  required String site,
  required String username,
  required String password,
}) async {
  await _credentials.invokeMethod<void>('save', {
    'id': _newLoginId(),
    'site': site,
    'username': username,
    'password': password,
  });
}

String _newLoginId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

String? _origin(String input) {
  final value = input.trim();
  if (value.isEmpty || value.contains(RegExp(r'\s'))) return null;
  final uri = Uri.tryParse(value.contains('://') ? value : 'https://$value');
  if (uri == null ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      (uri.scheme != 'https' && uri.scheme != 'http')) {
    return null;
  }
  final origin = uri.origin;
  return origin.length <= 256 ? origin : null;
}

class BrowserPasswordsPage extends StatefulWidget {
  const BrowserPasswordsPage({
    super.key,
    this.siteRequest = 0,
    this.requestedSite,
  });

  final int siteRequest;
  final String? requestedSite;

  @override
  State<BrowserPasswordsPage> createState() => _BrowserPasswordsPageState();
}

class _BrowserPasswordsPageState extends State<BrowserPasswordsPage> {
  List<BrowserLogin> _entries = [];
  final _search = TextEditingController();
  late String? _site = _origin(widget.requestedSite ?? '');
  String _query = '';
  bool _loading = true;
  bool _loadFailed = false;
  bool _importing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant BrowserPasswordsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.siteRequest != widget.siteRequest) {
      _site = _origin(widget.requestedSite ?? '');
      _query = '';
      _search.clear();
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final entries = await loadBrowserLogins();
      if (mounted) setState(() => _entries = entries);
    } on PlatformException {
      if (mounted) setState(() => _loadFailed = true);
    } on MissingPluginException {
      if (mounted) setState(() => _loadFailed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openEditor([BrowserLogin? login]) async {
    final saved = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (_) =>
          _LoginDialog(login: login, entries: _entries, site: _site),
    );
    if (mounted && saved == true) await _load();
  }

  Future<void> _showImportOptions() async {
    final choice = await showAppDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (context) => WindowAlertDialog(
        title: const Text('导入旧密码'),
        content: const Text(
          '选择以前导出的密码 CSV 文件。'
          '文件里含有明文密码，导入完成后可删除文件。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'import'),
            child: const Text('选择 CSV'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (choice == 'import') await _importPasswords();
  }

  Future<void> _importPasswords() async {
    setState(() => _importing = true);
    try {
      const picker = r"""
Add-Type -AssemblyName System.Windows.Forms
$dialog = New-Object System.Windows.Forms.OpenFileDialog
$dialog.Filter = 'CSV (*.csv)|*.csv'
if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
  [Console]::Out.Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dialog.FileName)))
}
""";
      final selected = await Process.run('powershell.exe', [
        '-NoProfile',
        '-STA',
        '-Command',
        picker,
      ]);
      if (selected.exitCode != 0) throw const FileSystemException();
      final path = (selected.stdout as String).trim();
      if (!mounted || path.isEmpty) return;
      final file = File(utf8.decode(base64Decode(path)));
      if (await file.length() > 8 * 1024 * 1024) {
        _notice('CSV 文件超过 8 MB');
        return;
      }
      final rows = readBrowserPasswordCsv(await file.readAsString());
      if (rows.isEmpty) throw const FormatException();
      final columns = rows.first
          .map((value) => value.trim().toLowerCase())
          .toList();
      final urlIndex = columns.indexOf('url');
      final userIndex = columns.indexOf('username');
      final passwordIndex = columns.indexOf('password');
      if (urlIndex < 0 || userIndex < 0 || passwordIndex < 0) {
        throw const FormatException();
      }
      final known = {
        for (final entry in _entries) (entry.site, entry.username),
      };
      final lastIndex = max(urlIndex, max(userIndex, passwordIndex));
      var imported = 0;
      var skipped = 0;
      var failed = 0;
      for (final row in rows.skip(1)) {
        if (!mounted) return;
        if (row.length <= lastIndex) {
          failed++;
          continue;
        }
        final site = _origin(row[urlIndex]);
        final username = row[userIndex].trim();
        final password = row[passwordIndex];
        if (site == null ||
            username.length > 513 ||
            password.isEmpty ||
            utf8.encode(password).length > 2560) {
          failed++;
          continue;
        }
        final key = (site, username);
        if (known.contains(key)) {
          skipped++;
          continue;
        }
        try {
          await _credentials.invokeMethod<void>('save', {
            'id': _newLoginId(),
            'site': site,
            'username': username,
            'password': password,
          });
          known.add(key);
          imported++;
        } on PlatformException {
          failed++;
        }
      }
      if (!mounted) return;
      await _load();
      _notice('导入 $imported 条，跳过重复 $skipped 条，失败 $failed 条');
    } on FormatException {
      _notice('请选用 Chromium 导出的密码 CSV 文件');
    } on FileSystemException {
      _notice('无法读取密码文件，请重试');
    } on ProcessException {
      _notice('无法打开文件选择器，请重试');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _delete(BrowserLogin login) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => WindowAlertDialog(
        title: const Text('删除已保存的密码？'),
        content: Text('${login.site}\n${login.username}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      await _credentials.invokeMethod<void>('delete', {'id': login.id});
      if (mounted) await _load();
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法删除密码，请重试')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final visible = _entries
        .where(
          (login) =>
              (_site == null || login.site == _site) &&
              (login.site.toLowerCase().contains(_query) ||
                  login.username.toLowerCase().contains(_query)),
        )
        .toList();
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 900),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                runSpacing: 8,
                spacing: 12,
                children: [
                  Text(
                    '密码管理',
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _loading || _loadFailed || _importing
                            ? null
                            : _openEditor,
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('添加密码'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _loading || _loadFailed || _importing
                            ? null
                            : _showImportOptions,
                        icon: const Icon(
                          Icons.file_download_outlined,
                          size: 18,
                        ),
                        label: const Text('导入旧密码'),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '密码保存在此设备，可按站点或账号搜索。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _search,
                onChanged: (value) =>
                    setState(() => _query = value.trim().toLowerCase()),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '搜索站点或账号',
                  prefixIcon: const Icon(Icons.search),
                  filled: true,
                  fillColor: colors.surface,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              if (_site case final site?)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: InputChip(
                      avatar: const Icon(Icons.language, size: 16),
                      label: Text(site, overflow: TextOverflow.ellipsis),
                      deleteButtonTooltipMessage: '显示所有站点',
                      onDeleted: () => setState(() => _site = null),
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              Expanded(
                child: _loading || _importing
                    ? const Center(child: CircularProgressIndicator())
                    : _loadFailed
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text('无法读取 Windows 凭据'),
                            TextButton(
                              onPressed: _load,
                              child: const Text('重试'),
                            ),
                          ],
                        ),
                      )
                    : visible.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _query.isEmpty
                                  ? Icons.lock_outline
                                  : Icons.search_off,
                              size: 36,
                              color: colors.onSurfaceVariant,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              _query.isNotEmpty
                                  ? '没有匹配的密码'
                                  : _site != null
                                  ? '当前站点还没有保存的密码'
                                  : '还没有保存的密码',
                            ),
                          ],
                        ),
                      )
                    : ListView.separated(
                        itemCount: visible.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final login = visible[index];
                          return Material(
                            color: colors.surface,
                            borderRadius: BorderRadius.circular(12),
                            clipBehavior: Clip.antiAlias,
                            child: ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 6,
                              ),
                              leading: Container(
                                width: 40,
                                height: 40,
                                decoration: BoxDecoration(
                                  color: const Color(0xfff0e9f8),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                padding: const EdgeInsets.all(9),
                                child: _PasswordSiteIcon(site: login.site),
                              ),
                              title: Text(
                                login.site,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              subtitle: Text(
                                login.username.isEmpty
                                    ? '未保存账号'
                                    : login.username,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onTap: () => _openEditor(login),
                              trailing: Theme(
                                data: theme.copyWith(
                                  hoverColor: const Color(0xfff1eafa),
                                  focusColor: const Color(0xffeee5f8),
                                  splashColor: const Color(0xffe7daf5),
                                ),
                                child: PopupMenuButton<String>(
                                  tooltip: '密码操作',
                                  color: Colors.white,
                                  surfaceTintColor: Colors.transparent,
                                  shadowColor: const Color(0x243b254f),
                                  elevation: 6,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(14),
                                    side: const BorderSide(
                                      color: Color(0xffe8e1ef),
                                    ),
                                  ),
                                  onSelected: (action) {
                                    if (action == 'edit') {
                                      _openEditor(login);
                                    } else {
                                      _delete(login);
                                    }
                                  },
                                  itemBuilder: (_) => const [
                                    PopupMenuItem(
                                      value: 'edit',
                                      child: Row(
                                        children: [
                                          Icon(
                                            Icons.edit_outlined,
                                            size: 18,
                                            color: Color(0xff6441aa),
                                          ),
                                          SizedBox(width: 12),
                                          Text(
                                            '查看或编辑',
                                            style: TextStyle(
                                              color: Color(0xff32283d),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    PopupMenuItem(
                                      value: 'delete',
                                      child: Row(
                                        children: [
                                          Icon(
                                            Icons.delete_outline,
                                            size: 18,
                                            color: Color(0xffae3545),
                                          ),
                                          SizedBox(width: 12),
                                          Text(
                                            '删除',
                                            style: TextStyle(
                                              color: Color(0xffae3545),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LoginDialog extends StatefulWidget {
  const _LoginDialog({required this.login, required this.entries, this.site});

  final BrowserLogin? login;
  final List<BrowserLogin> entries;
  final String? site;

  @override
  State<_LoginDialog> createState() => _LoginDialogState();
}

class _LoginDialogState extends State<_LoginDialog> {
  final _form = GlobalKey<FormState>();
  late final _site = TextEditingController(
    text: widget.login?.site ?? widget.site,
  );
  late final _username = TextEditingController(text: widget.login?.username);
  final _password = TextEditingController();
  bool _loading = false;
  bool _readFailed = false;
  bool _saving = false;
  bool _revealed = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    final login = widget.login;
    if (login != null) _read(login);
  }

  Future<void> _read(BrowserLogin login) async {
    _loading = true;
    try {
      final value = await _credentials.invokeMethod<String>('read', {
        'id': login.id,
      });
      if (mounted) _password.text = value ?? '';
    } on PlatformException {
      if (mounted) _readFailed = true;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _site.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !_form.currentState!.validate()) return;
    final site = _origin(_site.text)!;
    final username = _username.text.trim();
    if (widget.entries.any(
      (entry) =>
          entry.id != widget.login?.id &&
          entry.site == site &&
          entry.username == username,
    )) {
      setState(() => _message = '此站点已保存同一账号，请编辑已有记录');
      return;
    }
    setState(() {
      _saving = true;
      _message = null;
    });
    try {
      final id = widget.login?.id ?? _newLoginId();
      await _credentials.invokeMethod<void>('save', {
        'id': id,
        'site': site,
        'username': username,
        'password': _password.text,
      });
      if (mounted) Navigator.pop(context, true);
    } on PlatformException {
      if (mounted) setState(() => _message = '无法保存密码，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _copyPassword() async {
    if (_password.text.isEmpty) return;
    try {
      await Clipboard.setData(ClipboardData(text: _password.text));
      if (mounted) setState(() => _message = '密码已复制到系统剪贴板');
    } on PlatformException {
      if (mounted) setState(() => _message = '无法复制密码');
    }
  }

  @override
  Widget build(BuildContext context) {
    final canEdit = !_loading && !_readFailed && !_saving;
    return PopScope(
      canPop: !_saving,
      child: WindowAlertDialog(
        canClose: !_saving,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
        contentPadding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
        actionsPadding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xfff0e9f8),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(Icons.key_outlined, color: Color(0xff6441aa)),
            ),
            const SizedBox(width: 12),
            Expanded(child: Text(widget.login == null ? '添加密码' : '查看或编辑密码')),
          ],
        ),
        scrollable: true,
        content: SizedBox(
          width: 460,
          child: Form(
            key: _form,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextFormField(
                  controller: _site,
                  enabled: canEdit,
                  autofocus: widget.login == null,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.language_outlined),
                    labelText: '站点',
                    hintText: 'https://example.com',
                  ),
                  validator: (value) {
                    final origin = _origin(value ?? '');
                    return origin == null ? '请输入有效的 HTTP 或 HTTPS 网址' : null;
                  },
                ),
                const SizedBox(height: 18),
                TextFormField(
                  controller: _username,
                  enabled: canEdit,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.person_outline),
                    labelText: '账号（可选）',
                  ),
                  validator: (value) {
                    final username = (value ?? '').trim();
                    return username.length > 513 ? '账号最多 513 个字符' : null;
                  },
                ),
                const SizedBox(height: 18),
                TextFormField(
                  controller: _password,
                  enabled: canEdit,
                  obscureText: !_revealed,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.lock_outline),
                    labelText: '密码',
                    suffixIcon: IconButton(
                      tooltip: _revealed ? '隐藏密码' : '显示密码',
                      onPressed: canEdit
                          ? () => setState(() => _revealed = !_revealed)
                          : null,
                      icon: Icon(
                        _revealed ? Icons.visibility_off : Icons.visibility,
                      ),
                    ),
                  ),
                  validator: (value) {
                    final password = value ?? '';
                    if (password.isEmpty) return '请输入密码';
                    if (utf8.encode(password).length > 2560) return '密码过长';
                    return null;
                  },
                ),
                if (_loading)
                  const LinearProgressIndicator()
                else if (_readFailed)
                  const Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: Text('无法读取密码，请关闭后重试'),
                  ),
                if (widget.login != null && canEdit)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: _copyPassword,
                      icon: const Icon(Icons.copy_outlined, size: 16),
                      label: const Text('复制密码'),
                    ),
                  ),
                if (_message case final message?)
                  Semantics(liveRegion: true, child: Text(message)),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: canEdit ? _save : null,
            child: Text(_saving ? '正在保存…' : '保存'),
          ),
        ],
      ),
    );
  }
}

class _PasswordSiteIcon extends StatefulWidget {
  const _PasswordSiteIcon({required this.site});
  final String site;

  @override
  State<_PasswordSiteIcon> createState() => _PasswordSiteIconState();
}

class _PasswordSiteIconState extends State<_PasswordSiteIcon> {
  static final _cache = <String, Future<Uint8List?>>{};
  late Future<Uint8List?> _icon = _load();

  Future<Uint8List?> _load() {
    final origin = _origin(widget.site);
    if (origin == null) return Future.value();
    if (_cache.length >= 128) _cache.remove(_cache.keys.first);
    return _cache.putIfAbsent(origin, () async {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 4);
      try {
        final request = await client
            .getUrl(Uri.parse(origin).resolve('/favicon.ico'))
            .timeout(const Duration(seconds: 4));
        final response = await request.close().timeout(
          const Duration(seconds: 4),
        );
        if (response.statusCode != 200 || response.contentLength > 262144)
          return null;
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response.timeout(
          const Duration(seconds: 4),
        )) {
          if (bytes.length + chunk.length > 262144) return null;
          bytes.add(chunk);
        }
        return bytes.length == 0 ? null : bytes.takeBytes();
      } on Exception {
        return null;
      } finally {
        client.close(force: true);
      }
    });
  }

  @override
  void didUpdateWidget(covariant _PasswordSiteIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.site != widget.site) _icon = _load();
  }

  Widget _fallback() => Image.asset(
    'assets/red-pony-swallow.png',
    width: 22,
    height: 22,
    excludeFromSemantics: true,
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _icon,
    builder: (context, snapshot) {
      final bytes = snapshot.data;
      if (snapshot.connectionState != ConnectionState.done || bytes == null) {
        return _fallback();
      }
      return Image.memory(
        bytes,
        width: 22,
        height: 22,
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) => _fallback(),
      );
    },
  );
}
