import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'bookmark_store.dart';
import 'browser_list_search.dart';
import 'dlna_cast.dart' show CastPlaybackSettings, CastPlaybackSpeed;
import 'native_dialog.dart';
import 'video_playlist.dart';

typedef VideoPlaybackRecord = ({
  String id,
  String title,
  DateTime playedAt,
  String? path,
  String? downloadId,
  int? positionMs,
  CastPlaybackSettings? castSettings,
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
  bool _disposed = false;

  List<VideoPlaybackRecord> get records => _records;

  void refresh() => _publish(_read());

  VideoPlaybackRecord? recordPlayback(
    String media,
    String title, {
    String? id,
    String? downloadId,
    int? positionMs,
  }) {
    final path = _absolutePath(media);
    final recordId = id ?? (path != null
        ? videoPathKey(path)
        : downloadId != null
        ? 'task:$downloadId'
        : null);
    if (recordId == null) return null;
    final entry = (
      id: recordId,
      title: title,
      playedAt: DateTime.now(),
      path: path,
      downloadId: downloadId,
      positionMs: positionMs,
      castSettings: null,
    );
    record(entry);
    return entry;
  }

  void record(VideoPlaybackRecord record) => _update((records) {
    final settings = record.castSettings ??
        records.where((entry) => entry.id == record.id).firstOrNull?.castSettings;
    records.removeWhere((entry) => entry.id == record.id);
    records.insert(0, (
      id: record.id,
      title: record.title,
      playedAt: record.playedAt,
      path: record.path,
      downloadId: record.downloadId,
      positionMs: record.positionMs,
      castSettings: settings,
    ));
    return true;
  });

  void savePlayback(
    VideoPlaybackRecord record,
    int? positionMs, {
    CastPlaybackSettings? castSettings,
  }) => _update((records) {
    if (positionMs != null && positionMs < 0) return false;
    final index = records.indexWhere((entry) =>
        entry.id == record.id && entry.playedAt.isAtSameMomentAs(record.playedAt));
    if (index < 0) return false;
    final entry = records[index];
    final position = positionMs ?? entry.positionMs;
    final settings = castSettings == null ? entry.castSettings : (
      speed: castSettings.speed,
      volume: castSettings.volume ?? entry.castSettings?.volume,
    );
    if (entry.positionMs == position && entry.castSettings == settings) return false;
    records[index] = (
      id: entry.id,
      title: entry.title,
      playedAt: entry.playedAt,
      path: entry.path,
      downloadId: entry.downloadId,
      positionMs: position,
      castSettings: settings,
    );
    return true;
  });

  void remove(VideoPlaybackRecord record) => _update((records) {
    final count = records.length;
    records.removeWhere((entry) =>
      entry.id == record.id && entry.playedAt.isAtSameMomentAs(record.playedAt),
    );
    return records.length != count;
  });

  void clear() => _update((records) {
    if (records.isEmpty) return false;
    records.clear();
    return true;
  });

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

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
              positionMs: switch (entry['positionMs']) {
                final int position when position >= 0 => position,
                _ => null,
              },
              castSettings: switch (entry['castSpeed']) {
                final String name => (
                  speed: CastPlaybackSpeed.values.where((speed) => speed.name == name)
                      .firstOrNull ?? CastPlaybackSpeed.normal,
                  volume: switch (entry['castVolume']) {
                    final int volume when volume >= 0 && volume <= 100 => volume,
                    _ => null,
                  },
                ),
                _ => null,
              },
            ),
    ];
  }

  void _update(bool Function(List<VideoPlaybackRecord>) change) {
    final destination = file;
    final updated = withProfileFileWriteLock(destination, () {
      final latest = _read();
      final changed = change(latest);
      if (changed && destination != null) {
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
                if (entry.positionMs != null) 'positionMs': entry.positionMs,
                if (entry.castSettings case final settings?) ...{
                  'castSpeed': settings.speed.name,
                  if (settings.volume != null) 'castVolume': settings.volume,
                },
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
    if (_disposed || listEquals(_records, records)) return;
    _records = List.unmodifiable(records);
    notifyListeners();
  }
}

class VideoPlaybackRecording {
  VideoPlaybackRecording(
    this._history,
    this.initialMedia, {
    this.id,
    this.downloadId,
  });

  final VideoPlaybackRecords _history;
  final String initialMedia;
  final String? id;
  final String? downloadId;
  String? _media;
  VideoPlaybackRecord? _entry;

  void start(String media, String title, {int? positionMs}) {
    _media = media;
    _entry = null;
    try {
      _entry = _history.recordPlayback(
        media,
        title,
        id: media == initialMedia ? id : null,
        downloadId: media == initialMedia ? downloadId : null,
        positionMs: positionMs,
      );
    } on Exception catch (error) {
      debugPrint('无法保存播放记录：$error');
    }
  }

  void savePosition(String media, int positionMs) {
    try {
      _savePlayback(media, positionMs, null);
    } on Exception catch (error) {
      debugPrint('无法保存播放进度：$error');
    }
  }

  void savePlayback(String media, int? positionMs, CastPlaybackSettings settings) =>
      _savePlayback(media, positionMs, settings);

  void _savePlayback(String media, int? positionMs, CastPlaybackSettings? settings) {
    final entry = _entry;
    if (media != _media || entry == null) return;
    _history.savePlayback(entry, positionMs, castSettings: settings);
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

  String _recordSubtitle(VideoPlaybackRecord record) {
    final time = _formatTime(record.playedAt);
    final position = record.positionMs ?? 0;
    if (position <= 0) return time;
    final duration = Duration(milliseconds: position);
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$time · 播放到 ${duration.inMinutes}:$seconds';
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
                            subtitle: Text(_recordSubtitle(record)),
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
