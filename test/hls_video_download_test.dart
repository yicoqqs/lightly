import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clear_download/hls_video_dialog.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  test('resumes an AES-128 HLS download with decrypted segments', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final directory = await Directory.systemTemp.createTemp('lightly-hls-');
      addTearDown(() => directory.delete(recursive: true));
      final page = Uri.http('127.0.0.1:${server.port}', '/player');
      final clearSegment = List.generate(128 * 1024, (index) => index % 251);
      final firstKey = List.generate(16, (index) => index + 1);
      final secondKey = List.generate(16, (index) => 255 - index);
      final cipher = AesCbc.with128bits(macAlgorithm: MacAlgorithm.empty);
      final first = await cipher.encrypt(
        clearSegment,
        secretKey: SecretKey(firstKey),
        nonce: [...List.filled(15, 0), 25],
      );
      final second = await cipher.encrypt(
        [0x47, 1, 2],
        secretKey: SecretKey(secondKey),
        nonce: [0xab, ...List.filled(14, 0), 1],
      );
      var firstDownloads = 0;
      var firstKeyRequests = 0;
      var secondAvailable = false;
      server.listen((request) async {
        final response = request.response;
        if (request.headers.value(HttpHeaders.refererHeader) !=
            '${page.origin}/') {
          response.statusCode = HttpStatus.forbidden;
        } else {
          switch (request.uri.path) {
            case '/video.m3u8':
              await response.redirect(Uri.parse('/cdn/video.m3u8'));
              return;
            case '/cdn/video.m3u8':
              response.write('''#EXTM3U
#EXT-X-VERSION:5
#EXT-X-TARGETDURATION:2
#EXT-X-MEDIA-SEQUENCE:25
#EXT-X-KEY:METHOD=AES-128,URI="key,a.bin"
#EXTINF:2,
first.ts
#EXT-X-DISCONTINUITY
#EXT-X-KEY:METHOD=AES-128,URI="key,b.bin",IV=0xab000000000000000000000000000001,KEYFORMAT="identity"
#EXTINF:2,
second.ts
#EXT-X-KEY:METHOD=NONE
#EXTINF:2,
third.ts
#EXT-X-ENDLIST
''');
            case '/cdn/key,a.bin':
              firstKeyRequests++;
              response.add(firstKey);
            case '/cdn/key,b.bin':
              response.add(secondKey);
            case '/cdn/first.ts':
              firstDownloads++;
              response.add(first.cipherText);
            case '/cdn/second.ts':
              if (secondAvailable) {
                response.add(second.cipherText);
              } else {
                response.statusCode = HttpStatus.serviceUnavailable;
              }
            case '/cdn/third.ts':
              response.add([0x47, 3, 4]);
            default:
              response.statusCode = HttpStatus.notFound;
          }
        }
        await response.close();
      });

      const taskId = 'abc123abc123abc123abc123';
      final selection = (
        playlist: page.resolve('/video.m3u8'),
        page: page,
        filename: 'fixture',
      );
      Future<File> download(void Function(double?) onMerge) => downloadHlsVideo(
        selection,
        directory,
        taskId,
        HlsDownloadControl(),
        (_) {},
        onMerge,
        connections: 1,
      );
      await expectLater(
        download((_) => fail('Incomplete download reached FFmpeg')),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('503'),
          ),
        ),
      );

      secondAvailable = true;
      // Stop at the remux boundary so this test does not require FFmpeg.
      final mergeStarted = StateError('merge started');
      await expectLater(
        download((_) => throw mergeStarted),
        throwsA(same(mergeStarted)),
      );

      final workspace = hlsTaskDirectory(directory, taskId);
      final record =
          jsonDecode(
                await File('${workspace.path}/checkpoint.json').readAsString(),
              )
              as Map;
      final cache = '${workspace.path}/${record['folder']}';
      final local = await File('$cache/video.m3u8').readAsString();
      expect(local, contains('#EXT-X-DISCONTINUITY'));
      expect(local, isNot(contains('#EXT-X-KEY')));
      expect(await File('$cache/segment-0.ts').readAsBytes(), clearSegment);
      expect(await File('$cache/segment-1.ts').readAsBytes(), [0x47, 1, 2]);
      expect(await File('$cache/segment-2.ts').readAsBytes(), [0x47, 3, 4]);
      expect(firstDownloads, 1);
      expect(firstKeyRequests, 2);
    }, _RealHttpOverrides());
  });

  test(
    'downloads two segments at a time and retries a temporary failure',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final directory = await Directory.systemTemp.createTemp('lightly-hls-');
        addTearDown(() => directory.delete(recursive: true));
        final page = Uri.http('127.0.0.1:${server.port}', '/player');
        final requests = <String, int>{};
        final bothStarted = Completer<void>();
        var active = 0;
        var peak = 0;
        server.listen((request) async {
          final response = request.response;
          final path = request.uri.path;
          if (path == '/video.m3u8') {
            response.write('''#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2,
first.ts
#EXTINF:2,
second.ts
#EXTINF:2,
third.ts
#EXT-X-ENDLIST
''');
            await response.close();
            return;
          }
          active++;
          if (active > peak) peak = active;
          final attempt = requests.update(
            path,
            (count) => count + 1,
            ifAbsent: () => 1,
          );
          if (active == 2 && !bothStarted.isCompleted) bothStarted.complete();
          await bothStarted.future.timeout(
            const Duration(seconds: 3),
            onTimeout: () {},
          );
          if (path == '/second.ts' && attempt == 1) {
            response.statusCode = HttpStatus.serviceUnavailable;
          } else {
            response.write(path);
          }
          active--;
          await response.close();
        });

        const taskId = 'aaabbbcccdddeeefff000111';
        final progress = <HlsTransferProgress>[];
        final mergeStarted = StateError('merge started');
        await expectLater(
          downloadHlsVideo(
            (
              playlist: page.resolve('/video.m3u8'),
              page: page,
              filename: 'fixture',
            ),
            directory,
            taskId,
            HlsDownloadControl(),
            progress.add,
            (_) => throw mergeStarted,
            connections: 2,
          ),
          throwsA(same(mergeStarted)),
        );

        expect(peak, 2);
        expect(requests, {'/first.ts': 1, '/second.ts': 2, '/third.ts': 1});
        expect(progress.first.completed, 0);
        expect(progress.last.completed, 3);
        expect(progress.last.fraction, 1);
        expect(progress.every((sample) => sample.bytesPerSecond >= 0), isTrue);
        final workspace = hlsTaskDirectory(directory, taskId);
        final cache =
            (await workspace.list().where((entry) => entry is Directory).single)
                .path;
        final playlist = await File('$cache/video.m3u8').readAsLines();
        expect(playlist.where((line) => line.endsWith('.ts')), [
          'segment-0.ts',
          'segment-1.ts',
          'segment-2.ts',
        ]);
        expect(await File('$cache/segment-1.ts').readAsString(), '/second.ts');
      }, _RealHttpOverrides());
    },
  );

  test('pause stops all active HLS transfers before returning', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final directory = await Directory.systemTemp.createTemp('lightly-hls-');
      addTearDown(() => directory.delete(recursive: true));
      final page = Uri.http('127.0.0.1:${server.port}', '/player');
      final bothStarted = Completer<void>();
      var requested = 0;
      server.listen((request) async {
        final response = request.response;
        if (request.uri.path == '/video.m3u8') {
          response.write('''#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2,
first.ts
#EXTINF:2,
second.ts
#EXTINF:2,
third.ts
#EXT-X-ENDLIST
''');
          await response.close();
          return;
        }
        // Leave both bodies unfinished until the download closes their sockets.
        response.contentLength = 1024;
        response.add([0x47]);
        await response.flush();
        if (++requested == 2) bothStarted.complete();
      });

      const taskId = '120abc120abc120abc120abc';
      final control = HlsDownloadControl();
      final paused = expectLater(
        downloadHlsVideo(
          (
            playlist: page.resolve('/video.m3u8'),
            page: page,
            filename: 'fixture',
          ),
          directory,
          taskId,
          control,
          (_) {},
          (_) => fail('Paused download reached FFmpeg'),
          connections: 2,
        ),
        throwsA(isA<Exception>()),
      );
      try {
        await bothStarted.future.timeout(const Duration(seconds: 5));
      } finally {
        control.pause();
        await paused.timeout(const Duration(seconds: 5));
      }
      expect(requested, 2);
      final workspace = hlsTaskDirectory(directory, taskId);
      expect(
        await workspace
            .list(recursive: true)
            .where((entry) => entry.path.endsWith('.part'))
            .toList(),
        isEmpty,
      );
    }, _RealHttpOverrides());
  });
}
