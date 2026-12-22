import 'dart:convert';

import 'browser_sync_merge.dart';
import 'browser_sync_state.dart';
import 'download_settings.dart';
import 'quark_session_sync.dart';

class SyncConflictOption {
  const SyncConflictOption({
    required this.id,
    required this.label,
    required this.summary,
  });
  final String id;
  final String label;
  final String summary;
}

class SyncConflictItem {
  const SyncConflictItem({
    required this.key,
    required this.title,
    required this.subtitle,
    required this.options,
  });
  final String key;
  final String title;
  final String subtitle;
  final List<SyncConflictOption> options;
}

/// Only display-safe descriptions leave this class. Password values and review
/// signatures remain in memory, never in widget labels, logs or configuration.
class SyncConflictReview {
  SyncConflictReview._(this.items, this.signature, this._choices);
  final List<SyncConflictItem> items;
  final String signature;
  final Map<String, Map<String, Map<String, dynamic>>> _choices;

  factory SyncConflictReview(
    SyncState state,
    Map<String, dynamic> local,
    String device,
  ) {
    final keys = state.conflicts..sort();
    final items = <SyncConflictItem>[];
    final choices = <String, Map<String, Map<String, dynamic>>>{};
    for (final key in keys) {
      final path = (jsonDecode(key) as List).cast<String>();
      final here = <String, dynamic>{
        if (local.containsKey(key)) 'value': local[key] else 'deleted': true,
      };
      final options = <SyncConflictOption>[
        SyncConflictOption(
          id: 'local',
          label: '保留本机',
          summary: _summary(path, here),
        ),
      ];
      final available = <String, Map<String, dynamic>>{'local': here};
      final seen = <String>{syncCanonical(here)};
      for (final version in state.records[key]!) {
        final value = <String, dynamic>{
          if (version['deleted'] == true)
            'deleted': true
          else
            'value': version['value'],
        };
        if (!seen.add(syncCanonical(value))) continue;
        final id = base64Url.encode(
          utf8.encode(syncCanonical(version['clock'])),
        );
        final author = version['author'] as String;
        final origin = author == 'legacy'
            ? '旧版数据'
            : author == device
            ? '此设备已上传版本'
            : '设备 ${author.substring(0, 8)}';
        available[id] = value;
        options.add(
          SyncConflictOption(
            id: id,
            label: '$origin · 第 ${(version['clock'] as Map)[author]} 版',
            summary: _summary(path, value),
          ),
        );
      }
      choices[key] = available;
      items.add(
        SyncConflictItem(
          key: key,
          title: _title(path),
          subtitle: _subtitle(path),
          options: options,
        ),
      );
    }
    final signature = syncCanonical({
      for (final key in keys)
        key: {
          'versions': state.records[key],
          'local': {
            if (local.containsKey(key))
              'value': local[key]
            else
              'deleted': true,
          },
        },
    });
    return SyncConflictReview._(items, signature, choices);
  }

  bool accepts(Map<String, String> selections) =>
      selections.length == _choices.length &&
      _choices.entries.every(
        (entry) => entry.value.containsKey(selections[entry.key]),
      );

  Map<String, dynamic> selectedValues(Map<String, String> selections) {
    if (!accepts(selections)) {
      throw StateError('Every conflict requires a reviewed choice');
    }
    return {
      for (final entry in selections.entries)
        if (_choices[entry.key]![entry.value]!['deleted'] != true)
          entry.key: _choices[entry.key]![entry.value]!['value'],
    };
  }

  static const _labels = {
    'homeUrl': '主页网址',
    'openHomeInNewTabs': '新标签页打开主页',
    'recordHistory': '保存浏览历史',
    'directory': '下载目录',
    'connections': '下载连接数',
    'httpLimitKiB': '下载限速',
    'httpVerification': 'HTTP 续传校验',
    'taskLimit': '同时下载任务数',
    'sortByName': '书签按名称排序',
    'openInNewTab': '在新标签页打开书签',
  };

  static String _safe(Object? value) {
    final text = '$value'
        .replaceAll('\u0000', '书签顶层')
        .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]'), '');
    return text.length > 240 ? '${text.substring(0, 240)}…' : text;
  }

  static String _title(List<String> path) {
    if (path.first == quarkSessionSyncKey) return '网盘登录会话';
    if (path.first.startsWith('login:')) return '登录账号';
    if (path.first == 'file:bookmarks-bar.json') return '设置 · 显示书签栏';
    if (path.first == 'file:bookmarks.json') {
      return switch (path.length > 1 ? path[1] : '') {
        'entries' => '书签',
        'folders' => '书签文件夹',
        'order' => '书签排序',
        'metadata' => '书签设置 · ${_labels[path.last] ?? _safe(path.last)}',
        _ => '书签',
      };
    }
    return '设置 · ${_labels[path.last] ?? _safe(path.last)}';
  }

  static String _subtitle(List<String> path) {
    if (path.first == quarkSessionSyncKey) return '夸克网盘';
    if (path.first.startsWith('login:')) {
      final account = jsonDecode(path.first.substring(6)) as List;
      return '${_safe(account[0])} · ${account[1] == '' ? '未填写用户名' : _safe(account[1])}';
    }
    if (path.first == 'file:bookmarks.json' && path.length == 3) {
      return path.last.isEmpty ? '书签栏' : _safe(path.last);
    }
    return path.first == 'file:settings.json' ? '下载设置' : '浏览器设置';
  }

  static String _summary(List<String> path, Map value) {
    if (value['deleted'] == true) return '已删除';
    if (path.first == quarkSessionSyncKey) {
      final account = value['value'];
      final nickname = account is Map ? account['nickname'] : null;
      return nickname is String
          ? '${_safe(nickname)}（会话内容已隐藏）'
          : '已保存的会话（内容已隐藏）';
    }
    if (path.first.startsWith('login:') ||
        RegExp(
          r'password|token|secret|key',
          caseSensitive: false,
        ).hasMatch(path.last)) {
      return '已保存的凭据（内容已隐藏）';
    }
    final item = value['value'];
    if (path.first == 'file:settings.json' && path.last == 'httpVerification') {
      for (final mode in HttpVerification.values) {
        if (item == mode.name) return mode.label;
      }
    }
    if (path.length == 3 &&
        path.first == 'file:bookmarks.json' &&
        path[1] == 'entries' &&
        item is Map) {
      return '标题：${_safe(item['title'])}\n文件夹：${_safe(item['location'])}';
    }
    if (item is bool) return item ? '开启 / 存在' : '关闭';
    if (item is List) return '排序包含 ${item.length} 项';
    if (item is Map) return '包含 ${item.length} 项内容';
    if (item == null) return '未设置';
    return _safe(item);
  }
}
