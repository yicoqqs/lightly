import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'cast_preparation.dart';
import 'cast_video_format.dart';
import 'desktop_paths.dart';

enum CastTranscodeResolution { compatible, source }

class CastTranscode {
  static const compatibleFrameRate = 30.0;
  static const compatibleWidth = 1280;
  static const compatibleHeight = 720;

  const CastTranscode({
    required this.start,
    required this.rate,
    required this.resolution,
    this.copyVideo = false,
    this.copyAudio = false,
    this.sourceDuration,
    this.sourceFrameRate,
    this.hdr,
    this.preserveHdr = false,
  });

  final Duration start;
  final double rate;
  final CastTranscodeResolution resolution;
  final bool copyVideo;
  final bool copyAudio;
  final Duration? sourceDuration;
  final double? sourceFrameRate;
  final CastHdr? hdr;
  final bool preserveHdr;
  bool get toneMaps => !copyVideo && hdr != null && !preserveHdr;
  bool get convertsDolbyVision => !copyVideo && hdr == CastHdr.dolbyVision5;

  // Re-encoding cannot preserve the original Dolby Vision dynamic metadata.
  CastHdr? get outputHdr => toneMaps ? null : convertsDolbyVision ? CastHdr.pq : hdr;

  double? get videoFrameRate {
    if (copyVideo) return null;
    final fps = sourceFrameRate;
    if (resolution == CastTranscodeResolution.source &&
        fps != null && fps.isFinite && fps > 0) {
      return fps;
    }
    return compatibleFrameRate;
  }

  CastTranscode withSourceFormat(CastVideoFormat? format) => CastTranscode(
    start: start,
    rate: rate,
    resolution: resolution,
    copyVideo: copyVideo,
    copyAudio: copyAudio,
    hdr: hdr,
    preserveHdr: preserveHdr,
    sourceDuration: sourceDuration ?? format?.duration,
    sourceFrameRate: format?.fps ?? compatibleFrameRate,
  );

  int? get maxVideoWidth =>
      !copyVideo && resolution == CastTranscodeResolution.compatible
      ? compatibleWidth
      : null;

  Duration sourceTime(Duration streamTime) => start + Duration(
    microseconds: (streamTime.inMicroseconds * rate).round(),
  );

  Duration streamTime(Duration sourceTime) => Duration(
    microseconds: ((sourceTime - start).inMicroseconds / rate).round(),
  );
}

class CastTimeSeek {
  CastTimeSeek(this.position);

  final Duration position;
  final _clock = Stopwatch()..start();

  Duration get age => _clock.elapsed;
}

const _timeSeekHeader = 'TimeSeekRange.dlna.org';
const _contentFeaturesHeader = 'contentFeatures.dlna.org';
const _dlnaFlags = 'DLNA.ORG_FLAGS=01300000000000000000000000000000';

String _seconds(Duration duration) =>
    (duration.inMicroseconds / Duration.microsecondsPerSecond).toStringAsFixed(6);

class _CastEncoder {
  _CastEncoder(this._process) : _chunks = StreamIterator(_process.stdout) {
    // stdout is the MPEG-TS stream. Read only FFmpeg's machine-readable
    // speed field on stderr and keep draining the pipe if logging changes.
    _progressDone = _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach(_onProgress)
        .catchError((Object _) { _speed = null; });
  }

  final Process _process;
  final StreamIterator<List<int>> _chunks;
  final _sampleAge = Stopwatch();
  final _waiting = Stopwatch();
  late final Future<void> _progressDone;
  Duration? _outputTime;
  double? _speed;

  // Only count time spent waiting for FFmpeg, not time spent waiting for a
  // paused TV or a full socket to accept more bytes.
  bool get waitingForOutput => _waiting.isRunning &&
      _waiting.elapsed >= const Duration(seconds: 3);

  Future<bool> completedPreview(Duration? expected) async {
    final code = await exitCode;
    await _progressDone;
    final output = _outputTime;
    // A truncated HTTP response can look like a successful EOF to FFmpeg.
    return code == 0 && (expected == null || output == null ||
        output + const Duration(seconds: 1) >= expected);
  }

  double? get speed =>
      _sampleAge.elapsed < const Duration(seconds: 3) ? _speed : null;

  void _onProgress(String line) {
    if (line.startsWith('out_time_us=')) {
      final time = int.tryParse(line.substring('out_time_us='.length));
      if (time != null) _outputTime = Duration(microseconds: time);
      return;
    }
    if (!line.startsWith('speed=')) return;
    final value = line.substring('speed='.length).trim();
    final speed = value.endsWith('x')
        ? double.tryParse(value.substring(0, value.length - 1))
        : null;
    _speed = speed != null && speed.isFinite && speed > 0 ? speed : null;
    _sampleAge
      ..reset()
      ..start();
  }

  static Future<_CastEncoder> start(
    String media,
    CastTranscode settings, {
    required int? audioStream,
    required bool preview,
    Duration? start,
    Duration? outputOffset,
    Duration? outputDuration,
  }) async => _CastEncoder(await _startProcess(
    media,
    settings,
    audioStream: audioStream,
    preview: preview,
    start: start,
    outputOffset: outputOffset,
    outputDuration: outputDuration,
  ));

