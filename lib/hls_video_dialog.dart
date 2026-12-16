import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';

import 'desktop_paths.dart';
import 'floating_dialog.dart';
import 'video_download_dialog.dart';
import 'windows_media_proxy.dart';

const hlsDownloadPrefix = 'clear-hls:';
const dashDownloadPrefix = 'clear-dash:';
const youtubeDownloadAction = 'clear-youtube';
const hlsMaxConnections = 6;

typedef YoutubeSelection = ({Uri url, String filename, int height});
typedef YoutubeCastQualities = ({
  String title,
  Map<int, YoutubeCastSelection> byHeight,
});
typedef YoutubeCastMedia = ({
  String media,
  String? title,
  Map<String, String> headers,
  String? proxy,
  Future<void> Function()? dispose,
});

class YoutubeCastSelection {
  const YoutubeCastSelection._(
    this.height,
    this.title,
    this._formats,
    this._headers,
    this._duration,
  );

  final int height;
  final String title;
  final List<Map> _formats;
  final Map<String, String> _headers;
  final Object? _duration;

  bool get hasCombined => _formats.any(_isCombinedYoutubeCastFormat);
}

Uri? youtubeVideoUrl(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !['http', 'https'].contains(uri.scheme) ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  final id = switch (uri.host) {
    'www.youtube.com' ||
    'youtube.com' ||
    'm.youtube.com' when uri.path == '/watch' => uri.queryParameters['v'],
    'youtu.be' when uri.pathSegments.length == 1 => uri.pathSegments.first,
    _ => null,
  };
  if (id == null || !RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(id)) return null;
  return Uri.https('www.youtube.com', '/watch', {'v': id});
}

typedef HlsSelection = ({Uri playlist, Uri page, String filename});

typedef _Variant = ({Uri uri, String label});
typedef _HlsResource = ({Uri uri, _HlsKey? key, BigInt? iv});
typedef HlsTransferProgress = ({
  int completed,
  int total,
  int bytes,
  int bytesPerSecond,
  double fraction,
});

class _HlsKey {
  _HlsKey(this.uri, this.iv);

  final Uri uri;
  final BigInt? iv;
}

const _localHlsTags = {
  '#EXTM3U',
  '#EXTINF',
  '#EXT-X-VERSION',
  '#EXT-X-TARGETDURATION',
  '#EXT-X-MEDIA-SEQUENCE',
  '#EXT-X-DISCONTINUITY-SEQUENCE',
  '#EXT-X-DISCONTINUITY',
  '#EXT-X-BYTERANGE',
  '#EXT-X-ENDLIST',
  '#EXT-X-PLAYLIST-TYPE',
  '#EXT-X-INDEPENDENT-SEGMENTS',
  '#EXT-X-GAP',
};
final _mapUri = RegExp(r'\bURI="([^"]+)"');
final _localSegment = RegExp(
  r'^segment-\d+\.(m4s|mp4|ts|aac|mp3|m4a|vtt)$',
  caseSensitive: false,
);

final _invalidFilename = RegExp(r'[<>:"/\\|?*\x00-\x1f]');
final _reservedFilename = RegExp(
  r'^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)',
  caseSensitive: false,
);

String? _filenameError(String value) {
  final name = value.trim();
  if (name.isEmpty || name.toLowerCase() == '.mp4') return '请输入文件名';
  if (_invalidFilename.hasMatch(name) ||
      _reservedFilename.hasMatch(name) ||
      name.endsWith('.')) {
    return '请输入有效的 Windows 文件名';
  }
  if (name.length > 160) return '文件名不能超过 160 个字符';
  return null;
}

String _mp4Name(String value) {
  final name = value.trim();
  return name.toLowerCase().endsWith('.mp4') ? name : '$name.mp4';
}

class HlsDownloadControl {
  HttpClient? _client;
  Process? _process;
  bool paused = false;
  bool _merging = false;

  bool get canPause => !paused && !_merging;

  void pause() {
    if (canPause) cancel();
  }

  void cancel() {
    if (paused) return;
    paused = true;
    _client?.close(force: true);
    if (_process case final process?) unawaited(_stopStreamProcess(process));
  }

  void _checkPaused() {
    if (paused) throw const FormatException('下载已暂停');
  }
}

Directory hlsTaskDirectory(Directory directory, String id) {
  if (!RegExp(r'^[a-f0-9]{24}$').hasMatch(id)) {
    throw const FormatException('下载续传记录无效');
  }
  return Directory('${directory.path}${Platform.pathSeparator}.hls-task-$id');
}

