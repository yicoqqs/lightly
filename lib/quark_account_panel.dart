import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'download_engine.dart';
import 'quark_login_platform.dart';
import 'quark_share.dart';
import 'transfer_format.dart';

class QuarkAccountPanel extends StatefulWidget {
  const QuarkAccountPanel({
    super.key,
    required this.engine,
    required this.onBrowse,
  });

  final DownloadEngine engine;
  final VoidCallback onBrowse;

  @override
  State<QuarkAccountPanel> createState() => _QuarkAccountPanelState();
}

class _QuarkAccountPanelState extends State<QuarkAccountPanel> {
  late final _platform = QuarkLoginPlatform(widget.engine);
  late Future<String?> _account = _platform.account();
  late Future<QuarkQuota?> _quota = _loadQuota(_account);

  Future<QuarkQuota?> _loadQuota(Future<String?> account) async {
    try {
      if (await account == null) return null;
      final cookie = await _platform.previewCookie();
      if (cookie == null || cookie.isEmpty) return null;
      final client = QuarkShareClient(cookie: cookie);
      try {
        return await client.quota();
      } finally {
        client.close();
      }
    } catch (_) {
      return null;
    }
  }

  Future<void> _connect() async {
    final account = await showDialog<String>(
      context: context,
      useRootNavigator: false,
      barrierDismissible: false,
      builder: (_) => _QuarkConnectionDialog(platform: _platform),
    );
    if (mounted && account != null) {
      setState(() {
        _account = Future.value(account);
        _quota = _loadQuota(_account);
      });
    }
  }

  void _disconnect() {
    setState(() {
      _account = _platform.clear().then((_) => null);
      _quota = _loadQuota(_account);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows && !Platform.isAndroid) {
      return const Center(child: Text('此平台暂未接入夸克账号'));
    }
    return Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: 540,
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: FutureBuilder<String?>(
              future: _account,
              builder: (context, snapshot) {
                final loading =
                    snapshot.connectionState != ConnectionState.done;
                final account = snapshot.data;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('夸克网盘', style: Theme.of(context).textTheme.titleLarge),
                    const SizedBox(height: 8),
                    Text(
                      loading
                          ? '正在读取本机账号…'
                          : snapshot.hasError
                          ? '无法读取或更新本机账号'
                          : account == null
                          ? '未连接'
                          : '已连接 · $account',
                    ),
                    if (!loading && account != null) ...[
                      const SizedBox(height: 12),
                      FutureBuilder<QuarkQuota?>(
                        future: _quota,
                        builder: (context, snapshot) {
                          if (snapshot.connectionState !=
                              ConnectionState.done) {
                            return const Text('正在读取网盘容量…');
                          }
                          final quota = snapshot.data;
                          if (quota == null) {
                            return Row(
                              children: [
                                const Flexible(child: Text('暂时无法读取网盘容量')),
                                TextButton(
                                  onPressed: () => setState(
                                    () => _quota = _loadQuota(_account),
                                  ),
                                  child: const Text('重试'),
                                ),
                              ],
                            );
                          }
                          final used = formatTransferBytes(quota.used);
                          final total = formatTransferBytes(quota.total);
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text('已使用 $used / 总容量 $total'),
                              const SizedBox(height: 7),
                              LinearProgressIndicator(
                                value: (quota.used / quota.total)
                                    .clamp(0.0, 1.0)
                                    .toDouble(),
                                minHeight: 6,
                                borderRadius: BorderRadius.circular(3),
                                semanticsLabel: '夸克网盘容量使用进度',
                              ),
                            ],
                          );
                        },
                      ),
                    ],
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 8,
                      children: [
                        if (account != null && Platform.isWindows)
                          FilledButton.icon(
                            onPressed: loading ? null : widget.onBrowse,
                            icon: const Icon(Icons.folder_open_outlined),
                            label: const Text('浏览网盘文件'),
                          ),
                        if (account == null)
                          FilledButton(
                            onPressed: loading ? null : _connect,
                            child: const Text('连接夸克账号'),
                          )
                        else
                          FilledButton.tonal(
                            onPressed: loading ? null : _connect,
                            child: const Text('更新登录会话'),
                          ),
                        if (account != null || snapshot.hasError)
                          OutlinedButton(
                            onPressed: loading ? null : _disconnect,
                            child: const Text('断开连接'),
                          ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _QuarkConnectionDialog extends StatefulWidget {
  const _QuarkConnectionDialog({required this.platform});

  final QuarkLoginPlatform platform;

  @override
  State<_QuarkConnectionDialog> createState() => _QuarkConnectionDialogState();
}

class _QuarkConnectionDialogState extends State<_QuarkConnectionDialog> {
  final _cookie = TextEditingController();
  final _client = QuarkShareClient();
  bool _saving = false;
  bool _manual = false;
  String? _error;

  @override
  void dispose() {
    _client.close();
    _cookie.dispose();
    super.dispose();
  }

  Future<void> _openEmbedded() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final cookie = await widget.platform.openBrowser();
      if (cookie != null && mounted) await _saveCookie(cookie);
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(
        () => _error = switch (error.code) {
          'runtime_unavailable' when Platform.isWindows =>
            '内嵌浏览器不可用，请重新安装轻完整版。',
          'runtime_unavailable' => '系统 WebView 不可用，请在系统设置启用或更新。',
          _ => '无法打开夸克登录窗口，请重试。',
        },
      );
    } on MissingPluginException {
      if (mounted) setState(() => _error = '当前版本缺少内嵌浏览器组件。');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final cookie = _cookie.text.trim().replaceFirst(
      RegExp(r'^cookie:\s*', caseSensitive: false),
      '',
    );
    if (cookie.length > 16384 ||
        !cookie.contains('=') ||
        RegExp(r'[^\x20-\x7e]').hasMatch(cookie)) {
      setState(() => _error = '请粘贴完整的单行 Cookie 请求头');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    await _saveCookie(cookie);
  }

  Future<void> _saveCookie(String cookie) async {
    try {
      final name = await _client.accountNickname(cookie);
      if (!mounted) return;
      final saved = await widget.platform.save(name, cookie);
      if (mounted) Navigator.pop(context, saved);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = error is QuarkShareException
            ? error.message
            : error is StateError
            ? error.message.toString()
            : '无法验证或保存夸克会话，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('连接夸克账号'),
    content: SizedBox(
      width: 500,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _manual ? '粘贴夸克官网请求头中的 Cookie。' : '在应用内打开夸克官网。登录成功后，会话将自动验证并加密保存。',
          ),
          if (_manual)
            TextField(
              controller: _cookie,
              enabled: !_saving,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              decoration: const InputDecoration(labelText: 'Cookie'),
              onSubmitted: (_) => _save(),
            ),
          if (_saving) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 8),
            const Text('等待登录或验证会话…'),
          ],
          if (_error case final message?)
            Text(
              message,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _saving
            ? null
            : () => setState(() {
                _manual = !_manual;
                _error = null;
              }),
        child: Text(_manual ? '使用内嵌浏览器' : '手动导入'),
      ),
      TextButton(
        onPressed: _saving ? null : () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _saving ? null : (_manual ? _save : _openEmbedded),
        child: Text(_manual ? '验证并连接' : '打开夸克登录'),
      ),
    ],
  );
}
