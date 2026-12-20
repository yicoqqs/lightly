import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show BindingBase, kDebugMode, listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'bookmark_store.dart';
import 'browser_list_search.dart';
import 'dlna_cast.dart' show CastPlaybackSettings, CastPlaybackSpeed;
import 'download_files.dart';
import 'native_dialog.dart';
import 'recoverable_history.dart';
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

typedef VideoPlaybackSelection = ({VideoPlaybackRecord record, bool castDirectly});

String? _absolutePath(Object? value) => value is String && File(value).isAbsolute ? value : null;

typedef _Stored = ({VideoPlaybackRecord record, String? identity, int? durationMs});

typedef _Checkpoint = ({
  VideoPlaybackRecord record,
  int? positionMs,
  CastPlaybackSettings? settings,
  int? durationMs,
  String? identity,
});

bool _sameSession(VideoPlaybackRecord a, VideoPlaybackRecord b) =>
    a.id == b.id && a.playedAt.isAtSameMomentAs(b.playedAt);

int? _duration(Object? value) => value is int && value > 0 ? value : null;

String playbackClock(int ms) {
  final duration = Duration(milliseconds: ms);
  String two(int n) => n.toString().padLeft(2, '0');
  final minutes = duration.inMinutes;
  final seconds = two(duration.inSeconds.remainder(60));
  if (minutes < 60) return '$minutes:$seconds';
  return '${duration.inHours}:${two(minutes.remainder(60))}:$seconds';
}

class VideoPlaybackRecords extends ChangeNotifier {
  VideoPlaybackRecords({this.file, this.backgroundCheckpoints = false});

  final bool backgroundCheckpoints;
  final _checkpoints = <(String, DateTime), _Checkpoint>{};
  final _pendingIdentities = <Future<void>>{};
  Future<void>? _writer;
  List<_Checkpoint> _writing = const [];

  final File? file;
  List<_Stored> _entries = const [];
  Map<String, _Stored> _byId = const {};
  Map<String, VideoPlaybackRecord> _byDownload = const {};
  Map<String, VideoPlaybackRecord> _byPath = const {};
  Map<String, _Stored> _lastRemoved = const {};
  List<VideoPlaybackRecord> _records = const [];
  bool _disposed = false;
  bool _loaded = false;

  List<VideoPlaybackRecord> get records => _records;

  String? recoveryNotice;

  _Stored? _entry(VideoPlaybackRecord record) {
    final found = _byId[record.id];
    return found != null && _sameSession(found.record, record) ? found : null;
  }

  int? durationMs(VideoPlaybackRecord record) => _entry(record)?.durationMs;
  String? fileIdentity(VideoPlaybackRecord record) => _entry(record)?.identity;

  VideoPlaybackRecord? recordForDownload(String? path, String? gid) {
    if (!_ensureLoaded()) return null;
    final key = path == null ? null : videoPathKey(path);
    final byPath = _byPath[key];
    final byTask = _byDownload[gid];
    if (byTask == null ||
        (byTask.path != null && key != null && videoPathKey(byTask.path!) != key)) {
      return byPath;
    }
    return byPath != null && byPath.playedAt.isAfter(byTask.playedAt) ? byPath : byTask;
  }

  bool _ensureLoaded() {
    // The first local file can be opened before the history tab is visited.
    if (!_loaded && !_disposed && file != null) {
      try {
        refresh();
      } on FileSystemException {
        // A temporarily unavailable history file must not block opening media.
        return false;
      }
    }
    return true;
  }

  VideoPlaybackRecord? recordForPath(String path) {
    if (!_ensureLoaded()) return null;
    final key = videoPathKey(path);
    final byId = _byId[key]?.record;
    if (byId != null && byId.path != null && videoPathKey(byId.path!) == key) return byId;
    return _byPath[key];
  }

  String? identityForPath(String path) {
    final item = recordForPath(path);
    if (item == null) return null;
    if (fileIdentity(item) case final identity?) return identity;
    final key = videoPathKey(path);
    for (final item in _entries) {
      final savedPath = item.record.path;
      if (savedPath != null && videoPathKey(savedPath) == key && item.identity != null) {
        return item.identity;
      }
    }
    return null;
  }

  void refresh() {
    final result = _read();
    recoveryNotice ??= result.warning;
    _publish(result.rows);
  }

