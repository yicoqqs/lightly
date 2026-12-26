import 'dart:async';
import 'dart:convert';
import 'dart:io';

typedef CastVideoFormat = ({
  int? width,
  int? height,
  double? fps,
  double? bitrate,
  bool totalBitrate,
  Duration? duration,
});

bool hasCastVideoDetails(CastVideoFormat? format) =>
    format != null &&
    ((format.width != null && format.height != null) ||
        format.fps != null ||
        format.bitrate != null);

enum CastHdr {
  pq('smpte2084', 'HDR (PQ)'),
  hlg('arib-std-b67', 'HDR (HLG)'),
  // Profile 5 uses IPT-PQ. This transfer describes standard PQ output
  // after Dolby Vision conversion, never the input to the HDR10 filter.
  dolbyVision5('smpte2084', '杜比视界 P5');

  const CastHdr(this.transfer, this.label);
  final String transfer;
  final String label;
}

class CastLocalTracks {
  const CastLocalTracks(
    this.audioStream,
    this.audioCodec,
    this.videoCodec,
    this.startTimestamp,
    this.duration, {
    this.hdr,
    this.format,
  });

  final CastVideoFormat? format;
  final CastHdr? hdr;
  final int? audioStream;
  final String? audioCodec;
  final String? videoCodec;
  final double startTimestamp;
  final Duration? duration;

  bool get needsAac => const {'dts', 'truehd', 'mlp'}.contains(audioCodec);
  bool get canCopyVideo =>
      const {'h264', 'hevc', 'mpeg2video'}.contains(videoCodec);
  bool get canCopyAudio =>
      audioStream == null || const {'aac', 'ac3', 'mp2', 'mp3'}.contains(audioCodec);
}

Future<CastVideoFormat?> probeCastVideo(
  String source, {
  required bool remote,
  bool sequential = false,
}) async {
  final json = await _probeCastMedia(source, [
    // A Matroska preview can describe its tracks before the end index has
    // downloaded. Don't ask the downloader to jump away from playback for it.
    if (remote && sequential) ...['-seekable', '0'],
    '-select_streams', 'v',
    '-show_entries',
    'stream=width,height,avg_frame_rate,r_frame_rate,bit_rate:'
        'stream_disposition=attached_pic:format=bit_rate,duration',
  ], remote: remote);
  if (json == null) return null;
  try {
    return parseCastVideoFormat(json);
  } on FormatException {
    return null;
  }
}

const _hdrSideData =
    'stream_side_data=side_data_type,dv_profile,dv_bl_signal_compatibility_id';

Future<CastLocalTracks?> probeCastLocalTracks(String source) async {
  if (!File(source).isAbsolute) return null;
  final json = await _probeCastMedia(source, [
    '-show_entries',
    'stream=index,codec_name,codec_type,color_transfer:'
        'stream_disposition=default,attached_pic:$_hdrSideData:format=start_time,duration',
  ], remote: false);
  if (json == null) return null;
  return parseCastLocalTracks(json);
}

// Only the loopback URLs issued by DownloadEngine.previewUri are eligible for
// preview transcoding. In particular, never pass an arbitrary page URL, a
// playlist, or a URL with credentials/query parameters to the encoder.
final _previewAddress = RegExp(
  r'^http://127\.0\.0\.1:([1-9]\d{0,4})/preview/'
  r'http-(?:r-[0-9a-fA-F]{32}|[0-9a-f]+-[0-9a-f]+)/[0-9a-f]{64}$',
);

bool isCastDownloadPreviewUrl(String source) {
  final match = _previewAddress.firstMatch(source);
  return match != null && int.parse(match[1]!) <= 65535;
}

const castPreviewInputOptions = [
  '-protocol_whitelist', 'http,tcp',
  '-format_whitelist', 'mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,avi,flv,mpegts,mpeg',
];

const castPreviewEnvironment = {'no_proxy': '127.0.0.1', 'http_proxy': ''};

Future<CastLocalTracks?> probeCastPreview(
  String source, {
  required bool sequential,
}) async {
  if (!isCastDownloadPreviewUrl(source)) return null;
  final json = await _probeCastMedia(source, [
    if (sequential) ...['-seekable', '0'],
    '-show_entries',
    'stream=index,codec_name,codec_type,color_transfer,width,height,'
        'avg_frame_rate,r_frame_rate,bit_rate:stream_disposition=default,attached_pic:'
        '$_hdrSideData:format=start_time,duration,bit_rate',
  ], remote: true, preview: true);
  if (json == null) return null;
  try {
    final format = parseCastVideoFormat(json);
    return format == null ? null : parseCastLocalTracks(json, format: format);
  } on FormatException {
    return null;
  }
}

CastHdr? _sourceHdr(Map? picture) {
  final sideData = picture?['side_data_list'];
  if (sideData is List) {
    for (final record in sideData.whereType<Map>()) {
      if (record['side_data_type'] != 'DOVI configuration record') continue;
      if (record['dv_profile'] == 5) return CastHdr.dolbyVision5;
      // For backward-compatible Dolby Vision use the base layer, even
      // when the container omits the conventional transfer metadata.
      switch (record['dv_bl_signal_compatibility_id']) {
        case 1:
        case 6:
          return CastHdr.pq;
        case 4:
          return CastHdr.hlg;
        case 2:
          return null;
      }
    }
  }
  return switch (picture?['color_transfer']) {
    'smpte2084' => CastHdr.pq,
    'arib-std-b67' => CastHdr.hlg,
    _ => null,
  };
}

