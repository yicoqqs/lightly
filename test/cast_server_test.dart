import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:clear_download/cast_server.dart';

void main() {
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
    final file = File('${directory.path}/video.mp4');
    final bytes = List<int>.generate(1000, (index) => index % 256);
    await file.writeAsBytes(bytes);

    final server = await CastServer.start(
      media: file.path,
      page: '',
      title: '测试视频',
      host: '127.0.0.1',
    );
    addTearDown(server.close);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final request = await client.getUrl(Uri.parse(server.playUrl));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=10-19');
    final response = await request.close();
    expect(response.statusCode, 206);
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes 10-19/1000');
    final body = await response.fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
    expect(body, bytes.sublist(10, 20));
  });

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