  static Future<Process> _startProcess(
    String media,
    CastTranscode settings, {
    required int? audioStream,
    bool preview = false,
    Duration? start,
    Duration? outputOffset,
    Duration? outputDuration,
    File? outputFile,
  }) async {
    if (preview ? !isCastDownloadPreviewUrl(media) || outputFile != null
        : !File(media).isAbsolute || !await File(media).exists()) {
      throw const FileSystemException('找不到本地投屏视频');
    }
    final rate = settings.rate;
    final compatible = settings.resolution == CastTranscodeResolution.compatible;
    // Speed changes the timeline, not the target frame rate. Keep fractional
    // rates for FFmpeg and round only the number of frames in a one-second GOP.
    final fps = settings.videoFrameRate;
    var filter = 'setpts=PTS/$rate,fps=$fps';
    final nativeHdr = settings.hdr != null && settings.preserveHdr;
    if (settings.convertsDolbyVision) {
      // Profile 5 is IPT-PQ, not HDR10 YCbCr. The decoder's per-frame RPU
      // metadata is needed to reshape the picture before encoding either output.
      filter += ',tonemapx=apply_dovi=1:r=tv:';
      filter += nativeHdr
          ? 't=smpte2084:m=bt2020:p=bt2020:format=yuv420p10le'
          : 't=bt709:m=bt709:p=bt709:format=yuv420p';
    } else if (settings.toneMaps) {
      // Linearize PQ/HLG before mapping highlights and converting to Rec.709.
      filter += ',zscale=pin=bt2020:min=bt2020nc:tin=${settings.hdr!.transfer}'
          ':t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,'
          'tonemap=tonemap=mobius:desat=2,'
          'zscale=t=bt709:m=bt709:r=limited:dither=error_diffusion,'
          'format=yuv420p,sidedata=mode=delete:type=MASTERING_DISPLAY_METADATA,'
          'sidedata=mode=delete:type=CONTENT_LIGHT_LEVEL';
    }
    final maxWidth = settings.maxVideoWidth;
    final offset = start ?? settings.start;
    final encoder = settings.convertsDolbyVision ? dolbyVisionFfmpegExecutable : ffmpegExecutable;
    return Process.start(encoder, [
      '-hide_banner', '-loglevel', 'error', '-nostdin',
      if (!preview || offset > Duration.zero) ...['-ss', _seconds(offset)],
      if (settings.copyVideo) '-noaccurate_seek',
      if (preview) ...[
        ...castPreviewInputOptions,
        // The download engine can wait up to 45 s to fill a requested gap.
        '-rw_timeout', '50000000', '-reconnect', '1', '-reconnect_delay_max', '2',
      ] else ...['-protocol_whitelist', 'file'],
      '-i', media,
      '-map', '0:V:0', '-map', audioStream == null ? '0:a:0?' : '0:$audioStream',
      if (fps == null) ...['-c:v', 'copy'] else ...[
        '-vf',
        maxWidth != null
            ? "$filter,scale=w='min($maxWidth,iw)'"
                ":h='min(${CastTranscode.compatibleHeight},ih)'"
                ':force_original_aspect_ratio=decrease:force_divisible_by=2'
            : filter,
        if (nativeHdr) ...[
          '-c:v', 'libx265', '-preset', 'ultrafast', '-tune', 'zerolatency',
          '-pix_fmt', 'yuv420p10le', '-color_primaries', 'bt2020',
          '-color_trc', settings.outputHdr!.transfer, '-colorspace', 'bt2020nc',
          '-x265-params', 'repeat-headers=1:log-level=error',
        ] else ...[
          if (settings.toneMaps) ...[
            '-color_primaries', 'bt709', '-color_trc', 'bt709',
            '-colorspace', 'bt709', '-color_range', 'tv',
          ],
          '-c:v', 'libx264', '-preset', compatible ? 'veryfast' : 'superfast',
          '-tune', 'zerolatency', '-pix_fmt', 'yuv420p',
          '-profile:v', compatible ? 'baseline' : 'high',
          if (compatible) ...['-level:v', '3.1'],
          // An IDR with its own headers lets the TV recover quickly after tuning in.
          '-g', max(1, fps.round()).toString(), '-refs', '1',
          '-x264-params', 'scenecut=0:repeat-headers=1:aud=1:sliced-threads=0',
        ],
        '-crf', '20',
        '-maxrate', compatible ? '5M' : '24M',
        '-bufsize', compatible ? '5M' : '24M',
      ],
      if (rate != 1) ...['-af', 'atempo=$rate'],
      if (settings.copyAudio) ...['-c:a', 'copy'] else ...[
        '-c:a', 'aac', '-profile:a', 'aac_low', '-ar', '48000', '-ac', '2',
        '-b:a', '160k',
      ],
      if (outputDuration != null) ...['-t', _seconds(outputDuration)],
      if (outputOffset != null) ...['-output_ts_offset', _seconds(outputOffset)],
      if (outputFile != null) ...[
        '-progress', 'pipe:1', '-nostats',
        '-movflags', '+faststart', '-f', 'mp4', outputFile.path,
      ] else ...[
        if (!settings.copyVideo || preview) ...[
          '-stats_period', '0.25', '-progress', 'pipe:2', '-nostats',
        ],
        '-muxdelay', '0.35', '-pcr_period', '20', '-f', 'mpegts', 'pipe:1',
      ],
    ], environment: preview ? castPreviewEnvironment : null);
  }

  Future<void> prepare({required bool preview}) async {
    if (!await _chunks.moveNext().timeout(Duration(seconds: preview ? 45 : 12))) {
      throw StateError('无法生成投屏倍速视频');
    }
  }

  List<int> get firstChunk => _chunks.current;
  Future<int> get exitCode => _process.exitCode;

  Stream<List<int>> remainingOutput() async* {
    while (true) {
      _waiting..reset()..start();
      if (!await _chunks.moveNext()) break;
      _waiting.stop();
      yield _chunks.current;
    }
  }

  void stop() {
    _process.kill();
    unawaited(_chunks.cancel());
  }
}

