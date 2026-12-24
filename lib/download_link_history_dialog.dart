import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'download_link_history.dart';
import 'floating_download_dialog.dart';
import 'native_dialog.dart';

class DownloadLinkHistoryDialog extends StatefulWidget {
  const DownloadLinkHistoryDialog({super.key, required this.history});

  final DownloadLinkHistory history;

  @override
  State<DownloadLinkHistoryDialog> createState() =>
      _DownloadLinkHistoryDialogState();
}

class _DownloadLinkHistoryDialogState extends State<DownloadLinkHistoryDialog> {
  final _search = TextEditingController();
  List<DownloadLinkEntry> _entries = const [];
  bool _readFailed = false;

  @override
  void initState() {
    super.initState();
    _load();
    widget.history.addListener(_refresh);
  }

  void _load() {
    try {
      _entries = widget.history.load();
      _readFailed = false;
    } on Exception {
      _readFailed = true;
    }
  }

  void _refresh() => setState(_load);

  @override
  void dispose() {
    widget.history.removeListener(_refresh);
    _search.dispose();
    super.dispose();
  }

  void _message(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _copy(String address) async {
    try {
      await Clipboard.setData(ClipboardData(text: address));
      if (mounted) _message('下载链接已复制');
    } on Exception {
      if (mounted) _message('复制下载链接失败');
    }
  }

  void _change(VoidCallback action) {
    try {
      action();
    } on Exception {
      _message('无法保存下载记录，请重试');
    }
  }

  Future<void> _clear() async {
    final confirm = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => WindowAlertDialog(
        title: const Text('清空下载记录？'),
        content: const Text('将清空全部下载链接。下载任务和本地文件会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirm == true && mounted) _change(widget.history.clear);
  }

  String _timestamp(int milliseconds) {
    if (milliseconds <= 0 || milliseconds > 8640000000000000) return '';
    final time = DateTime.fromMillisecondsSinceEpoch(milliseconds);
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }

  Widget _row(DownloadLinkEntry entry, bool wide) {
    final theme = Theme.of(context);
    final name = entry.name.trim();
    void replay() => Navigator.pop<DownloadLinkEntry>(context, entry);
    return ListTile(
      contentPadding: const EdgeInsets.only(left: 12, right: 4),
      leading: wide
          ? Icon(Icons.link_rounded, color: theme.colorScheme.onSurfaceVariant)
          : null,
      title: Text(
        name.isEmpty ? entry.address : name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (name.isNotEmpty)
            Text(entry.address, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (entry.completedAt > 0)
            Text(
              _timestamp(entry.completedAt),
              style: theme.textTheme.bodySmall,
            ),
        ],
      ),
      onTap: replay,
      onLongPress: () => _copy(entry.address),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (wide)
            IconButton(
              tooltip: entry.inBrowser ? '在浏览器中打开' : '重新下载',
              icon: Icon(
                entry.inBrowser ? Icons.open_in_new : Icons.download_outlined,
                size: 20,
              ),
              onPressed: replay,
            ),
          IconButton(
            tooltip: '复制下载链接',
            icon: const Icon(Icons.content_copy_outlined, size: 18),
            onPressed: () => _copy(entry.address),
          ),
          IconButton(
            tooltip: '删除下载链接记录',
            icon: const Icon(Icons.delete_outline_rounded, size: 20),
            onPressed: () =>
                _change(() => widget.history.remove(entry.address)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final query = _search.text.trim().toLowerCase();
    final entries = query.isEmpty
        ? _entries
        : _entries
              .where(
                (entry) =>
                    entry.name.toLowerCase().contains(query) ||
                    entry.address.toLowerCase().contains(query),
              )
              .toList();
    return FloatingDownloadDialog(
      title: '下载记录',
      width: 680,
      leading: const Icon(Icons.history_rounded, size: 20),
      action: TextButton(
        onPressed: _readFailed || _entries.isEmpty ? null : _clear,
        child: const Text('清空'),
      ),
      child: SizedBox(
        height: 448,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: TextField(
                controller: _search,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  hintText: '搜索文件名或下载链接',
                  prefixIcon: const Icon(Icons.search, size: 19),
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清除搜索',
                          icon: const Icon(Icons.close, size: 16),
                          onPressed: () => setState(_search.clear),
                        ),
                ),
              ),
            ),
            Expanded(
              child: _readFailed
                  ? Center(
                      child: TextButton.icon(
                        onPressed: _refresh,
                        icon: const Icon(Icons.refresh),
                        label: const Text('无法读取下载记录，点击重试'),
                      ),
                    )
                  : entries.isEmpty
                  ? Center(child: Text(query.isEmpty ? '暂无下载记录' : '没有匹配的下载记录'))
                  : LayoutBuilder(
                      builder: (context, constraints) => ListView.separated(
                        key: ValueKey(query),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        itemCount: entries.length,
                        itemBuilder: (_, i) =>
                            _row(entries[i], constraints.maxWidth >= 450),
                        separatorBuilder: (_, _) =>
                            const Divider(height: 1, indent: 12, endIndent: 12),
                      ),
                    ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '点击记录重新下载，长按复制链接',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                  if (!_readFailed) Text('共 ${entries.length} 条'),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
