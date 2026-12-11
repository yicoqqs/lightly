import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'browser_permission_overview.dart';
import 'native_dialog.dart';

Uri? siteDataOrigin(String input) {
  final value = input.trim();
  if (value.isEmpty || value.contains(RegExp(r'\s'))) return null;
  final url = Uri.tryParse(value.contains('://') ? value : 'https://$value');
  if (url == null ||
      (url.scheme != 'https' && url.scheme != 'http') ||
      url.host.isEmpty ||
      url.userInfo.isNotEmpty) {
    return null;
  }
  return Uri.tryParse(url.origin);
}

class BrowserSiteDataDialog extends StatefulWidget {
  const BrowserSiteDataDialog({
    super.key,
    required this.channel,
    required this.tabId,
    required this.visitedUrls,
    this.onOpenAdvanced,
    this.currentOrigin,
    this.clearOnly = false,
    this.connection,
  });

  final MethodChannel channel;
  final int tabId;
  final Iterable<String> visitedUrls;
  final VoidCallback? onOpenAdvanced;
  final Uri? currentOrigin;
  final bool clearOnly;
  final String? connection;

  @override
  State<BrowserSiteDataDialog> createState() => _BrowserSiteDataDialogState();
}

class _BrowserSiteDataDialogState extends State<BrowserSiteDataDialog> {
  final _search = TextEditingController();
  final _sites = <String, Uri>{};
  Set<String> _cookieHosts = {};
  bool _loadingSites = true;
  bool _working = false;
  Uri? _selected;
  Map<String, String>? _permissions;
  String? _status;
  Map<String, Object?>? _audioInput;
  List<String>? _cookieExceptions;
  bool _cookieExceptionsWritable = false;

