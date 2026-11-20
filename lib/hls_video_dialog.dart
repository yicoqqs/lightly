import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';

import 'video_download_dialog.dart';

const hlsDownloadPrefix = 'clear-hls:';
const dashDownloadPrefix = 'clear-dash:';
const youtubeDownloadAction = 'clear-youtube';

typedef YoutubeSelection = ({Uri url, String filename, int height});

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
typedef HlsTransferProgress = ({
  int completed,
  int total,
  int bytes,
  int bytesPerSecond,
  double fraction,
});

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
    if (!canPause) return;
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
  ValueChanged<double?> onMerge,
) async {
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
  final playlist = await _readPlaylist(selection.playlist, referer);
  control._checkPaused();
  _checkVod(playlist.lines);
  final resources = <Uri, String>{};
  String localResource(String reference) {
    final uri = playlist.uri.resolve(reference);
    if (!['http', 'https'].contains(uri.scheme) || uri.userInfo.isNotEmpty) {
      throw const FormatException('视频分片地址无效');
    }
    return resources.putIfAbsent(uri, () {
      final filename = uri.pathSegments.lastOrNull ?? '';
      final extension = RegExp(
        r'\.(m4s|mp4|ts|aac|mp3|m4a|vtt)$',
        caseSensitive: false,
      ).firstMatch(filename)?.group(0);
      return 'segment-${resources.length}${extension ?? '.ts'}';
    });
  }

  final localPlaylist = <String>[];
  for (final line in playlist.lines) {
    if (!line.startsWith('#')) {
      localPlaylist.add(localResource(line));
    } else if (line.startsWith('#EXT-X-MAP:')) {
      if (!_mapUri.hasMatch(line)) {
        throw const FormatException('无法识别视频初始化分片');
      }
      localPlaylist.add(
        line.replaceAllMapped(
          _mapUri,
          (match) => 'URI="${localResource(match[1]!)}"',
        ),
      );
    } else if (_localHlsTags.contains(line.split(':').first)) {
      localPlaylist.add(line);
    }
  }
  if (resources.isEmpty) throw const FormatException('播放列表没有可下载的分片');

  final manifestKey = jsonEncode([
    localPlaylist,
    resources.keys.map((uri) => uri.toString()).toList(),
  ]);
  if (record is! Map || record['manifest'] != manifestKey) cached = null;
  final temporary = cached ?? await workspace.createTemp('parts-');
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
  control._checkPaused();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  control._client = client;
  const timeout = Duration(seconds: 30);
  try {
    final missing = <MapEntry<Uri, String>>[];
    var savedBytes = 0;
    for (final resource in resources.entries) {
      final file = File('${temporary.path}$separator${resource.value}');
      final length = await file.exists() ? await file.length() : 0;
      if (length == 0) {
        missing.add(resource);
      } else {
        savedBytes += length;
      }
    }
    var downloaded = resources.length - missing.length;
    final clock = Stopwatch()..start();
    var lastReport = 0;
    var lastBytes = savedBytes;
    var speed = 0;
    void report(int bytes, {double withinSegment = 0, bool force = false}) {
      final elapsed = clock.elapsedMilliseconds - lastReport;
      if (elapsed >= 250 ||
          (force && speed == 0 && elapsed > 0 && bytes > lastBytes)) {
        speed = ((bytes - lastBytes) * 1000 / elapsed).round();
        lastBytes = bytes;
        lastReport = clock.elapsedMilliseconds;
      } else if (!force) {
        return;
      }
      onProgress((
        completed: downloaded,
        total: resources.length,
        bytes: bytes,
        bytesPerSecond: speed,
        fraction: (downloaded + withinSegment) / resources.length,
      ));
    }

    report(savedBytes, force: true);
    for (final resource in missing) {
      control._checkPaused();
      final request = await client.getUrl(resource.key).timeout(timeout);
      request.headers.set(HttpHeaders.refererHeader, referer);
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        throw FormatException('分片下载失败（HTTP ${response.statusCode}）');
      }
      final target = '${temporary.path}$separator${resource.value}';
      final file = File('$target.part');
      final sink = file.openWrite();
      var received = 0;
      try {
        await sink.addStream(
          response.timeout(timeout).map((chunk) {
            received += chunk.length;
            report(
              savedBytes + received,
              withinSegment: response.contentLength > 0
                  ? (received / response.contentLength).clamp(0.0, 0.99)
                  : 0,
            );
            return chunk;
          }),
        );
      } finally {
        await sink.close();
      }
      if (await file.length() == 0) throw const FormatException('收到空视频分片');
      await file.rename(target);
      downloaded++;
      savedBytes += received;
      report(savedBytes, force: true);
    }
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
  required ValueChanged<double?> onProgress,
  required String failure,
}) async {
  final hasDuration = duration.isFinite && duration > 0;
  onProgress(hasDuration ? 0 : null);
  final separator = Platform.pathSeparator;
  try {
    final executable = File(
      '${File(Platform.resolvedExecutable).parent.path}${separator}ffmpeg.exe',
    );
    final process = await Process.start(
      await executable.exists() ? executable.path : 'ffmpeg',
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
    final progress = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((line) {
          if (!hasDuration || !line.startsWith('out_time_us=')) return;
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
    return await _saveMp4(output, directory, filename);
  } on ProcessException {
    throw const FormatException('无法启动 FFmpeg，请检查程序目录');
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

Future<Process> _startStreamProcess(Uri source, List<String> arguments) async {
  if (!['http', 'https'].contains(source.scheme) ||
      source.userInfo.isNotEmpty) {
    throw const FormatException('视频源地址无效');
  }
  final executable = File(
    '${File(Platform.resolvedExecutable).parent.path}'
    '${Platform.pathSeparator}yt-dlp.exe',
  );
  if (!await executable.exists()) {
    throw const FormatException('应用目录缺少视频下载组件 yt-dlp.exe');
  }
  return Process.start(executable.path, [
    '--ignore-config',
    '--no-plugin-dirs',
    '--no-cache-dir',
    '--no-playlist',
    '--no-color',
    '--encoding',
    'utf-8',
    '--js-runtimes',
    'node',
    '--socket-timeout',
    '20',
    '--retries',
    '2',
    ...arguments,
    '--',
    source.toString(),
  ]);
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

Future<({String title, List<int> heights})> _inspectYoutube(Uri url) async {
  final source = youtubeVideoUrl(url.toString());
  if (source == null) throw const FormatException('无效的 YouTube 视频链接');
  final process = await _startStreamProcess(source, [
    '--dump-single-json',
    '--skip-download',
  ]);
  final stdout = process.stdout.transform(utf8.decoder).join();
  unawaited(process.stderr.drain<void>());
  final status = await _streamProcessExit(process, const Duration(seconds: 80));
  final response = await stdout;
  if (status != 0) {
    throw const FormatException('此 YouTube 视频当前未解析到可下载格式');
  }
  final data = jsonDecode(response) as Map;
  if (data['is_live'] == true) throw const FormatException('暂不支持 YouTube 直播下载');
  final formats = (data['formats'] as List? ?? [])
      .whereType<Map>()
      .where((format) => format['has_drm'] != true && format['url'] is String)
      .toList();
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
  if (heights.isEmpty) {
    throw const FormatException('此 YouTube 视频当前未解析到可下载格式');
  }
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
    '--ffmpeg-location',
    File(Platform.resolvedExecutable).parent.path,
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
  ]);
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
  return _saveMp4(output, directory, _mp4Name(filename));
}

class YoutubeVideoDialog extends StatefulWidget {
  const YoutubeVideoDialog({super.key, required this.url});

  final Uri url;

  @override
  State<YoutubeVideoDialog> createState() => _YoutubeVideoDialogState();
}

class _YoutubeVideoDialogState extends State<YoutubeVideoDialog> {
  late final _formats = _inspectYoutube(widget.url).then((video) {
    if (mounted) {
      final title = video.title.replaceAll(_invalidFilename, ' ').trim();
      final name = String.fromCharCodes(title.runes.take(75)).trim();
      _filename.text = _filenameError(name) == null ? name : 'YouTube 视频';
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
      return AlertDialog(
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
  });

  final Uri playlist;
  final Uri page;
  final String title;
  final bool dash;

  @override
  State<HlsVideoDialog> createState() => _HlsVideoDialogState();
}

class _HlsVideoDialogState extends State<HlsVideoDialog> {
  late final Future<List<_Variant>> _variants = _inspect();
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
      variants.add((uri: playlist.uri.resolve(path), label: label));
    }
    if (variants.isNotEmpty) return variants;
    _checkVod(playlist.lines);
    return [(uri: playlist.uri, label: '原始画质')];
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<_Variant>>(
    future: _variants,
    builder: (context, snapshot) {
      final variants = snapshot.data;
      final failure = snapshot.error;
      return AlertDialog(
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
  String referer,
) async {
  final response = await _readManifest(uri, referer);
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

Future<({Uri uri, String text})> _readManifest(Uri uri, String referer) async {
  if (!['http', 'https'].contains(uri.scheme) || uri.userInfo.isNotEmpty) {
    throw const FormatException('播放列表地址无效');
  }
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  const timeout = Duration(seconds: 15);
  try {
    final request = await client.getUrl(uri).timeout(timeout);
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
    client.close(force: true);
  }
}

void _checkVod(List<String> lines) {
  if (lines.any(
    (line) =>
        (line.startsWith('#EXT-X-KEY:') ||
            line.startsWith('#EXT-X-SESSION-KEY:')) &&
        !RegExp(r'(?:^|[:,])METHOD=NONE(?:,|$)').hasMatch(line),
  )) {
    throw const FormatException('当前测试版只支持未加密的 HLS 视频');
  }
  if (!lines.contains('#EXT-X-ENDLIST') ||
      !lines.any((line) => line.startsWith('#EXTINF:'))) {
    throw const FormatException('当前测试版只支持已结束的 HLS 点播列表');
  }
}
