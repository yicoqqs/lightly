import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clear_download/cast_server.dart';
import 'package:clear_download/cast_video_format.dart';
import 'package:flutter_test/flutter_test.dart';

const _loopback = '127.0.0.1';
final _previewPath = '/preview/http-abc-123/${'a' * 64}';

Future<void> _waitFor(bool Function() ready, String state) async {
  final timer = Stopwatch()..start();
  while (!ready()) {
    if (timer.elapsed > const Duration(seconds: 15)) {
      fail('Timed out waiting for $state');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  test('web pages and unrelated HTTP routes cannot use download transcoding', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    var hits = 0;
    upstream.listen((request) async {
      hits++;
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    });
    final origin = 'http://$_loopback:${upstream.port}';
    for (final (media, page) in [
      ('$origin/movie.mkv', ''),
      ('$origin$_previewPath', 'https://example.invalid/watch'),
    ]) {
      final server = await CastServer.start(
        media: media,
        page: page,
        title: '电影.mkv',
        host: _loopback,
        hdrPolicy: (_) => true,
      );
      addTearDown(server.close);
      expect(server.isDownloadPreview, isFalse);
      expect(server.hdr, isNull);
      expect(server.transcode, isNull);
      await expectLater(
        server.transcodeFrom(_loopback, const CastTranscode(
          start: Duration.zero,
          rate: 2,
          resolution: CastTranscodeResolution.compatible,
        )),
        throwsA(isA<FileSystemException>()),
      );
    }
    expect(hits, 0);
  });

  test('HDR preview buffers, streams SDR, seeks at 2x and detects early EOF', () async {
    final dir = await Directory.systemTemp.createTemp('cast-download-');
    addTearDown(() => dir.delete(recursive: true));
    final source = File.fromUri(dir.uri.resolve('input.mkv'));
    final sample = await Process.run('ffmpeg', [
      '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=1536x864:rate=24',
      '-t', '8', '-an', '-c:v', 'libx264', '-pix_fmt', 'yuv420p10le',
      '-preset', 'ultrafast', '-g', '24', '-color_trc', 'smpte2084',
      '-color_primaries', 'bt2020', '-colorspace', 'bt2020nc',
      '-cues_to_front', '1', source.path,
    ]);
    expect(sample.exitCode, 0, reason: '${sample.stderr}');
    final bytes = await source.readAsBytes();
    var available = bytes.length;
    final preview = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final releaseTail = Completer<void>();
    addTearDown(() async {
      if (!releaseTail.isCompleted) releaseTail.complete();
      await preview.close(force: true);
    });
    final offsets = <int>[];
    preview.listen((request) async {
      final response = request.response;
      if (request.uri.path != _previewPath) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final bounds = CastServer.parseRangeForTest(range, available);
      if (bounds == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$available');
        await response.close();
        return;
      }
      final (start, end) = bounds;
      offsets.add(start);
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
      response.contentLength = end - start;
      if (range != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${end - 1}/$available',
        );
      }
      try {
        if (request.method != 'HEAD') {
          // The index is at the front. Hold back the final third until the TV
          // has received video and the encoder needs more downloaded bytes.
          final split = (bytes.length * 2 ~/ 3).clamp(start, end);
          if (start < split) {
            response.add(Uint8List.sublistView(bytes, start, split));
            await response.flush();
          }
          if (split < end) {
            await releaseTail.future;
            response.add(Uint8List.sublistView(bytes, split, end));
          }
        }
        await response.close();
      } on IOException {
        // FFprobe and FFmpeg may close a range early after reading the header.
      }
    });

    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() => client.close(force: true));
    Future<void> checkOutput(
      CastServer server, {
      required int width,
      required int height,
      required int fps,
      required int seconds,
    }) async {
      expect(server.isDownloadPreview, isTrue);
      expect(server.isIndexed, isFalse);
      expect(server.transcode?.toneMaps, isTrue);
      expect(server.playUrl.contains('/preview/'), isFalse);
      final response = await (await client.getUrl(Uri.parse(server.playUrl))).close();
      expect(response.statusCode, HttpStatus.ok);
      final output = File.fromUri(dir.uri.resolve('output-$fps.ts'));
      final written = response.pipe(output.openWrite());
      try {
        if (!releaseTail.isCompleted) {
          await _waitFor(() => server.previewBuffering, 'download buffering');
          expect(server.previewInterrupted, isFalse);
          expect(server.transcodeReachedEnd, isFalse);
          expect(await output.length(), isPositive);
        }
      } finally {
        if (!releaseTail.isCompleted) releaseTail.complete();
        await written;
      }
      await _waitFor(() => server.transcodeReachedEnd, 'normal playback end');
      expect(server.previewInterrupted, isFalse);
      expect(server.previewBuffering, isFalse);
      final probe = await Process.run('ffprobe', [
        '-v', 'error', '-select_streams', 'v:0', '-show_entries',
        'stream=color_transfer,color_space,color_primaries,width,height,r_frame_rate:format=duration',
        '-of', 'json', output.path,
      ]);
      expect(probe.exitCode, 0, reason: '${probe.stderr}');
      final metadata = jsonDecode(probe.stdout as String) as Map;
      expect((metadata['streams'] as List).single, {
        'color_transfer': 'bt709',
        'color_space': 'bt709',
        'color_primaries': 'bt709',
        'width': width,
        'height': height,
        'r_frame_rate': '$fps/1',
      });
      expect(double.parse(metadata['format']['duration'] as String), closeTo(seconds, 0.2));
    }

    final server = await CastServer.start(
      media: 'http://$_loopback:${preview.port}$_previewPath',
      page: '',
      title: '电影.mkv',
      host: _loopback,
      hdrPolicy: (hdr) => hdr == CastHdr.pq,
    );
    addTearDown(server.close);
    expect(server.hdr, CastHdr.pq);
    await checkOutput(server, width: 1536, height: 864, fps: 24, seconds: 8);

    offsets.clear();
    final resumed = await server.transcodeFrom(_loopback, CastTranscode(
      start: const Duration(seconds: 4),
      rate: 2,
      resolution: CastTranscodeResolution.compatible,
      hdr: server.hdr,
    ));
    addTearDown(resumed.close);
    await checkOutput(resumed, width: 1280, height: 720, fps: 30, seconds: 2);
    expect(offsets.any((position) => position > 0), isTrue);

    // The MKV still declares an eight-second duration. A clean HTTP EOF after
    // only part of the movie must not be mistaken for playlist completion.
    available = bytes.length * 2 ~/ 3;
    final truncated = await (await client.getUrl(Uri.parse(server.playUrl))).close();
    expect(truncated.statusCode, HttpStatus.ok);
    await truncated.drain<void>();
    await _waitFor(() => server.previewInterrupted, 'truncated preview');
    expect(server.transcodeReachedEnd, isFalse);
    expect(server.previewBuffering, isFalse);
  }, timeout: const Timeout(Duration(minutes: 1)),
      skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1');
}