Future<File> downloadHlsVideo(
  HlsSelection selection,
  Directory directory,
  String taskId,
  HlsDownloadControl control,
  ValueChanged<HlsTransferProgress> onProgress,
  ValueChanged<double?> onMerge, {
  int connections = hlsMaxConnections,
}) async {
  await directory.create(recursive: true);
  final workspace = hlsTaskDirectory(directory, taskId);
  final workspaceType = await FileSystemEntity.type(
    workspace.path,
    followLinks: false,
  );
  if (workspaceType != FileSystemEntityType.notFound &&
      workspaceType != FileSystemEntityType.directory) {
    throw const FormatException('下载续传目录不可用');
  }
  await workspace.create();
  final separator = Platform.pathSeparator;
  final filename = _mp4Name(selection.filename);
  final nameError = _filenameError(filename);
  if (nameError != null) throw FormatException(nameError);
  final checkpoint = File('${workspace.path}${separator}checkpoint.json');
  final record = await checkpoint.exists()
      ? jsonDecode(await checkpoint.readAsString())
      : null;
  Directory? cached;
  if (record case {
    'folder': final String folder,
  } when RegExp(r'^parts-[a-zA-Z0-9]+$').hasMatch(folder)) {
    final candidate = Directory('${workspace.path}$separator$folder');
    if (await FileSystemEntity.type(candidate.path, followLinks: false) ==
        FileSystemEntityType.directory) {
      cached = candidate;
    }
  }
  if (cached != null) {
    final local = File('${cached.path}${separator}video.m3u8');
    final lines = await _readyPlaylist(local, cached);
    if (lines != null) {
      return _convertHls(local, lines, directory, filename, control, onMerge);
    }
  }

  final referer = '${selection.page.origin}/';
  final workers = connections.clamp(1, hlsMaxConnections);
  late final List<String> localPlaylist;
  late final Directory temporary;
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..maxConnectionsPerHost = workers;
  control._client = client;
  const timeout = Duration(seconds: 30);
  try {
    control._checkPaused();
    final playlist = await _readPlaylist(
      selection.playlist,
      referer,
      client: client,
    );
    final (:lines, :resources) = _planHls(playlist);
    localPlaylist = lines;
    final keys = <_HlsKey, ({SecretKey secret, String digest})>{};
    for (final key
        in resources.keys.map((resource) => resource.key).nonNulls.toSet()) {
      control._checkPaused();
      final bytes = await _readHlsKey(client, key.uri, referer, timeout);
      keys[key] = (
        secret: SecretKey(bytes),
        digest: base64UrlEncode((await Sha256().hash(bytes)).bytes),
      );
    }
    // Keep the previous checkpoint shape for clear streams.
    final manifestKey = jsonEncode([
      localPlaylist,
      [
        for (final resource in resources.keys)
          if (resource.key == null)
            resource.uri.toString()
          else
            [
              resource.uri.toString(),
              keys[resource.key]!.digest,
              resource.iv.toString(),
            ],
      ],
    ]);
    control._checkPaused();
    if (record is! Map || record['manifest'] != manifestKey) cached = null;
    temporary = cached ?? await workspace.createTemp('parts-');
    if (cached == null) {
      final next = await File('${checkpoint.path}.tmp').writeAsString(
        jsonEncode({
          'manifest': manifestKey,
          'folder': temporary.path.split(separator).last,
        }),
        flush: true,
      );
      await next.rename(checkpoint.path);
    }

    final ready = <String>{};
    var savedBytes = 0;
    if (cached != null) {
      final segmentNames = resources.values.toSet();
      await for (final entry in temporary.list(followLinks: false)) {
        control._checkPaused();
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (!segmentNames.contains(name)) continue;
        final length = await entry.length();
        if (length > 0) {
          ready.add(name);
          savedBytes += length;
        }
      }
    }
    final missing = resources.entries
        .where((part) => !ready.contains(part.value))
        .toList();
    var downloaded = ready.length;
    var networkBytes = 0;
    final receiving = <int, ({int bytes, double fraction})>{};
    final clock = Stopwatch()..start();
    var lastReport = 0;
    var lastBytes = 0;
    var speed = 0;
    void report({bool force = false}) {
      if (control.paused) return;
      final elapsed = clock.elapsedMilliseconds - lastReport;
      if (elapsed >= 250 ||
          (force && speed == 0 && elapsed > 0 && networkBytes > lastBytes)) {
        speed = ((networkBytes - lastBytes) * 1000 / elapsed).round();
        lastBytes = networkBytes;
        lastReport = clock.elapsedMilliseconds;
      } else if (!force) {
        return;
      }
      var bytes = savedBytes;
      var progress = downloaded.toDouble();
      for (final part in receiving.values) {
        bytes += part.bytes;
        progress += part.fraction;
      }
      onProgress((
        completed: downloaded,
        total: resources.length,
        bytes: bytes,
        bytesPerSecond: speed,
        fraction: progress / resources.length,
      ));
    }

    var next = 0;
    var stopping = false;
    Future<void> downloadParts() async {
      try {
        while (!stopping && next < missing.length) {
          final index = next++;
          final resource = missing[index];
          final (:uri, :key, :iv) = resource.key;
          final target = File('${temporary.path}$separator${resource.value}');
          for (var attempt = 0; !stopping; attempt++) {
            control._checkPaused();
            try {
              final bytes = await _downloadHlsSegment(
                client: client,
                uri: uri,
                referer: referer,
                target: target,
                control: control,
                timeout: timeout,
                key: keys[key]?.secret,
                iv: iv,
                onChunk: (length, received, expected) {
                  networkBytes += length;
                  receiving[index] = (
                    bytes: received,
                    fraction: expected > 0
                        ? (received / expected).clamp(0.0, 0.99)
                        : 0.0,
                  );
                  report();
                },
              );
              receiving.remove(index);
              savedBytes += bytes;
              downloaded++;
              report();
              break;
            } catch (error) {
              receiving.remove(index);
              final retryable =
                  error is TimeoutException ||
                  error is SocketException ||
                  error is HttpException ||
                  (error is _HlsSegmentHttpError && error.retryable);
              if (stopping || control.paused || attempt >= 2 || !retryable) {
                rethrow;
              }
              await Future<void>.delayed(
                Duration(milliseconds: 450 * (attempt + 1)),
              );
            }
          }
        }
      } catch (_) {
        if (stopping) return;
        stopping = true;
        client.close(force: true);
        rethrow;
      }
    }

    report(force: true);
    await Future.wait(
      List.generate(min(workers, missing.length), (_) => downloadParts()),
    );
    control._checkPaused();
    report(force: true);
  } on TimeoutException {
    throw const FormatException('视频分片下载超时');
  } finally {
    client.close(force: true);
    control._client = null;
  }
  final local = File('${temporary.path}${separator}video.m3u8');
  final pending = await File(
    '${local.path}.part',
  ).writeAsString('${localPlaylist.join('\n')}\n', flush: true);
  await pending.rename(local.path);
  return _convertHls(
    local,
    localPlaylist,
    directory,
    filename,
    control,
    onMerge,
  );
}

class _HlsSegmentHttpError extends FormatException {
  _HlsSegmentHttpError(this.status) : super('分片下载失败（HTTP $status）');

  final int status;

  bool get retryable =>
      status == HttpStatus.requestTimeout ||
      status == HttpStatus.tooManyRequests ||
      (status >= 500 && status < 600);
}

Future<int> _downloadHlsSegment({
  required HttpClient client,
  required Uri uri,
  required String referer,
  required File target,
  required HlsDownloadControl control,
  required Duration timeout,
  required SecretKey? key,
  required BigInt? iv,
  required void Function(int length, int received, int expected) onChunk,
}) async {
  final request = await client.getUrl(uri).timeout(timeout);
  request.headers.set(HttpHeaders.refererHeader, referer);
  final file = File('${target.path}.part');
  try {
    final response = await request.close().timeout(timeout);
    if (response.statusCode != HttpStatus.ok) {
      await response.listen(null).cancel();
      throw _HlsSegmentHttpError(response.statusCode);
    }
    final expected =
        response.compressionState ==
            HttpClientResponseCompressionState.decompressed
        ? -1
        : response.contentLength;
    var received = 0;
    final chunks = response.timeout(timeout).map((chunk) {
      control._checkPaused();
      received += chunk.length;
      onChunk(chunk.length, received, expected);
      return chunk;
    });
    final sink = file.openWrite();
    try {
      await sink.addStream(
        key == null ? chunks : _decryptSegment(chunks, key, iv!),
      );
    } finally {
      await sink.close();
    }
    control._checkPaused();
    if (expected >= 0 && received != expected) {
      throw const FormatException('视频分片不完整');
    }
    final length = await file.length();
    if (length == 0) throw const FormatException('收到空视频分片');
    await file.rename(target.path);
    return length;
  } catch (_) {
    request.abort();
    if (await file.exists()) await file.delete();
    rethrow;
  }
}