/// Serves one media item to a TV on the local network.
///
/// Local files are streamed straight from disk. Remote URLs (the direct video
/// or HLS playlist discovered by the in-page player) are proxied so the TV only
/// ever talks to this computer and the original page URL can be sent as the
/// `Referer` header, which several CDNs require.
class CastServer {
  CastServer._(
    this._server,
    this._token,
    this._media,
    this._page,
    this._name,
    this._localAddress,
    this._mime,
    this._upstreamHeaders,
    this._upstreamProxy,
    this.transcode,
    this._localTracks,
    this.isDownloadPreview,
  ) {
    if (isDownloadPreview) {
      _client.findProxy = (_) => 'DIRECT';
    } else if (_upstreamProxy case final proxy?) {
      final origin = Uri.parse(_media).origin;
      _client.findProxy = (url) => url.origin == origin
          ? proxy
          : HttpClient.findProxyFromEnvironment(url);
    }
  }

  final HttpServer _server;
  final String _token;
  final String _media;
  final String _page;
  final String _name;
  final String _localAddress;
  final String? _mime;
  final Map<String, String> _upstreamHeaders;
  final String? _upstreamProxy;
  final CastTranscode? transcode;
  CastLocalTracks? _localTracks;
  final bool isDownloadPreview;
  bool _previewInterrupted = false;
  final _previewWait = Stopwatch();
  int _previewReads = 0;

  bool get previewInterrupted => _previewInterrupted;
  bool get previewBuffering => isDownloadPreview && !_previewInterrupted &&
      (_streamingEncoder?.waitingForOutput == true ||
          (_previewWait.isRunning && _previewWait.elapsed >= const Duration(seconds: 3)));
  final _encoders = <_CastEncoder>{};
  final _indexedReads = <Future<void>>{};
  late final _transcodeStarted = Completer<void>();
  _CastEncoder? _preparedEncoder;
  _CastEncoder? _streamingEncoder;
  File? _indexedFile;
  int _timeSeekRequests = 0;
  int _transcodeRequests = 0;
  bool _transcodeReachedEnd = false;
  CastTimeSeek? _remoteSeek;
  bool _closed = false;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..autoUncompress = false;

  static Future<CastServer> start({
    required String media,
    required String page,
    required String title,
    required String host,
    String? mime,
    Map<String, String> upstreamHeaders = const {},
    String? upstreamProxy,
    CastTranscode? transcode,
    FutureOr<bool> Function(CastHdr)? hdrPolicy,
    CastTranscodeResolution hdrResolution = CastTranscodeResolution.source,
    Duration? position,
    double hdrRate = 1,
    bool indexCopy = false,
    bool allowDownloadPreview = true,
    CastPreparation? preparation,
  }) async {
    final name = _mediaName(title, media);
    final preview = allowDownloadPreview && page.isEmpty && upstreamHeaders.isEmpty &&
        upstreamProxy == null && isCastDownloadPreviewUrl(media);
    CastLocalTracks? tracks;
    if (preview) {
      preparation?.report('正在读取边下边看视频信息…');
      tracks = await probeCastPreview(media, sequential: _sequentialPreview(name));
      preparation?.check();
    } else if (page.isEmpty && File(media).isAbsolute &&
        (hdrPolicy != null || media.toLowerCase().endsWith('.mkv') || transcode != null)) {
      tracks = await probeCastLocalTracks(media);
    }
    final settings = transcode ??
        await _hdrStream(tracks, hdrPolicy, position, hdrResolution, rate: hdrRate) ??
        await _normalStream(media, media.toLowerCase().endsWith('.mkv') ? tracks : null,
            position, remux: false);
    return _start(
      media: media,
      page: page,
      name: name,
      preview: preview,
      host: host,
      mime: mime,
      upstreamHeaders: Map.unmodifiable(upstreamHeaders),
      upstreamProxy: upstreamProxy,
      transcode: settings,
      localTracks: tracks,
      indexCopy: indexCopy,
      preparation: preparation,
    );
  }

  CastHdr? get hdr => _localTracks?.hdr;

  static bool _sequentialPreview(String name) =>
      const {'video/x-matroska', 'video/webm'}.contains(contentTypeFor(name));

  Future<CastVideoFormat?> previewFormat({bool retry = false}) async {
    if (!isDownloadPreview || _closed) return null;
    if (retry && !hasCastVideoDetails(_localTracks?.format)) {
      final tracks = await probeCastPreview(_media, sequential: _sequentialPreview(_name));
      if (!_closed && tracks != null) _localTracks = tracks;
    }
    return _localTracks?.format;
  }

  static Future<CastTranscode?> _hdrStream(
    CastLocalTracks? tracks,
    FutureOr<bool> Function(CastHdr)? policy,
    Duration? position,
    CastTranscodeResolution resolution, {
    double rate = 1,
  }) async {
    final hdr = tracks?.hdr;
    if (hdr == null || policy == null || !await policy(hdr)) return null;
    return CastTranscode(
      start: position ?? Duration.zero,
      rate: rate,
      resolution: resolution,
      hdr: hdr,
      sourceDuration: tracks?.duration,
    );
  }

  static Future<CastTranscode?> _normalStream(
    String media,
    CastLocalTracks? tracks,
    Duration? position, {
    required bool remux,
  }) async {
    if (!remux && tracks?.needsAac != true) return null;
    if (tracks == null || !tracks.canCopyVideo) {
      if (remux) throw StateError('当前视频无法在原画模式下重新定位');
      return null;
    }
    final requested = position ?? Duration.zero;
    // FFmpeg seeks the engine's range stream directly. A separate keyframe
    // scan here would compete with the same download for a missing range.
    final start = isCastDownloadPreviewUrl(media)
        ? requested
        : await probeCastKeyframe(media, requested, tracks);
    if (start == null) throw StateError('找不到可继续播放的关键帧');
    return CastTranscode(
      start: start,
      rate: 1,
      resolution: CastTranscodeResolution.source,
      copyVideo: true,
      copyAudio: tracks.canCopyAudio,
    );
  }

