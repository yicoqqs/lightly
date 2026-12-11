import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'browser_site_data.dart';
import 'floating_dialog.dart';

class BrowserPrivacySettingsDialog extends StatefulWidget {
  const BrowserPrivacySettingsDialog({
    super.key,
    required this.channel,
    required this.tabId,
    required this.cookies,
  });

  final MethodChannel channel;
  final int tabId;
  final bool cookies;

  @override
  State<BrowserPrivacySettingsDialog> createState() =>
      _BrowserPrivacySettingsDialogState();
}

class _BrowserPrivacySettingsDialogState
    extends State<BrowserPrivacySettingsDialog> {
  final _site = TextEditingController();
  Map<String, Object?>? _settings;
  bool _working = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _site.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final settings = await widget.channel.invokeMapMethod<String, Object?>(
        'privacyPreferences',
        {'id': widget.tabId},
      );
      if (mounted) setState(() => _settings = settings ?? {});
    } on PlatformException {
      if (mounted) setState(() => _settings = {});
    } on MissingPluginException {
      if (mounted) setState(() => _settings = {});
    }
  }

  Future<void> _save(String method, Map<String, Object> arguments) async {
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await widget.channel.invokeMethod<void>(method, {
        'id': widget.tabId,
        ...arguments,
      });
      if (mounted && method == 'setCookieException') _site.clear();
      if (mounted) await _load();
    } on PlatformException {
      if (mounted) setState(() => _error = '无法保存此设置');
    } on MissingPluginException {
      if (mounted) setState(() => _error = '当前版本无法保存此设置');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  void _addSite() {
    final origin = siteDataOrigin(_site.text);
    if (origin == null) {
      setState(() => _error = '请输入有效的 HTTP 或 HTTPS 网址');
      return;
    }
    _save('setCookieException', {'site': origin.origin});
  }

  @override
  Widget build(BuildContext context) {
    final key = widget.cookies ? 'blockThirdParty' : 'httpsOnly';
    final writable = widget.cookies ? 'cookieWritable' : 'httpsWritable';
    final enabled = _settings?[key] as bool?;
    final canEdit = !_working && _settings?[writable] == true;
    final balanced = widget.cookies
        ? null
        : _settings?['httpsBalanced'] as bool?;
    final canEditBalanced =
        !_working && _settings?['httpsBalancedWritable'] == true;
    final canEditExceptions =
        !_working && _settings?['exceptionsWritable'] == true;
    final exceptions =
        (_settings?['cookieExceptions'] as List?)?.whereType<String>().toList()
          ?..sort();
    return WindowAlertDialog(
      scrollable: true,
      title: Text(widget.cookies ? '第三方 Cookie' : '安全'),
      content: SizedBox(
        width: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_settings == null || _working) const LinearProgressIndicator(),
            if (_settings != null && enabled == null && balanced == null)
              const Text('当前浏览器内核未提供这项设置。'),
            if (enabled != null)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(widget.cookies ? '阻止第三方 Cookie' : '始终优先使用 HTTPS'),
                subtitle: Text(
                  widget.cookies
                      ? '限制其他网站在当前页面读取或保存 Cookie'
                      : '优先尝试加密连接，回退到 HTTP 前提示',
                ),
                value: enabled,
                onChanged: canEdit
                    ? (value) => _save('setPrivacyPreference', {
                        'key': key,
                        'enabled': value,
                      })
                    : null,
              ),
            if (balanced != null)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('HTTPS 优先（平衡模式）'),
                subtitle: const Text('使用内核的平衡模式优先尝试 HTTPS'),
                value: balanced,
                onChanged: canEditBalanced
                    ? (value) => _save('setPrivacyPreference', {
                        'key': 'httpsBalanced',
                        'enabled': value,
                      })
                    : null,
              ),
            if (widget.cookies && exceptions != null) ...[
              const Divider(),
              const Text('允许第三方 Cookie 的网站'),
              if (exceptions.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 10),
                  child: Text('尚未添加例外'),
                ),
              for (final site in exceptions)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(site),
                  trailing: IconButton(
                    tooltip: '移除 $site',
                    onPressed: canEditExceptions
                        ? () => _save('removeCookieException', {'site': site})
                        : null,
                    icon: const Icon(Icons.delete_outline),
                  ),
                ),
              TextField(
                controller: _site,
                enabled: canEditExceptions,
                decoration: const InputDecoration(labelText: '网站地址'),
                onSubmitted: (_) => _addSite(),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: canEditExceptions ? _addSite : null,
                  child: const Text('添加例外'),
                ),
              ),
            ],
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _working ? null : () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