Future<List<String>?> _readyPlaylist(File playlist, Directory cache) async {
  if (await FileSystemEntity.type(playlist.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return null;
  }
  final lines = await playlist.readAsLines();
  if (lines.isEmpty ||
      lines.first != '#EXTM3U' ||
      !lines.contains('#EXT-X-ENDLIST')) {
    return null;
  }
  final segments = <String>{};
  for (final line in lines) {
    if (line.startsWith('#EXT-X-MAP:')) {
      final matches = _mapUri.allMatches(line);
      if (matches.length != 1) return null;
      final uri = matches.single[1]!;
      if (!_localSegment.hasMatch(uri)) return null;
      segments.add(uri);
    } else if (_localSegment.hasMatch(line)) {
      segments.add(line);
    } else if (!_localHlsTags.contains(line.split(':').first)) {
      return null;
    }
  }
  if (segments.isEmpty) return null;
  for (final segment in segments) {
    final file = File('${cache.path}${Platform.pathSeparator}$segment');
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() == 0) {
      return null;
    }
  }
  return lines;
}

Future<File> _convertHls(
  File local,
  List<String> lines,
  Directory directory,
  String filename,
  HlsDownloadControl control,
  ValueChanged<double?> onMerge,
) async {
  control._checkPaused();
  control._merging = true;
  final duration = lines
      .where((line) => line.startsWith('#EXTINF:'))
      .map((line) => double.tryParse(line.substring(8).split(',').first) ?? 0)
      .fold(0.0, (total, seconds) => total + seconds);
  return _writeMp4(
    inputArguments: ['-protocol_whitelist', 'file', '-i', local.path],
    output: File('${local.parent.path}${Platform.pathSeparator}video.mp4'),
    directory: directory,
    filename: filename,
    duration: duration,
    control: control,
    onProgress: onMerge,
    failure: '视频分片已下载，但合并失败',
  );
}

Future<File> downloadDashVideo(
  HlsSelection selection,
  Directory directory,
  String taskId,
  HlsDownloadControl control,
  void Function(double? progress, int speed, bool merging) onProgress,
) async {
  final referer = '${selection.page.origin}/';
  final manifest = await _inspectDash(selection.playlist, referer);
  return _downloadResumableVideo(
    source: manifest.uri,
    filename: selection.filename,
    directory: directory,
    taskId: taskId,
    control: control,
    cacheKey: manifest.cacheKey,
    extractorArguments: ['--use-extractors', 'Generic', '--referer', referer],
    format: 'bv[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv+ba/b/bv',
    failure: 'DASH 下载或合并失败，请检查视频源是否仍可播放',
    onProgress: onProgress,
  );
}

Future<File> _writeMp4({
  required List<String> inputArguments,
  required File output,
  required Directory directory,
  required String filename,
  required double duration,
  required HlsDownloadControl control,
  required ValueChanged<double?> onProgress,
  required String failure,
}) async {
  final hasDuration = duration.isFinite && duration > 0;
  onProgress(hasDuration ? 0 : null);
  control._checkPaused();
  try {
    final process = await Process.start(
      ffmpegExecutable,
      [
        '-nostdin',
        '-y',
        '-loglevel',
        'error',
        '-nostats',
        '-stats_period',
        '0.25',
        '-progress',
        'pipe:1',
        ...inputArguments,
        '-c',
        'copy',
        '-movflags',
        '+faststart',
        output.path,
      ],
    );
    control._process = process;
    if (control.paused) await _stopStreamProcess(process);
    final progress = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((line) {
          if (control.paused || !hasDuration || !line.startsWith('out_time_us=')) {
            return;
          }
          final timestamp = int.tryParse(line.substring(12));
          if (timestamp != null) {
            onProgress(
              (timestamp / Duration.microsecondsPerSecond / duration).clamp(
                0.0,
                0.99,
              ),
            );
          }
        });
    unawaited(process.stderr.drain<void>());
    final status = await process.exitCode.timeout(
      const Duration(minutes: 30),
      onTimeout: () async {
        process.kill();
        await process.exitCode;
        return -1;
      },
    );
    await progress;
    if (status != 0 || !await output.exists() || await output.length() == 0) {
      throw FormatException(failure);
    }
    control._checkPaused();
    return await _saveMp4(output, directory, filename);
  } on ProcessException {
    throw const FormatException('无法启动 FFmpeg，请检查程序目录');
  } finally {
    control._process = null;
  }
}

Future<File> _saveMp4(File output, Directory directory, String filename) async {
  final separator = Platform.pathSeparator;
  final stem = filename.substring(0, filename.length - 4);
  for (var index = 0; ; index++) {
    final candidate = index == 0 ? filename : '$stem (${index + 1}).mp4';
    final destination = File('${directory.path}$separator$candidate');
    try {
      await destination.create(exclusive: true);
    } on PathExistsException {
      continue;
    }
    File saved;
    try {
      saved = await output.rename(destination.path);
    } catch (_) {
      await destination.delete();
      rethrow;
    }
    return saved;
  }
}

Future<Process> _startStreamProcess(
  Uri source,
  List<String> arguments, {
  File? resolvedInfo,
}) async {
  if (!['http', 'https'].contains(source.scheme) ||
      source.userInfo.isNotEmpty) {
    throw const FormatException('视频源地址无效');
  }
  final name = Platform.isMacOS ? 'yt-dlp' : 'yt-dlp.exe';
  final executable = File(
    '${File(Platform.resolvedExecutable).parent.path}'
    '${Platform.pathSeparator}$name',
  );
  final bundled = await executable.exists();
  if (!bundled && !Platform.isMacOS) {
    throw FormatException('应用目录缺少视频下载组件 $name');
  }
  final homebrew = '/usr/local/bin/$name';
  final program = bundled
      ? executable.path
      : await File(homebrew).exists()
      ? homebrew
      : name;
  final path = Platform.environment['PATH'] ?? '/usr/bin:/bin:/usr/sbin:/sbin';
  final bundledNode = File(
    '${executable.parent.path}${Platform.pathSeparator}'
    '${Platform.isWindows ? 'node.exe' : 'node'}',
  );
  final hasBundledNode =
      (Platform.isMacOS || Platform.isWindows) && await bundledNode.exists();
  final nodeRuntime = hasBundledNode
      ? 'node:${bundledNode.path}'
      : 'node';
  return Process.start(program, [
    '--ignore-config',
    '--no-plugin-dirs',
    '--no-cache-dir',
    '--no-playlist',
    '--no-color',
    '--encoding',
    'utf-8',
    if (Platform.isWindows && hasBundledNode) '--no-js-runtimes',
    '--js-runtimes',
    nodeRuntime,
    '--socket-timeout',
    '20',
    '--retries',
    '2',
    ...arguments,
    if (resolvedInfo != null) ...[
      '--load-info-json',
      resolvedInfo.path,
    ] else ...[
      '--',
      source.toString(),
    ],
  ], environment: Platform.isMacOS ? {'PATH': '/usr/local/bin:$path'} : null);
}