  static Future<CastServer> _start({
    required String media,
    required String page,
    required String name,
    required String host,
    required String? mime,
    required Map<String, String> upstreamHeaders,
    required String? upstreamProxy,
    required bool preview,
    CastTranscode? transcode,
    CastLocalTracks? localTracks,
    bool indexCopy = false,
    CastPreparation? preparation,
  }) async {
    preparation?.check();
    if (transcode != null && !preview && !File(media).isAbsolute) {
      throw const FileSystemException('仅支持本地视频或下载预览转码');
    }
    if (transcode != null && !transcode.copyVideo &&
        transcode.resolution == CastTranscodeResolution.source &&
        transcode.sourceFrameRate == null) {
      transcode = transcode.withSourceFormat(
        preview ? localTracks?.format : await probeCastVideo(media, remote: false),
      );
      preparation?.check();
    }
    final localAddress = await _resolveLocalAddress(host);
    preparation?.check();
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    final instance = CastServer._(
      server,
      _newToken(),
      media,
      page,
      name,
      localAddress,
      mime,
      upstreamHeaders,
      upstreamProxy,
      transcode,
      localTracks,
      preview,
    );
    server.listen(instance._handle, onError: (Object _) {});
    if (transcode != null) {
      try {
        final codec = localTracks?.videoCodec;
        if (!preview && indexCopy && transcode.copyVideo && (codec == 'h264' || codec == 'hevc')) {
          instance._indexedFile = await instance._writeIndexedFile(transcode, preparation);
        } else {
          instance._preparedEncoder = await instance._startEncoder(transcode, preparation: preparation);
        }
      } catch (_) {
        await instance.close();
        rethrow;
      }
    }
    return instance;
  }

  /// The URL that should be handed to the TV.
  String get playUrl => _mediaUrl(_localAddress);

  String get inspectionUrl => _mediaUrl('127.0.0.1');

  String _mediaUrl(String address) => Uri(
    scheme: 'http',
    host: address,
    port: _server.port,
    pathSegments: [
      'cast',
      _token,
      isIndexed ? 'video.mp4' : (transcode == null ? _name : 'video.ts'),
    ],
  ).toString();

  String get localAddress => _localAddress;
  String get originalContentType => _mime ?? contentTypeFor(_name);
  String get contentType {
    if (isIndexed) return 'video/mp4';
    return transcode == null ? originalContentType : 'video/mpeg';
  }

  bool get isIndexed => _indexedFile != null;
  bool get canSeekBytes =>
      isIndexed || (transcode == null && (isDownloadPreview || File(_media).isAbsolute));
  bool get copiesVideo => transcode?.copyVideo == true;
  bool get copiesAudio => transcode?.copyAudio == true;

  CastTimeSeek? get remoteSeek => _remoteSeek;
  bool get transcodeReachedEnd => _transcodeReachedEnd;
  double? get transcodeSpeed => _streamingEncoder?.speed;
  Duration? get sourceDuration => transcode?.sourceDuration ?? _localTracks?.duration;

  Duration? get resourceDuration {
    final settings = transcode;
    final length = sourceDuration;
    if (length == null || settings == null) return length;
    return length > settings.start ? settings.streamTime(length) : null;
  }

  String get dlnaFeatures {
    if (isIndexed) return 'DLNA.ORG_OP=01;DLNA.ORG_CI=1;$_dlnaFlags';
    if (transcode != null) {
      final operation = _canTimeSeek ? '10' : '00';
      return 'DLNA.ORG_OP=$operation;DLNA.ORG_CI=1;$_dlnaFlags';
    }
    return canSeekBytes
        ? 'DLNA.ORG_OP=01;DLNA.ORG_CI=0;$_dlnaFlags'
        : '*';
  }

  bool get _canTimeSeek => !isDownloadPreview && copiesVideo && resourceDuration != null;

  Future<void> waitForTranscodeClient() =>
      _transcodeStarted.future.timeout(const Duration(seconds: 8));

  Future<CastServer> forDevice(
    String host, {
    Duration? position,
    FutureOr<bool> Function(CastHdr)? hdrPolicy,
    CastTranscodeResolution hdrResolution = CastTranscodeResolution.source,
    bool remux = false,
    bool indexCopy = false,
    CastPreparation? preparation,
  }) async {
    if (isDownloadPreview && _localTracks == null && (remux || hdrPolicy != null)) {
      await previewFormat(retry: true);
    }
    final tracks = _localTracks ??
        (remux && !isDownloadPreview ? await probeCastLocalTracks(_media) : null);
    final settings = await _hdrStream(tracks, hdrPolicy, position, hdrResolution) ??
        await _normalStream(_media, tracks, position, remux: remux);
    return _forMedia(host, settings, tracks, indexCopy: indexCopy, preparation: preparation);
  }

  Future<CastServer> transcodeFrom(String host, CastTranscode settings) =>
      _forMedia(host, settings, _localTracks);

