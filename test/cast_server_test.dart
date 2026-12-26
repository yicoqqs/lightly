import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:clear_download/cast_server.dart';
import 'package:clear_download/cast_video_format.dart';

void main() {
  test('only re-encoded Dolby Vision uses reshaping and reports its actual output', () {
    CastTranscode settings({bool copy = false, bool preserve = false}) => CastTranscode(
      start: Duration.zero, rate: 1, hdr: CastHdr.dolbyVision5,
      resolution: CastTranscodeResolution.source, copyVideo: copy, preserveHdr: preserve,
    );
    expect(settings(copy: true).convertsDolbyVision, isFalse);
    expect(settings(copy: true).outputHdr, CastHdr.dolbyVision5);
    expect(settings().convertsDolbyVision, isTrue);
    expect(settings().outputHdr, isNull);
    expect(settings(preserve: true).convertsDolbyVision, isTrue);
    expect(settings(preserve: true).outputHdr, CastHdr.pq);
  });

  // A lavfi test pattern cannot provide per-frame Dolby Vision RPU metadata.
  final dolbySample = Platform.environment['LIGHTLY_TEST_DOVI'];
  test('casts a real Profile 5 sample as original, SDR or re-encoded PQ', () async {
    final dir = await Directory.systemTemp.createTemp('cast-dovi-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File.fromUri(dir.uri.resolve('sample.mkv'));
    final sample = await Process.run('ffmpeg', [
      '-v', 'error', '-i', dolbySample!, '-map', '0:V:0', '-an', '-t', '1',
      '-c:v', 'copy', file.path,
    ]);
    expect(sample.exitCode, 0, reason: '${sample.stderr}');
    final original = await CastServer.start(
      media: file.path, page: '', title: 'dv', host: '127.0.0.1',
      hdrPolicy: (_) => false,
    );
    addTearDown(original.close);
    expect(original.hdr, CastHdr.dolbyVision5);
    expect(original.transcode, isNull);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    for (final preserve in [false, true]) {
      final server = await CastServer.start(
        media: file.path, page: '', title: 'dv', host: '127.0.0.1',
        hdrPolicy: (_) => true,
        transcode: preserve ? const CastTranscode(
          start: Duration.zero, rate: 1.5, hdr: CastHdr.dolbyVision5,
          resolution: CastTranscodeResolution.compatible, preserveHdr: true,
        ) : null,
      );
      addTearDown(server.close);
      final output = File.fromUri(dir.uri.resolve('out-$preserve.ts'));
      final response = await (await client.getUrl(Uri.parse(server.inspectionUrl))).close();
      await response.pipe(output.openWrite());
      final probe = await Process.run('ffprobe', [
        '-v', 'error', '-select_streams', 'v:0', '-show_entries',
        'stream=color_transfer,color_space,color_primaries,pix_fmt', '-of', 'json', output.path,
      ]);
      expect(probe.exitCode, 0, reason: '${probe.stderr}');
      expect(jsonDecode(probe.stdout)['streams'].single, {
        'color_transfer': preserve ? 'smpte2084' : 'bt709',
        'color_space': preserve ? 'bt2020nc' : 'bt709',
        'color_primaries': preserve ? 'bt2020' : 'bt709',
        'pix_fmt': preserve ? 'yuv420p10le' : 'yuv420p',
      });
    }
  }, skip: dolbySample == null);

  for (final hdr in [CastHdr.pq, CastHdr.hlg]) {
    test('maps ${hdr.name} to Rec.709 and preserves native HDR at 2x', () async {
      final dir = await Directory.systemTemp.createTemp('cast-hdr-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File.fromUri(dir.uri.resolve('hdr.mp4'));
      final sample = await Process.run('ffmpeg', [
        '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=60',
        '-t', '2', '-pix_fmt', 'yuv420p10le', '-c:v', 'libx265',
        '-preset', 'ultrafast', '-color_trc', hdr.transfer,
        '-color_primaries', 'bt2020', '-colorspace', 'bt2020nc', file.path,
      ]);
      expect(sample.exitCode, 0, reason: '${sample.stderr}');
      for (final native in [false, true]) {
        final server = await CastServer.start(
          media: file.path, page: '', title: 'hdr', host: '127.0.0.1',
          hdrPolicy: (_) => true,
          transcode: native ? CastTranscode(
            start: Duration.zero, rate: 2, hdr: hdr, preserveHdr: true,
            resolution: CastTranscodeResolution.source,
          ) : null,
        );
        addTearDown(server.close);
        expect(server.hdr, hdr);
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final output = File.fromUri(dir.uri.resolve('out-$native.ts'));
        final response = await (await client.getUrl(Uri.parse(server.playUrl))).close();
        await response.pipe(output.openWrite());
        final probe = await Process.run('ffprobe', [
          '-v', 'error', '-select_streams', 'v:0', '-show_entries',
          'stream=color_transfer,color_space,color_primaries,r_frame_rate,pix_fmt',
          '-of', 'json', output.path,
        ]);
        expect(probe.exitCode, 0, reason: '${probe.stderr}');
        expect(jsonDecode(probe.stdout)['streams'].single, {
          'color_transfer': native ? hdr.transfer : 'bt709',
          'color_space': native ? 'bt2020nc' : 'bt709',
          'color_primaries': native ? 'bt2020' : 'bt709',
          'r_frame_rate': '60/1',
          'pix_fmt': native ? 'yuv420p10le' : 'yuv420p',
        });
      }
    }, skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1');
  }

  test('parses range headers', () {
    expect(CastServer.parseRangeForTest(null, 1000), (0, 1000));
    expect(CastServer.parseRangeForTest('bytes=0-99', 1000), (0, 100));
    expect(CastServer.parseRangeForTest('bytes=10-', 1000), (10, 1000));
    expect(CastServer.parseRangeForTest('bytes=-200', 1000), (800, 1000));
    expect(CastServer.parseRangeForTest('bytes=999-', 1000), (999, 1000));
    expect(CastServer.parseRangeForTest('bytes=1000-', 1000), isNull);
    expect(CastServer.parseRangeForTest('bytes=0-1,4-5', 1000), isNull);
  });

  test('serves a local file with range requests', () async {
    final directory = await Directory.systemTemp.createTemp('cast-test');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/video#60.mov');
    final bytes = List<int>.generate(1000, (index) => index % 256);
    await file.writeAsBytes(bytes);

    final server = await CastServer.start(
      media: file.path,
      page: '',
      title: '测试视频',
      host: '127.0.0.1',
    );
    addTearDown(server.close);
    expect(server.playUrl, endsWith('.mov'));
    expect(server.contentType, 'video/quicktime');

    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final request = await client.getUrl(Uri.parse(server.playUrl));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=10-19');
    final response = await request.close();
    expect(response.statusCode, 206);
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes 10-19/1000');
    expect(response.headers.value('contentFeatures.dlna.org'), contains('DLNA.ORG_OP=01'));
    final body = await response.fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
    expect(body, bytes.sublist(10, 20));
  });

  test('live encoder exposes FFmpeg speed only while serving video', () async {
    final directory = await Directory.systemTemp.createTemp('cast-speed-');
    addTearDown(() => directory.delete(recursive: true));
    final source = File.fromUri(directory.uri.resolve('video.mp4'));
    final sample = await Process.run('ffmpeg', [
      '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=1280x720:rate=10',
      '-t', '12', '-c:v', 'libx264', '-preset', 'ultrafast', source.path,
    ]);
    expect(sample.exitCode, 0, reason: '${sample.stderr}');
    final server = await CastServer.start(
      media: source.path,
      page: '',
      title: 'encoder speed',
      host: '127.0.0.1',
      transcode: const CastTranscode(
        start: Duration.zero,
        rate: 0.75,
        resolution: CastTranscodeResolution.source,
      ),
    );
    addTearDown(server.close);
    expect(server.transcodeSpeed, isNull);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final response = await (await client.getUrl(Uri.parse(server.playUrl))).close();
    expect(response.statusCode, HttpStatus.ok);
    double? measuredSpeed;
    await for (final _ in response) {
      measuredSpeed ??= server.transcodeSpeed;
    }
    expect(measuredSpeed, greaterThan(0));
    await server.close();
    expect(server.transcodeSpeed, isNull);
  }, skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1'
      ? 'Requires FFmpeg on PATH'
      : false);

  Future<void> checkDoubleSpeedStream({
    required String frameRate,
    int width = 320,
    int height = 180,
    CastTranscodeResolution resolution = CastTranscodeResolution.source,
  }) async {
    final directory = await Directory.systemTemp.createTemp('cast-fps-');
    addTearDown(() => directory.delete(recursive: true));
    final source = File.fromUri(directory.uri.resolve('source.mp4'));
    final sample = await Process.run('ffmpeg', [
      '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=${width}x$height:rate=$frameRate',
      '-t', '2', '-c:v', 'libx264', '-preset', 'ultrafast', source.path,
    ]);
    expect(sample.exitCode, 0, reason: '${sample.stderr}');
    final server = await CastServer.start(
      media: source.path,
      page: '',
      title: 'double speed',
      host: '127.0.0.1',
      transcode: CastTranscode(
        start: Duration.zero,
        rate: 2.0,
        resolution: resolution,
        sourceDuration: const Duration(seconds: 2),
      ),
    );
    addTearDown(server.close);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(Uri.parse(server.playUrl));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    expect(response.headers.value('contentFeatures.dlna.org'), contains('DLNA.ORG_OP=00'));
    expect(response.headers.value('X-AvailableSeekRange'), isNull);
    final output = File.fromUri(directory.uri.resolve('received.ts'));
    await response.pipe(output.openWrite());
    final probe = await Process.run('ffprobe', [
      '-v', 'error', '-select_streams', 'v:0',
      '-show_entries', 'stream=width,height,r_frame_rate:format=duration',
      '-of', 'json', output.path,
    ]);
    expect(probe.exitCode, 0, reason: '${probe.stderr}');
    final metadata = jsonDecode(probe.stdout as String) as Map;
    expect((metadata['streams'] as List).single, {
      'width': width,
      'height': height,
      'r_frame_rate': resolution == CastTranscodeResolution.source ? frameRate : '30/1',
    });
    expect(
      double.parse((metadata['format'] as Map)['duration'] as String),
      closeTo(1, 0.15),
    );

    final range = await client.headUrl(Uri.parse(server.playUrl));
    range.headers.set('TimeSeekRange.dlna.org', 'npt=0.5-0.9');
    final head = await range.close();
    expect(head.statusCode, HttpStatus.ok);
    expect(head.headers.value('TimeSeekRange.dlna.org'), isNull);
    await head.drain<void>();
    expect(server.remoteSeek, isNull);
  }

  group('double-speed live transcode', () {
    test('keeps 4K 60 fps without TV seeking', () => checkDoubleSpeedStream(
      frameRate: '60/1', width: 3840, height: 2160,
    ));
    test('preserves fractional source frame rates', () => checkDoubleSpeedStream(
      frameRate: '24000/1001',
    ));
    test('keeps compatibility mode at 30 fps', () => checkDoubleSpeedStream(
      frameRate: '60/1', resolution: CastTranscodeResolution.compatible,
    ));
  }, skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1'
      ? 'Requires FFmpeg and FFprobe on PATH'
      : false);

  test('rewrites HLS playlist URIs through the proxy', () async {
    final directory = await Directory.systemTemp.createTemp('cast-test');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/video.mp4');
    await file.writeAsBytes(List<int>.filled(16, 0));

    final server = await CastServer.start(
      media: file.path,
      page: '',
      title: '测试视频',
      host: '127.0.0.1',
    );
    addTearDown(server.close);

    const playlist = '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
        '#EXTINF:4.0,\nseg0.ts\n#EXTINF:4.0,\nseg1.ts\n';
    final rewritten = server.rewritePlaylistForTest(
      playlist,
      Uri.parse('http://cdn.example.com/live/master.m3u8'),
    );
    final lines = const LineSplitter().convert(rewritten).toList();
    expect(lines.first, '#EXTM3U');
    expect(lines[1], startsWith('#EXT-X-KEY:METHOD=AES-128,URI="http://'));
    expect(lines[1], contains('/proxy?u='));
    expect(lines[2], '#EXTINF:4.0,');
    expect(lines[3], contains(server.localAddress));
    expect(lines[3], contains('/cast/'));
    expect(lines[3], contains('/proxy?u='));
  });

  test('forwards TV range requests to the download preview', () async {
    final preview = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => preview.close(force: true));
    const previewPath = '/preview/http-test/test-token';
    final forwarded = <(String, String?)>[];
    preview.listen((request) async {
      forwarded.add((
        request.uri.path,
        request.headers.value(HttpHeaders.rangeHeader),
      ));
      final response = request.response;
      response.statusCode = HttpStatus.partialContent;
      response.headers.contentType = ContentType.binary;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 7-9/20');
      response.contentLength = 3;
      response.add([7, 8, 9]);
      await response.close();
    });

    final server = await CastServer.start(
      media: Uri.http('127.0.0.1:${preview.port}', previewPath).toString(),
      page: '',
      title: 'video.mkv',
      host: '127.0.0.1',
    );
    addTearDown(server.close);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(Uri.parse(server.playUrl));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=7-9');
    final response = await request.close();
    final data = await response.expand((chunk) => chunk).toList();
    expect(forwarded, [(previewPath, 'bytes=7-9')]);
    expect(response.statusCode, HttpStatus.partialContent);
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 7-9/20',
    );
    expect(response.headers.contentType?.mimeType, 'video/x-matroska');
    expect(data, [7, 8, 9]);
  });

  test('keeps the upstream MP4 proxy and headers when changing devices', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final requests = <(String, String?, String?, String?)>[];
    upstream.listen((request) async {
      requests.add((
        request.uri.path,
        request.headers.value(HttpHeaders.userAgentHeader),
        request.headers.value(HttpHeaders.refererHeader),
        request.headers.value(HttpHeaders.rangeHeader),
      ));
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.contentType = ContentType.binary
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-1/10')
        ..contentLength = 2
        ..add([4, 8]);
      await request.response.close();
    });

    const referer = 'https://www.youtube.com/';
    final original = await CastServer.start(
      media: 'http://video.example.test/videoplayback',
      page: 'https://www.youtube.com/watch?v=jNQXAC9IVRw',
      title: 'Video',
      host: '127.0.0.1',
      mime: 'video/mp4',
      upstreamHeaders: const {'User-Agent': 'Media parser', 'Referer': referer},
      upstreamProxy: 'PROXY 127.0.0.1:${upstream.port}',
    );
    addTearDown(original.close);
    final replacement = await original.forDevice('localhost');
    addTearDown(replacement.close);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    for (final server in [original, replacement]) {
      final request = await client.getUrl(Uri.parse(server.playUrl));
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
      final response = await request.close();
      expect(response.statusCode, HttpStatus.partialContent);
      expect(response.headers.contentType?.mimeType, 'video/mp4');
      expect(await response.expand((chunk) => chunk).toList(), [4, 8]);
    }
    expect(
      requests,
      List.filled(2, ('/videoplayback', 'Media parser', referer, 'bytes=0-1')),
    );
  });
}