Future<void> _stopStreamProcess(Process process) async {
  final windows = Platform.environment['SystemRoot'];
  if (Platform.isWindows && windows != null) {
    try {
      final result = await Process.run('$windows\\System32\\taskkill.exe', [
        '/PID',
        process.pid.toString(),
        '/T',
        '/F',
      ]);
      if (result.exitCode == 0) return;
    } on ProcessException {
      // Fall back to the process handle if the system utility is unavailable.
    }
  }
  process.kill();
}

Future<int> _streamProcessExit(Process process, Duration timeout) =>
    process.exitCode.timeout(
      timeout,
      onTimeout: () async {
        await _stopStreamProcess(process);
        await process.exitCode;
        return -1;
      },
    );

Future<Map<String, dynamic>> _readYoutubeInfo(
  Uri url, {
  required FormatException unavailable,
  HlsDownloadControl? control,
}) async {
  final source = youtubeVideoUrl(url.toString());
  if (source == null) throw const FormatException('无效的 YouTube 视频链接');
  control?._checkPaused();
  final process = await _startStreamProcess(source, [
    '--dump-single-json',
    '--skip-download',
  ]);
  if (control != null) control._process = process;
  final stdout = process.stdout.transform(utf8.decoder).join();
  unawaited(process.stderr.drain<void>());
  final int status;
  final String response;
  try {
    if (control?.paused == true) await _stopStreamProcess(process);
    status = await _streamProcessExit(process, const Duration(seconds: 80));
    response = await stdout;
  } finally {
    if (control != null) control._process = null;
  }
  control?._checkPaused();
  if (status != 0 || response.isEmpty) throw unavailable;
  final Object? data;
  try {
    data = jsonDecode(response);
  } on FormatException {
    throw unavailable;
  }
  if (data is! Map<String, dynamic>) throw unavailable;
  return data;
}

Iterable<Map> _youtubeFormats(Map info) {
  final formats = info['formats'];
  if (formats is! List) return const [];
  return formats.whereType<Map>().where(
    (format) => format['has_drm'] != true && format['url'] is String,
  );
}

Future<({String title, List<int> heights})> _inspectYoutube(Uri url) async {
  const unavailable = FormatException('此 YouTube 视频当前未解析到可下载格式');
  final data = await _readYoutubeInfo(url, unavailable: unavailable);
  if (data['is_live'] == true) throw const FormatException('暂不支持 YouTube 直播下载');
  final formats = _youtubeFormats(data);
  final hasAudio = formats.any(
    (format) =>
        format['ext'] == 'm4a' &&
        format['vcodec'] == 'none' &&
        format['acodec'] != null &&
        format['acodec'] != 'none',
  );
  final heights = <int>{
    for (final format in formats)
      if (format['ext'] == 'mp4' &&
          format['vcodec'] != null &&
          format['vcodec'] != 'none' &&
          (hasAudio ||
              (format['acodec'] != null && format['acodec'] != 'none')) &&
          format['height'] is int)
        format['height'] as int,
  }.toList()..sort((a, b) => b.compareTo(a));
  if (heights.isEmpty) throw unavailable;
  return (title: data['title'] as String? ?? '', heights: heights);
}

Future<File> downloadYoutubeVideo(
  YoutubeSelection selection,
  Directory directory,
  String taskId,
  HlsDownloadControl control,
  void Function(double? progress, int speed, bool merging) onProgress,
) async {
  final source = youtubeVideoUrl(selection.url.toString());
  if (source == null) throw const FormatException('无效的 YouTube 视频链接');
  final height = selection.height;
  return _downloadResumableVideo(
    source: source,
    filename: selection.filename,
    directory: directory,
    taskId: taskId,
    control: control,
    extractorArguments: const [],
    format:
        'bv[height=$height][ext=mp4]+ba[ext=m4a]/b[height=$height][ext=mp4]',
    failure: 'YouTube 下载失败，所选清晰度可能已不可用',
    onProgress: onProgress,
  );
}

const _youtubeCastUnavailable = FormatException('未能解析可投屏的 YouTube 视频源，请稍后重试');

void _checkYoutubeCastInfo(Map info) {
  if (info['has_drm'] == true) throw _youtubeCastUnavailable;
  if (info['is_live'] == true || info['is_upcoming'] == true) {
    throw const FormatException('此投屏方式适用于 YouTube 点播视频');
  }
}

Future<YoutubeCastQualities> loadYoutubeCastQualities(
  Uri video,
  HlsDownloadControl control,
) async => youtubeCastQualitiesFromInfo(
  await _readYoutubeInfo(video, unavailable: _youtubeCastUnavailable, control: control),
);

YoutubeCastQualities youtubeCastQualitiesFromInfo(Map info) {
  _checkYoutubeCastInfo(info);
  final formats = _youtubeFormats(info).where(
    (format) => _youtubeCastAddress(format['url']) != null,
  );
  final audio = formats.where(
    (format) => format['ext'] == 'm4a' &&
        format['vcodec'] == 'none' &&
        _isYoutubeAac(format['acodec']),
  ).toList();
  final options = <int, List<Map>>{};
  for (final format in formats) {
    final height = format['height'];
    final codec = format['vcodec'];
    if (height is! int || height <= 0 || format['ext'] != 'mp4' ||
        codec is! String || !codec.startsWith('avc1')) {
      continue;
    }
    if (_isCombinedYoutubeCastFormat(format) ||
        (audio.isNotEmpty && format['acodec'] == 'none')) {
      (options[height] ??= []).add(format);
    }
  }
  if (options.isEmpty) throw _youtubeCastUnavailable;
  final heights = options.keys.toList()..sort((a, b) => b.compareTo(a));
  final title = info['title'] is String ? info['title'] as String : '';
  final headers = _youtubeCastHeaders(info['http_headers']);
  return (
    title: title,
    byHeight: {
      for (final height in heights)
        height: YoutubeCastSelection._(
          height, title, [...options[height]!, ...audio], headers, info['duration'],
        ),
    },
  );
}

bool _isYoutubeAac(Object? value) => value is String && value.startsWith('mp4a');

bool _isCombinedYoutubeCastFormat(Map format) =>
    _isYoutubeAac(format['acodec']) &&
    format['vcodec'] != 'none' &&
    format['protocol'] == 'https';

Uri? _youtubeCastAddress(Object? address) {
  final url = address is String ? Uri.tryParse(address) : null;
  return url != null &&
          url.scheme == 'https' &&
          url.userInfo.isEmpty &&
          url.port == 443 &&
          url.host.endsWith('.googlevideo.com')
      ? url
      : null;
}