  Future<CastServer> _forMedia(
    String host,
    CastTranscode? settings,
    CastLocalTracks? tracks, {
    bool indexCopy = false,
    CastPreparation? preparation,
  }) => _start(
    media: _media,
    preview: isDownloadPreview,
    page: _page,
    name: _name,
    host: host,
    mime: _mime,
    upstreamHeaders: _upstreamHeaders,
    upstreamProxy: _upstreamProxy,
    transcode: settings,
    localTracks: tracks,
    indexCopy: indexCopy,
    preparation: preparation,
  );

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _preparedEncoder = null;
    for (final encoder in _encoders.toList()) {
      _releaseEncoder(encoder);
    }
    _client.close(force: true);
    final indexedFile = _indexedFile;
    await _server.close(force: true);
    if (indexedFile != null) {
      await Future.wait(_indexedReads.toList());
      await _deleteIndexedFile(indexedFile);
      _indexedFile = null;
    }
  }

  Future<File> _writeIndexedFile(CastTranscode settings, CastPreparation? preparation) async {
    final phase = preparation?.accepted == true ? '电视已接收视频，正在准备兼容文件' : '正在准备兼容文件';
    preparation?.report('$phase…');
    final directory = await Directory.systemTemp.createTemp('lightly-cast-');
    final output = File.fromUri(directory.uri.resolve('video.mp4'));
    try {
      final free = availableCastSpace(directory);
      if (free != null && free < 32 * 1024 * 1024) {
        throw const CastPreparationException('临时目录可用空间不足，请释放空间后重试');
      }
      preparation?.check();
      final process = await _CastEncoder._startProcess(
        _media,
        settings,
        audioStream: _localTracks?.audioStream,
        outputFile: output,
      );
      preparation?.watch(process);
      final duration = _localTracks?.duration;
      final remaining = duration == null ? 0 : (duration - settings.start).inMicroseconds;
      final progress = Stopwatch()..start();
      var lastTime = -1;
      var lastPercent = -1;
      String? failure;
      final timer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (progress.elapsed >= const Duration(seconds: 90)) {
          failure = '生成兼容文件长时间没有进展，请重试';
        } else if ((availableCastSpace(directory) ?? (1 << 40)) < 16 * 1024 * 1024) {
          failure = '临时目录可用空间不足，请释放空间后重试';
        }
        if (failure != null) process.kill();
      });
      final reader = process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (!line.startsWith('out_time_us=')) return;
            final time = int.tryParse(line.substring('out_time_us='.length));
            if (time == null || time <= lastTime) return;
            lastTime = time;
            progress.reset();
            if (remaining <= 0 || preparation?.canCancel != true) return;
            final percent = (time * 100 ~/ remaining).clamp(0, 99);
            if (lastPercent != percent) {
              lastPercent = percent;
              preparation!.report('$phase $percent%');
            }
          });
      unawaited(process.stderr.drain<void>());
      try {
        final status = await process.exitCode;
        preparation?.check();
        if (failure != null) throw CastPreparationException(failure!);
        if (status != 0 || await output.length() == 0) {
          throw const CastPreparationException('无法生成兼容文件，请检查磁盘空间和视频格式');
        }
        return output;
      } finally {
        timer.cancel();
        preparation?.watch(null);
        await reader.cancel();
      }
    } catch (_) {
      await _deleteIndexedFile(output);
      rethrow;
    }
  }

  static Future<void> _deleteIndexedFile(File file) async {
    try {
      if (await file.exists()) await file.delete();
      await file.parent.delete();
    } on FileSystemException {
      // A disconnected client may still be closing its read handle.
    }
  }

  static String _newToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(18, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static const _videoExtensions = {
    'mp4',
    'm4v',
    'mkv',
    'webm',
    'mov',
    'avi',
    'ts',
    'flv',
    'm3u8',
    'mpd',
    'mp3',
    'm4a',
    'aac',
  };

  static String _mediaName(String title, String media) {
    // A # in a local filename is part of the path, not a URI fragment.
    final mediaPath = File(media).isAbsolute ? media : Uri.tryParse(media)?.path ?? media;
    final mediaExtension = mediaPath.contains('.')
        ? mediaPath.split('.').last.toLowerCase()
        : '';
    var name = title
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (name.isEmpty) name = 'video';
    final extension = name.contains('.')
        ? name.split('.').last.toLowerCase()
        : '';
    if (name.length > 96) {
      name = _videoExtensions.contains(extension)
          ? '${name.substring(0, 95 - extension.length)}.$extension'
          : name.substring(0, 96);
    }
    if (_videoExtensions.contains(extension)) return name;
    if (_videoExtensions.contains(mediaExtension)) {
      return '$name.$mediaExtension';
    }
    return '$name.mp4';
  }

  static String contentTypeFor(String name) {
    final extension = name.contains('.')
        ? name.split('.').last.toLowerCase()
        : '';
    return switch (extension) {
      'mp4' || 'm4v' => 'video/mp4',
      'mkv' => 'video/x-matroska',
      'webm' => 'video/webm',
      'mov' => 'video/quicktime',
      'avi' => 'video/x-msvideo',
      'ts' => 'video/mp2t',
      'flv' => 'video/x-flv',
      'm3u8' => 'application/vnd.apple.mpegurl',
      'mpd' => 'application/dash+xml',
      'm4a' => 'audio/mp4',
      'mp3' => 'audio/mpeg',
      'aac' => 'audio/aac',
      _ => 'application/octet-stream',
    };
  }

  static bool _isPrivate(String address) {
    if (address.startsWith('10.')) return true;
    if (address.startsWith('192.168.')) return true;
    if (address.startsWith('169.254.')) return true;
    final parts = address.split('.');
    if (parts.length != 4) return false;
    final first = int.tryParse(parts[0]);
    final second = int.tryParse(parts[1]);
    return first == 172 && second != null && second >= 16 && second <= 31;
  }

  static int _addressRank(String address) {
    if (address.startsWith('192.168.')) return 3;
    if (address.startsWith('10.')) return 2;
    if (address.startsWith('172.')) return 1;
    return 0;
  }

  /// Finds the local address that the TV can use to reach this computer.
  static Future<String> _resolveLocalAddress(String host) async {
    if (host == '127.0.0.1' || host == 'localhost') return '127.0.0.1';
    InternetAddress? target;
    try {
      final targets = await InternetAddress.lookup(host);
      target = targets.firstWhere(
        (address) => address.type == InternetAddressType.IPv4,
        orElse: () => targets.first,
      );
    } catch (_) {
      // Fall through to the interface scan below.
    }
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    final addresses = [
      for (final interface in interfaces) ...interface.addresses,
    ];
    if (target != null && !target.isLoopback) {
      // Prefer an address on the same subnet as the TV.
      for (final address in addresses) {
        if (_sameSubnet(address.address, target.address)) {
          return address.address;
        }
      }
    }
    final private = addresses
        .where((address) => _isPrivate(address.address))
        .toList()
      ..sort((a, b) => _addressRank(b.address) - _addressRank(a.address));
    if (private.isNotEmpty) return private.first.address;
    if (addresses.isNotEmpty) return addresses.first.address;
    throw StateError('找不到可供电视访问的局域网地址，请检查网络连接');
  }

  static bool _sameSubnet(String a, String b) {
    final aParts = a.split('.');
    final bParts = b.split('.');
    if (aParts.length != 4 || bParts.length != 4) return false;
    for (var i = 0; i < 3; i++) {
      if (aParts[i] != bParts[i]) return false;
    }
    return true;
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
        return;
      }
      final segments = request.uri.pathSegments;
      if (segments.length < 2 || segments[0] != 'cast') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      if (segments[1] != _token) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }
      if (_indexedFile case final indexed?) {
        final done = Completer<void>();
        _indexedReads.add(done.future);
        try {
          await _serveFile(request, indexed, indexed: true);
        } finally {
          _indexedReads.remove(done.future);
          done.complete();
        }
        return;
      }
      if (transcode case final settings?) {
        await _serveTranscode(request, settings);
        return;
      }
      if (isDownloadPreview) {
        // Never interpret a preview as a playlist or allow a client to
        // substitute a different upstream address.
        await _proxy(request, Uri.parse(_media), contentType: originalContentType);
        return;
      }
      if (segments.length >= 3 && segments[2] == 'proxy') {
        final encoded = request.uri.queryParameters['u'];
        final target = encoded == null ? null : _decodeTarget(encoded);
        if (target == null) {
          request.response.statusCode = HttpStatus.badRequest;
          await request.response.close();
          return;
        }
        await _proxy(request, target);
        return;
      }
      final file = File(_media);
      if (await file.exists()) {
        await _serveFile(request, file);
      } else {
        await _serveRemote(request, Uri.parse(_media));
      }
    } catch (_) {
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {
        // The TV may already have closed the connection.
      }
    }
  }

  Future<_CastEncoder> _startEncoder(
    CastTranscode settings, {
    CastPreparation? preparation,
    Duration? start,
    Duration? outputOffset,
    Duration? outputDuration,
  }) async {
    if (isDownloadPreview) preparation?.report('正在等待下载数据并准备转码…');
    final encoder = await _CastEncoder.start(
      _media,
      settings,
      preview: isDownloadPreview,
      audioStream: _localTracks?.audioStream,
      start: start,
      outputOffset: outputOffset,
      outputDuration: outputDuration,
    );
    if (_closed) {
      encoder.stop();
      throw StateError('投屏已结束');
    }
    _encoders.add(encoder);
    try {
      preparation?.watch(encoder._process);
      await encoder.prepare(preview: isDownloadPreview);
      preparation?.check();
      return encoder;
    } catch (_) {
      _releaseEncoder(encoder);
      preparation?.check();
      if (isDownloadPreview) {
        throw const CastPreparationException('暂时无法转码，请检查下载进度后重试');
      }
      rethrow;
    } finally {
      preparation?.watch(null);
    }
  }

  void _releaseEncoder(_CastEncoder encoder) {
    if (identical(_streamingEncoder, encoder)) _streamingEncoder = null;
    if (_encoders.remove(encoder)) encoder.stop();
  }

  static Duration? _parseNpt(String text) {
    final parts = text.split(':');
    if (parts.length != 1 && parts.length != 3) return null;
    if (!RegExp(r'^\d+(?:\.\d+)?$').hasMatch(parts.last)) return null;
    final seconds = double.tryParse(parts.last);
    if (seconds == null || !seconds.isFinite) return null;
    var total = seconds;
    if (parts.length == 3) {
      if (!RegExp(r'^\d+:\d{2}:').hasMatch(text)) return null;
      final hours = int.tryParse(parts[0]);
      final minutes = int.tryParse(parts[1]);
      if (hours == null || minutes == null || minutes >= 60 || seconds >= 60) {
        return null;
      }
      total += hours * 3600.0 + minutes * 60;
    }
    final microseconds = total * Duration.microsecondsPerSecond;
    if (microseconds >= 0x7fffffffffffffff) return null;
    return Duration(microseconds: microseconds.round());
  }

  static ({Duration start, Duration? end})? _parseTimeRange(String header) {
    final match = RegExp(
      r'^npt=([^- /]+)-([^ /]*)(?:/([^ /]+))?$',
      caseSensitive: false,
    ).firstMatch(header.trim());
    if (match == null) return null;
    final start = _parseNpt(match[1]!);
    final end = match[2]!.isEmpty ? null : _parseNpt(match[2]!);
    final total = match[3];
    if (start == null ||
        (match[2]!.isNotEmpty && end == null) ||
        (total != null && total != '*' && _parseNpt(total) == null)) {
      return null;
    }
    return (start: start, end: end);
  }

  Future<void> _serveTranscode(
    HttpRequest request,
    CastTranscode settings,
  ) async {
    final response = request.response;
    response.headers.set(HttpHeaders.contentTypeHeader, contentType);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'none');
    response.headers.set('transferMode.dlna.org', 'Streaming');
    response.headers.set(_contentFeaturesHeader, dlnaFeatures);
    final duration = _canTimeSeek ? resourceDuration : null;
    if (duration != null) {
      response.headers.set('X-AvailableSeekRange', '1 npt=0-${_seconds(duration)}');
    }
    response.persistentConnection = false;
    response.headers.chunkedTransferEncoding = false;

    final requested = request.headers.value(_timeSeekHeader);
    var sourceStart = settings.start;
    Duration? offset;
    Duration? limit;
    if (requested != null && duration != null) {
      final range = _parseTimeRange(requested);
      if (range == null) {
        response.statusCode = HttpStatus.badRequest;
        await response.close();
        return;
      }
      final requestedEnd = range.end;
      final end = requestedEnd == null || requestedEnd > duration
          ? duration
          : requestedEnd;
      if (range.start >= end) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await response.close();
        return;
      }
      sourceStart = settings.sourceTime(range.start);
      final tracks = _localTracks;
      if (settings.copyVideo && range.start > Duration.zero && tracks != null) {
        final keyframe = await probeCastKeyframe(_media, sourceStart, tracks);
        if (keyframe == null || keyframe > sourceStart) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await response.close();
          return;
        }
        sourceStart = keyframe >= settings.start ? keyframe : settings.start;
      }
      offset = settings.streamTime(sourceStart);
      if (end < duration) limit = end - offset;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        _timeSeekHeader,
        'npt=${_seconds(offset)}-${_seconds(end)}/${_seconds(duration)}',
      );
    }
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    final seekRequest = offset == null ? null : ++_timeSeekRequests;
    final transcodeRequest = ++_transcodeRequests;
    _streamingEncoder = null;
    _transcodeReachedEnd = false;
    _previewInterrupted = false;
    var encoder = _preparedEncoder;
    _preparedEncoder = null;
    if (encoder != null && (sourceStart != settings.start || limit != null)) {
      _releaseEncoder(encoder);
      encoder = null;
    }
    try {
      encoder ??= await _startEncoder(
        settings,
        start: sourceStart,
        outputOffset: offset,
        outputDuration: limit,
      );
    } catch (_) {
      if (isDownloadPreview && !_closed && transcodeRequest == _transcodeRequests) {
        _previewInterrupted = true;
      }
      rethrow;
    }
    try {
      if (transcodeRequest == _transcodeRequests) _streamingEncoder = encoder;
      response.add(encoder.firstChunk);
      await response.flush();
      if (offset != null && seekRequest == _timeSeekRequests) {
        _remoteSeek = CastTimeSeek(offset);
      }
      if (!_transcodeStarted.isCompleted) _transcodeStarted.complete();
      await response.addStream(encoder.remainingOutput());
      await response.close();
      if (limit == null) {
        final finished = isDownloadPreview
            ? await encoder.completedPreview(resourceDuration)
            : await encoder.exitCode == 0;
        if (!_closed && transcodeRequest == _transcodeRequests) {
          _transcodeReachedEnd = finished;
          _previewInterrupted = isDownloadPreview && !finished;
        }
      }
    } finally {
      _releaseEncoder(encoder);
    }
  }

  static Uri? _decodeTarget(String encoded) {
    try {
      final padded = encoded.padRight((encoded.length + 3) ~/ 4 * 4, '=');
      final uri = Uri.parse(utf8.decode(base64Url.decode(padded)));
      if (uri.scheme != 'http' && uri.scheme != 'https') return null;
      return uri;
    } catch (_) {
      return null;
    }
  }

  String _proxyUrl(Uri target) => Uri(
    scheme: 'http',
    host: _localAddress,
    port: _server.port,
    pathSegments: ['cast', _token, 'proxy'],
    queryParameters: {
      'u': base64UrlEncode(utf8.encode(target.toString())).replaceAll('=', ''),
    },
  ).toString();

  void _applyUpstreamHeaders(HttpClientRequest request) {
    request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
    if (_page.isNotEmpty) {
      request.headers.set(HttpHeaders.refererHeader, _page);
    }
    _upstreamHeaders.forEach(request.headers.set);
  }

  static const _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/154.0.0.0 Safari/537.36';

  Future<void> _serveFile(
    HttpRequest request,
    File file, {
    bool indexed = false,
  }) async {
    final length = await file.length();
    final range = _parseRange(request.headers.value(HttpHeaders.rangeHeader), length);
    final response = request.response;
    if (range == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
      await response.close();
      return;
    }
    final (start, end) = range;
    final partial = request.headers.value(HttpHeaders.rangeHeader) != null;
    response.statusCode = partial
        ? HttpStatus.partialContent
        : HttpStatus.ok;
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (dlnaFeatures != '*') response.headers.set(_contentFeaturesHeader, dlnaFeatures);
    response.headers.set(HttpHeaders.contentTypeHeader, contentType);
    response.headers.set(HttpHeaders.contentLengthHeader, '${end - start}');
    if (partial) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${end - 1}/$length',
      );
    }
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    var contentStart = start;
    if (indexed && start < end && !_transcodeStarted.isCompleted) {
      final firstEnd = min(start + 256 * 1024, end);
      await response.addStream(file.openRead(start, firstEnd));
      await response.flush();
      if (!_transcodeStarted.isCompleted) _transcodeStarted.complete();
      contentStart = firstEnd;
    }
    if (contentStart < end) {
      await response.addStream(file.openRead(contentStart, end));
    }
    await response.close();
  }

  Future<void> _serveRemote(HttpRequest request, Uri target) async {
    final isPlaylist = target.path.toLowerCase().endsWith('.m3u8');
    if (isPlaylist) {
      await _servePlaylist(request, target);
      return;
    }
    await _proxy(request, target, contentType: _mime ?? contentTypeFor(_name));
  }

  Future<void> _servePlaylist(HttpRequest request, Uri target) async {
    final upstream = await _client.getUrl(target);
    _applyUpstreamHeaders(upstream);
    final response = await upstream.close();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      await response.drain<void>();
      return;
    }
    final source = await utf8.decoder.bind(response).join();
    final rewritten = _rewritePlaylist(source, target);
    final body = utf8.encode(rewritten);
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/vnd.apple.mpegurl',
    );
    request.response.headers.set(HttpHeaders.contentLengthHeader, '${body.length}');
    if (request.method == 'HEAD') {
      await request.response.close();
      return;
    }
    request.response.add(body);
    await request.response.close();
  }

  String _rewritePlaylist(String source, Uri base) {
    final output = StringBuffer();
    final uriAttribute = RegExp(r'URI="([^"]+)"');
    for (final line in const LineSplitter().convert(source)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        output.writeln(line);
        continue;
      }
      if (trimmed.startsWith('#')) {
        output.writeln(
          line.replaceAllMapped(uriAttribute, (match) {
            final resolved = base.resolve(match.group(1)!);
            return 'URI="${_proxyUrl(resolved)}"';
          }),
        );
        continue;
      }
      output.writeln(_proxyUrl(base.resolve(trimmed)));
    }
    return output.toString();
  }

  Future<void> _proxy(
    HttpRequest request,
    Uri target, {
    String? contentType,
  }) async {
    final previewRead = isDownloadPreview && request.method == 'GET' ? ++_previewReads : null;
    if (previewRead != null) _previewWait..reset()..start();
    final HttpClientResponse response;
    try {
      final upstream = await _client.openUrl(request.method, target);
      if (isDownloadPreview) upstream.followRedirects = false;
      _applyUpstreamHeaders(upstream);
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) upstream.headers.set(HttpHeaders.rangeHeader, range);
      response = await upstream.close();
    } on IOException {
      if (!_closed && previewRead == _previewReads) _previewInterrupted = true;
      rethrow;
    } finally {
      if (previewRead == _previewReads) _previewWait.stop();
    }
    if (previewRead == _previewReads) {
      _previewInterrupted = response.statusCode != HttpStatus.ok &&
          response.statusCode != HttpStatus.partialContent &&
          response.statusCode != HttpStatus.requestedRangeNotSatisfiable;
    }
    final out = request.response;
    out.statusCode = response.statusCode;
    for (final name in const [
      HttpHeaders.contentTypeHeader,
      HttpHeaders.contentLengthHeader,
      HttpHeaders.contentRangeHeader,
      HttpHeaders.acceptRangesHeader,
    ]) {
      final value = response.headers.value(name);
      if (value != null) out.headers.set(name, value);
    }
    final upstreamType = out.headers.contentType?.mimeType;
    if (upstreamType == null ||
        (contentType != null && upstreamType == 'application/octet-stream')) {
      out.headers.set(
        HttpHeaders.contentTypeHeader,
        contentType ?? 'application/octet-stream',
      );
    }
    if (out.headers.value(HttpHeaders.acceptRangesHeader) == null) {
      out.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    }
    if (request.method == 'HEAD') {
      await response.drain<void>();
      await out.close();
      return;
    }
    await out.addStream(previewRead == null ? response : _previewBytes(response, previewRead));
    await out.close();
  }

  Stream<List<int>> _previewBytes(HttpClientResponse response, int id) async* {
    try {
      if (id == _previewReads) _previewWait..reset()..start();
      await for (final chunk in response) {
        if (id == _previewReads) _previewWait.stop();
        yield chunk;
        if (id == _previewReads) _previewWait..reset()..start();
      }
    } on IOException {
      if (!_closed && id == _previewReads) _previewInterrupted = true;
      rethrow;
    } finally {
      if (id == _previewReads) _previewWait.stop();
    }
  }

  /// Returns an inclusive start and exclusive end, or null for `416`.
  static (int, int)? _parseRange(String? header, int length) {
    if (header == null || header.isEmpty) return (0, length);
    if (!header.startsWith('bytes=')) return null;
    final parts = header.substring(6);
    if (parts.contains(',')) return null;
    final dash = parts.indexOf('-');
    if (dash < 0) return null;
    final startText = parts.substring(0, dash).trim();
    final endText = parts.substring(dash + 1).trim();
    if (startText.isEmpty) {
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) return null;
      final start = max(0, length - suffix);
      return (start, length);
    }
    final start = int.tryParse(startText);
    if (start == null || start < 0 || start >= length) return null;
    final end = endText.isEmpty ? length : int.tryParse(endText);
    if (end == null) return null;
    final exclusive = min(length, end + 1);
    if (exclusive <= start) return null;
    return (start, exclusive);
  }

  /// Exposed for tests: parse a single-range `Range` header.
  static (int, int)? parseRangeForTest(String? header, int length) =>
      _parseRange(header, length);

  /// Exposed for tests: rewrite playlist URIs to go through this server.
  String rewritePlaylistForTest(String source, Uri base) =>
      _rewritePlaylist(source, base);
}