CastLocalTracks? parseCastLocalTracks(String json, {CastVideoFormat? format}) {
  final data = jsonDecode(json);
  if (data is! Map || data['streams'] is! List) return null;
  final streams = (data['streams'] as List).whereType<Map>();
  final audio = streams.where((stream) => stream['codec_type'] == 'audio');
  final preferred = audio.where((stream) {
    final disposition = stream['disposition'];
    return disposition is Map && disposition['default'] == 1;
  }).firstOrNull ?? audio.firstOrNull;
  final picture = streams.where((stream) {
    final disposition = stream['disposition'];
    return stream['codec_type'] == 'video' &&
        (disposition is! Map || disposition['attached_pic'] != 1);
  }).firstOrNull;
  final start = _readTimestamp(data['format']?['start_time']) ?? 0;
  final length = _readTimestamp(data['format']?['duration']);
  return CastLocalTracks(
    preferred?['index'] as int?,
    preferred?['codec_name'] as String?,
    picture?['codec_name'] as String?,
    start,
    length == null || length <= 0
        ? null
        : Duration(microseconds: (length * 1000000).round()),
    hdr: _sourceHdr(picture),
    format: format,
  );
}

Future<Duration?> probeCastKeyframe(
  String source,
  Duration position,
  CastLocalTracks tracks,
) async {
  if (position <= Duration.zero) return Duration.zero;
  final target = tracks.startTimestamp + position.inMicroseconds / 1000000;
  final json = await _probeCastMedia(source, [
    '-read_intervals', '${target.toStringAsFixed(6)}%+#1',
    '-select_streams', 'V:0',
    '-show_entries', 'packet=pts_time,flags',
  ], remote: false);
  if (json == null) return null;
  final data = jsonDecode(json);
  if (data is! Map || data['packets'] is! List) return null;
  final packet = (data['packets'] as List).whereType<Map>().firstOrNull;
  if (!(packet?['flags']?.toString().contains('K') ?? false)) return null;
  final timestamp = _readTimestamp(packet?['pts_time']);
  if (timestamp == null) return null;
  final offset = Duration(
    microseconds: ((timestamp - tracks.startTimestamp) * 1000000).round(),
  );
  return offset < Duration.zero ? Duration.zero : offset;
}

double? _readTimestamp(Object? value) {
  final parsed = double.tryParse(value.toString());
  return parsed != null && parsed.isFinite ? parsed : null;
}

Future<String?> _probeCastMedia(
  String source,
  List<String> options, {
  required bool remote,
  bool preview = false,
}) async {
  final name = Platform.isWindows ? 'ffprobe.exe' : 'ffprobe';
  final bundled = File.fromUri(
    File(Platform.resolvedExecutable).parent.uri.resolve(name),
  );
  try {
    final process = await Process.start(
      await bundled.exists() ? bundled.path : name,
      [
        '-v', 'error',
        '-rw_timeout', '5000000',
        '-analyzeduration', '2000000',
        '-probesize', '2000000',
        if (preview) ...castPreviewInputOptions else ...[
          '-protocol_whitelist', remote ? 'http,https,tcp,tls,crypto' : 'file',
        ],
        ...options,
        '-of', 'json',
        '-i', source,
      ],
      environment: preview ? castPreviewEnvironment : null,
    );
    final output = process.stdout.transform(utf8.decoder).join();
    unawaited(process.stderr.drain<void>());
    final status = await process.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        process.kill();
        return -1;
      },
    );
    final json = await output;
    return status == 0 ? json : null;
  } on Exception {
    return null;
  }
}

CastVideoFormat? parseCastVideoFormat(String json) {
  final data = jsonDecode(json);
  if (data is! Map || data['streams'] is! List) return null;
  final video = (data['streams'] as List).whereType<Map>().where((stream) {
    if (stream['codec_type'] != null && stream['codec_type'] != 'video') return false;
    final disposition = stream['disposition'];
    return disposition is! Map || disposition['attached_pic'] != 1;
  }).firstOrNull;
  if (video == null) return null;

  double? positive(Object? value) {
    final number = double.tryParse(value.toString());
    return number != null && number.isFinite && number > 0 ? number : null;
  }

  double? rate(Object? value) {
    final parts = value.toString().split('/');
    if (parts.length != 2) return positive(value);
    final numerator = positive(parts[0]);
    final denominator = positive(parts[1]);
    return numerator != null && denominator != null
        ? positive(numerator / denominator)
        : null;
  }

  final videoBitrate = positive(video['bit_rate']);
  final format = data['format'];
  final bitrate = videoBitrate ?? (format is Map ? positive(format['bit_rate']) : null);
  final seconds = format is Map ? positive(format['duration']) : null;
  return (
    width: positive(video['width'])?.toInt(),
    height: positive(video['height'])?.toInt(),
    fps: rate(video['avg_frame_rate']) ?? rate(video['r_frame_rate']),
    bitrate: bitrate,
    totalBitrate: videoBitrate == null && bitrate != null,
    duration: seconds == null
        ? null
        : Duration(milliseconds: (seconds * 1000).round()),
  );
}