Map<String, String> _youtubeCastHeaders(Object? reported) {
  const forwarded = {'user-agent', 'referer', 'origin', 'accept-language'};
  return {
    if (reported is Map)
      for (final entry in reported.entries)
        if (entry.key is String &&
            entry.value is String &&
            forwarded.contains((entry.key as String).toLowerCase()))
          (entry.key as String).toLowerCase(): entry.value as String,
  };
}

Future<YoutubeCastMedia> prepareYoutubeCast(
  Uri source,
  YoutubeCastSelection selection,
  HlsDownloadControl control,
  void Function() onPrepareMp4,
) async {
  final video = youtubeVideoUrl(source.toString());
  if (video == null) throw const FormatException('无效的 YouTube 视频链接');
  final height = selection.height;
  final format = 'b[height=$height][ext=mp4][vcodec^=avc1][acodec^=mp4a][protocol=https]/'
      'bv[height=$height][ext=mp4][vcodec^=avc1]+ba[ext=m4a][acodec^=mp4a]';
  for (final candidate in selection._formats.reversed.where(_isCombinedYoutubeCastFormat)) {
    control._checkPaused();
    final url = _youtubeCastAddress(candidate['url'])!;
    final headers = {
      ...selection._headers,
      ..._youtubeCastHeaders(candidate['http_headers']),
    };
    final proxy = windowsMediaProxy(url);
    if (await _canRelayYoutube(url, video, headers, proxy, control)) {
      return (
        media: url.toString(),
        title: selection.title,
        headers: headers,
        proxy: proxy,
        dispose: null,
      );
    }
  }

  // TVs generally need one seekable file when the source has separate tracks.
  control._checkPaused();
  onPrepareMp4();
  final directory = await Directory.systemTemp.createTemp('lightly-youtube-cast-');
  Future<void> cleanup() async {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // Temporary storage is best-effort after the media server has closed.
    }
  }

  try {
    final info = File.fromUri(directory.uri.resolve('cast.info.json'));
    // Keep the resolved tracks. Supplying a webpage URL makes yt-dlp re-extract on failure.
    await info.writeAsString(jsonEncode({
      'id': video.queryParameters['v'],
      'title': selection.title,
      'duration': selection._duration,
      'http_headers': selection._headers,
      'formats': selection._formats,
    }));
    final File file;
    try {
      file = await _downloadResumableVideo(
        source: video,
        resolvedInfo: info,
        filename: 'YouTube.mp4',
        directory: directory,
        taskId: '000000000000000000000000',
        control: control,
        extractorArguments: const ['--check-formats'],
        format: format,
        failure: '${height}p 播放地址暂不可用，请重新选择清晰度',
        onProgress: (_, _, _) {},
      );
    } finally {
      try {
        await info.delete();
      } on FileSystemException {
        // Session cleanup also removes the temporary metadata file.
      }
    }
    return (
      media: file.path,
      title: selection.title,
      headers: const <String, String>{},
      proxy: null,
      dispose: cleanup,
    );
  } catch (_) {
    await cleanup();
    rethrow;
  }
}

Future<bool> _canRelayYoutube(
  Uri url,
  Uri page,
  Map<String, String> headers,
  String? proxy,
  HlsDownloadControl control,
) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..autoUncompress = false;
  if (proxy != null) client.findProxy = (_) => proxy;
  control._client = client;
  try {
    if (control.paused) return false;
    final request = await client.getUrl(url);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.refererHeader, page.toString());
    headers.forEach(request.headers.set);
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
    final response = await request.close().timeout(const Duration(seconds: 6));
    return response.statusCode == HttpStatus.partialContent &&
        response.headers.value(HttpHeaders.contentRangeHeader) != null;
  } on IOException {
    return false;
  } on TimeoutException {
    return false;
  } finally {
    client.close(force: true);
    control._client = null;
  }
}

Future<File> _downloadResumableVideo({
  required Uri source,
  required String filename,
  required Directory directory,
  required String taskId,
  required HlsDownloadControl control,
  required List<String> extractorArguments,
  required String format,
  required String failure,
  required void Function(double? progress, int speed, bool merging) onProgress,
  String? cacheKey,
  File? resolvedInfo,
}) async {
  final taskDirectory = hlsTaskDirectory(directory, taskId);
  final separator = Platform.pathSeparator;
  final workspace = cacheKey == null
      ? taskDirectory
      : Directory('${taskDirectory.path}$separator$cacheKey');
  if (await FileSystemEntity.type(taskDirectory.path, followLinks: false) ==
          FileSystemEntityType.link ||
      await FileSystemEntity.type(workspace.path, followLinks: false) ==
          FileSystemEntityType.link) {
    throw const FormatException('视频临时目录不可用');
  }
  await workspace.create(recursive: true);
  final error = _filenameError(filename);
  if (error != null) throw FormatException(error);
  control._checkPaused();
  final process = await _startStreamProcess(source, [
    ...extractorArguments,
    '--no-simulate',
    '--continue',
    '--part',
    '--no-overwrites',
    '--abort-on-unavailable-fragments',
    '--downloader',
    'native',
    '--newline',
    '--progress',
    '--progress-delta',
    '0.35',
    '--progress-template',
    'download:clear-progress|%(progress._percent_str)s|%(progress.speed)s',
    '--progress-template',
    'postprocess:clear-merge',
    '--print',
    'after_move:clear-output|%(format_id)s',
    if (!Platform.isMacOS || ffmpegExecutable != 'ffmpeg') ...[
      '--ffmpeg-location',
      Platform.isMacOS ? ffmpegExecutable : File(Platform.resolvedExecutable).parent.path,
    ],
    '-f',
    format,
    '--merge-output-format',
    'mp4',
    '--remux-video',
    'mp4',
    '-P',
    workspace.path,
    '-o',
    'video.%(format_id)s.%(ext)s',
  ], resolvedInfo: resolvedInfo);
  control._process = process;
  if (control.paused) await _stopStreamProcess(process);
  String? completedFormat;
  unawaited(process.stderr.drain<void>());
  final progress = process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .forEach((line) {
        if (line == 'clear-merge') {
          control._merging = true;
          if (!control.paused) onProgress(null, 0, true);
        } else if (line.startsWith('clear-output|')) {
          final format = line.substring('clear-output|'.length);
          if (RegExp(r'^[A-Za-z0-9_+.-]+$').hasMatch(format)) {
            completedFormat = format;
          }
        } else if (line.startsWith('clear-progress|')) {
          final fields = line.split('|');
          if (fields.length != 3) return;
          final percent = double.tryParse(fields[1].replaceAll('%', '').trim());
          final speed = double.tryParse(fields[2]);
          if (!control.paused) {
            onProgress(
              percent == null ? null : (percent / 100).clamp(0.0, 1.0),
              speed?.isFinite == true ? speed!.round() : 0,
              false,
            );
          }
        }
      });
  final int status;
  try {
    status = await _streamProcessExit(process, const Duration(hours: 3));
    await progress;
  } finally {
    control._process = null;
  }
  control._checkPaused();
  control._merging = true;
  final resultFormat = completedFormat;
  if (resultFormat == null) {
    throw FormatException(failure);
  }
  final output = File('${workspace.path}${separator}video.$resultFormat.mp4');
  if (status != 0 || !await output.exists() || await output.length() == 0) {
    throw FormatException(failure);
  }
  control._checkPaused();
  return _saveMp4(output, directory, _mp4Name(filename));
}

