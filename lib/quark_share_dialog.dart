import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'cloud_share.dart';
import 'file_icon.dart';
import 'file_preview_list.dart';
import 'floating_download_dialog.dart';
import 'quark_share.dart';
import 'transfer_format.dart';

typedef QuarkSelection = ({
  QuarkShareSession? session,
  List<QuarkDownloadFile> files,
  int skipped,
});

typedef QuarkDownloadFile = ({QuarkShareEntry entry, List<String> folders});

class QuarkShareDialog extends StatefulWidget {
  const QuarkShareDialog({
    super.key,
    required this.share,
    this.cookie,
    this.client,
    this.resolveLink,
    this.resumeFileId,
    this.resumeFileName,
    this.replacementSize,
    this.onPreviewReady,
  }) : assert(resumeFileId == null || replacementSize == null);

  final CloudShare share;
  final String? cookie;
  final SharePreviewClient? client;
  final String? resumeFileId;
  final String? resumeFileName;

  /// A replacement share may use a different file ID. Zero means no bytes
  /// have been downloaded and the original file size is unknown.
  final int? replacementSize;
  final ValueChanged<String>? onPreviewReady;
  final Future<String> Function(
    QuarkShareSession session,
    QuarkShareEntry file,
  )?
  resolveLink;

  @override
  State<QuarkShareDialog> createState() => _QuarkShareDialogState();
}

class _QuarkShareDialogState extends State<QuarkShareDialog> {
  late final _client = widget.client ?? QuarkShareClient(cookie: widget.cookie);
  late final _passcode = TextEditingController(text: widget.share.passcode);
  final _scroll = ScrollController();
  final _path = <QuarkShareEntry>[];
  QuarkShareSession? _session;
  List<QuarkShareEntry> _entries = [];
  final _selected = <String, QuarkDownloadFile>{};
  bool _loading = false;
  bool _loaded = false;
  bool _reportedPreview = false;
  bool _expanding = false;
  String? _error;
  String? _copyingFile;
  String? _copyFeedback;

  bool get _singleFile =>
      widget.resumeFileId != null || widget.replacementSize != null;

  @override
  void initState() {
    super.initState();
    _load([]);
  }

