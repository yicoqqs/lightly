import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import 'bilibili_video.dart';
import 'bookmark_store.dart';
import 'cast_server.dart' show CastTranscodeResolution;
import 'dlna_cast.dart';
import 'douyin_video.dart';
import 'video_playback_records.dart';
import 'video_playlist.dart';

/// A reference to a local playback record or a public video page. Never
/// serialize a signed media URL, an HTTP header or the local server address.
class CastRecovery {
  const CastRecovery({
    required this.owner,
    required this.device,
    required this.title,
    required this.positionMs,
    this.udn,
    this.recordId,
    this.recordTime,
    this.page,
    this.fingerprint,
    this.speed = CastPlaybackSpeed.normal,
    this.volume,
    this.resolution = CastTranscodeResolution.source,
    this.mode = VideoPlaylistMode.sequential,
  });

  final String owner;
  final String device;
  final String? udn;
  final String title;
  final int positionMs;
  final String? recordId;
  final int? recordTime;
  final String? page;
  final String? fingerprint;
  final CastPlaybackSpeed speed;
  final int? volume;
  final CastTranscodeResolution resolution;
  final VideoPlaylistMode mode;

  static String? publicPage(String? source) {
    if (source == null) return null;
    final douyin = DouyinLink.parse(source);
    if (douyin != null && !douyin.isShortLink) return douyin.uri.toString();
    final bili = BilibiliLink.parse(source);
    if (bili?.id != null) return bili!.uri.toString();
    return null;
  }

  bool matches(CastDevice? recent) =>
      udn != null && udn!.isNotEmpty && recent?.udn == udn;

  VideoPlaybackRecord? resumeRecord(Iterable<VideoPlaybackRecord> records) {
    final entry = records
        .where(
          (e) =>
              e.id == recordId &&
              e.playedAt.microsecondsSinceEpoch == recordTime,
        )
        .firstOrNull;
    if (entry == null) return null;
    return (
      id: entry.id,
      title: entry.title,
      playedAt: entry.playedAt,
      path: entry.path,
      downloadId: entry.downloadId,
      positionMs: positionMs,
      castSettings: (
        speed: speed,
        volume: volume ?? entry.castSettings?.volume,
      ),
    );
  }

  Map<String, Object?> toJson() => {
    'owner': owner,
    'device': device,
    'udn': udn,
    'title': title.contains('://') ? '上次的视频' : title,
    'position': positionMs,
    if (recordId != null) 'record': recordId,
    if (recordTime != null) 'recordTime': recordTime,
    if (publicPage(page) case final url?) 'page': url,
    if (fingerprint != null) 'fingerprint': fingerprint,
    'speed': speed.name,
    'volume': volume,
    'resolution': resolution.name,
    'playlist': mode.name,
  };

  static CastRecovery? decode(String content) {
    try {
      final data = jsonDecode(content);
      if (data is! Map<String, dynamic> || data['owner'] is! String) {
        return null;
      }
      final id = data['record'] as String?;
      final page = publicPage(data['page'] as String?);
      final fingerprint = data['fingerprint'] as String?;
      final position = data['position'] as int;
      final volume = data['volume'] as int?;
      if (position < 0 ||
          position > 315360000000 ||
          volume != null && (volume < 0 || volume > 100) ||
          id == null && page == null && fingerprint == null) {
        return null;
      }
      return CastRecovery(
        owner: data['owner'] as String,
        device: data['device'] as String,
        title: data['title'] as String,
        udn: data['udn'] as String?,
        recordId: id,
        recordTime: data['recordTime'] as int?,
        page: page,
        fingerprint: fingerprint,
        positionMs: position,
        volume: volume,
        speed: CastPlaybackSpeed.values.byName(data['speed'] as String),
        resolution: CastTranscodeResolution.values.byName(
          data['resolution'] as String,
        ),
        mode: VideoPlaylistMode.values.byName(data['playlist'] as String),
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    } on ArgumentError {
      return null;
    }
  }
}

/// Serialize checkpoints off the UI thread. A late close in one browser
/// window must never delete a newer recovery record from another window.
class CastRecoveryStore {
  CastRecoveryStore(this.file);
  final File? file;
  Future<void> _pending = Future.value();

  Future<void> flush() => _pending;

  Future<CastRecovery?> read() async {
    await _pending;
    final source = file;
    if (source == null) return null;
    try {
      if (!await source.exists() || await source.length() > 65536) return null;
      return CastRecovery.decode(await source.readAsString());
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<void> save(CastRecovery recovery, {required bool first}) =>
      _queue(recovery.owner, jsonEncode(recovery.toJson()), first);
  Future<void> forget(String owner) => _queue(owner, null, false);

  Future<void> _queue(String owner, String? content, bool first) {
    final source = file;
    if (source == null) return Future.value();
    return _pending = _pending
        .then((_) => _write(source, owner, content, first))
        .catchError((Object e) => debugPrint('无法保存投屏恢复信息：$e'));
  }

  static Future<void> _write(
    File source,
    String owner,
    String? content,
    bool first,
  ) => Isolate.run(
    () => withProfileFileWriteLock(source, () {
      if (!first &&
          (!source.existsSync() ||
              CastRecovery.decode(source.readAsStringSync())?.owner != owner)) {
        return;
      }
      if (content == null) {
        source.deleteSync();
        return;
      }
      final tmp = File('${source.path}.$pid.tmp');
      tmp.writeAsStringSync(content, flush: true);
      tmp.renameSync(source.path);
    }),
  );
}