  VideoPlaybackRecord? recordPlayback(
    String media,
    String title, {
    String? id,
    String? downloadId,
    int? positionMs,
    int? durationMs,
  }) {
    final path = _absolutePath(media);
    final recordId =
        id ??
        (path != null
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
    record(entry, durationMs: durationMs);
    return entry;
  }

  void record(VideoPlaybackRecord record, {int? durationMs}) => _update((entries) {
    final previous = entries.where((item) => item.record.id == record.id).firstOrNull;
    final sameFile = previous?.record.path == record.path;
    entries.removeWhere((item) => item.record.id == record.id);
    entries.insert(0, (
      record: (
        id: record.id,
        title: record.title,
        playedAt: record.playedAt,
        path: record.path,
        downloadId: record.downloadId,
        positionMs: record.positionMs,
        castSettings: record.castSettings ?? previous?.record.castSettings,
      ),
      durationMs: _duration(durationMs) ?? (sameFile ? previous?.durationMs : null),
      identity: sameFile ? previous?.identity : null,
    ));
    return true;
  });

  // Called only once playback actually starts, never while browsing old rows.
  void _rememberFile(VideoPlaybackRecord record) {
    if (record.path == null || fileIdentity(record) != null) return;
    // Standalone Dart tests have no platform messenger. In release builds
    // debugBindingType always returns null, even with a Windows host.
    if (Platform.isWindows && kDebugMode && BindingBase.debugBindingType() == null) return;
    final pending = _identify(record);
    _pendingIdentities.add(pending);
    unawaited(pending.whenComplete(() => _pendingIdentities.remove(pending)));
  }

  Future<void> _identify(VideoPlaybackRecord record) async {
    try {
      final identity = await downloadFileIdentity(File(record.path!));
      if (identity == null || _disposed || _entry(record) == null) return;
      _save((
        record: record,
        positionMs: null,
        settings: null,
        durationMs: null,
        identity: identity,
      ));
    } catch (error) {
      // Capturing an optional file stamp must never interrupt playback.
      debugPrint('无法记录视频文件标识：$error');
    }
  }

  // Only explicit approval of a changed file should discard the old movie's
  // position and TV settings. A fresh session also invalidates pending writes.
  void acceptFileIdentity(VideoPlaybackRecord record, String identity) {
    if (identity.isEmpty) return;
    _update((entries) {
      final index = entries.indexWhere((item) => _sameSession(item.record, record));
      if (index < 0 || entries[index].identity == identity) return false;
      final entry = entries[index].record;
      entries[index] = (
        record: (
          id: entry.id,
          title: entry.title,
          playedAt: DateTime.now(),
          path: entry.path,
          downloadId: entry.downloadId,
          positionMs: 0,
          castSettings: null,
        ),
        identity: identity,
        durationMs: null,
      );
      return true;
    });
  }

  // A new location belongs to this history entry only. Never retarget a
  // download task or let a second window's newer history entry be overwritten.
  bool relocate(
    VideoPlaybackRecord record,
    File file, {
    required String? identity,
    required bool keepProgress,
  }) {
    if (!file.isAbsolute || !isWindowsVideoFileName(file.path)) return false;
    final key = videoPathKey(file.path);
    var applied = false;
    _update((entries) {
      final index = entries.indexWhere((item) => _sameSession(item.record, record));
      if (index < 0) return false;
      final item = entries[index];
      final current = item.record;
      final duplicate = entries.any(
        (other) =>
            !_sameSession(other.record, record) &&
            (other.record.id == key ||
                (other.record.path != null && videoPathKey(other.record.path!) == key)),
      );
      if (duplicate) return false;
      entries[index] = (
        record: (
          id: key,
          title: file.uri.pathSegments.last,
          playedAt: current.id == key ? DateTime.now() : current.playedAt,
          path: file.path,
          downloadId: null,
          positionMs: keepProgress ? current.positionMs : 0,
          castSettings: keepProgress ? current.castSettings : null,
        ),
        identity: identity,
        durationMs: keepProgress ? item.durationMs : null,
      );
      applied = true;
      return true;
    });
    return applied;
  }

  void savePlayback(
    VideoPlaybackRecord record,
    int? positionMs, {
    CastPlaybackSettings? castSettings,
    int? durationMs,
  }) => _save((
    record: record,
    positionMs: positionMs,
    settings: castSettings,
    durationMs: _duration(durationMs),
    identity: null,
  ));

  void _save(_Checkpoint checkpoint) {
    if ((checkpoint.positionMs ?? 0) < 0) return;
    if (!backgroundCheckpoints || file == null) {
      _update((list) => _applyProgress(list, checkpoint));
      return;
    }
    final updated = [..._entries];
    final key = (checkpoint.record.id, checkpoint.record.playedAt);
    if (!_applyProgress(updated, checkpoint)) return;
    _checkpoints[key] = _mergeProgress(_checkpoints[key], checkpoint);
    _writer ??= Future.microtask(_drain);
    _publish(updated);
  }

  static _Checkpoint _mergeProgress(_Checkpoint? prior, _Checkpoint latest) {
    final settings = latest.settings;
    return (
      record: latest.record,
      positionMs: latest.positionMs ?? prior?.positionMs,
      durationMs: latest.durationMs ?? prior?.durationMs,
      identity: latest.identity ?? prior?.identity,
      settings: settings == null
          ? prior?.settings
          : (speed: settings.speed, volume: settings.volume ?? prior?.settings?.volume),
    );
  }

  Future<void> _drain() async {
    while (_checkpoints.isNotEmpty) {
      final batch = _checkpoints.values.toList();
      _checkpoints.clear();
      _writing = batch;
      try {
        final notice = await _writeCheckpoints(file!.path, batch);
        if (!_disposed && recoveryNotice == null && notice != null) {
          recoveryNotice = notice;
          notifyListeners();
        }
      } catch (error) {
        debugPrint('无法保存播放进度：$error');
        // Retain the latest position for another attempt on the next flush.
        for (final item in batch) {
          final key = (item.record.id, item.record.playedAt);
          final next = _checkpoints[key];
          _checkpoints[key] = next == null ? item : _mergeProgress(item, next);
        }
        break;
      } finally {
        _writing = const [];
      }
    }
    _writer = null;
  }

  Future<void> flush() async {
    if (_pendingIdentities.isNotEmpty) await Future.wait(_pendingIdentities.toList());
    if (_checkpoints.isNotEmpty) _writer ??= Future.microtask(_drain);
    await _writer;
    if (_checkpoints.isNotEmpty && _writer == null) {
      throw FileSystemException('播放进度保存失败', file?.path);
    }
  }

  static Future<String?> _writeCheckpoints(String path, List<_Checkpoint> batch) => Isolate.run(() {
    final store = VideoPlaybackRecords(file: File(path));
    // Re-read under the same lock as record/remove. A late progress tick
    // cannot recreate a deleted item or replace a more recent session.
    store._update((latest) {
      var dirty = false;
      for (final item in batch) {
        dirty |= _applyProgress(latest, item);
      }
      return dirty;
    });
    return store.recoveryNotice;
  });

  static bool _applyProgress(List<_Stored> records, _Checkpoint update) {
    final index = records.indexWhere((item) => _sameSession(item.record, update.record));
    if (index < 0) return false;
    final stored = records[index];
    final entry = stored.record;
    final castSettings = update.settings;
    final settings = castSettings == null
        ? entry.castSettings
        : (speed: castSettings.speed, volume: castSettings.volume ?? entry.castSettings?.volume);
    final next = (
      record: (
        id: entry.id,
        title: entry.title,
        playedAt: entry.playedAt,
        path: entry.path,
        downloadId: entry.downloadId,
        positionMs: update.positionMs ?? entry.positionMs,
        castSettings: settings,
      ),
      identity: stored.identity ?? update.identity,
      durationMs: update.durationMs ?? stored.durationMs,
    );
    if (stored == next) return false;
    records[index] = next;
    return true;
  }

  void remove(VideoPlaybackRecord record) => removeRecords([record]);

  List<VideoPlaybackRecord> removeRecords(List<VideoPlaybackRecord> selected) {
    final keys = {for (final item in selected) (item.id, item.playedAt.toUtc())};
    final removed = <String, _Stored>{};
    _update((records) {
      records.removeWhere((item) {
        final entry = item.record;
        if (!keys.contains((entry.id, entry.playedAt.toUtc()))) return false;
        removed[entry.id] = item;
        return true;
      });
      return removed.isNotEmpty;
    });
    if (removed.isNotEmpty) _lastRemoved = removed;
    return [for (final item in removed.values) item.record];
  }

  void restoreRecords(List<VideoPlaybackRecord> removed) => _update((records) {
    final ids = records.map((item) => item.record.id).toSet();
    final before = records.length;
    for (final record in removed) {
      if (!ids.add(record.id)) continue;
      final saved = _lastRemoved[record.id];
      records.add(
        saved != null && _sameSession(saved.record, record)
            ? saved
            : (record: record, identity: null, durationMs: null),
      );
    }
    if (records.length == before) return false;
    records.sort((a, b) => b.record.playedAt.compareTo(a.record.playedAt));
    return true;
  });

  void clear() => _update((records) {
    if (records.isEmpty) return false;
    records.clear();
    _lastRemoved = const {};
    return true;
  });

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  HistoryRead<_Stored> _read() {
    final source = file;
    if (source == null) return (rows: [..._entries], warning: null);
    return readHistory<_Stored>(source, (entry) {
      if (entry case {
        'id': final String id,
        'title': final String title,
        'playedAt': final String timestamp,
      } when id.isNotEmpty) {
        if (DateTime.tryParse(timestamp) case final playedAt?) {
          return (
            durationMs: _duration(entry['durationMs']),
            identity: switch (entry['fileIdentity']) {
              final String stamp when stamp.isNotEmpty => stamp,
              _ => null,
            },
            record: (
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
                  speed:
                      CastPlaybackSpeed.values.where((speed) => speed.name == name).firstOrNull ??
                      CastPlaybackSpeed.normal,
                  volume: switch (entry['castVolume']) {
                    final int volume when volume >= 0 && volume <= 100 => volume,
                    _ => null,
                  },
                ),
                _ => null,
              },
            ),
          );
        }
      }
      return null;
    });
  }

  void _update(bool Function(List<_Stored>) change) {
    final destination = file;
    final updated = withProfileFileWriteLock(destination, () {
      final result = _read();
      recoveryNotice ??= result.warning;
      final latest = result.rows;
      // A synchronous episode change can arrive before the last 5-second
      // checkpoint reaches disk. Carry its settings into the new session.
      var changed = false;
      for (final item in [..._writing, ..._checkpoints.values]) {
        changed |= _applyProgress(latest, item);
      }
      changed |= change(latest);
      if ((changed || result.warning != null) && destination != null) {
        writeHistory(
          destination,
          jsonEncode([
            for (final (:record, :identity, :durationMs) in latest)
              {
                if (identity != null) 'fileIdentity': identity,
                if (durationMs != null) 'durationMs': durationMs,
                'id': record.id,
                'title': record.title,
                'playedAt': record.playedAt.toUtc().toIso8601String(),
                if (record.path != null) 'path': record.path,
                if (record.downloadId != null) 'downloadId': record.downloadId,
                if (record.positionMs != null) 'positionMs': record.positionMs,
                if (record.castSettings case final settings?) ...{
                  'castSpeed': settings.speed.name,
                  if (settings.volume != null) 'castVolume': settings.volume,
                },
              },
          ]),
          damaged: result.warning != null,
        );
      }
      return latest;
    });
    _publish(updated);
  }

  void _publish(List<_Stored> entries) {
    _loaded = true;
    if (_disposed || listEquals(_entries, entries)) return;
    _entries = List.unmodifiable(entries);
    _byId = {for (final item in entries) item.record.id: item};
    _records = List.unmodifiable(entries.map((item) => item.record));
    // Newest entries come first. Prefer them when multiple sessions share a file.
    _byDownload = {};
    _byPath = {};
    for (final record in _records) {
      if (record.downloadId case final id?) _byDownload.putIfAbsent(id, () => record);
      if (record.path case final path?) _byPath.putIfAbsent(videoPathKey(path), () => record);
    }
    notifyListeners();
  }
}

