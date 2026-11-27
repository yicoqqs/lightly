import 'dart:io';

import 'package:flutter/material.dart';

import 'android_storage.dart';
import 'cloud_session_row.dart';
import 'download_engine.dart';

class UcSessionCard extends StatefulWidget {
  const UcSessionCard({super.key, required this.engine});

  final DownloadEngine engine;

  @override
  State<UcSessionCard> createState() => _UcSessionCardState();
}

class _UcSessionCardState extends State<UcSessionCard> {
  String? _account;
  String? _error;
  bool _busy = true;

  @override
  void initState() {
    super.initState();
    _read();
  }

  Future<void> _read() async {
    try {
      final String? account;
      if (Platform.isAndroid) {
        final local = await androidQuarkLogin.invokeMapMethod<String, String>(
          'readUcAccount',
        );
        account = local?['nickname'];
      } else {
        account = await widget.engine.call('getUcAccount') as String?;
      }
      if (mounted) setState(() => _account = account);
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取本机 UC 网盘会话');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _update({required bool clear}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final engine = widget.engine;
      if (clear) {
        if (Platform.isAndroid) {
          await androidQuarkLogin.invokeMethod<void>('clearUcAccount');
        }
        await engine.call('clearUcAccount');
        if (mounted) setState(() => _account = null);
        return;
      }
      final cookie = await androidQuarkLogin.invokeMethod<String>('openUc');
      if (cookie == null || !mounted) return;
      final nickname =
          await engine.call('validateUcAccount', [cookie]) as String;
      if (Platform.isAndroid) {
        await androidQuarkLogin.invokeMethod<void>('saveUcAccount', {
          'name': nickname,
          'cookie': cookie,
        });
      }
      await engine.call('setUcAccount', [nickname, cookie]);
      if (mounted) setState(() => _account = nickname);
    } catch (_) {
      if (mounted) {
        setState(() => _error = clear ? '无法清除 UC 网盘会话' : 'UC 网盘未确认登录，请重试');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => CloudSessionRow(
    icon: Icons.cloud_queue_outlined,
    title: 'UC 网盘',
    status: _busy
        ? '正在处理…'
        : _account == null
        ? '游客模式'
        : '已保存登录会话',
    detail: _account,
    message: _error,
    busy: _busy,
    error: _error != null,
    ready: _account != null,
    actions: [
      FilledButton.tonal(
        onPressed: _busy ? null : () => _update(clear: false),
        child: Text(_account == null ? '登录 UC' : '更新会话'),
      ),
      if (_account != null)
        OutlinedButton(
          onPressed: _busy ? null : () => _update(clear: true),
          child: const Text('清除会话'),
        ),
    ],
  );
}
