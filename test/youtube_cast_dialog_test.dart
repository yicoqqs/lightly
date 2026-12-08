import 'dart:io';

import 'package:clear_download/hls_video_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _RangeHeaders extends Fake implements HttpHeaders {
  final values = <String, String>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = value.toString();
  }

  @override
  String? value(String name) => values[name.toLowerCase()];
}

class _RangeResponse extends Fake implements HttpClientResponse {
  @override
  int get statusCode => HttpStatus.partialContent;

  @override
  final headers = _RangeHeaders()
    ..set(HttpHeaders.contentRangeHeader, 'bytes 0-0/100');
}

class _RangeRequest extends Fake implements HttpClientRequest {
  @override
  final headers = _RangeHeaders();

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async => _RangeResponse();
}

class _RangeClient extends Fake implements HttpClient {
  final requested = <Uri>[];
  final request = _RangeRequest();

  @override
  Duration? connectionTimeout;

  @override
  bool autoUncompress = true;

  @override
  set findProxy(String Function(Uri)? callback) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requested.add(url);
    return request;
  }

  @override
  void close({bool force = false}) {}
}

class _CastHttp extends HttpOverrides {
  final client = _RangeClient();

  @override
  HttpClient createHttpClient(SecurityContext? context) => client;
}

void main() {
  const muxedUrl = 'https://fixture.googlevideo.com/240?sig=resolved';
  final info = {
    'title': 'Test video',
    'formats': [
      {
        'url': 'https://fixture.googlevideo.com/720',
        'height': 720,
        'ext': 'mp4',
        'vcodec': 'avc1',
        'acodec': 'none',
        'protocol': 'https',
      },
      {
        'url': muxedUrl,
        'height': 240,
        'ext': 'mp4',
        'vcodec': 'avc1',
        'acodec': 'mp4a',
        'protocol': 'https',
        'http_headers': {'User-Agent': 'Resolved player'},
      },
      {
        'url': 'https://fixture.googlevideo.com/audio',
        'ext': 'm4a',
        'vcodec': 'none',
        'acodec': 'mp4a',
        'protocol': 'https',
      },
      {
        'url': 'https://fixture.googlevideo.com/drm',
        'height': 1080,
        'ext': 'mp4',
        'vcodec': 'avc1',
        'acodec': 'mp4a',
        'protocol': 'https',
        'has_drm': true,
      },
      {
        'url': 'https://fixture.googlevideo.com/av1',
        'height': 2160,
        'ext': 'mp4',
        'vcodec': 'av01',
        'acodec': 'none',
        'protocol': 'https',
      },
    ],
  };

  test('only offers compatible resolutions with audio', () {
    final qualities = youtubeCastQualitiesFromInfo(info);
    expect(qualities.byHeight.keys, [720, 240]);
    expect(qualities.byHeight[720]?.hasCombined, isFalse);
    expect(qualities.byHeight[240]?.hasCombined, isTrue);
    final formats = info['formats']! as List;
    final noSeparateAudio = youtubeCastQualitiesFromInfo({
      ...info,
      'formats': formats.whereType<Map>().where((format) => format['ext'] != 'm4a').toList(),
    });
    expect(noSeparateAudio.byHeight.keys, [240]);
  });

  test('relays the address and headers from the selected resolution', () async {
    final http = _CastHttp();
    final choices = youtubeCastQualitiesFromInfo(info);
    final media = await HttpOverrides.runWithHttpOverrides(
      () => prepareYoutubeCast(
        Uri.parse('https://www.youtube.com/watch?v=jNQXAC9IVRw'),
        choices.byHeight[240]!,
        HlsDownloadControl(),
        () => fail('Combined MP4 should be relayed directly'),
      ),
      http,
    );
    expect(media.media, muxedUrl);
    expect(http.client.requested, [Uri.parse(muxedUrl)]);
    expect(http.client.request.headers.value(HttpHeaders.rangeHeader), 'bytes=0-0');
    expect(media.headers['user-agent'], 'Resolved player');
  });

  testWidgets('returns the resolved option and explains when it needs merging', (
    tester,
  ) async {
    YoutubeCastSelection? result;
    var extractions = 0;
    final qualities = youtubeCastQualitiesFromInfo(info);
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () async {
            result = await showDialog<YoutubeCastSelection>(
              context: context,
              builder: (_) => YoutubeCastDialog(
                loadQualities: (_) async {
                  extractions++;
                  return qualities;
                },
              ),
            );
          },
          child: const Text('Open'),
        ),
      )),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('240p'), findsOneWidget);
    await tester.tap(find.text('240p'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('720p').last);
    await tester.pumpAndSettle();
    expect(find.text('该清晰度需要先合并音视频，准备完成后开始投屏。'), findsOneWidget);
    await tester.tap(find.text('开始投屏'));
    await tester.pumpAndSettle();
    expect(result, same(qualities.byHeight[720]));
    expect(extractions, 1);
  });
}
