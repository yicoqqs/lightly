import 'dart:collection';

import 'cloud_share.dart';
import 'quark_share.dart';

bool isExpiredQuarkShare(String? message) {
  final text = message?.toLowerCase() ?? '';
  return (text.contains('stoken') || text.contains('fid_token')) &&
      const ['过期', '失效', '无效', 'expired', 'invalid'].any(text.contains);
}

typedef QuarkRetrySelection = ({
  QuarkShareSession session,
  QuarkShareEntry file,
});

/// Only shared by downloads in the same explicit retry operation.
class QuarkShareRetry {
  QuarkShareRetry(this.share, this.client);

  final CloudShare share;
  final SharePreviewClient client;
  QuarkShareSession? _session;
  final _folders = <String, List<QuarkShareEntry>>{};
  String? _confirmedParent;
  bool _cancelled = false;

  Future<QuarkRetrySelection> resolve(
    Map<String, dynamic> status, {
    required Future<QuarkRetrySelection?> Function(String id) confirm,
  }) async {
    final target = status['quarkShareFile'];
    if (status['status'] != 'error' ||
        status['provider'] != 'quark' ||
        status['sourceUrl'] !=
            Uri.https('pan.quark.cn', '/s/${share.id}').toString() ||
        !(isExpiredQuarkShare(status['errorMessage'] as String?) ||
            (status['quarkRetryOriginal'] == true &&
                status['verificationGeneration'] is int)) ||
        target is! Map ||
        target['id'] is! String ||
        target['name'] is! String ||
        target['size'] is! int) {
      throw const QuarkShareException('无法确认原夸克任务，请刷新下载列表后重试');
    }
    final id = target['id'] as String;
    final size = target['size'] as int;
    final parent = target['parentId'] as String? ?? '';
    if (id.isEmpty || size <= 0) {
      throw const QuarkShareException('原分享缺少文件标识或大小，已保留进度');
    }
    if (_cancelled) throw const QuarkShareException('已取消重新确认夸克分享');
    QuarkShareEntry? file;
    try {
      final session = _session ??= await client.open(share);
      file = await _find(session, id, parent);
    } on QuarkShareException catch (error) {
      // Protected shares require the user to enter the passcode again.
      if (!RegExp(
        '提取码|密码|访问码|口令|passcode',
        caseSensitive: false,
      ).hasMatch(error.message)) {
        rethrow;
      }
    }
    final needsConfirmation = file == null || file.token.isEmpty;
    if (needsConfirmation) {
      final picked = await confirm(id);
      if (picked == null) {
        _cancelled = true;
        throw const QuarkShareException('已取消重新确认夸克分享，进度已保留');
      }
      file = picked.file;
      if (picked.session.id != share.id || picked.session.token.isEmpty) {
        throw const QuarkShareException('未能确认原分享，已保留进度');
      }
      _session = picked.session;
      _folders.clear();
    }
    final session = _session!;
    if (session.id != share.id ||
        session.token.isEmpty ||
        file.isDirectory ||
        file.id != id ||
        file.name != target['name'] ||
        file.size != size ||
        file.token.isEmpty) {
      throw const QuarkShareException('分享文件与原任务不一致，已保留进度');
    }
    if (needsConfirmation) _confirmedParent = file.parentId;
    return (session: session, file: file);
  }

  Future<QuarkShareEntry?> _find(
    QuarkShareSession session,
    String id,
    String parent,
  ) async {
    // Older tasks have no parent ID. Bound automatic lookup to a few
    // folders, then let the user navigate larger shares in the picker.
    final pending = Queue<String>();
    if (parent.isEmpty && _confirmedParent != null) {
      pending.add(_confirmedParent!);
    }
    pending.add(parent.isEmpty ? '0' : parent);
    final visited = <String>{};
    while (pending.isNotEmpty && visited.length < 8) {
      final folder = pending.removeFirst();
      if (!visited.add(folder)) continue;
      final List<QuarkShareEntry> entries;
      try {
        entries = _folders[folder] ??= await client.list(
          session,
          directory: folder,
        );
      } on QuarkShareException {
        // A folder found during legacy lookup may have been moved or
        // removed. Let the user locate the original file in the share.
        if (folder == '0') rethrow;
        return null;
      }
      for (final entry in entries) {
        if (entry.id == id) return entry;
        if (parent.isEmpty && entry.isDirectory) pending.add(entry.id);
      }
    }
    return null;
  }

  void close() {
    _folders.clear();
    _session = null;
    client.close();
  }
}