class VideoPlaybackRecording {
  VideoPlaybackRecording(this._history, this.initialMedia, {this.id, this.downloadId});

  final VideoPlaybackRecords _history;
  final String initialMedia;
  final String? id;
  final String? downloadId;
  String? _media;
  VideoPlaybackRecord? _entry;

  void start(String media, String title, {int? positionMs, int? durationMs}) {
    _media = media;
    _entry = null;
    try {
      _entry = _history.recordPlayback(
        media,
        title,
        id: media == initialMedia ? id : null,
        downloadId: media == initialMedia ? downloadId : null,
        positionMs: positionMs,
        durationMs: durationMs,
      );
      if (_entry case final entry?) _history._rememberFile(entry);
    } on Exception catch (error) {
      debugPrint('无法保存播放记录：$error');
    }
  }

  void savePosition(String media, int positionMs, {int? durationMs}) {
    try {
      _savePlayback(media, positionMs, null, durationMs);
    } on Exception catch (error) {
      debugPrint('无法保存播放进度：$error');
    }
  }

  void savePlayback(
    String media,
    int? positionMs,
    CastPlaybackSettings settings, {
    int? durationMs,
  }) => _savePlayback(media, positionMs, settings, durationMs);

  void _savePlayback(
    String media,
    int? positionMs,
    CastPlaybackSettings? settings,
    int? durationMs,
  ) {
    final entry = _entry;
    if (media != _media || entry == null) return;
    _history.savePlayback(entry, positionMs, castSettings: settings, durationMs: durationMs);
  }
}