  @override
  void initState() {
    super.initState();
    if (widget.currentOrigin case final origin?) {
      _selected = origin;
      _readPermissions(origin);
      _loadAudioInput();
      _readCookieExceptions();
      return;
    }
    for (final address in widget.visitedUrls) {
      final origin = siteDataOrigin(address);
      if (origin != null) _sites[origin.origin] = origin;
    }
    _loadSites();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Map<String, Object?> _arguments([Uri? origin]) => {
    'id': widget.tabId,
    if (origin != null) 'origin': origin.origin,
  };

  Future<void> _loadSites() async {
    try {
      final hosts = await widget.channel.invokeListMethod<String>(
        'siteCookieHosts',
        _arguments(),
      );
      if (!mounted) return;
      setState(() {
        _cookieHosts = hosts?.toSet() ?? {};
        final knownHosts = _sites.values.map((site) => site.host).toSet();
        for (final host in _cookieHosts.difference(knownHosts)) {
          final origin = Uri(scheme: 'https', host: host);
          _sites[origin.origin] = origin;
        }
        _loadingSites = false;
      });
    } on PlatformException {
      if (mounted)
        setState(() {
          _loadingSites = false;
          _status = '无法读取 Cookie 网站列表';
        });
    } on MissingPluginException {
      if (mounted)
        setState(() {
          _loadingSites = false;
          _status = '当前版本无法读取 Cookie 网站列表';
        });
    }
  }

  Future<void> _select(Uri origin) async {
    setState(() {
      _selected = origin;
      _status = null;
      _permissions = null;
    });
    if (widget.clearOnly) {
      await _clear(origin);
    } else {
      await _readPermissions(origin);
    }
  }

  Future<void> _readPermissions(Uri origin) async {
    try {
      final values = await widget.channel.invokeMapMethod<String, String>(
        'sitePermissions',
        _arguments(origin),
      );
      if (mounted && _selected == origin) {
        setState(() => _permissions = values ?? {});
      }
    } on PlatformException {
      if (mounted && _selected == origin) {
        setState(() => _permissions = {});
      }
    } on MissingPluginException {
      if (mounted && _selected == origin) {
        setState(() => _permissions = {});
      }
    }
  }

  Future<bool> _request(String method, Uri origin) async {
    try {
      await widget.channel.invokeMethod<void>(method, _arguments(origin));
      return true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> _readCookieExceptions() async {
    Map<String, Object?>? settings;
    try {
      settings = await widget.channel.invokeMapMethod<String, Object?>(
        'privacyPreferences',
        _arguments(),
      );
    } on PlatformException {
      // Leave the controls unavailable if the rule list could not be read.
    } on MissingPluginException {
      // Older builds do not expose the preference list.
    }
    if (mounted) {
      setState(() {
        _cookieExceptions = (settings?['cookieExceptions'] as List?)
            ?.whereType<String>()
            .toList();
        _cookieExceptionsWritable = settings?['exceptionsWritable'] == true;
      });
    }
  }

  Future<void> _toggleCookieException(Uri origin, String? existing) async {
    setState(() {
      _working = true;
      _status = null;
    });
    try {
      await widget.channel.invokeMethod<void>(
        existing == null ? 'setCookieException' : 'removeCookieException',
        {..._arguments(), 'site': existing ?? origin.origin},
      );
      if (mounted) await _readCookieExceptions();
    } on PlatformException {
      if (mounted) setState(() => _status = '无法更新此网站的 Cookie 例外');
    } on MissingPluginException {
      if (mounted) setState(() => _status = '当前版本无法更新 Cookie 例外');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Widget _cookieExceptionTile(Uri origin) {
    final rules = _cookieExceptions;
    final existing = rules?.where((pattern) {
      if (pattern.contains('*')) return false;
      return siteDataOrigin(pattern)?.origin == origin.origin;
    }).firstOrNull;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('第三方 Cookie 例外'),
      subtitle: Text(
        rules == null
            ? '无法读取例外规则'
            : existing == null
            ? '此网址未单独设置允许例外'
            : '此网址已单独允许第三方 Cookie',
      ),
      trailing: TextButton(
        onPressed: _working || !_cookieExceptionsWritable || rules == null
            ? null
            : () => _toggleCookieException(origin, existing),
        child: Text(existing == null ? '添加允许例外' : '移除例外'),
      ),
    );
  }

  Future<void> _clear(Uri origin) async {
    var storage = true;
    var cookies = true;
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => WindowAlertDialog(
          scrollable: true,
          title: const Text('清除这个网站的数据？'),
          content: SizedBox(
            width: 410,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(origin.origin),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Cookie'),
                  subtitle: Text('清除 ${origin.host} 的 Cookie，可能会退出网站登录'),
                  value: cookies,
                  onChanged: (checked) =>
                      update(() => cookies = checked == true),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('本地存储和离线数据'),
                  subtitle: const Text('清除此网址的本地存储、数据库和离线缓存'),
                  value: storage,
                  onChanged: (checked) =>
                      update(() => storage = checked == true),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: storage || cookies
                  ? () => Navigator.pop(context, true)
                  : null,
              child: const Text('清除数据'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() => _working = true);
    final selections = [
      if (storage) ('clearSiteStorage', '本地存储和离线数据'),
      if (cookies) ('clearSiteCookies', 'Cookie'),
    ];
    final results = await Future.wait([
      for (final (method, _) in selections) _request(method, origin),
    ]);
    if (!mounted) return;
    final failed = [
      for (var i = 0; i < results.length; i++)
        if (!results[i]) selections[i].$2,
    ];
    setState(() {
      _working = false;
      if (cookies && results.last) _cookieHosts.remove(origin.host);
      _status = failed.isEmpty ? '已清除此网站所选的数据' : '未能清除：${failed.join('、')}';
    });
  }

  Future<void> _setPermission(
    Uri origin,
    String permission,
    String value,
  ) async {
    setState(() {
      _working = true;
      _status = null;
    });
    try {
      await widget.channel.invokeMethod<void>('setSitePermission', {
        ..._arguments(origin),
        'permission': permission,
        'value': value,
      });
      if (mounted) await _readPermissions(origin);
    } on PlatformException {
      if (mounted) setState(() => _status = '无法更新网站权限');
    } on MissingPluginException {
      if (mounted) setState(() => _status = '当前版本无法更新网站权限');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _loadAudioInput() async {
    Map<String, Object?>? input;
    try {
      input = await widget.channel.invokeMapMethod<String, Object?>(
        'defaultAudioInput',
        _arguments(),
      );
    } on PlatformException {
      // Keep the browser test available when Windows device details are unavailable.
    } on MissingPluginException {
      // Older builds may not provide Windows device details.
    }
    if (mounted) setState(() => _audioInput = input ?? {});
  }

  Future<void> _openWindowsSoundSettings() async {
    try {
      await widget.channel.invokeMethod<void>(
        'openWindowsSoundSettings',
        _arguments(),
      );
    } on PlatformException {
      if (mounted) setState(() => _status = '请手动打开 Windows 设置 → 系统 → 声音。');
    } on MissingPluginException {
      if (mounted) setState(() => _status = '请手动打开 Windows 设置 → 系统 → 声音。');
    }
  }

  Future<void> _testMicrophone(Uri origin) async {
    setState(() {
      _working = true;
      _status = '正在检测麦克风…';
    });
    String? result;
    try {
      result = await widget.channel
          .invokeMethod<String>('testSiteMicrophone', _arguments(origin))
          .timeout(const Duration(seconds: 12), onTimeout: () => 'Timeout');
    } on PlatformException {
      result = 'DiagnosticError';
    } on MissingPluginException {
      result = 'DiagnosticError';
    }
    if (!mounted) return;
    setState(() {
      _working = false;
      _status = switch (result?.split(':').first) {
        'NotFoundError' => '未找到浏览器可用的麦克风。请接入麦克风，并在 Windows 声音设置中选择正确的输入设备。',
        'NotAllowedError' ||
        'PermissionDeniedError' => '麦克风访问被拒绝。请检查本站权限，以及 Windows 是否允许桌面应用访问麦克风。',
        'NotReadableError' ||
        'TrackStartError' ||
        'AbortError' => '麦克风无法启动。请在 Windows 声音设置中测试输入，或关闭正在独占麦克风的程序后重试。',
        'SecurityError' => '当前页面的安全限制阻止了麦克风采集。',
        'ok' => '麦克风打开成功。如果语音搜索仍失败，请检查网站的语音识别功能。',
        'PermissionRequired' => '请先将此网站的麦克风权限设为允许。',
        'Timeout' => '麦克风请求超时，内核没有返回结果。',
        'OriginChanged' => '网页已切换或不是 HTTPS，请在目标网页重新检测。',
        'MediaUnavailable' => '当前页面无法使用麦克风采集接口。',
        'DiagnosticError' || null => '无法运行麦克风检测。',
        _ => '麦克风未打开：$result',
      };
    });
    await _loadAudioInput();
  }

  Future<void> _resetPermissions(Uri origin) async {
    setState(() => _working = true);
    final done = await _request('resetSitePermissions', origin);
    if (done && mounted) await _readPermissions(origin);
    if (!mounted) return;
    setState(() {
      _working = false;
      _status = done ? '已重置网站权限' : '无法重置网站权限';
    });
  }

  Widget _websiteList() {
    final query = _search.text.trim().toLowerCase();
    final direct = siteDataOrigin(query);
    final sites =
        _sites.values
            .where((site) => site.origin.toLowerCase().contains(query))
            .toList()
          ..sort((a, b) {
            final order = a.host.compareTo(b.host);
            return order == 0 ? a.origin.compareTo(b.origin) : order;
          });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _search,
          decoration: const InputDecoration(
            prefixIcon: Icon(Icons.search),
            labelText: '搜索网站或输入网址',
          ),
          onChanged: (_) => setState(() {}),
          onSubmitted: (value) {
            final origin = siteDataOrigin(value);
            if (origin != null) _select(origin);
          },
        ),
        const SizedBox(height: 8),
        if (!widget.clearOnly)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              icon: const Icon(Icons.shield_outlined),
              label: const Text('网站权限总览'),
              onPressed: () => showAppDialog<void>(
                context: context,
                useRootNavigator: false,
                builder: (_) => BrowserPermissionOverview(
                  channel: widget.channel,
                  tabId: widget.tabId,
                ),
              ),
            ),
          ),
        const Text('显示有 Cookie 的网站和浏览历史中出现的网站。'),
        if (_loadingSites) const LinearProgressIndicator(),
        if (direct != null && !_sites.containsKey(direct.origin))
          ListTile(
            leading: const Icon(Icons.language),
            title: Text('管理 ${direct.origin}'),
            onTap: () => _select(direct),
          ),
        Expanded(
          child: sites.isEmpty
              ? const Center(child: Text('没有匹配的网站'))
              : ListView.builder(
                  itemCount: sites.length,
                  itemBuilder: (_, index) {
                    final site = sites[index];
                    return ListTile(
                      title: Text(site.host),
                      subtitle: Text(
                        _cookieHosts.contains(site.host)
                            ? '${site.origin} · Cookie'
                            : site.origin,
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => _select(site),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _websiteDetails(Uri origin) {
    if (widget.clearOnly) {
      return ListView(
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(origin.origin),
            trailing: FilledButton(
              onPressed: _working ? null : () => _clear(origin),
              child: const Text('清除网站数据'),
            ),
          ),
          if (_working) const LinearProgressIndicator(),
        ],
      );
    }
    const labels = {
      'camera': '摄像头',
      'microphone': '麦克风',
      'location': '位置',
      'popups': '弹出式窗口',
    };
    const values = {'allow': '允许', 'block': '阻止', 'ask': '询问', 'default': '默认'};
    return ListView(
      children: [
        Text(origin.origin, style: Theme.of(context).textTheme.titleMedium),
        if (widget.currentOrigin == origin)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              widget.connection == 'encrypted'
                  ? Icons.lock_outline
                  : Icons.info_outline,
            ),
            title: Text(switch (widget.connection) {
              'encrypted' => '连接已加密',
              'unencrypted' => '连接未加密（HTTP）',
              'warning' => '连接存在安全问题',
              _ => '无法确认连接状态',
            }),
          ),
        const SizedBox(height: 8),
        if (widget.currentOrigin == origin)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(switch (_audioInput?['status']) {
              'present' => 'Windows 默认输入：${_audioInput?['name'] ?? '已检测到设备'}',
              'missing' => 'Windows 没有默认输入设备',
              _ =>
                _audioInput == null
                    ? '正在读取 Windows 默认输入…'
                    : '无法读取 Windows 默认输入设备',
            }),
          ),
        if (_working || _permissions == null) const LinearProgressIndicator(),
        for (final entry in labels.entries)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(entry.value),
            trailing: PopupMenuButton<String>(
              enabled:
                  !_working && _permissions?.containsKey(entry.key) == true,
              tooltip: '修改${entry.value}权限',
              position: PopupMenuPosition.under,
              offset: const Offset(0, 4),
              constraints: const BoxConstraints(minWidth: 160),
              color: Theme.of(context).colorScheme.surface,
              surfaceTintColor: Colors.transparent,
              elevation: 4,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
              ),
              onSelected: (value) => _setPermission(origin, entry.key, value),
              itemBuilder: (_) => [
                for (final (value, label) in const [
                  ('allow', '允许'),
                  ('block', '阻止'),
                  ('default', '恢复默认'),
                ])
                  CheckedPopupMenuItem<String>(
                    value: value,
                    checked: _permissions?[entry.key] == value,
                    child: Text(label),
                  ),
              ],
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(values[_permissions?[entry.key]] ?? '—'),
                  const Icon(Icons.arrow_drop_down),
                ],
              ),
            ),
          ),
        if (widget.currentOrigin == origin) _cookieExceptionTile(origin),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            if (widget.currentOrigin == origin && origin.scheme == 'https')
              OutlinedButton.icon(
                onPressed: _working ? null : () => _testMicrophone(origin),
                icon: const Icon(Icons.mic_none),
                label: const Text('检测麦克风'),
              ),
            if (widget.currentOrigin == origin)
              TextButton(
                onPressed: _openWindowsSoundSettings,
                child: const Text('打开 Windows 声音设置'),
              ),
            OutlinedButton(
              onPressed: _working ? null : () => _resetPermissions(origin),
              child: const Text('重置权限'),
            ),
            FilledButton(
              onPressed: _working ? null : () => _clear(origin),
              child: const Text('清除网站数据'),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    return WindowAlertDialog(
      title: Row(
        children: [
          if (selected != null && widget.currentOrigin == null)
            IconButton(
              tooltip: '返回网站列表',
              onPressed: _working
                  ? null
                  : () => setState(() {
                      _selected = null;
                      _status = null;
                    }),
              icon: const Icon(Icons.arrow_back),
            ),
          Flexible(
            child: Text(
              widget.currentOrigin != null
                  ? '当前网站'
                  : widget.clearOnly
                  ? '按网站清除浏览数据'
                  : selected == null
                  ? '网站数据管理'
                  : '网站数据与权限',
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 540,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: selected == null
                  ? _websiteList()
                  : _websiteDetails(selected),
            ),
            if (_status != null)
              Semantics(liveRegion: true, child: Text(_status!)),
          ],
        ),
      ),
      actions: [
        if (widget.onOpenAdvanced != null)
          TextButton(
            onPressed: _working ? null : widget.onOpenAdvanced,
            child: const Text('更多网站设置'),
          ),
        TextButton(
          onPressed: _working ? null : () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
