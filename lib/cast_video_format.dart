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

Future<CastVideoFormat?> probeCastVideo(String source, {required bool remote}) async {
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
        '-protocol_whitelist', remote ? 'http,https,tcp,tls,crypto' : 'file',
        '-select_streams', 'v',
        '-show_entries',
        'stream=width,height,avg_frame_rate,r_frame_rate,bit_rate:'
            'stream_disposition=attached_pic:format=bit_rate,duration',
        '-of', 'json',
        '-i', source,
      ],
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
    return status == 0 ? parseCastVideoFormat(json) : null;
  } on Exception {
    return null;
  }
}

CastVideoFormat? parseCastVideoFormat(String json) {
  final data = jsonDecode(json);
  if (data is! Map || data['streams'] is! List) return null;
  final video = (data['streams'] as List).whereType<Map>().where((stream) {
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