class VideoPlaybackRecordsDialog extends StatefulWidget {
  const VideoPlaybackRecordsDialog({super.key, required this.history});

  final VideoPlaybackRecords history;

  @override
  State<VideoPlaybackRecordsDialog> createState() => _VideoPlaybackRecordsDialogState();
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
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('无法更新播放记录，请重试')));
    } on FormatException {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('无法读取播放记录')));
    }
  }

  List<VideoPlaybackRecord> _removed = const [];

  void _remove(BuildContext context, List<VideoPlaybackRecord> selected) {
    _edit(context, () {
      final removed = widget.history.removeRecords(selected);
      if (mounted && removed.isNotEmpty) setState(() => _removed = removed);
    });
  }

  Future<void> _confirmClear(
    BuildContext context,
    List<VideoPlaybackRecord> selected, {
    required bool filtered,
    required int hidden,
  }) async {
    final label = filtered ? '清除匹配的 ${selected.length} 条' : '清空全部 ${selected.length} 条';
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => WindowAlertDialog(
        title: Text('$label播放记录？'),
        content: Text(
          filtered
              ? '只移除本次搜索结果，其他记录和视频文件都会保留。'
              : hidden > 0
              ? '包括当前未显示的 $hidden 条记录。视频文件会保留。'
              : '视频文件会保留。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(filtered ? '清除' : '清空'),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      _remove(context, selected);
    }
  }

  String _formatTime(DateTime playedAt) {
    final time = playedAt.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
  }

  final _fileChecks = <(String, String?), Future<String?>>{};
  bool _choosing = false;
  String? _notice;

  // Inspect only rows built by the list. File IO may involve removable
  // drives or network shares and must not hold up opening the dialog.
  Future<String?> _fileStatus(String path, String? expected) async {
    final file = File(path);
    try {
      if (!await file.exists()) return '文件已失效';
      if (expected != null) {
        final current = await downloadFileIdentity(file);
        if (current != null && current != expected) return '文件已变更';
      }
    } on FileSystemException {
      return '文件不可用';
    }
    return null;
  }

  Widget _availability(VideoPlaybackRecord record, String path) {
    final stamp = widget.history.fileIdentity(record);
    final key = (path, stamp);
    return FutureBuilder<String?>(
      key: ValueKey(key),
      future: _fileChecks.putIfAbsent(key, () => _fileStatus(path, stamp)),
      builder: (context, result) {
        final message = result.data;
        if (message == null) return const SizedBox.shrink();
        return Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(message, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            TextButton.icon(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: _choosing ? null : () => _relocate(record),
              icon: const Icon(Icons.folder_open_outlined, size: 15),
              label: const Text('重新定位'),
            ),
          ],
        );
      },
    );
  }

  Future<File?> _chooseFile(String previous) async {
    if (Platform.isWindows) {
      const browser = MethodChannel('clear_download/browser');
      final paths = await browser.invokeListMethod<String>('pickPlaybackFile', {
        'folder': false,
        'initial': File(previous).parent.path,
      });
      return paths == null || paths.isEmpty ? null : File(paths.first);
    }
    const files = MethodChannel('clear_download/linux_files');
    final selected = await files.invokeMethod<String>('pickPlaybackFile');
    return selected == null ? null : File(selected);
  }

  Future<void> _relocate(VideoPlaybackRecord record) async {
    final previous = record.path;
    if (_choosing || previous == null) return;
    setState(() {
      _choosing = true;
      _notice = null;
    });
    try {
      final file = await _chooseFile(previous);
      if (file == null || !mounted) return;
      if (!isWindowsVideoFileName(file.path) || !await file.exists()) {
        _notice = '请选择有效的视频文件';
        return;
      }
      final identity = await downloadFileIdentity(file);
      if (!mounted) return;
      final expected = widget.history.fileIdentity(record);
      final sameFile = expected != null && identity == expected;
      bool keepProgress = sameFile;
      if (!sameFile) {
        final answer = await showAppDialog<bool>(
          context: context,
          builder: (context) => WindowAlertDialog(
            title: const Text('确认视频文件'),
            content: Text('无法确认“${file.uri.pathSegments.last}”是否为上次的视频。如果是原视频，可以保留进度和投屏设置。'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('重置进度和设置'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('保留进度和设置'),
              ),
            ],
          ),
        );
        if (answer == null || !mounted) return;
        keepProgress = answer;
      }
      final updated = widget.history.relocate(
        record,
        file,
        identity: identity,
        keepProgress: keepProgress,
      );
      if (!updated) {
        _notice = '该视频已有记录或原记录已更新，请重新选择';
        return;
      }
      _fileChecks.removeWhere((key, _) => key.$1 == previous || key.$1 == file.path);
      _notice = '已重新定位到 ${file.path}';
      if (_terms.isNotEmpty) {
        _search.clear();
        _terms = const [];
      }
    } on FileSystemException {
      _notice = '无法更新记录，请确认文件可用并重试';
    } on PlatformException {
      _notice = '无法打开文件选择器，请重试';
    } on MissingPluginException {
      _notice = '当前版本不支持选择视频文件';
    } finally {
      if (mounted) setState(() => _choosing = false);
    }
  }

  Widget _progress(VideoPlaybackRecord record, int total) {
    final position = (record.positionMs ?? 0).clamp(0, total);
    final remaining = total - position;
    final label = remaining == 0 ? '已播完' : '剩余 ${playbackClock(remaining)}';
    return Row(
      children: [
        Expanded(
          flex: 2,
          child: LinearProgressIndicator(
            value: position / total,
            minHeight: 4,
            borderRadius: BorderRadius.circular(4),
            semanticsLabel: '${record.title} 播放进度',
          ),
        ),
        const SizedBox(width: 10),
        Flexible(child: Text(label, style: Theme.of(context).textTheme.bodySmall)),
      ],
    );
  }

  String _recordSubtitle(VideoPlaybackRecord record) {
    final time = _formatTime(record.playedAt);
    final position = record.positionMs ?? 0;
    return position > 0 ? '$time · 播放到 ${playbackClock(position)}' : time;
  }

  Map<String, String> _directories(List<VideoPlaybackRecord> records) {
    final titles = <String, int>{};
    for (final record in records) {
      final key = record.title.toLowerCase();
      titles[key] = (titles[key] ?? 0) + 1;
    }
    final labels = <String, String>{};
    final choices = <String, List<String>>{};
    final counts = <(String, String), int>{};
    for (final record in records) {
      final key = record.title.toLowerCase();
      final path = record.path;
      if (titles[key] == 1 &&
          (_terms.isEmpty || path == null || matchesBrowserSearch(_terms, record.title, ''))) {
        continue;
      }
      if (path == null) {
        labels[record.id] = '下载任务 ${record.downloadId ?? record.id}';
        continue;
      }
      final parts = File(path).parent.uri.pathSegments.where((s) => s.isNotEmpty).toList();
      final options = choices[record.id] = <String>[];
      for (var i = parts.length - 1; i >= 0; i--) {
        final suffix = parts.skip(i).join(' / ');
        final pair = (key, suffix.toLowerCase());
        counts[pair] = (counts[pair] ?? 0) + 1;
        options.add(suffix);
      }
    }
    for (final record in records) {
      final options = choices[record.id];
      if (options == null) continue;
      labels[record.id] = options.firstWhere(
        (name) =>
            counts[(record.title.toLowerCase(), name.toLowerCase())] == 1 &&
            matchesBrowserSearch(_terms, record.title, name),
        orElse: () => record.path!,
      );
    }
    return labels;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.history,
    builder: (context, _) {
      final records = widget.history.records;
      final directories = _directories(records);
      final filtering = _terms.isNotEmpty;
      final matches = records
          .where((record) => matchesBrowserSearch(_terms, record.title, record.path ?? ''))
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
                hint: '搜索视频名称或目录',
                onChanged: (query) => setState(() => _terms = browserSearchTerms(query)),
                onOpenFirst: () {
                  if (matches.isNotEmpty) {
                    Navigator.pop(context, (record: matches.first, castDirectly: false));
                  }
                },
                onEmptyEscape: () => Navigator.pop(context),
              ),
              if ((_notice ?? widget.history.recoveryNotice) case final notice?)
                Tooltip(
                  message: notice,
                  child: Text(
                    notice,
                    style: Theme.of(context).textTheme.bodySmall,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              if (filtering || _removed.isNotEmpty) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        filtering
                            ? '匹配 ${matches.length} 条，共 ${records.length} 条'
                            : '已移除 ${_removed.length} 条记录',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    if (_removed.isNotEmpty)
                      TextButton(
                        onPressed: () => _edit(context, () {
                          widget.history.restoreRecords(_removed);
                          setState(() => _removed = const []);
                        }),
                        child: const Text('撤销删除'),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              Expanded(
                child: matches.isEmpty
                    ? Center(child: Text(records.isEmpty ? '暂无播放记录' : '未找到匹配的视频'))
                    : ListView.builder(
                        itemCount: matches.length,
                        itemBuilder: (context, index) {
                          final record = matches[index];
                          final directory = directories[record.id];
                          final settings = record.castSettings;
                          final contextName = [
                            if (directory != null) directory,
                            record.title,
                          ].join(' / ');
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
                                  icon: Icon(
                                    Icons.play_circle_outline,
                                    semanticLabel: '播放 $contextName',
                                  ),
                                ),
                                IconButton(
                                  tooltip: '投屏到电视',
                                  visualDensity: VisualDensity.compact,
                                  onPressed: record.path == null && record.downloadId == null
                                      ? null
                                      : () => Navigator.pop(context, (
                                          record: record,
                                          castDirectly: true,
                                        )),
                                  icon: Icon(Icons.cast, semanticLabel: '投屏 $contextName'),
                                ),
                              ],
                            ),
                            title: Tooltip(
                              message: record.path ?? record.title,
                              child: Text(
                                record.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (directory != null)
                                  Text(directory, maxLines: 1, overflow: TextOverflow.ellipsis),
                                Text(_recordSubtitle(record)),
                                if (widget.history.durationMs(record) case final duration?)
                                  _progress(record, duration),
                                if (settings != null)
                                  Text(
                                    '上次投屏 ${settings.speed.label}${settings.volume == null ? '' : ' · 音量 ${settings.volume}%'}',
                                  ),
                                if (record.path case final path?) _availability(record, path),
                              ],
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if ((record.positionMs ?? 0) > 0)
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    tooltip: '从头播放',
                                    icon: const Icon(Icons.replay, size: 19),
                                    onPressed: () => Navigator.pop(context, (
                                      record: (
                                        id: record.id,
                                        title: record.title,
                                        playedAt: record.playedAt,
                                        path: record.path,
                                        downloadId: record.downloadId,
                                        positionMs: 0,
                                        castSettings: record.castSettings,
                                      ),
                                      castDirectly: false,
                                    )),
                                  ),
                                IconButton(
                                  tooltip: '删除播放记录',
                                  onPressed: () => _remove(context, [record]),
                                  icon: const Icon(Icons.delete_outline),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
        actions: [
          if (filtering)
            TextButton(
              onPressed: matches.isEmpty
                  ? null
                  : () => _confirmClear(context, matches, filtered: true, hidden: 0),
              child: Text('清除匹配的 ${matches.length} 条'),
            ),
          TextButton(
            onPressed: records.isEmpty
                ? null
                : () => _confirmClear(
                    context,
                    records,
                    filtered: false,
                    hidden: records.length - matches.length,
                  ),
            child: Text(filtering ? '清空全部 ${records.length} 条' : '清空记录'),
          ),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
        ],
      );
    },
  );
}