class YoutubeCastDialog extends StatefulWidget {
  const YoutubeCastDialog({super.key, required this.loadQualities});

  final Future<YoutubeCastQualities> Function(HlsDownloadControl) loadQualities;

  @override
  State<YoutubeCastDialog> createState() => _YoutubeCastDialogState();
}

class _YoutubeCastDialogState extends State<YoutubeCastDialog> {
  final _control = HlsDownloadControl();
  late final _qualities = widget.loadQualities(_control);
  int? _selected;

  @override
  void dispose() {
    _control.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _qualities,
    builder: (context, snapshot) {
      final video = snapshot.data;
      final options = video?.byHeight;
      final selected = _selected ??
          options?.values.where((item) => item.hasCombined).firstOrNull?.height ??
          options?.keys.first;
      return VideoDownloadDialog<YoutubeCastSelection>(
        site: 'YouTube ',
        forCasting: true,
        selection: options?[selected],
        children: [
          if (snapshot.hasError)
            Text(switch (snapshot.error) {
              FormatException(:final message) => message,
              _ => '无法读取 YouTube 清晰度，请稍后重试',
            })
          else if (video == null || options == null)
            const LinearProgressIndicator()
          else ...[
            if (video.title.isNotEmpty) ...[
              VideoWorkInfo(title: video.title, author: ''),
              const SizedBox(height: 12),
            ],
            VideoQualityField(
              value: selected,
              options: {for (final height in options.keys) height: '${height}p'},
              onChanged: (height) => setState(() => _selected = height),
            ),
            if (options[selected]?.hasCombined == false) ...[
              const SizedBox(height: 12),
              const Text('该清晰度需要先合并音视频，准备完成后开始投屏。'),
            ],
          ],
        ],
      );
    },
  );
}

class YoutubeVideoDialog extends StatefulWidget {
  const YoutubeVideoDialog({super.key, required this.url, this.onPreviewReady});

  final Uri url;
  final ValueChanged<String>? onPreviewReady;

  @override
  State<YoutubeVideoDialog> createState() => _YoutubeVideoDialogState();
}

class _YoutubeVideoDialogState extends State<YoutubeVideoDialog> {
  late final _formats = _inspectYoutube(widget.url).then((video) {
    if (mounted) {
      final title = video.title.replaceAll(_invalidFilename, ' ').trim();
      final name = String.fromCharCodes(title.runes.take(75)).trim();
      _filename.text = _filenameError(name) == null ? name : 'YouTube 视频';
      if (ModalRoute.of(context)?.isCurrent ?? true) {
        widget.onPreviewReady?.call(_filename.text);
      }
    }
    return video;
  });
  final _filename = TextEditingController();
  int? _selected;
  String? _error;

  @override
  void dispose() {
    _filename.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _formats,
    builder: (context, snapshot) {
      final video = snapshot.data;
      final failure = snapshot.error;
      final selected = _selected ?? video?.heights.first;
      return WindowAlertDialog(
        scrollable: true,
        icon: const Icon(Icons.video_file_outlined),
        title: const Text('YouTube 视频下载'),
        content: SizedBox(
          width: 380,
          child: failure != null
              ? Text(
                  failure is FormatException
                      ? failure.message
                      : '无法解析 YouTube 视频',
                )
              : video == null
              ? const LinearProgressIndicator()
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: _filename,
                      decoration: InputDecoration(
                        labelText: '保存文件名',
                        helperText: '保存为 MP4',
                        errorText: _error,
                      ),
                      onChanged: (_) {
                        if (_error != null) setState(() => _error = null);
                      },
                    ),
                    const SizedBox(height: 12),
                    VideoQualityField(
                      value: selected,
                      options: {
                        for (final height in video.heights)
                          height: '${height}p',
                      },
                      onChanged: (height) => setState(() => _selected = height),
                    ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          if (selected != null)
            FilledButton.icon(
              onPressed: () {
                final filename = _mp4Name(_filename.text);
                final error = _filenameError(filename);
                if (error != null) {
                  setState(() => _error = error);
                  return;
                }
                Navigator.pop<YoutubeSelection>(context, (
                  url: widget.url,
                  filename: filename,
                  height: selected,
                ));
              },
              icon: const Icon(Icons.download),
              label: const Text('加入下载任务'),
            ),
        ],
      );
    },
  );
}

class HlsVideoDialog extends StatefulWidget {
  const HlsVideoDialog({
    super.key,
    required this.playlist,
    required this.page,
    required this.title,
    this.dash = false,
    this.onPreviewReady,
  });

  final Uri playlist;
  final Uri page;
  final String title;
  final bool dash;
  final ValueChanged<String>? onPreviewReady;

  @override
  State<HlsVideoDialog> createState() => _HlsVideoDialogState();
}

class _HlsVideoDialogState extends State<HlsVideoDialog> {
  late final _variants = _inspect().then((variants) {
    if (mounted &&
        variants.isNotEmpty &&
        (ModalRoute.of(context)?.isCurrent ?? true)) {
      widget.onPreviewReady?.call(_filename.text);
    }
    return variants;
  });
  late final TextEditingController _filename = TextEditingController(
    text: _initialName(),
  );
  String? _nameError;
  int _selected = 0;

  String _initialName() {
    final cleaned = widget.title
        .replaceAll(_invalidFilename, ' ')
        .trim()
        .replaceFirst(RegExp(r'\.+$'), '');
    final name = String.fromCharCodes(cleaned.runes.take(75)).trim();
    return _filenameError(name) == null
        ? name
        : widget.dash
        ? 'DASH 视频'
        : 'HLS 视频';
  }

  @override
  void dispose() {
    _filename.dispose();
    super.dispose();
  }