  @override
  void dispose() {
    if (widget.client == null) _client.close();
    _passcode.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load(List<QuarkShareEntry> path) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final session =
          _session ??
          await _client.open(widget.share, passcode: _passcode.text.trim());
      if (!mounted) return;
      final directory = path.isEmpty ? '0' : path.last.id;
      final entries = await _client.list(session, directory: directory);
      if (!mounted) return;
      if (_scroll.hasClients) _scroll.jumpTo(0);
      setState(() {
        _session = session;
        _loaded = true;
        _path
          ..clear()
          ..addAll(path);
        _entries = entries;
        if (_singleFile) _selected.clear();
        _loading = false;
      });
      if (!_reportedPreview &&
          !_singleFile &&
          entries.isNotEmpty &&
          (ModalRoute.of(context)?.isCurrent ?? true)) {
        _reportedPreview = true;
        widget.onPreviewReady?.call(
          session.title.trim().isEmpty ? widget.share.platform.label : session.title,
        );
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error is QuarkShareException
            ? error.message
            : '无法连接${widget.share.platform.label}，请重试';
        _loading = false;
      });
    }
  }

  Future<void> _copyDownloadLink(QuarkShareEntry file) async {
    final resolve = widget.resolveLink;
    final session = _session;
    if (resolve == null || session == null || _copyingFile != null) return;
    setState(() {
      _copyingFile = file.id;
      _copyFeedback = null;
    });
    try {
      final link = await resolve(session, file);
      if (!mounted) return;
      await Clipboard.setData(ClipboardData(text: link));
      if (mounted) {
        setState(() {
          _copyFeedback = widget.share.platform == CloudPlatform.quark
              ? '已复制临时直链，使用时可能需要夸克会话。'
              : '已复制临时直链，请尽快使用。';
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _copyFeedback = error is StateError
              ? error.message.toString()
              : '无法复制下载链接，请重试。',
        );
      }
    } finally {
      if (mounted) setState(() => _copyingFile = null);
    }
  }

  ({bool selectable, String detail}) _entryState(QuarkShareEntry entry) {
    if (entry.isDirectory) return (selectable: !_singleFile, detail: '文件夹');
    final size = widget.replacementSize;
    if (entry.token.isEmpty ||
        (size != null && (entry.id.trim().isEmpty || entry.token.trim().isEmpty))) {
      return (selectable: false, detail: '该文件暂无下载凭证');
    }
    if (size != null && entry.size <= 0) {
      return (selectable: false, detail: '无法确认文件大小');
    }
    final detail = formatTransferBytes(entry.size);
    if (size != null && size != 0 && size != entry.size) {
      return (selectable: false, detail: '$detail · 与原文件大小不符');
    }
    return (
      selectable: widget.resumeFileId == null || entry.id == widget.resumeFileId,
      detail: detail,
    );
  }

  bool get _canConfirm => !_singleFile
      ? _selected.isNotEmpty
      : _selected.length == 1 &&
            _entryState(_selected.values.single.entry).selectable;

  Future<void> _confirmDownload() async {
    final session = _session;
    if (_loading || _expanding || !_canConfirm || session == null) return;
    setState(() {
      _expanding = true;
      _error = null;
    });
    final folders = _selected.values
        .where((item) => item.entry.isDirectory)
        .toList();
    final files = <String, QuarkDownloadFile>{};
    final visitedFolders = <String>{};
    final skipped = <String>{};
    try {
      while (folders.isNotEmpty && mounted) {
        final folder = folders.removeLast();
        if (!visitedFolders.add(folder.entry.id)) continue;
        final path = [...folder.folders, folder.entry.name];
        final children = await _client.list(
          session,
          directory: folder.entry.id,
        );
        if (!mounted) return;
        for (final child in children) {
          if (child.isDirectory) {
            folders.add((entry: child, folders: path));
          } else if (child.token.isNotEmpty) {
            files.putIfAbsent(child.id, () => (entry: child, folders: path));
          } else {
            skipped.add(child.id);
          }
        }
      }
      if (!mounted) return;
      for (final item in _selected.values.where(
        (item) => !item.entry.isDirectory,
      )) {
        files.putIfAbsent(
          item.entry.id,
          () => (entry: item.entry, folders: const []),
        );
      }
      if (files.isEmpty) {
        throw const QuarkShareException('选中的文件夹没有可下载的文件');
      }
      Navigator.pop<QuarkSelection>(context, (
        session: session,
        files: files.values.toList(),
        skipped: skipped.difference(files.keys.toSet()).length,
      ));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _expanding = false;
        _error = error is QuarkShareException ? error.message : '无法读取所选文件夹，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final size = widget.replacementSize;
    final heading = size != null
        ? '选择夸克续传文件'
        : widget.resumeFileId != null
        ? '重新确认夸克分享'
        : widget.share.platform == CloudPlatform.quark
        ? '夸克分享预览'
        : '${widget.share.platform.label}分享预览';
    final title = widget.resumeFileName ?? _session?.title;
    const root = '分享根目录';
    final breadcrumb = [root, ..._path.map((entry) => entry.name)].join(' / ');
    final busy = _loading || _expanding;

    return FloatingDownloadDialog(
      title: heading,
      subtitle: title?.isNotEmpty == true ? title : null,
      leading: fileIconTile(colors, 'cloud', highlighted: true),
      closeTooltip: '关闭预览',
      width: 640,
      child: SizedBox(
        height: 486,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: !_loaded
                  ? Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _passcode,
                            enabled: !busy,
                            decoration: const InputDecoration(
                              labelText: '提取码',
                              isDense: true,
                            ),
                            onSubmitted: (_) => _load([]),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: busy ? null : () => _load([]),
                          child: const Text('提取'),
                        ),
                      ],
                    )
                  : DecoratedBox(
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          if (_path.isNotEmpty) ...[
                            IconButton(
                              tooltip: '返回上一级',
                              icon: const Icon(Icons.arrow_back, size: 18),
                              onPressed: busy
                                  ? null
                                  : () => _load(
                                      _path.sublist(0, _path.length - 1),
                                    ),
                            ),
                            if (_path.length > 1)
                              IconButton(
                                tooltip: '返回根目录',
                                icon: const Icon(Icons.home_outlined, size: 18),
                                onPressed: busy ? null : () => _load([]),
                              ),
                          ] else
                            Padding(
                              padding: const EdgeInsets.all(10),
                              child: Icon(
                                Icons.folder_open_outlined,
                                size: 18,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          Expanded(
                            child: Tooltip(
                              message: breadcrumb,
                              child: Text(
                                _path.isEmpty ? root : _path.last.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall,
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            child: Text(
                              '${_entries.length} 项',
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
            ),
            if (busy) const LinearProgressIndicator(minHeight: 2),
            if (_singleFile && _loaded)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: Text(
                  size == null
                      ? '请打开原文件所在的目录，勾选原文件后继续下载。'
                      : size == 0
                      ? '请选择与原任务对应的文件，下载时会保留原文件名。'
                      : '请选择与原文件（${formatTransferBytes(size)}）相同的文件。续传前会核对已下载内容。',
                  style: theme.textTheme.bodySmall,
                ),
              ),
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
                child: Tooltip(
                  message: error,
                  child: Text(
                    error,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: colors.error),
                  ),
                ),
              ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: Material(
                  color: colors.surface,
                  shape: RoundedRectangleBorder(
                    side: BorderSide(color: colors.outlineVariant),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _entries.isEmpty
                      ? Center(
                          child: busy || _error != null || !_loaded
                              ? const SizedBox.shrink()
                              : Text(
                                  '此目录为空',
                                  style: TextStyle(
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                        )
                      : FilePreviewList(
                          controller: _scroll,
                          itemCount: _entries.length,
                          itemBuilder: (_, index) =>
                              _buildEntry(_entries[index], colors),
                        ),
                ),
              ),
            ),
            Divider(height: 1, color: colors.outlineVariant),
            if (_copyFeedback case final feedback?)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                child: Text(
                  feedback,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 16, 6),
              child: OverflowBar(
                alignment: MainAxisAlignment.end,
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: busy || !_canConfirm ? null : _confirmDownload,
                    child: Text(
                      size != null
                          ? '校验并续传'
                          : widget.resumeFileId != null
                          ? '继续下载'
                          : _expanding
                          ? '正在读取文件夹…'
                          : _selected.values.any(
                              (item) => item.entry.isDirectory,
                            )
                          ? '下载所选项目（${_selected.length}）'
                          : '下载选中文件（${_selected.length}）',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEntry(QuarkShareEntry entry, ColorScheme colors) {
    final selected = _selected.containsKey(entry.id);
    final (:selectable, :detail) = _entryState(entry);
    final name = Text(entry.name, maxLines: 1, overflow: TextOverflow.ellipsis);
    final typeIcon = entry.isDirectory ? 'folder' : fileIconForName(entry.name);
    final busy = _loading || _expanding;
    final canSelect = !busy && selectable;
    void updateSelection(bool? checked) => setState(() {
      if (checked == true) {
        if (_singleFile) _selected.clear();
        _selected[entry.id] = (
          entry: entry,
          folders: _path.map((parent) => parent.name).toList(),
        );
      } else {
        _selected.remove(entry.id);
      }
    });
    return ListTile(
      enabled: !_singleFile || entry.isDirectory || selectable,
      contentPadding: const EdgeInsets.only(left: 12, right: 2),
      visualDensity: VisualDensity.compact,
      selected: selected,
      selectedTileColor: colors.primaryContainer.withValues(alpha: 0.55),
      hoverColor: colors.surfaceContainerHigh.withValues(alpha: 0.65),
      leading: fileIconTile(
        colors,
        typeIcon,
        highlighted: typeIcon != 'file',
        warm: entry.isDirectory || typeIcon == 'file-archive',
      ),
      title: widget.replacementSize == null
          ? name
          : Tooltip(message: entry.name, child: name),
      subtitle: Text(detail),
      onTap: busy || (!entry.isDirectory && !selectable)
          ? null
          : entry.isDirectory
          ? () => _load([..._path, entry])
          : () => updateSelection(!selected),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (entry.isDirectory)
            const Icon(Icons.chevron_right, size: 20)
          else if (!_singleFile && widget.resolveLink != null)
            IconButton(
              tooltip: '复制下载链接',
              onPressed: canSelect && _copyingFile == null
                  ? () => _copyDownloadLink(entry)
                  : null,
              icon: _copyingFile == entry.id
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.link, size: 20),
            ),
          if (!_singleFile || selectable)
            Tooltip(
              message: entry.isDirectory ? '下载整个文件夹' : '选择文件',
              child: Checkbox(
                value: selected,
                onChanged: canSelect ? updateSelection : null,
              ),
            ),
        ],
      ),
    );
  }
}
