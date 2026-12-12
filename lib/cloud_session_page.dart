import 'package:flutter/material.dart';

import 'cloud_session_row.dart';
import 'quark_login_platform.dart';
import 'quark_session_sync.dart';
import 'quark_share.dart';
import 'uc_session_card.dart';
import 'native_dialog.dart';

class CloudSessionPage extends StatefulWidget {
  const CloudSessionPage({super.key, required this.quark});

  final QuarkLoginPlatform quark;

  @override
  State<CloudSessionPage> createState() => _CloudSessionPageState();
}

class _CloudSessionPageState extends State<CloudSessionPage> {
  late Future<String?> _account = widget.quark.account();
  String? _operation;
  String? _error;

  @override
  void initState() {
    super.initState();
    syncedQuarkSessionRevision.addListener(_reload);
  }

  @override
  void dispose() {
    syncedQuarkSessionRevision.removeListener(_reload);
    super.dispose();
  }

  void _reload() => setState(() {
    _error = null;
    _account = widget.quark.account();
  });

  Future<void> _signIn() async {
    if (_operation != null) return;
    setState(() {
      _operation = '正在等待夸克登录…';
      _error = null;
    });
    try {
      final cookie = await widget.quark.openBrowser();
      if (cookie == null || !mounted) return;
      final client = QuarkShareClient();
      try {
        final name = await client.accountNickname(cookie);
        if (!mounted) return;
        final saved = await widget.quark.save(name, cookie);
        if (mounted) setState(() => _account = Future.value(saved));
      } finally {
        client.close();
      }
    } catch (_) {
      if (mounted) setState(() => _error = '无法登录或保存夸克会话，请重试。');
    } finally {
      if (mounted) setState(() => _operation = null);
    }
  }

  Future<void> _clear() async {
    if (_operation != null) return;
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      useNativeWindow: true,
      builder: (context) => AlertDialog(
        title: const Text('清除夸克登录会话？'),
        content: const Text('清除后，夸克分享会以游客身份获取下载链接。启用同步时，这次清除也会同步到其他设备。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _operation != null) return;
    setState(() {
      _operation = '正在清除会话…';
      _error = null;
    });
    try {
      await widget.quark.clear();
      if (mounted) setState(() => _account = Future.value(null));
    } catch (_) {
      if (mounted) setState(() => _error = '无法清除夸克会话，请重试。');
    } finally {
      if (mounted) setState(() => _operation = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    const divider = Divider(height: 1, indent: 20, endIndent: 20);
    return Scaffold(
      appBar: AppBar(title: const Text('网盘登录会话')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 24, 16, 32),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 920),
              child: SizedBox(
                width: double.infinity,
                child: Material(
                  color: colors.surface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                    side: BorderSide(color: colors.outlineVariant),
                  ),
                  child: Column(
                    children: [
                      FutureBuilder<String?>(
                        future: _account,
                        builder: (context, snapshot) {
                          final loading =
                              snapshot.connectionState != ConnectionState.done;
                          final busy = loading || _operation != null;
                          final account = snapshot.data;
                          return CloudSessionRow(
                            icon: Icons.cloud_outlined,
                            title: '夸克网盘',
                            status:
                                _operation ??
                                (loading
                                    ? '正在读取…'
                                    : snapshot.hasError
                                    ? '读取失败'
                                    : account == null
                                    ? '游客模式'
                                    : '已保存登录会话'),
                            detail: account,
                            message: _error,
                            busy: busy,
                            error: snapshot.hasError || _error != null,
                            ready: account != null,
                            actions: [
                              FilledButton.tonal(
                                onPressed: busy ? null : _signIn,
                                child: Text(account == null ? '登录夸克' : '更新会话'),
                              ),
                              if (account != null || snapshot.hasError)
                                OutlinedButton(
                                  onPressed: busy ? null : _clear,
                                  child: const Text('清除会话'),
                                ),
                              if (snapshot.hasError)
                                TextButton(
                                  onPressed: busy ? null : _reload,
                                  child: const Text('重新读取'),
                                ),
                            ],
                          );
                        },
                      ),
                      divider,
                      UcSessionCard(engine: widget.quark.engine),
                      divider,
                      const CloudSessionRow(
                        icon: Icons.link,
                        title: '蓝奏云',
                        status: '免登录',
                        ready: true,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