  Future<List<_Variant>> _inspect() async {
    if (widget.dash) {
      final source = await _inspectDash(
        widget.playlist,
        '${widget.page.origin}/',
      );
      return [(uri: source.uri, label: '自动选择')];
    }
    final playlist = await _readPlaylist(
      widget.playlist,
      '${widget.page.origin}/',
    );
    final variants = <_Variant>[];
    for (var index = 0; index + 1 < playlist.lines.length; index++) {
      final line = playlist.lines[index];
      final path = playlist.lines[index + 1];
      if (!line.startsWith('#EXT-X-STREAM-INF:') || path.startsWith('#')) {
        continue;
      }
      final resolution = RegExp(r'RESOLUTION=(\d+x\d+)').firstMatch(line);
      final bandwidth = RegExp(r'(?:[:,])BANDWIDTH=(\d+)').firstMatch(line);
      final label =
          resolution?.group(1) ??
          (bandwidth == null
              ? '线路 ${variants.length + 1}'
              : '${int.parse(bandwidth.group(1)!) ~/ 1000} kbps');
      variants.add((uri: _hlsUri(playlist.uri, path), label: label));
    }
    if (variants.isNotEmpty) return variants;
    _planHls(playlist);
    return [(uri: playlist.uri, label: '原始画质')];
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<_Variant>>(
    future: _variants,
    builder: (context, snapshot) {
      final variants = snapshot.data;
      final failure = snapshot.error;
      return WindowAlertDialog(
        scrollable: true,
        icon: const Icon(Icons.video_file_outlined),
        title: Text(widget.dash ? 'DASH 视频下载' : 'HLS 视频下载'),
        content: SizedBox(
          width: 380,
          child: failure != null
              ? Text(failure is FormatException ? failure.message : '无法读取视频源')
              : variants == null
              ? const LinearProgressIndicator()
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: _filename,
                      decoration: InputDecoration(
                        labelText: '保存文件名',
                        helperText: '保存为 MP4',
                        errorText: _nameError,
                      ),
                      onChanged: (_) {
                        if (_nameError != null) {
                          setState(() => _nameError = null);
                        }
                      },
                    ),
                    if (!widget.dash) const SizedBox(height: 12),
                    if (!widget.dash)
                      VideoQualityField(
                        value: _selected,
                        options: {
                          for (final (index, variant) in variants.indexed)
                            index: variant.label,
                        },
                        onChanged: (value) => setState(() => _selected = value),
                      ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          if (variants != null)
            FilledButton.icon(
              onPressed: () {
                final filename = _mp4Name(_filename.text);
                final error = _filenameError(filename);
                if (error != null) {
                  setState(() => _nameError = error);
                  return;
                }
                Navigator.pop<HlsSelection>(context, (
                  playlist: variants[_selected].uri,
                  page: widget.page,
                  filename: filename,
                ));
              },
              icon: const Icon(Icons.download),
              label: const Text('加入下载任务'),
            ),
        ],
      );
    },
  );
}

Future<({Uri uri, List<String> lines})> _readPlaylist(
  Uri uri,
  String referer, {
  HttpClient? client,
}) async {
  final response = await _readManifest(uri, referer, client: client);
  final lines = const LineSplitter()
      .convert(response.text)
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  if (lines.isEmpty || lines.first != '#EXTM3U') {
    throw const FormatException('视频源没有返回有效的 HLS 播放列表');
  }
  return (uri: response.uri, lines: lines);
}

Future<({Uri uri, String cacheKey})> _inspectDash(
  Uri uri,
  String referer,
) async {
  final response = await _readManifest(uri, referer);
  final document = response.text.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
  final manifest = RegExp(r'<(?:[\w.-]+:)?MPD\b([^>]*)>').firstMatch(document);
  if (manifest == null ||
      RegExp(
        r'<!\s*(?:DOCTYPE|ENTITY)\b',
        caseSensitive: false,
      ).hasMatch(document)) {
    throw const FormatException('视频源没有返回有效的 DASH 播放列表');
  }
  if (RegExp(
    r'<(?:[\w.-]+:)?ContentProtection\b',
    caseSensitive: false,
  ).hasMatch(document)) {
    throw const FormatException('此 DASH 视频受加密保护');
  }
  final attributes = manifest.group(1)!;
  if (RegExp(
    r"""\btype\s*=\s*(['"])dynamic\1""",
    caseSensitive: false,
  ).hasMatch(attributes)) {
    throw const FormatException('当前支持 DASH 点播，直播源暂不可下载');
  }
  final digest = await Sha256().hash(utf8.encode(document));
  return (
    uri: response.uri,
    cacheKey: digest.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join(),
  );
}

Future<({Uri uri, String text})> _readManifest(
  Uri uri,
  String referer, {
  HttpClient? client,
}) async {
  if (!['http', 'https'].contains(uri.scheme) || uri.userInfo.isNotEmpty) {
    throw const FormatException('播放列表地址无效');
  }
  final connection =
      client ?? (HttpClient()..connectionTimeout = const Duration(seconds: 10));
  const timeout = Duration(seconds: 15);
  try {
    final request = await connection.getUrl(uri).timeout(timeout);
    request.headers.set(HttpHeaders.refererHeader, referer);
    final response = await request.close().timeout(timeout);
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw const FormatException('视频源拒绝访问，可能需要登录或浏览器会话');
    }
    if (response.statusCode != 200) {
      throw FormatException('播放列表读取失败（HTTP ${response.statusCode}）');
    }
    final bytes = <int>[];
    await for (final chunk in response.timeout(timeout)) {
      if (bytes.length + chunk.length > 2 * 1024 * 1024) {
        throw const FormatException('播放列表过大');
      }
      bytes.addAll(chunk);
    }
    for (final redirect in response.redirects) {
      uri = uri.resolveUri(redirect.location);
    }
    return (uri: uri, text: utf8.decode(bytes));
  } on TimeoutException {
    throw const FormatException('读取播放列表超时');
  } on SocketException {
    throw const FormatException('无法连接视频源');
  } finally {
    if (client == null) connection.close(force: true);
  }
}

final _hlsCipher = AesCbc.with128bits(
  macAlgorithm: MacAlgorithm.empty,
  paddingAlgorithm: PaddingAlgorithm.zero,
);

