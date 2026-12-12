import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'bookmark_store.dart';
import 'browser_list_search.dart';
import 'native_dialog.dart';
import 'video_playlist.dart';

typedef VideoPlaybackRecord = ({
  String id,
  String title,
  DateTime playedAt,
  String? path,
  String? downloadId,
});

typedef VideoPlaybackSelection = ({
  VideoPlaybackRecord record,
  bool castDirectly,
});

String? _absolutePath(Object? value) =>
    value is String && File(value).isAbsolute ? value : null;

class VideoPlaybackRecords extends ChangeNotifier {
  VideoPlaybackRecords({this.file});

  final File? file;
  List<VideoPlaybackRecord> _records = const [];

  List<VideoPlaybackRecord> get records => _records;

  void refresh() => _publish(_read());

  void recordPlayback(
    String media,
    String title, {
    String? id,
    String? downloadId,
  }) {
    final path = _absolutePath(media);
    final recordId = id ?? (path != null
        ? videoPathKey(path)
        : downloadId != null
        ? 'task:$downloadId'
        : null);
    if (recordId == null) return;
    record((
      id: recordId,
      title: title,
      playedAt: DateTime.now(),
      path: path,
      downloadId: downloadId,
    ));
  }

  void record(VideoPlaybackRecord record) => _update((records) {
    records.removeWhere((entry) => entry.id == record.id);
    records.insert(0, record);
  });

  void remove(VideoPlaybackRecord record) => _update((records) {
    records.removeWhere((entry) =>
      entry.id == record.id && entry.playedAt.isAtSameMomentAs(record.playedAt),
    );
  });

  void clear() => _update((records) => records.clear());

  List<VideoPlaybackRecord> _read() {
    final source = file;
    if (source == null) return [..._records];
    if (!source.existsSync()) return [];
    final data = jsonDecode(source.readAsStringSync());
    if (data is! List) throw const FormatException('Invalid playback records');
    return [
      for (final entry in data)
        if (entry case {
          'id': final String id,
          'title': final String title,
          'playedAt': final String timestamp,
        })
          if (DateTime.tryParse(timestamp) case final playedAt?)
            (
              id: id,
              title: title,
              playedAt: playedAt.toLocal(),
              path: _absolutePath(entry['path']) ?? _absolutePath(id),
              downloadId: switch (entry['downloadId']) {
                final String value when value.isNotEmpty => value,
                _ when id.startsWith('task:') && id.length > 5 => id.substring(5),
                _ => null,
              },
            ),
    ];
  }

  void _update(void Function(List<VideoPlaybackRecord>) change) {
    final destination = file;
    final updated = withProfileFileWriteLock(destination, () {
      final latest = _read();
      change(latest);
      if (destination != null) {
        final temporary = File('${destination.path}.tmp');
        temporary.writeAsStringSync(
          jsonEncode([
            for (final entry in latest)
              {
                'id': entry.id,
                'title': entry.title,
                'playedAt': entry.playedAt.toUtc().toIso8601String(),
                  if (entry.path != null) 'path': entry.path,
                  if (entry.downloadId != null) 'downloadId': entry.downloadId,
              },
          ]),
          flush: true,
        );
        temporary.renameSync(destination.path);
      }
      return latest;
    });
    _publish(updated);
  }

  void _publish(List<VideoPlaybackRecord> records) {
    _records = List.unmodifiable(records);
    notifyListeners();
  }
}

class VideoPlaybackRecordsDialog extends StatefulWidget {
  const VideoPlaybackRecordsDialog({super.key, required this.history});

  final VideoPlaybackRecords history;

  @override
  State<VideoPlaybackRecordsDialog> createState() =>
      _VideoPlaybackRecordsDialogState();
}

class _VideoPlaybackRecordsDialogState extends State<VideoPlaybackRecordsDialog> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  List<String> _terms = const [];

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _edit(BuildContext context, VoidCallback change) {
    try {
      change();
    } on FileSystemException {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法更新播放记录，请重试')),
      );
    } on FormatException {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法读取播放记录')),
      );
    }
  }

  Future<void> _confirmClear(BuildContext context) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => WindowAlertDialog(
        title: const Text('清空播放记录？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      _edit(context, widget.history.clear);
    }
  }

  String _formatTime(DateTime playedAt) {
    final time = playedAt.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.history,
    builder: (context, _) {
      final records = widget.history.records;
      final matches = records
          .where((record) => matchesBrowserSearch(_terms, record.title, ''))
          .toList();
      return WindowAlertDialog(
        title: const Text('播放记录'),
        content: SizedBox(
          width: 460,
          height: records.isEmpty ? 140 : 340,
          child: Column(
            children: [
              BrowserListSearch(
                controller: _search,
                focusNode: _searchFocus,
                hint: '搜索视频名称',
                onChanged: (query) =>
                    setState(() => _terms = browserSearchTerms(query)),
                onOpenFirst: () {
                  if (matches.isNotEmpty) {
                    Navigator.pop(context, (record: matches.first, castDirectly: false));
                  }
                },
                onEmptyEscape: () => Navigator.pop(context),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: matches.isEmpty
                    ? Center(
                        child: Text(records.isEmpty ? '暂无播放记录' : '未找到匹配的视频'),
                      )
                    : ListView.builder(
                        itemCount: matches.length,
                        itemBuilder: (context, index) {
                          final record = matches[index];
                          void play() =>
                              Navigator.pop(context, (record: record, castDirectly: false));
                          return ListTile(
                            onTap: play,
                            contentPadding: EdgeInsets.zero,
                            leading: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  tooltip: '播放视频',
                                  visualDensity: VisualDensity.compact,
                                  onPressed: play,
                                  icon: const Icon(Icons.play_circle_outline),
                                ),
                                IconButton(
                                  tooltip: '投屏到电视',
                                  visualDensity: VisualDensity.compact,
                                  onPressed: record.path == null && record.downloadId == null
                                      ? null
                                      : () => Navigator.pop(
                                          context,
                                          (record: record, castDirectly: true),
                                        ),
                                  icon: const Icon(Icons.cast),
                                ),
                              ],
                            ),
                            title: Text(
                              record.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(_formatTime(record.playedAt)),
                            trailing: IconButton(
                              tooltip: '删除播放记录',
                              onPressed: () =>
                                  _edit(context, () => widget.history.remove(record)),
                              icon: const Icon(Icons.delete_outline),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: records.isEmpty ? null : () => _confirmClear(context),
            child: const Text('清空记录'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      );
    },
  );
}