Stream<List<int>> _decryptSegment(
  Stream<List<int>> chunks,
  SecretKey key,
  BigInt iv,
) async* {
  const blockSize = AesCbc.blockLengthInBytes;
  final buffer = Uint8List(64 * 1024);
  var nonce = Uint8List(blockSize);
  for (var index = blockSize - 1; index >= 0; index--) {
    nonce[index] = iv.toUnsigned(8).toInt();
    iv >>= 8;
  }

  var length = 0;
  await for (final chunk in chunks) {
    var offset = 0;
    while (offset < chunk.length) {
      final count = min(buffer.length - length, chunk.length - offset);
      buffer.setRange(length, length + count, chunk, offset);
      length += count;
      offset += count;
      if (length != buffer.length) continue;

      // Keep the last block to validate PKCS#7 padding at the end of the segment.
      final end = length - blockSize;
      yield await _hlsCipher.decrypt(
        SecretBox(
          Uint8List.sublistView(buffer, 0, end),
          nonce: nonce,
          mac: Mac.empty,
        ),
        secretKey: key,
      );
      nonce = buffer.sublist(end - blockSize, end);
      buffer.setRange(0, blockSize, buffer, end);
      length = blockSize;
    }
  }
  if (length == 0 || length % blockSize != 0) {
    throw const FormatException('加密视频分片不完整');
  }
  final tail = await _hlsCipher.decrypt(
    SecretBox(
      Uint8List.sublistView(buffer, 0, length),
      nonce: nonce,
      mac: Mac.empty,
    ),
    secretKey: key,
  );
  final padding = tail.last;
  if (padding < 1 ||
      padding > blockSize ||
      tail.skip(tail.length - padding).any((byte) => byte != padding)) {
    throw const FormatException('视频分片解密失败，密钥或分片不匹配');
  }
  yield tail.sublist(0, tail.length - padding);
}

Future<List<int>> _readHlsKey(
  HttpClient client,
  Uri uri,
  String referer,
  Duration timeout,
) async {
  final request = await client.getUrl(uri).timeout(timeout);
  request.headers.set(HttpHeaders.refererHeader, referer);
  final response = await request.close().timeout(timeout);
  if (response.statusCode != HttpStatus.ok) {
    throw FormatException('读取视频密钥失败（HTTP ${response.statusCode}）');
  }
  final bytes = <int>[];
  await for (final chunk in response.timeout(timeout)) {
    if (bytes.length + chunk.length > AesCbc.blockLengthInBytes) {
      throw const FormatException('视频密钥格式无效');
    }
    bytes.addAll(chunk);
  }
  if (bytes.length == AesCbc.blockLengthInBytes) return bytes;
  throw const FormatException('视频密钥格式无效');
}

_HlsKey? _parseHlsKey(Uri playlist, String fields) {
  const invalidKey = FormatException('视频密钥配置无效');
  final attributes = <String, String>{};
  var offset = 0;
  for (final match in RegExp(
    r'([A-Z0-9-]+)=("[^"]*"|[^",]+)(?:,|$)',
  ).allMatches(fields)) {
    final name = match[1]!;
    if (match.start != offset || attributes.containsKey(name)) throw invalidKey;
    final value = match[2]!;
    attributes[name] = value.startsWith('"')
        ? value.substring(1, value.length - 1)
        : value;
    offset = match.end;
  }
  if (offset != fields.length || !attributes.containsKey('METHOD')) {
    throw invalidKey;
  }
  if (attributes['METHOD'] == 'NONE') return null;
  if (attributes['METHOD'] != 'AES-128' ||
      (attributes['KEYFORMAT'] ?? 'identity') != 'identity' ||
      (attributes['KEYFORMATVERSIONS'] ?? '1') != '1') {
    throw const FormatException('此播放列表的加密方式暂不支持');
  }
  final uri = attributes['URI'];
  if (uri == null || uri.isEmpty) throw invalidKey;
  final iv = attributes['IV'];
  if (iv != null && !RegExp(r'^0[xX][0-9a-fA-F]{1,32}$').hasMatch(iv)) {
    throw invalidKey;
  }
  return _HlsKey(
    _hlsUri(playlist, uri),
    iv == null ? null : BigInt.parse(iv.substring(2), radix: 16),
  );
}

({List<String> lines, Map<_HlsResource, String> resources}) _planHls(
  ({Uri uri, List<String> lines}) playlist,
) {
  if (!playlist.lines.contains('#EXT-X-ENDLIST') ||
      !playlist.lines.any((line) => line.startsWith('#EXTINF:'))) {
    throw const FormatException('当前测试版只支持已结束的 HLS 点播列表');
  }
  final resources = <_HlsResource, String>{};
  var sequence = BigInt.zero;
  _HlsKey? key;
  var byteRange = false;
  String localResource(String reference, BigInt? iv) {
    final uri = _hlsUri(playlist.uri, reference);
    return resources.putIfAbsent((uri: uri, key: key, iv: iv), () {
      final filename = uri.pathSegments.lastOrNull ?? '';
      final extension = RegExp(
        r'\.(m4s|mp4|ts|aac|mp3|m4a|vtt)$',
        caseSensitive: false,
      ).firstMatch(filename)?.group(0);
      return 'segment-${resources.length}${extension ?? '.ts'}';
    });
  }

  final local = <String>[];
  for (final line in playlist.lines) {
    final separator = line.indexOf(':');
    final tag = separator < 0 ? line : line.substring(0, separator);
    switch (tag) {
      case '#EXT-X-KEY':
        key = _parseHlsKey(
          playlist.uri,
          separator < 0 ? '' : line.substring(separator + 1),
        );
      case '#EXT-X-SESSION-KEY':
        throw const FormatException('会话密钥只适用于 HLS 主播放列表');
      case '#EXT-X-MEDIA-SEQUENCE':
        final value = separator < 0 ? '' : line.substring(separator + 1);
        final number = BigInt.tryParse(value);
        if (!RegExp(r'^[0-9]{1,20}$').hasMatch(value) ||
            number == null ||
            number.bitLength > 64) {
          throw const FormatException('无效的视频分片序号');
        }
        sequence = number;
        local.add(line);
      case '#EXT-X-BYTERANGE':
        byteRange = true;
        local.add(line);
      case '#EXT-X-MAP':
        final match = _mapUri.firstMatch(line);
        if (match == null) throw const FormatException('无法识别视频初始化分片');
        if (key != null &&
            (key.iv == null || RegExp(r'(?:[:,])BYTERANGE=').hasMatch(line))) {
          throw const FormatException('此播放列表的加密初始化分片暂不支持');
        }
        final name = localResource(match[1]!, key?.iv);
        local.add(line.replaceRange(match.start, match.end, 'URI="$name"'));
      default:
        if (!line.startsWith('#')) {
          if (key != null && byteRange) {
            throw const FormatException('此播放列表的加密字节范围分片暂不支持');
          }
          local.add(
            localResource(line, key == null ? null : key.iv ?? sequence),
          );
          sequence += BigInt.one;
          byteRange = false;
        } else if (_localHlsTags.contains(tag)) {
          local.add(line);
        }
    }
  }
  if (resources.isEmpty) throw const FormatException('播放列表没有可下载的分片');
  return (lines: local, resources: resources);
}

Uri _hlsUri(Uri playlist, String reference) {
  final uri = playlist.resolve(reference);
  if (!['http', 'https'].contains(uri.scheme) ||
      uri.userInfo.isNotEmpty ||
      uri.host.isEmpty) {
    throw const FormatException('视频分片或密钥地址无效');
  }
  return uri;
}
