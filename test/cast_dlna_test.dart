import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart' show Clock, withClock;
import 'package:flutter_test/flutter_test.dart';

import 'package:clear_download/cast_preparation.dart';
import 'package:clear_download/cast_server.dart' show CastTranscodeResolution;
import 'package:clear_download/cast_video_format.dart' show CastHdr;
import 'package:clear_download/dlna_cast.dart';
import 'package:clear_download/video_playback_records.dart';
import 'package:clear_download/video_playlist.dart';

void main() {
  String previewUrl(HttpServer server) =>
      'http://127.0.0.1:${server.port}/preview/http-abc-123/${'abcdef01' * 8}';

  const description = '''
<?xml version="1.0" encoding="utf-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
    <friendlyName>&#23458;&#21381;&#30005;&#35270;</friendlyName>
    <manufacturer>Xiaomi</manufacturer>
    <modelName>Mi TV 4A</modelName>
    <UDN>uuid:local-test-tv</UDN>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
        <controlURL>/upnp/control/ConnectionManager</controlURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <controlURL>/upnp/control/AVTransport1</controlURL>
        <eventSubURL>/upnp/event/AVTransport1</eventSubURL>
        <SCPDURL>/AVTransport1.xml</SCPDURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
        <controlURL>/upnp/control/RenderingControl1</controlURL>
      </service>
    </serviceList>
  </device>
</root>''';

  group('renderer lifecycle', () {
    const source = 'https://video.example.test/movie.mp4?v=1&lang=zh';
    final manager = CastManager.instance;
    late CastDevice device;
    late String fingerprint;
    late String address;
    late String state;
    late String elapsed;
    late String xml;
    late bool offline;
    late bool rejectPlay;
    final commands = <String>[];

    setUp(() async {
      final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => tv.close(force: true));
      addTearDown(() async {
        manager.defaultResolution = CastTranscodeResolution.source;
        manager.restoreSpeed = manager.restoreVolume = true;
        await manager.stop();
      });
      xml = description;
      address = source;
      fingerprint = await CastManager.mediaFingerprint(source);
      elapsed = '00:00:23';
      state = 'PAUSED_PLAYBACK';
      offline = false;
      rejectPlay = false;
      commands.clear();
      device = parseDeviceDescription(
        description, 'http://127.0.0.1:${tv.port}/description.xml',
      )!;
      tv.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final action = request.headers.value('SOAPACTION')?.split('#').last.replaceAll('"', '');
        if (action == null) {
          request.response.write(xml);
        } else if (offline) {
          request.response.statusCode = HttpStatus.serviceUnavailable;
        } else {
          commands.add(action);
          if (action == 'SetAVTransportURI') {
            address = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!.replaceAll('&amp;', '&');
          }
          if (action == 'Seek') {
            elapsed = RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!;
          }
          if (action == 'Play') {
            if (rejectPlay) {
              request.response.statusCode = HttpStatus.internalServerError;
            } else {
              state = 'PLAYING';
            }
          }
          if (action == 'Pause') state = 'PAUSED_PLAYBACK';
          request.response.write(
            '<response><CurrentTransportState>$state</CurrentTransportState>'
            '<TrackURI>${escapeXml(address)}</TrackURI><CurrentVolume>37</CurrentVolume>'
            '<TrackDuration>00:02:00</TrackDuration><RelTime>$elapsed</RelTime></response>',
          );
        }
        await request.response.close();
      });
    });

    Future<CastSession?> rejoin() => manager.rejoinDirect(
      device: CastDevice.fromJson(device.toJson())!,
      title: 'Movie',
      mediaFingerprint: fingerprint,
    );

    Future<CastSession> relay() => manager.start(
      device: device, media: source, title: 'Movie', webVideo: true, page: '',
    );

    Future<void> read(CastSession session) async {
      session.invalidatePoll();
      await session.checkRenderer();
    }

    test('only trusted download previews enable local video controls', () async {
      final preview = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => preview.close(force: true));
      var requests = 0;
      preview.listen((request) async {
        requests++;
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });
      final url = previewUrl(preview);
      for (final (media, page, webVideo) in [
        ('http://127.0.0.1:${preview.port}/video.mkv', '', false),
        ('http://127.0.0.1:${preview.port}/preview/http-test/fixture', '', false),
        (url, '', true),
        (url, 'https://video.example.test/', false),
      ]) {
        final session = await manager.start(
          device: device, media: media, page: page, title: 'movie.mkv', webVideo: webVideo,
        );
        expect(session.isDownloadPreview, isFalse);
        expect(session.canSetPlaybackSpeed, isFalse);
        expect(session.sourceHdr, isNull);
        commands.clear();
        await session.setPlaybackSpeed(CastPlaybackSpeed.fast);
        expect(session.playbackSpeed, CastPlaybackSpeed.normal);
        expect(session.streamTranscode, isNull);
        expect(commands, isNot(contains('Play')));
        await manager.stop();
      }
      expect(requests, 0);
    });

    Future<void> recoverMkvPreview({required bool background}) async {
      final folder = await Directory.systemTemp.createTemp('cast-preview-');
      addTearDown(() => folder.delete(recursive: true));
      manager.hdrPreferencesForTest = File.fromUri(folder.uri.resolve('hdr.json'));
      addTearDown(() => manager.hdrPreferencesForTest = null);
      final file = File.fromUri(folder.uri.resolve('sample.mkv'));
      final sample = await Process.run('ffmpeg', [
        '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=25',
        '-t', '2', '-c:v', 'libx264', '-preset', 'ultrafast',
        '-color_trc', 'smpte2084', '-color_primaries', 'bt2020',
        '-colorspace', 'bt2020nc', file.path,
      ]);
      expect(sample.exitCode, 0, reason: '${sample.stderr}');
      final bytes = await file.readAsBytes();
      final preview = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => preview.close(force: true));
      final ranges = <String?>[];
      var ready = false;
      preview.listen((request) async {
        final range = request.headers.value(HttpHeaders.rangeHeader);
        ranges.add(range);
        if (!ready || range != null) {
          request.response.statusCode = HttpStatus.serviceUnavailable;
        } else {
          request.response.contentLength = bytes.length;
          request.response.add(bytes);
        }
        await request.response.close();
      });
      final session = await manager.start(
        device: device,
        media: previewUrl(preview),
        page: '',
        title: '第1期 上.MKV',
      );
      expect(session.isDownloadPreview, isTrue);
      expect(session.canSetPlaybackSpeed, isTrue);
      expect(session.sourceHdr, isNull);
      final playing = session.mediaUrl;
      commands.clear();
      var now = DateTime(2026);
      await withClock(Clock(() => now), () async {
        if (background) {
          await read(session);
          now = now.add(const Duration(seconds: 9));
          await read(session);
          expect(session.sourceHdr, isNull);
        } else {
          final first = session.videoFormat;
          expect(session.videoFormat, same(first));
          expect(await first, isNull);
          now = now.add(const Duration(seconds: 9));
          expect(session.videoFormat, same(first));
        }
        expect(ranges, [null]);
        ready = true;
        now = now.add(const Duration(seconds: 1));
        if (background) {
          // A collapsed details panel never requests videoFormat.
          final detected = Completer<void>();
          session.addListener(() {
            if (!detected.isCompleted && session.sourceHdr != null) detected.complete();
          });
          await read(session);
          await detected.future.timeout(const Duration(seconds: 5));
        }
        final retry = session.videoFormat;
        expect(session.videoFormat, same(retry));
        final info = await retry;
        expect((info?.width, info?.height, info?.fps), (320, 180, 25.0));
        expect(session.sourceHdr, CastHdr.pq);
        expect(info?.bitrate, greaterThan(0));
        expect(info?.totalBitrate, isTrue);
        now = now.add(const Duration(hours: 1));
        session.retryVideoFormat();
        expect(session.videoFormat, same(retry));
        expect(ranges, [null, null]);
      });
      expect(session.mediaUrl, playing);
      expect(commands, everyElement(startsWith('Get')));
    }

    test('MKV download previews read sequentially and recover without recasting',
        () => recoverMkvPreview(background: false),
        skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1');
    test('background renderer polling detects HDR without opening download preview details',
        () => recoverMkvPreview(background: true),
        skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1');

    test('download preview has a retry limit and permits a manual retry', () async {
      final preview = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => preview.close(force: true));
      final ranges = <String?>[];
      preview.listen((request) async {
        ranges.add(request.headers.value(HttpHeaders.rangeHeader));
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
      });
      final session = await manager.start(
        device: device,
        media: previewUrl(preview),
        page: '',
        title: 'movie.mp4',
      );
      var now = DateTime(2026);
      await withClock(Clock(() => now), () async {
        for (var i = 0; i < 6; i++) {
          expect(await session.videoFormat, isNull);
          now = now.add(const Duration(minutes: 10));
        }
        expect(ranges, List.filled(4, 'bytes=0-'));
        session.retryVideoFormat();
        final retry = session.videoFormat;
        session.retryVideoFormat();
        expect(session.videoFormat, same(retry));
        expect(await retry, isNull);
        expect(ranges, hasLength(5));
      });
    }, skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1');

    test('interrupted download preview retries once at the last good position', () async {
      final preview = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => preview.close(force: true));
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      final media = 'http://127.0.0.1:${preview.port}/preview/'
          'http-r-${'0123ABcd' * 4}/${'abcdef01' * 8}';
      var paused = false;
      preview.listen((request) async {
        expect(request.uri.path, Uri.parse(media).path);
        final response = request.response;
        if (paused) {
          response.statusCode = HttpStatus.conflict;
        } else if (request.headers.value(HttpHeaders.rangeHeader) == 'bytes=4096-4099') {
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 4096-4099/8192');
          response.add([1, 2, 3, 4]);
        } else {
          // The metadata probe may run before the first segment is available.
          response.statusCode = HttpStatus.serviceUnavailable;
        }
        await response.close();
      });
      Future<int> readChunk() async {
        final request = await client.getUrl(Uri.parse(address));
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=4096-4099');
        final response = await request.close();
        await response.drain<void>();
        return response.statusCode;
      }

      final session = await manager.start(
        device: device, media: media, page: '', title: '${'Long.Title.' * 10}HDR.MKV',
      );
      final endings = <CastEndReason>[];
      session.onEnded = endings.add;
      final firstUrl = address;
      expect(Uri.parse(address).pathSegments.last, endsWith('.mkv'));
      expect(session.isDownloadPreview, isTrue);
      expect(session.streamTranscode, isNull);
      expect(await readChunk(), HttpStatus.partialContent);
      await read(session);
      const position = Duration(seconds: 23);
      expect(session.cachedSourcePosition, position);
      commands.clear();

      paused = true;
      expect(await readChunk(), HttpStatus.conflict);
      state = 'STOPPED';
      elapsed = '00:00:00';
      for (var i = 0; i < 6; i++) {
        await read(session);
      }
      expect(session.previewInterrupted, isTrue);
      expect(session.reachedEnd, isFalse);
      expect(endings, isEmpty);
      expect(manager.session, same(session));
      expect(session.cachedSourcePosition, position);
      final info = await session.positionInfo();
      expect(info.position, position);
      expect(info.televisionPosition, isNull);
      expect(commands, everyElement(startsWith('Get')));

      paused = false;
      final retry = session.seek(session.cachedSourcePosition!);
      expect(await session.seek(Duration.zero), isNull);
      expect(await retry, position);
      expect(address, isNot(firstUrl));
      expect(session.media, media);
      expect(session.previewInterrupted, isFalse);
      expect(session.streamTranscode, isNull);
      expect(await readChunk(), HttpStatus.partialContent);
      await read(session);
      expect(session.cachedSourcePosition, position);
      expect(elapsed, '00:00:23');
      expect(state, 'PLAYING');
      expect(commands.where((command) => !command.startsWith('Get')), [
        'SetAVTransportURI', 'Play', 'Seek',
      ]);
      expect(endings, isEmpty);
    });

    test('reattaches read-only to a paused direct stream and verifies each command', () async {
      expect(fingerprint, isNot(contains(source)));
      elapsed = '00:02:00';
      final session = (await rejoin())!;
      expect(session.webMode, WebCastMode.direct);
      expect(session.mediaUrl, source);
      expect(session.cachedSourcePosition, const Duration(minutes: 2));
      expect(session.diagnostics.transport, 'PAUSED_PLAYBACK');
      expect(session.diagnostics.latencyMs, isNonNegative);
      expect(await rejoin(), isNull);
      await read(session);
      await read(session);
      expect(manager.session, same(session));
      expect(commands, everyElement(startsWith('Get')));
      address = '$source&different=1';
      await expectLater(session.resume(), throwsStateError);
      await manager.stop(expected: session);
      expect(commands, everyElement(startsWith('Get')));
    });

    test('detaching an abandoned rejoin is silent and ignores subsequent sessions', () async {
      final abandoned = (await rejoin())!;
      await manager.detach(expected: abandoned);
      expect(manager.session, isNull);
      expect(abandoned.active, isFalse);
      final current = (await rejoin())!;
      await manager.detach(expected: abandoned);
      expect(manager.session, same(current));
      expect(commands, everyElement(startsWith('Get')));
    });

    test('unbound standalone remote stays available at the end of playback', () async {
      final session = await relay();
      await read(session);
      state = 'STOPPED';
      elapsed = '00:02:00';
      await read(session);
      await read(session);
      expect(session.reachedEnd, isTrue);
      expect(session.active, isTrue);
      expect(manager.session, same(session));
      await session.resume();
      expect(session.reachedEnd, isFalse);
      expect(state, 'PLAYING');
    });

    test('refuses changed or unidentifiable devices, media and stopped playback', () async {
      xml = description.replaceAll('uuid:local-test-tv', 'uuid:other-tv');
      expect(await rejoin(), isNull);
      xml = description.replaceAll('<UDN>uuid:local-test-tv</UDN>', '');
      expect(await rejoin(), isNull);
      expect(commands, isEmpty);
      xml = description;
      address = '';
      expect(await rejoin(), isNull);
      address = source.replaceAll('lang=zh', 'lang=en');
      expect(await rejoin(), isNull);
      address = source;
      state = 'STOPPED';
      expect(await rejoin(), isNull);
      expect(commands, everyElement(startsWith('Get')));
      expect(manager.session, isNull);
    });

    test('relay detects another controller, tolerating a single stale URI', () async {
      final session = await relay();
      final endings = <CastEndReason>[];
      session.onEnded = endings.add;
      await read(session);
      final ours = address;
      commands.clear();
      address = source;
      await read(session);
      address = ours;
      await read(session);
      expect(endings, isEmpty);
      address = source;
      elapsed = '00:01:05';
      await read(session);
      await read(session);
      expect(endings, [CastEndReason.replaced]);
      expect(session.active, isFalse);
      expect(session.cachedSourcePosition, const Duration(seconds: 23));
      expect(manager.session, isNull);
      expect(commands, everyElement(startsWith('Get')));
    });

    test('changed local media cannot be paused or trigger an unwanted next episode', () async {
      final directory = await Directory.systemTemp.createTemp('lightly-cast-switch-');
      addTearDown(() => directory.delete(recursive: true));
      final first = await File.fromUri(directory.uri.resolve('1.mp4')).writeAsBytes([1]);
      await File.fromUri(directory.uri.resolve('2.mp4')).writeAsBytes([2]);
      final session = await manager.start(
        device: device, media: first.path, title: '1.mp4', page: '',
        playlist: await VideoPlaylist.load(first.path),
      );
      elapsed = '00:01:59';
      await read(session);
      commands.clear();
      final endings = <CastEndReason>[];
      session.onEnded = endings.add;
      address = Uri.parse(address).replace(host: 'other.example.test').toString();
      await expectLater(session.pause(), throwsStateError);
      await expectLater(session.setVolume(90), throwsStateError);
      state = 'STOPPED';
      await read(session);
      await read(session);
      expect(endings, [CastEndReason.replaced]);
      expect(session.playlist!.currentIndex, 0);
      expect(commands, everyElement(startsWith('Get')));
    });

    for (final scenario in ['missing', 'changed', 'rejected', 'success']) {
      test('bound auto-advance handles $scenario once and releases failed casts', () async {
        final directory = await Directory.systemTemp.createTemp('lightly-cast-end-');
        addTearDown(() => directory.delete(recursive: true));
        final first = await File.fromUri(directory.uri.resolve('1.mp4')).writeAsBytes([1]);
        final second = await File.fromUri(directory.uri.resolve('2.mp4')).writeAsBytes([2]);
        final playlist = (await VideoPlaylist.load(first.path))!;
        var checks = 0;
        playlist.verifyMedia = (_) async {
          checks++;
          return scenario != 'changed';
        };
        final session = await manager.start(
          device: device, media: first.path, title: '1.mp4', page: '', playlist: playlist,
        );
        final endings = <CastEndReason>[];
        session.onEnded = endings.add;
        await read(session);
        commands.clear();
        if (scenario == 'missing') await second.delete();
        rejectPlay = scenario == 'rejected';
        state = 'STOPPED';
        elapsed = '00:02:00';
        await read(session);
        await read(session);
        await read(session);
        await read(session);
        expect(checks, scenario == 'missing' ? 0 : 1);
        final sent = scenario == 'success' || scenario == 'rejected';
        expect(commands.where((c) => c == 'Play'), hasLength(sent ? 1 : 0));
        expect(commands, isNot(contains('Stop')));
        if (scenario == 'success') {
          expect(endings, isEmpty);
          expect(session.media, second.path);
          expect(session.active, isTrue);
          expect(manager.session, same(session));
        } else {
          expect(endings, [CastEndReason.nextUnavailable]);
          expect(session.playlistError, contains(switch (scenario) {
            'missing' => '文件不存在',
            'changed' => '文件已变更',
            _ => '电视未接受',
          }));
          expect(session.active, isFalse);
          expect(session.switching, isFalse);
          expect(manager.session, isNull);
        }
      });
    }

    test('web cast completes without an open remote or playlist', () async {
      final session = await relay();
      final finished = Completer<CastEndReason>();
      session.onEnded = finished.complete;
      await read(session);
      elapsed = '00:02:00';
      state = 'STOPPED';
      expect(await finished.future.timeout(const Duration(seconds: 7)), CastEndReason.completed);
      expect(manager.session, isNull);
      expect(commands, isNot(contains('Stop')));
    });

    test('renderer stop preserves position without sending another Stop', () async {
      final session = await relay();
      final endings = <CastEndReason>[];
      session.onEnded = endings.add;
      await read(session);
      state = 'STOPPED';
      await read(session);
      await read(session);
      expect(endings, [CastEndReason.stopped]);
      expect(session.cachedSourcePosition, const Duration(seconds: 23));
      expect(commands, isNot(contains('Stop')));
    });

    test('read-only recovery survives brief outages and releases on sustained loss', () async {
      final session = (await rejoin())!;
      final endings = <CastEndReason>[];
      session.onEnded = endings.add;
      offline = true;
      await read(session);
      expect(session.diagnostics.consecutiveFailures, 1);
      expect(session.diagnostics.reconnecting, isTrue);
      offline = false;
      await read(session);
      expect(session.diagnostics.consecutiveFailures, 0);
      expect(session.diagnostics.lastResponse, isNotNull);
      expect(session.diagnostics.reconnecting, isFalse);
      expect(endings, isEmpty);
      offline = true;
      await read(session);
      await withClock(Clock.fixed(DateTime.now().add(const Duration(minutes: 2))),
          () => read(session));
      expect(endings, [CastEndReason.disconnected]);
      expect(manager.session, isNull);
      expect(commands, everyElement(startsWith('Get')));
    });

    test('explicit resolution overrides defaults and restore switches are independent', () async {
      manager.defaultResolution = CastTranscodeResolution.compatible;
      manager.restoreSpeed = false;
      manager.restoreVolume = false;
      const settings = (speed: CastPlaybackSpeed.fast, volume: 13);
      final first = await manager.start(
        device: device, media: source, title: 'Movie', page: '', initialSettings: settings,
      );
      expect(first.transcodeResolution, CastTranscodeResolution.compatible);
      expect(first.playbackSpeed, CastPlaybackSpeed.normal);
      expect(commands, isNot(contains('SetVolume')));
      manager.restoreVolume = true;
      final second = await manager.start(
        device: device, media: source, title: 'Movie', page: '', initialSettings: settings,
        initialResolution: CastTranscodeResolution.source,
      );
      expect(second.transcodeResolution, CastTranscodeResolution.source);
      expect(second.cachedVolume, 13);
      expect(commands.where((action) => action == 'SetVolume'), hasLength(1));
    });
  });

  test('web cast switches the TV address and restores a rejected route', () async {
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    const source = 'https://video.example.test/movie.mp4';
    final addresses = <String>[];
    final actions = <String>[];
    var state = 'STOPPED';
    var rejectDirect = false;
    var activeAddress = '';
    tv.listen((request) async {
      final action = request.headers.value('SOAPACTION')!.split('#').last
          .replaceAll('"', '');
      final body = await utf8.decoder.bind(request).join();
      actions.add(action);
      if (action == 'SetAVTransportURI') {
        activeAddress = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
        addresses.add(activeAddress);
        state = 'STOPPED';
      }
      if (rejectDirect && activeAddress == source && action == 'Play') {
        request.response.statusCode = HttpStatus.internalServerError;
      } else {
        if (action == 'Play') state = 'PLAYING';
        if (action == 'Pause') state = 'PAUSED_PLAYBACK';
        request.response.write(
          '<response><CurrentTransportState>$state</CurrentTransportState>'
          '<TrackDuration>00:02:00</TrackDuration>'
          '<RelTime>00:00:23</RelTime></response>',
        );
      }
      await request.response.close();
    });
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${tv.port}/description.xml',
    )!;
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final session = await manager.start(
      device: device,
      media: source,
      page: '',
      title: 'Web video',
      webVideo: true,
    );
    final relay = session.mediaUrl;
    expect(Uri.parse(relay).host, '127.0.0.1');
    expect(session.webMode, WebCastMode.original);
    expect(session.canDirectCast, isTrue);
    expect(session.canSetPlaybackSpeed, isFalse);
    await session.pause();

    rejectDirect = true;
    await expectLater(session.setWebMode(WebCastMode.direct), throwsStateError);
    expect(addresses, [relay, source, relay]);
    expect(session.webMode, WebCastMode.original);
    expect(await session.transportState(), 'PAUSED_PLAYBACK');

    rejectDirect = false;
    actions.clear();
    await session.setWebMode(WebCastMode.direct);
    expect(addresses.last, source);
    expect(session.mediaUrl, source);
    expect(session.webMode, WebCastMode.direct);
    expect(actions, containsAllInOrder(['SetAVTransportURI', 'Play', 'Seek', 'Pause']));

    await session.setWebMode(WebCastMode.original);
    expect(addresses.last, relay);
    expect(session.webMode, WebCastMode.original);
    expect(await session.transportState(), 'PAUSED_PLAYBACK');
  });

  test('Douyin and Bilibili always relay web video to the TV', () async {
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    final addresses = <String>[];
    tv.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final address = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)?.group(1);
      if (address != null) addresses.add(address);
      await request.response.close();
    });
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${tv.port}/description.xml',
    )!;
    final manager = CastManager.instance;
    addTearDown(manager.stop);

    for (final page in [
      'https://www.douyin.com/?recommend=1',
      'https://www.bilibili.com/',
    ]) {
      final session = await manager.start(
        device: device,
        media: 'https://video.example.test/movie.mp4',
        page: page,
        title: 'Web video',
        webVideo: true,
      );
      expect(session.webMode, WebCastMode.original);
      expect(session.canDirectCast, isFalse);
      expect(Uri.parse(session.mediaUrl).host, '127.0.0.1');
      await expectLater(session.setWebMode(WebCastMode.direct), throwsStateError);
      await manager.stop(expected: session);
    }

    expect(addresses, hasLength(2));
    expect(addresses.map((url) => Uri.parse(url).host), everyElement('127.0.0.1'));
  });

  test('parses a MediaRenderer description', () {
    final device = parseDeviceDescription(
      description,
      'http://192.168.1.10:49152/description.xml',
    );
    expect(device, isNotNull);
    expect(device!.name, '客厅电视');
    expect(device.model, 'Mi TV 4A');
    expect(device.manufacturer, 'Xiaomi');
    expect(
      device.controlUrl.toString(),
      'http://192.168.1.10:49152/upnp/control/AVTransport1',
    );
    expect(device.serviceType, 'urn:schemas-upnp-org:service:AVTransport:1');
    expect(device.host, '192.168.1.10');
    expect(
      device.renderingControlUrl.toString(),
      'http://192.168.1.10:49152/upnp/control/RenderingControl1',
    );
    expect(
      device.renderingControlType,
      'urn:schemas-upnp-org:service:RenderingControl:1',
    );
  });

  test('round-trips a device through JSON', () {
    final device = parseDeviceDescription(
      description,
      'http://192.168.1.10:49152/description.xml',
    )!;
    final restored = CastDevice.fromJson(device.toJson());
    expect(restored, isNotNull);
    expect(restored!.controlUrl, device.controlUrl);
    expect(restored.name, device.name);
    expect(restored.renderingControlUrl, device.renderingControlUrl);
  });

  test('resolves an absolute control URL', () {
    final xml = description.replaceFirst(
      '/upnp/control/AVTransport1',
      'http://192.168.1.10:8080/control',
    );
    final device = parseDeviceDescription(
      xml,
      'http://192.168.1.10:49152/description.xml',
    );
    expect(device!.controlUrl.toString(), 'http://192.168.1.10:8080/control');
  });

  test('resolves relative control paths with vendor URNs', () {
    final xml = description
        .replaceFirst(
          '/upnp/control/AVTransport1',
          '_urn:schemas-upnp-org:service:AVTransport_control',
        )
        .replaceFirst(
          '/upnp/control/RenderingControl1',
          '_urn:schemas-upnp-org:service:RenderingControl_control',
        );
    final device = parseDeviceDescription(
      xml,
      'http://192.168.1.10:49152/description.xml',
    );
    expect(
      device?.controlUrl.toString(),
      'http://192.168.1.10:49152/_urn:schemas-upnp-org:service:AVTransport_control',
    );
    expect(
      device?.renderingControlUrl?.toString(),
      'http://192.168.1.10:49152/_urn:schemas-upnp-org:service:RenderingControl_control',
    );
  });

  test('ignores devices without AVTransport', () {
    final xml = description.replaceFirst(
      '<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>',
      '<serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>',
    );
    expect(parseDeviceDescription(xml, 'http://x/'), isNull);
  });

  test('unescapes XML entities in the friendly name', () {
    final xml = description.replaceFirst(
      '&#23458;&#21381;&#30005;&#35270;',
      '&amp;Living Room',
    );
    final device = parseDeviceDescription(xml, 'http://x/');
    expect(device!.name, '&Living Room');
  });

  test('formats a clock position for AVTransport', () {
    expect(escapeXml('a&b<c>"d"'), 'a&amp;b&lt;c&gt;&quot;d&quot;');
  });

  test('cancelling a queued cast leaves the active session intact', () async {
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    final commands = <String>[];
    renderer.listen((request) async {
      commands.add(request.headers.value('SOAPACTION')!.split('#').last.replaceAll('"', ''));
      await request.drain<void>();
      request.response.write('<response><RelTime>00:01:00</RelTime></response>');
      await request.response.close();
    });
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${renderer.port}/description.xml',
    )!;
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    const media = 'https://example.invalid/clip.mp4';
    final current = await manager.start(device: device, media: media, page: '', title: 'A');
    late CastPreparation request;
    request = CastPreparation((stage) {
      if (stage.contains('正在检查视频格式')) request.cancel();
    });
    await expectLater(
      manager.start(
        device: device,
        media: media,
        page: '',
        title: 'B',
        resumeActiveMedia: true,
        preparation: request,
      ),
      throwsA(isA<CastPreparationException>()),
    );
    expect(manager.session, same(current));
    expect(current.active, isTrue);
    expect(commands, isNot(contains('Stop')));
    final waiting = CastPreparation((_) {});
    final pending = waiting.waitForClient(Completer<void>().future);
    waiting.cancel();
    await expectLater(pending, throwsA(isA<CastPreparationException>()));
  });

  test('picker hands off before volume and Stop does not wait for GetVolume', () async {
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    final setting = Completer<void>();
    final release = Completer<void>();
    final stopped = Completer<void>();
    final queried = Completer<void>();
    final releaseQuery = Completer<void>();
    final manager = CastManager.instance;
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      if (!releaseQuery.isCompleted) releaseQuery.complete();
      await manager.stop();
    });
    renderer.listen((request) async {
      final action = request.headers.value('SOAPACTION')!.split('#').last.replaceAll('"', '');
      await request.drain<void>();
      if (action == 'SetVolume') {
        setting.complete();
        await release.future;
      }
      if (action == 'GetVolume') {
        queried.complete();
        await releaseQuery.future;
      }
      if (action == 'Stop') stopped.complete();
      request.response.write('<response><RelTime>00:00:45</RelTime>'
          '<CurrentVolume>78</CurrentVolume></response>');
      await request.response.close();
    });
    int? lastPosition;
    int? lastVolume;
    final start = manager.start(
      device: parseDeviceDescription(description, 'http://127.0.0.1:${renderer.port}/description.xml')!,
      media: 'https://example.invalid/clip.mp4',
      title: 'clip',
      page: '',
      preparation: CastPreparation((_) {}),
      initialSettings: (speed: CastPlaybackSpeed.normal, volume: 44),
      savePlayback: (_, position, settings) {
        lastPosition = position;
        lastVolume = settings.volume;
      },
    );
    await setting.future.timeout(const Duration(seconds: 5));
    final session = await start.timeout(const Duration(seconds: 1));
    expect(session.restoringSettings, isTrue);
    release.complete();
    await session.settingsReady;
    expect(session.restoringSettings, isFalse);
    final finish = manager.stop(expected: session);
    await queried.future.timeout(const Duration(seconds: 1));
    await stopped.future.timeout(const Duration(seconds: 1));
    await finish.timeout(const Duration(seconds: 1));
    expect(lastVolume, 44);
    expect(lastPosition, 45000);
    releaseQuery.complete();
  });

  test('recasting can cancel or resume while the TV withholds GetVolume', () async {
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    final requested = Completer<void>();
    final release = Completer<void>();
    final commands = <String>[];
    renderer.listen((request) async {
      final action = request.headers.value('SOAPACTION')!.split('#').last.replaceAll('"', '');
      await request.drain<void>();
      commands.add(action);
      if (action == 'GetVolume') {
        if (!requested.isCompleted) requested.complete();
        await release.future;
      }
      request.response.write('<response><RelTime>00:00:25</RelTime>'
          '<TrackDuration>00:05:00</TrackDuration><CurrentVolume>52</CurrentVolume>'
          '<CurrentTransportState>PLAYING</CurrentTransportState></response>');
      await request.response.close();
    });
    final directory = Directory.systemTemp.createTempSync('lightly-recast-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File.fromUri(directory.uri.resolve('sample.mp4'))..createSync();
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${renderer.port}/description.xml',
    )!;
    final manager = CastManager.instance;
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      await manager.stop();
    });
    Future<CastSession> start([CastPreparation? preparation]) => manager.start(
      device: device,
      media: file.path,
      page: '',
      title: 'sample',
      resumeActiveMedia: true,
      preparation: preparation,
    );
    final original = await start();
    final stages = <String>[];
    final preparation = CastPreparation(stages.add);
    final first = start(preparation);
    await requested.future.timeout(const Duration(seconds: 2));
    expect(stages.last, contains('当前投屏进度'));
    preparation.cancel();
    await expectLater(
      first.timeout(const Duration(seconds: 1)),
      throwsA(isA<CastPreparationException>()),
    );
    expect(manager.session, same(original));
    expect(original.active, isTrue);
    expect(commands, isNot(contains('Stop')));

    final replay = await start(CastPreparation((_) {})).timeout(const Duration(seconds: 3));
    expect(manager.session, same(replay));
    expect(replay.cachedSourcePosition, const Duration(seconds: 25));
    expect(original.active, isFalse);
    expect(commands.where((command) => command == 'Stop'), hasLength(1));
    expect(release.isCompleted, isFalse);
  });

  test('episode changes verify files and keep duration tied to the playing video', () async {
    final directory = Directory.systemTemp.createTempSync('lightly-episode-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final first = File.fromUri(directory.uri.resolve('1.mp4'))..createSync();
    final second = File.fromUri(directory.uri.resolve('2.mp4'))..createSync();
    final playlist = (await VideoPlaylist.load(first.path))!;
    final checked = <String>[];
    var allow = false;
    playlist.verifyMedia = (path) async {
      checked.add(path);
      return allow;
    };
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    var switches = 0;
    renderer.listen((request) async {
      final action = request.headers.value('SOAPACTION')!.split('#').last.replaceAll('"', '');
      await request.drain<void>();
      if (action == 'SetAVTransportURI') switches++;
      final duration = switches == 1 ? '00:10:00' : '00:02:00';
      request.response.write('<response><TrackDuration>$duration</TrackDuration>'
          '<CurrentTransportState>PLAYING</CurrentTransportState>'
          '<RelTime>00:00:10</RelTime></response>');
      await request.response.close();
    });
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final session = await manager.start(
      device: parseDeviceDescription(
        description,
        'http://127.0.0.1:${renderer.port}/description.xml',
      )!,
      media: first.path,
      page: '',
      title: '1.mp4',
      playlist: playlist,
    );
    await session.positionInfo();
    expect(session.cachedSourceDuration, const Duration(minutes: 10));
    File.fromUri(directory.uri.resolve('3.mp4')).createSync();
    await session.refreshPlaylist();
    expect(session.playlist!.items, hasLength(3));
    await session.playPlaylistItem(1);
    expect(checked, [second.path]);
    expect(session.playlistError, '文件已变更，请从播放记录重新确认');
    expect(session.active, isTrue);
    expect(session.switching, isFalse);
    expect(session.media, first.path);
    expect(session.cachedSourceDuration, const Duration(minutes: 10));
    expect(switches, 1);
    allow = true;
    await session.playPlaylistItem(1);
    expect(checked, [second.path, second.path]);
    expect(session.playlistError, isNull);
    expect(session.media, second.path);
    expect(session.cachedSourceDuration, isNull);
    await session.positionInfo();
    expect(session.cachedSourceDuration, const Duration(minutes: 2));
    expect(switches, 2);
  });

  test('a TV rejecting volume can retry without restarting playback', () async {
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    var plays = 0;
    var attempts = 0;
    renderer.listen((request) async {
      final action = request.headers.value('SOAPACTION')!.split('#').last.replaceAll('"', '');
      await request.drain<void>();
      if (action == 'Play') plays++;
      if (action == 'SetVolume' && ++attempts == 1) {
        request.response.statusCode = HttpStatus.internalServerError;
      }
      request.response.write('<response><CurrentVolume>44</CurrentVolume></response>');
      await request.response.close();
    });
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final stages = <String>[];
    final session = await manager.start(
      device: parseDeviceDescription(
        description,
        'http://127.0.0.1:${renderer.port}/description.xml',
      )!,
      media: 'https://example.invalid/clip.mp4',
      title: 'A',
      page: '',
      preparation: CastPreparation(stages.add),
      initialSettings: (speed: CastPlaybackSpeed.normal, volume: 44),
    );
    expect(session.restoringSettings, isTrue);
    await session.settingsReady;
    expect(session.restoringSettings, isFalse);
    expect(session.restoreWarning, contains('音量 44%'));
    expect(session.active, isTrue);
    await session.retryRestore();
    expect(session.restoreWarning, isNull);
    expect(attempts, 2);
    expect(plays, 1);
  });

  test('confirms the player position before starting a local cast session', () async {
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    final directory = await Directory.systemTemp.createTemp('cast-from-player-');
    addTearDown(() => directory.delete(recursive: true));
    final video = await File.fromUri(directory.uri.resolve('video.mp4'))
        .writeAsBytes([1, 2, 3]);
    var address = '';
    var target = '';
    var seekRequests = 0;
    var positionQueries = 0;
    tv.listen((request) async {
      final action = request.headers.value('SOAPACTION')!.split('#').last
          .replaceAll('"', '');
      final body = await utf8.decoder.bind(request).join();
      if (action == 'SetAVTransportURI') {
        address = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
      }
      if (action == 'Seek') {
        target = RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!;
        seekRequests++;
      }
      if (action == 'GetPositionInfo') positionQueries++;
      // The renderer ignores an early seek while loading the original file.
      final clock = seekRequests >= 2 ? target : '00:00:00';
      request.response.write(
        '<response><RelTime>$clock</RelTime><TrackDuration>00:30:00</TrackDuration>'
        '<TrackURI>$address</TrackURI></response>',
      );
      await request.response.close();
    });
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    const start = Duration(minutes: 10, seconds: 32);
    final session = await manager.start(
      device: parseDeviceDescription(
        description,
        'http://127.0.0.1:${tv.port}/description.xml',
      )!,
      media: video.path,
      title: 'Local video',
      page: '',
      position: start,
    );
    expect(target, '00:10:32');
    expect(seekRequests, 2);
    expect(positionQueries, greaterThan(seekRequests));
    expect(session.mediaUrl, endsWith('.mp4'));
    expect(await session.position(), start);
  });

  test('casts the default DTS track as AAC and keeps the original picture', () async {
    final directory = await Directory.systemTemp.createTemp('cast-dts-');
    addTearDown(() => directory.delete(recursive: true));
    final source = File.fromUri(directory.uri.resolve('multi-track.mkv'));
    final sample = await Process.run('ffmpeg', [
      '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24',
      '-f', 'lavfi', '-i', 'sine=frequency=440',
      '-f', 'lavfi', '-i', 'sine=frequency=880',
      '-map', '0:v:0', '-map', '1:a:0', '-map', '2:a:0', '-t', '2',
      '-c:v', 'libx264', '-preset', 'ultrafast', '-g', '12', '-sc_threshold', '0',
      '-c:a:0', 'aac', '-metadata:s:a:0', 'language=eng', '-disposition:a:0', '0',
      '-c:a:1', 'dca', '-strict', '-2', '-metadata:s:a:1', 'language=jpn',
      '-disposition:a:1', 'default', source.path,
    ]);
    expect(sample.exitCode, 0, reason: '${sample.stderr}');

    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final received = File.fromUri(directory.uri.resolve('received.ts'));
    var address = '';
    var clock = '00:00:00';
    var downloadAddress = '';
    String? currentSpeed;
    final speeds = <String>[];
    Future<void>? download;
    Future<void> downloadCast() async {
      final response = await (await client.getUrl(Uri.parse(address))).close();
      expect(response.headers.contentType?.mimeType,
          address.endsWith('.mp4') ? 'video/mp4' : 'video/mpeg');
      await response.pipe(received.openWrite());
    }
    tv.listen((request) async {
      final action = request.headers.value('SOAPACTION')!.split('#').last
          .replaceAll('"', '');
      final body = await utf8.decoder.bind(request).join();
      if (action == 'SetAVTransportURI') {
        address = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
        clock = '00:00:00';
      }
      if (action == 'Play') {
        final speed = RegExp(r'<Speed>([^<]+)').firstMatch(body)![1]!;
        speeds.add(speed);
        currentSpeed = speed == '2' ? null : speed;
        if (downloadAddress != address) {
          downloadAddress = address;
          download = downloadCast();
        }
      }
      request.response.write(
        '<response><CurrentTransportState>PLAYING</CurrentTransportState>'
        '${currentSpeed == null ? '' : '<CurrentSpeed>$currentSpeed</CurrentSpeed>'}'
        '<RelTime>$clock</RelTime><TrackDuration>00:00:00</TrackDuration>'
        '</response>',
      );
      await request.response.close();
    });
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final session = await manager.start(
      device: parseDeviceDescription(
        description,
        'http://127.0.0.1:${tv.port}/description.xml',
      )!,
      media: source.path,
      title: 'Multi-track MKV',
      page: '',
    );
    expect(session.playbackSpeed, CastPlaybackSpeed.normal);
    expect(session.transcodesAudioOnly, isTrue);
    expect(session.transcodesVideo, isFalse);
    expect(session.mediaUrl, endsWith('/video.ts'));
    await download!;
    final probe = await Process.run('ffprobe', [
      '-v', 'error', '-select_streams', 'a',
      '-show_entries', 'stream=codec_name,channels:stream_tags=language',
      '-of', 'json', received.path,
    ]);
    expect(probe.exitCode, 0, reason: '${probe.stderr}');
    final audio = (jsonDecode(probe.stdout as String)['streams'] as List).single;
    expect(audio['codec_name'], 'aac');
    expect(audio['channels'], 2);
    expect(audio['tags']['language'], 'jpn');

    Future<List<String>> frameHashes(File video) async {
      final result = await Process.run('ffmpeg', [
        '-v', 'error', '-i', video.path, '-map', '0:v:0',
        '-f', 'framemd5', 'pipe:1',
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return const LineSplitter().convert(result.stdout as String)
          .where((line) => !line.startsWith('#') && line.isNotEmpty)
          .map((line) => line.split(',').last.trim())
          .toList();
    }
    final originalFrames = await frameHashes(source);
    expect(originalFrames, hasLength(48));
    expect(await frameHashes(received), originalFrames);
    expect((await session.positionInfo()).duration!.inMilliseconds, closeTo(2000, 100));

    final original = session.mediaUrl;
    await session.setPlaybackSpeed(CastPlaybackSpeed.faster);
    expect(speeds.last, '5/4');
    expect(session.mediaUrl, original);
    expect(session.transcodesAudioOnly, isTrue);
    await session.resume();
    expect(speeds.last, '5/4');

    await session.setPlaybackSpeed(CastPlaybackSpeed.doubleSpeed);
    await download!;
    expect(session.transcodesVideo, isTrue);
    expect(session.mediaUrl, endsWith('/video.ts'));
    expect(speeds.sublist(speeds.length - 2), ['2', '1']);
    clock = '00:00:00.650';
    expect((await session.position())!.inMilliseconds, 1300);
    await session.setPlaybackSpeed(CastPlaybackSpeed.normal);
    await download!;
    expect(session.transcodesAudioOnly, isTrue);
    expect(session.transcodesVideo, isFalse);
    expect((await session.position())!.inMilliseconds, closeTo(1000, 50));
    expect(await frameHashes(received), originalFrames.skip(24).toList());
    final resumedAudio = await Process.run('ffprobe', [
      '-v', 'error', '-select_streams', 'a', '-show_entries', 'stream=codec_name',
      '-of', 'json', received.path,
    ]);
    expect(resumedAudio.exitCode, 0, reason: '${resumedAudio.stderr}');
    final resumedStreams = jsonDecode(resumedAudio.stdout as String)['streams'] as List;
    expect(resumedStreams.single['codec_name'], 'aac');

    final remoteSeek = await client.getUrl(Uri.parse(session.mediaUrl));
    remoteSeek.headers.set('TimeSeekRange.dlna.org', 'npt=0.600-');
    final section = await remoteSeek.close();
    expect(section.statusCode, HttpStatus.partialContent);
    expect(section.headers.value('TimeSeekRange.dlna.org'), startsWith('npt=0.500000-'));
    await section.drain<void>();
    clock = '00:00:00.600';
    expect((await session.position())!.inMilliseconds, closeTo(1600, 50));
  }, skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1'
      ? 'Requires FFmpeg and FFprobe on PATH'
      : false);

  test('adjusts local cast speed without reloading or losing pause', () async {
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    final directory = await Directory.systemTemp.createTemp('cast-speed-');
    addTearDown(() => directory.delete(recursive: true));
    final video = await File.fromUri(directory.uri.resolve('video.mp4'))
        .writeAsBytes([1, 2, 3]);
    var transport = 'STOPPED';
    var currentSpeed = '1';
    var clock = '00:00:00';
    var mediaLoads = 0;
    var ignoreFastSeek = false;
    final requestedSpeeds = <String>[];
    final seekTargets = <String>[];
    tv.listen((request) async {
      final action = request.headers.value('SOAPACTION')!.split('#').last
          .replaceAll('"', '');
      final body = await utf8.decoder.bind(request).join();
      final response = request.response;
      if (action == 'Play') {
        final speed = RegExp(r'<Speed>([^<]+)').firstMatch(body)![1]!;
        requestedSpeeds.add(speed);
        currentSpeed = speed == '3/2' ? '1.5' : speed;
        transport = 'PLAYING';
      }
      if (action == 'SetAVTransportURI') mediaLoads++;
      if (action == 'Pause') transport = 'PAUSED_PLAYBACK';
      if (action == 'Seek') {
        final target = RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!;
        seekTargets.add(target);
        if (!ignoreFastSeek || currentSpeed == '1') clock = target;
      }
      response.write(
        '<response><CurrentTransportState>$transport</CurrentTransportState>'
        '<CurrentSpeed>$currentSpeed</CurrentSpeed><RelTime>$clock</RelTime>'
        '<TrackDuration>00:01:00</TrackDuration></response>',
      );
      await response.close();
    });
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${tv.port}/description.xml',
    )!;
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final session = await manager.start(
      device: device,
      media: video.path,
      title: 'Local video',
      page: '',
    );
    expect(session.canSetPlaybackSpeed, isTrue);
    expect(session.playbackSpeed, CastPlaybackSpeed.normal);
    await session.pause();
    await session.setPlaybackSpeed(CastPlaybackSpeed.fast);
    expect(session.playbackSpeed, CastPlaybackSpeed.fast);
    expect(await session.transportState(), 'PAUSED_PLAYBACK');
    await session.resume();
    expect(requestedSpeeds.last, '3/2');
    expect(await session.seek(const Duration(seconds: 22)), const Duration(seconds: 22));
    ignoreFastSeek = true;
    await session.pause();
    expect(await session.seek(const Duration(seconds: 23)), const Duration(seconds: 23));
    expect(seekTargets, ['00:00:22', '00:00:23', '00:00:23']);
    expect(await session.position(), const Duration(seconds: 23));
    expect(await session.transportState(), 'PAUSED_PLAYBACK');
    expect(currentSpeed, '1.5');
    await session.setPlaybackSpeed(CastPlaybackSpeed.normal);
    expect(session.playbackSpeed, CastPlaybackSpeed.normal);
    expect(requestedSpeeds, ['1', '3/2', '3/2', '1', '3/2', '1']);
    expect(mediaLoads, 1);
  });

  test('rechecks native speed from a transcoded stream and preserves position', () async {
    final directory = await Directory.systemTemp.createTemp('cast-transcode-');
    addTearDown(() => directory.delete(recursive: true));
    final video = File.fromUri(directory.uri.resolve('video.mkv'));
    final sample = await Process.run('ffmpeg', [
      '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=1440x800:rate=60',
      '-f', 'lavfi', '-i', 'sine=frequency=440', '-t', '12',
      '-c:v', 'libx264', '-preset', 'ultrafast', '-g', '60', '-sc_threshold', '0',
      '-c:a', 'ac3',
      video.path,
    ]);
    expect(sample.exitCode, 0, reason: '${sample.stderr}');
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    var state = 'STOPPED';
    var clock = '00:00:04';
    var streaming = false;
    var indexed = false;
    var rejectNextStream = false;
    var rejectSeek = true;
    var applySeek = false;
    var reportedDuration = '00:00:12';
    var waitingToPause = true;
    var pauseRetries = 0;
    var address = '';
    var currentSpeed = '1';
    String? supportedSpeed;
    String? trackOverride;
    final playSpeeds = <String>[];
    final speedRequests = <(String, String)>[];
    final addresses = <String>[];
    final seeks = <String>[];
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final streams = <String, Future<File>>{};
    Future<File> downloadStream(String url) async {
      final uri = Uri.parse(url);
      final mp4 = url.endsWith('.mp4');
      final response = await (await client.getUrl(uri)).close();
      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers.contentType?.mimeType, mp4 ? 'video/mp4' : 'video/mpeg');
      final received = File.fromUri(
        directory.uri.resolve('received-${uri.port}.${mp4 ? 'mp4' : 'ts'}'),
      );
      await response.pipe(received.openWrite());
      return received;
    }
    Future<File> captureStream(String url) =>
        streams.putIfAbsent(url, () => downloadStream(url));

    tv.listen((request) async {
      expect(request.headers.value(HttpHeaders.connectionHeader), 'close');
      final action = request.headers.value('SOAPACTION')!.split('#').last
          .replaceAll('"', '');
      final body = await utf8.decoder.bind(request).join();
      final response = request.response;
      switch (action) {
        case 'SetAVTransportURI':
          address = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
          addresses.add(address);
          streaming = address.endsWith('.ts');
          indexed = address.endsWith('.mp4');
          if (streaming) {
            expect(body, contains('http-get:*:video/mpeg:DLNA.ORG_OP='));
            expect(body, contains('duration='));
          }
          if (indexed) {
            expect(body, contains('http-get:*:video/mp4:DLNA.ORG_OP=01'));
            expect(body, contains('duration='));
          }
          if (playSpeeds.isNotEmpty) clock = '00:00:00';
        case 'Play':
          final speed = RegExp(r'<Speed>([^<]+)').firstMatch(body)![1]!;
          playSpeeds.add(speed);
          speedRequests.add((address, speed));
          if (speed == '3/2') {
            response.statusCode = HttpStatus.internalServerError;
            // Some renderers reject non-1× Play with no UPnP error code.
            response.write('Action failed');
            await response.close();
            return;
          }
          if ((streaming || indexed) && rejectNextStream) {
            rejectNextStream = false;
            response.statusCode = HttpStatus.internalServerError;
            await response.close();
            return;
          }
          if (streaming) {
            unawaited(captureStream(address));
          } else if (indexed) {
            final open = await client.getUrl(Uri.parse(address));
            open.headers.set(HttpHeaders.rangeHeader, 'bytes=0-65535');
            final header = await open.close();
            expect(header.statusCode, HttpStatus.partialContent);
            await header.drain<void>();
          }
          if (speed == '1' || speed == supportedSpeed) currentSpeed = speed;
          state = 'PLAYING';
        case 'Pause':
          if ((streaming || indexed) && waitingToPause) {
            waitingToPause = false;
            pauseRetries++;
            response.write(
              '<u:UPnPError xmlns:u="urn:schemas-upnp-org:control-1-0">'
              '<u:errorCode>701</u:errorCode></u:UPnPError>',
            );
            await response.close();
            return;
          }
          state = 'PAUSED_PLAYBACK';
        case 'Seek':
          seeks.add(RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!);
          if (rejectSeek) {
            response.statusCode = HttpStatus.internalServerError;
            response.write('<UPnPError><errorCode>710</errorCode></UPnPError>');
            await response.close();
            return;
          }
          // Some renderers acknowledge Seek but leave their clock unchanged.
          if (applySeek) clock = seeks.last;
      }
      response.write(
        '<response><CurrentTransportState>$state</CurrentTransportState>'
        '<CurrentSpeed>$currentSpeed</CurrentSpeed><RelTime>$clock</RelTime>'
        '<TrackURI>${trackOverride ?? address}</TrackURI>'
        '<TrackDuration>${streaming || indexed ? '00:00:00' : reportedDuration}</TrackDuration>'
        '</response>',
      );
      await response.close();
    });
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final session = await manager.start(
      device: parseDeviceDescription(
        description,
        'http://127.0.0.1:${tv.port}/description.xml',
      )!,
      media: video.path,
      title: 'Local video',
      page: '',
    );
    await session.pause();
    expect(session.transcodeResolution, CastTranscodeResolution.source);
    await session.setTranscodeResolution(CastTranscodeResolution.compatible);
    await session.setPlaybackSpeed(CastPlaybackSpeed.fast);
    expect(session.usesSoftwareSpeed, isTrue);
    expect(await session.transportState(), 'PAUSED_PLAYBACK');
    expect(playSpeeds, ['1', '3/2', '1']);
    expect(pauseRetries, 1);
    final firstStream = session.mediaUrl;
    final received = await captureStream(firstStream);
    final probe = await Process.run('ffprobe', [
      '-v', 'error', '-show_entries',
      'format=duration:stream=index,codec_name,profile,level,width,height,'
          'r_frame_rate,has_b_frames,pix_fmt,sample_rate:'
          'packet=stream_index,pts_time,flags',
      '-of', 'json', received.path,
    ]);
    expect(probe.exitCode, 0, reason: '${probe.stderr}');
    final output = jsonDecode(probe.stdout as String) as Map;
    final streamsInfo = (output['streams'] as List).cast<Map>();
    final picture = streamsInfo.singleWhere((stream) => stream['codec_name'] == 'h264');
    final audio = streamsInfo.singleWhere((stream) => stream['codec_name'] == 'aac');
    expect(picture['profile'], contains('Baseline'));
    expect(picture['level'], 31);
    expect(picture['has_b_frames'], 0);
    expect(picture['pix_fmt'], 'yuv420p');
    expect(picture['width'], lessThanOrEqualTo(1280));
    expect(picture['height'], lessThanOrEqualTo(720));
    expect(picture['r_frame_rate'], '30/1');
    expect(audio['sample_rate'], '48000');
    final videoPackets = (output['packets'] as List).cast<Map>()
        .where((packet) => packet['stream_index'] == picture['index']);
    expect(videoPackets.first['flags'], contains('K'));
    final keyframes = [
      for (final packet in videoPackets)
        if ((packet['flags'] as String).contains('K'))
          double.parse(packet['pts_time'] as String),
    ];
    expect(keyframes.length, greaterThan(4));
    for (var index = 1; index < keyframes.length; index++) {
      expect(keyframes[index] - keyframes[index - 1], closeTo(1, 0.04));
    }
    final decode = await Process.run('ffmpeg', [
      '-v', 'error', '-xerror', '-i', received.path, '-f', 'null', '-',
    ]);
    expect(decode.exitCode, 0, reason: '${decode.stderr}');
    expect(double.parse(output['format']['duration'] as String), closeTo(8 / 1.5, 0.3));

    await session.resume();
    clock = '00:00:02';
    expect(await session.positionInfo(), (
      position: const Duration(seconds: 7),
      duration: const Duration(seconds: 12),
      televisionPosition: const Duration(seconds: 2),
      televisionDuration: null,
      estimated: false,
    ));
    rejectSeek = false;
    applySeek = true;
    rejectNextStream = true;
    await expectLater(
      session.setTranscodeResolution(CastTranscodeResolution.source),
      throwsA(
        isA<CastTranscodeFailed>().having(
          (error) => error.message,
          'message',
          '电视未接受电脑转码的播放指令',
        ),
      ),
    );
    expect(session.transcodeResolution, CastTranscodeResolution.compatible);
    expect(session.playbackSpeed, CastPlaybackSpeed.fast);
    expect(await session.position(), const Duration(seconds: 7));
    await session.pause();
    await session.setTranscodeResolution(CastTranscodeResolution.source);
    expect(session.transcodeResolution, CastTranscodeResolution.source);
    expect(session.playbackSpeed, CastPlaybackSpeed.fast);
    expect(await session.position(), const Duration(seconds: 7));
    expect(await session.transportState(), 'PAUSED_PLAYBACK');
    final sourceResolutionStream = await captureStream(session.mediaUrl);
    final dimensions = await Process.run('ffprobe', [
      '-v', 'error', '-select_streams', 'v:0',
      '-show_entries', 'stream=width,height,r_frame_rate', '-of', 'json',
      sourceResolutionStream.path,
    ]);
    expect(dimensions.exitCode, 0, reason: '${dimensions.stderr}');
    final sourcePicture = (jsonDecode(dimensions.stdout as String)['streams'] as List).single;
    expect(sourcePicture, containsPair('width', 1440));
    expect(sourcePicture, containsPair('height', 800));
    expect(sourcePicture, containsPair('r_frame_rate', '60/1'));
    expect(session.streamTranscode?.videoFrameRate, 60);
    await session.resume();
    rejectSeek = false;
    applySeek = true;
    await session.setPlaybackSpeed(CastPlaybackSpeed.doubleSpeed);
    expect(session.mediaUrl, isNot(firstStream));
    expect(await session.position(), const Duration(seconds: 7));
    expect(playSpeeds.last, '1');
    expect(speedRequests.where((request) => request.$2 == '2').single.$1, endsWith('.mkv'));
    final beforeSeek = session.mediaUrl;
    expect(
      await session.seek(const Duration(seconds: 5)),
      const Duration(seconds: 5),
    );
    expect(session.mediaUrl, isNot(beforeSeek));
    final afterSeek = await captureStream(session.mediaUrl);
    expect(session.streamTranscode?.videoFrameRate, 60);
    final remaining = await Process.run('ffprobe', [
      '-v', 'error', '-show_entries', 'format=duration',
      '-of', 'default=noprint_wrappers=1:nokey=1', afterSeek.path,
    ]);
    expect(remaining.exitCode, 0, reason: '${remaining.stderr}');
    expect(double.parse((remaining.stdout as String).trim()), closeTo(3.5, 0.3));
    final noClock = await session.positionInfo();
    expect(noClock.estimated, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 1150));
    final advancing = await session.positionInfo();
    expect(advancing.estimated, isTrue);
    expect(advancing.televisionPosition!, greaterThan(noClock.televisionPosition!));
    expect(advancing.position, const Duration(seconds: 5) + advancing.televisionPosition! * 2);
    await session.pause();
    final frozen = await session.position();
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(await session.position(), frozen);
    await session.resume();
    clock = '00:00:01.250';
    const switchPosition = Duration(milliseconds: 7500);
    final doubled = await session.positionInfo();
    expect(doubled.position, switchPosition);
    expect(doubled.televisionPosition, const Duration(milliseconds: 1250));
    expect(doubled.estimated, isFalse);
    trackOverride = firstStream;
    clock = '00:00:09';
    final stale = await session.positionInfo();
    expect(stale.position, switchPosition);
    expect(stale.televisionPosition, isNull);
    trackOverride = null;
    clock = '00:00:01.250';
    await session.pause();
    rejectSeek = false;
    applySeek = true;
    await session.setPlaybackSpeed(CastPlaybackSpeed.normal);
    expect(session.playbackSpeed, CastPlaybackSpeed.normal);
    expect(session.usesSoftwareSpeed, isFalse);
    expect(session.transcodesVideo, isFalse);
    expect(session.transcodeResolution, CastTranscodeResolution.source);
    final normal = await session.positionInfo();
    expect(normal.position, const Duration(seconds: 7));
    expect(normal.televisionPosition, normal.position);
    expect(await session.transportState(), 'PAUSED_PLAYBACK');
    expect(addresses.first, endsWith('.mkv'));
    expect(addresses.last, endsWith('.mkv'));
    expect(seeks, ['00:00:07', '00:00:07']);

    clock = '00:00:06';
    await session.setPlaybackSpeed(CastPlaybackSpeed.doubleSpeed);
    clock = '00:00:00.250';
    supportedSpeed = '5/4';
    await session.setPlaybackSpeed(CastPlaybackSpeed.faster);
    expect(playSpeeds.last, '5/4');
    expect(session.mediaUrl, endsWith('.mkv'));
    expect(session.transcodesVideo, isFalse);
    expect(await session.position(), const Duration(seconds: 6));
    expect(await session.transportState(), 'PAUSED_PLAYBACK');

    await session.setPlaybackSpeed(CastPlaybackSpeed.doubleSpeed);
    clock = '00:00:00.250';
    applySeek = false;
    rejectSeek = true;
    await session.setPlaybackSpeed(CastPlaybackSpeed.normal);
    expect(addresses[addresses.length - 2], endsWith('.mkv'));
    expect(session.mediaUrl, endsWith('/video.ts'));
    expect(session.transcodesVideo, isFalse);
    expect(session.transcodesAudioOnly, isFalse);
    expect((await session.position())!.inMilliseconds, closeTo(6000, 30));
    expect(await session.transportState(), 'PAUSED_PLAYBACK');

    reportedDuration = '00:00:00';
    for (final rejects in [true, false]) {
      rejectSeek = rejects;
      final local = await manager.start(
        device: session.device,
        media: video.path,
        title: 'Local video',
        page: '',
      );
      clock = '00:00:02';
      final before = await local.positionInfo();
      expect(before.duration!.inMilliseconds, closeTo(12000, 300));
      await local.pause();
      const target = Duration(milliseconds: 6500);
      await local.seek(target);
      expect(seeks.last, '00:00:06');
      expect(local.usesSoftwareSpeed, isTrue);
      expect(local.playbackSpeed, CastPlaybackSpeed.normal);
      expect(local.transcodesVideo, isFalse);
      expect(local.transcodesAudioOnly, isFalse);
      expect((await local.position())!.inMilliseconds, closeTo(6000, 30));
      expect(await local.transportState(), 'PAUSED_PLAYBACK');
    }
    expect(seeks, ['00:00:07', '00:00:07', ...List.filled(4, '00:00:06')]);
    final remux = await captureStream(manager.session!.mediaUrl);
    final remuxProbe = await Process.run('ffprobe', [
      '-v', 'error', '-show_entries', 'stream=codec_name,width,r_frame_rate',
      '-of', 'json', remux.path,
    ]);
    expect(remuxProbe.exitCode, 0, reason: '${remuxProbe.stderr}');
    final remuxStreams = (jsonDecode(remuxProbe.stdout as String)['streams'] as List).cast<Map>();
    final remuxPicture = remuxStreams.singleWhere((stream) => stream['codec_name'] == 'h264');
    expect(remuxPicture['width'], 1440);
    expect(remuxPicture['r_frame_rate'], '60/1');
    expect(remuxStreams.any((stream) => stream['codec_name'] == 'ac3'), isTrue);

    final remuxSession = manager.session!;
    final beforeRemuxSeek = remuxSession.mediaUrl;
    await remuxSession.setPlaybackSpeed(CastPlaybackSpeed.faster);
    final seekCount = seeks.length;
    final scrubbed = await remuxSession.seek(const Duration(milliseconds: 8500));
    expect(seeks, hasLength(seekCount));
    expect(scrubbed!.inMilliseconds, closeTo(8000, 30));
    expect(remuxSession.mediaUrl, isNot(beforeRemuxSeek));
    expect(remuxSession.transcodesVideo, isFalse);
    expect(playSpeeds.last, '5/4');
    expect(await remuxSession.position(), scrubbed);
    expect(await remuxSession.transportState(), 'PAUSED_PLAYBACK');

    final startedFromPlayer = await manager.start(
      device: remuxSession.device,
      media: video.path,
      title: 'Local video',
      page: '',
      position: const Duration(milliseconds: 6500),
    );
    expect(seeks.last, '00:00:06');
    expect(addresses[addresses.length - 2], endsWith('.mkv'));
    final indexedUrl = startedFromPlayer.mediaUrl;
    expect(indexedUrl, endsWith('/video.mp4'));
    expect(startedFromPlayer.transcodesVideo, isFalse);
    expect((await startedFromPlayer.position())!.inMilliseconds, closeTo(6000, 30));
    final indexedFile = await captureStream(indexedUrl);
    final rangeRequest = await client.getUrl(Uri.parse(indexedUrl));
    rangeRequest.headers.set(HttpHeaders.rangeHeader, 'bytes=100-199');
    final range = await rangeRequest.close();
    expect(range.statusCode, HttpStatus.partialContent);
    expect(range.headers.value(HttpHeaders.contentRangeHeader), 'bytes 100-199/${await indexedFile.length()}');
    expect(await range.expand((chunk) => chunk).toList(), (await indexedFile.readAsBytes()).sublist(100, 200));
    final mp4Probe = await Process.run('ffprobe', [
      '-v', 'error', '-select_streams', 'v:0',
      '-show_entries', 'stream=codec_name,width,r_frame_rate:format=duration',
      '-of', 'json', indexedFile.path,
    ]);
    expect(mp4Probe.exitCode, 0, reason: '${mp4Probe.stderr}');
    final mp4 = jsonDecode(mp4Probe.stdout as String) as Map;
    expect((mp4['streams'] as List).single, {
      'codec_name': 'h264', 'width': 1440, 'r_frame_rate': '60/1',
    });
    expect(double.parse(mp4['format']['duration'] as String), closeTo(6, 0.2));
    clock = '00:00:03';
    expect((await startedFromPlayer.position())!.inMilliseconds, closeTo(9000, 30));
    clock = '00:00:01';
    expect((await startedFromPlayer.position())!.inMilliseconds, closeTo(7000, 30));
    applySeek = true;
    final relativeSeek = await startedFromPlayer.seek(const Duration(seconds: 10));
    expect(relativeSeek!.inMilliseconds, closeTo(10000, 30));
    expect(seeks.last, '00:00:04');
    expect(startedFromPlayer.mediaUrl, indexedUrl);

    await startedFromPlayer.setPlaybackSpeed(CastPlaybackSpeed.fast);
    expect(startedFromPlayer.playbackSpeed, CastPlaybackSpeed.fast);
    expect(startedFromPlayer.transcodesVideo, isTrue);
    expect(startedFromPlayer.mediaUrl, endsWith('/video.ts'));
    await captureStream(startedFromPlayer.mediaUrl);
    final liveSeek = await startedFromPlayer.seek(const Duration(seconds: 11));
    expect(liveSeek, const Duration(seconds: 11));
    expect(startedFromPlayer.transcodesVideo, isTrue);
    expect(startedFromPlayer.mediaUrl, endsWith('/video.ts'));
    expect(await startedFromPlayer.transportState(), 'PLAYING');
    await captureStream(startedFromPlayer.mediaUrl);
    final liveDuration = (await startedFromPlayer.positionInfo()).duration;
    expect(liveDuration!.inMilliseconds, closeTo(12000, 30));

    final earlier = await startedFromPlayer.seek(const Duration(seconds: 2));
    expect(earlier, const Duration(seconds: 2));
    expect(startedFromPlayer.transcodesVideo, isTrue);
    expect((await startedFromPlayer.positionInfo()).duration, liveDuration);

    const savedPosition = Duration(seconds: 6);
    final replay = await manager.start(
      device: session.device,
      media: video.path,
      title: 'Local video',
      page: '',
      position: savedPosition,
      initialSettings: (speed: CastPlaybackSpeed.fast, volume: null),
    );
    expect(replay.transcodesVideo, isTrue);
    expect(replay.streamTranscode?.start, savedPosition);
    expect(replay.playbackSpeed, CastPlaybackSpeed.fast);
    final replayPosition = await replay.positionInfo();
    expect(replayPosition.estimated, isTrue);
    expect(replayPosition.position, greaterThanOrEqualTo(savedPosition));
    await Future.wait(streams.values);
  }, skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1'
      ? 'Requires FFmpeg and FFprobe on PATH'
      : false);

  test('HDR mode keeps position and volume and is remembered per renderer', () async {
    final dir = await Directory.systemTemp.createTemp('cast-hdr-remote-');
    addTearDown(() => dir.delete(recursive: true));
    final media = File.fromUri(dir.uri.resolve('hdr.mp4'));
    final sample = await Process.run('ffmpeg', [
      '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24',
      '-t', '12', '-c:v', 'libx264', '-preset', 'ultrafast',
      '-color_trc', 'smpte2084', '-color_primaries', 'bt2020',
      '-colorspace', 'bt2020nc', media.path,
    ]);
    expect(sample.exitCode, 0, reason: '${sample.stderr}');
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    var url = '';
    var state = 'STOPPED';
    var volume = 0;
    var sink = 'http-get:*:video/mp4:*';
    tv.listen((request) async {
      final action = request.headers.value('SOAPACTION')!.split('#').last.replaceAll('"', '');
      final body = await utf8.decoder.bind(request).join();
      switch (action) {
        case 'SetAVTransportURI':
          url = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
          volume = 0;
        case 'Play':
          state = 'PLAYING';
          if (url.endsWith('.ts')) {
            final response = await (await client.getUrl(Uri.parse(url))).close();
            await response.drain<void>();
          }
        case 'Pause':
          state = 'PAUSED_PLAYBACK';
        case 'SetVolume':
          volume = int.parse(RegExp(r'<DesiredVolume>(\d+)').firstMatch(body)![1]!);
      }
      request.response.write(
        '<response><Sink>$sink</Sink><TrackURI>$url</TrackURI>'
        '<CurrentTransportState>$state</CurrentTransportState>'
        '<CurrentSpeed>1</CurrentSpeed><RelTime>00:00:04</RelTime>'
        '<TrackDuration>00:00:12</TrackDuration></response>',
      );
      await request.response.close();
    });
    final manager = CastManager.instance;
    manager.hdrPreferencesForTest = File.fromUri(dir.uri.resolve('hdr.json'));
    addTearDown(() => manager.hdrPreferencesForTest = null);
    addTearDown(manager.stop);
    Future<CastSession> start(String id) => manager.start(
      device: parseDeviceDescription(
        description.replaceAll('local-test-tv', id),
        'http://127.0.0.1:${tv.port}/device.xml',
      )!,
      media: media.path, title: 'HDR', page: '',
    );
    final session = await start('first');
    expect(session.transcodesVideo, isFalse);
    await session.setVolume(34);
    await session.pause();
    await session.setHdrMode(CastHdrMode.sdr);
    expect(session.streamTranscode?.toneMaps, isTrue);
    expect(session.streamTranscode?.start, const Duration(seconds: 4));
    expect(state, 'PAUSED_PLAYBACK');
    expect(volume, 34);
    await session.setPlaybackSpeed(CastPlaybackSpeed.fast);
    expect(session.streamTranscode?.toneMaps, isTrue);
    expect(session.streamTranscode?.rate, 1.5);
    expect(session.playbackSpeed, CastPlaybackSpeed.fast);
    await manager.stop();
    final resumed = await start('first');
    expect(resumed.hdrMode, CastHdrMode.sdr);
    expect(resumed.streamTranscode?.toneMaps, isTrue);
    await manager.stop();

    // The renderer's SDR preference also applies to an in-progress download.
    // The remote must describe the original PQ track, not the 30 fps TS output.
    final preview = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => preview.close(force: true));
    final bytes = await media.readAsBytes();
    var reads = 0;
    preview.listen((request) async {
      reads++;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final offset = range == null ? 0 : int.parse(RegExp(r'^bytes=(\d+)-').firstMatch(range)![1]!);
      final response = request.response;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (range != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader, 'bytes $offset-${bytes.length - 1}/${bytes.length}',
        );
      }
      response.contentLength = bytes.length - offset;
      response.add(bytes.sublist(offset));
      await response.close();
    });
    final download = await manager.start(
      device: resumed.device, media: previewUrl(preview), title: 'hdr.mp4', page: '',
      initialResolution: CastTranscodeResolution.compatible,
    );
    expect(download.isDownloadPreview, isTrue);
    expect(download.canSetPlaybackSpeed, isTrue);
    expect(download.hdrMode, CastHdrMode.sdr);
    expect(download.sourceHdr, CastHdr.pq);
    expect(download.streamTranscode?.toneMaps, isTrue);
    expect(download.streamTranscode?.videoFrameRate, 30.0);
    final readsBeforeDetails = reads;
    final info = await download.videoFormat;
    expect((info?.width, info?.height, info?.fps), (320, 180, 24.0));
    expect(info?.duration, const Duration(seconds: 12));
    expect(reads, readsBeforeDetails);
    await manager.stop();

    expect((await start('second')).transcodesVideo, isFalse);
    await manager.stop();
    sink = 'http-get:*:video/mp4:HDR=0';
    expect((await start('third')).streamTranscode?.toneMaps, isTrue);
  }, skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1');

  test('saves cast progress periodically without a remote or playlist', () async {
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    final directory = await Directory.systemTemp.createTemp('lightly-cast-');
    addTearDown(() => directory.delete(recursive: true));
    final media = await File.fromUri(
      directory.uri.resolve('video.mp4'),
    ).writeAsBytes([1]);
    final recordsFile = File.fromUri(directory.uri.resolve('history.json'));
    final history = VideoPlaybackRecords(file: recordsFile);
    addTearDown(history.dispose);
    final recording = VideoPlaybackRecording(history, media.path);
    final manager = CastManager.instance;
    addTearDown(manager.stop);

    final saved = <int>[];
    final firstSave = Completer<void>();
    final pausedSample = Completer<void>();
    final resumedSave = Completer<void>();
    final delayedSample = Completer<void>();
    Completer<void>? releaseSample;
    var transport = 'PLAYING';
    var clock = '00:00:37';
    renderer.listen((request) async {
      await request.drain<void>();
      final action = request.headers
          .value('SOAPACTION')!
          .split('#')
          .last
          .replaceAll('"', '');
      final response = request.response;
      final body =
          '<response><CurrentTransportState>$transport</CurrentTransportState>'
          '<TrackDuration>00:02:00</TrackDuration><RelTime>$clock</RelTime></response>';
      if (action == 'GetPositionInfo' && releaseSample != null) {
        final held = releaseSample!;
        releaseSample = null;
        delayedSample.complete();
        await held.future;
      }
      response.write(body);
      await response.close();
      if (action == 'GetPositionInfo' &&
          transport == 'PAUSED_PLAYBACK' &&
          !pausedSample.isCompleted) {
        pausedSample.complete();
      }
    });
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${renderer.port}/description.xml',
    )!;
    final session = await manager.start(
      device: device,
      media: media.path,
      title: 'Video',
      page: '',
      onPlaybackStarted: recording.start,
      savePlayback: (path, position, settings) {
        recording.savePlayback(path, position, settings);
        if (position == null) return;
        saved.add(position);
        if (position == 37000 && !firstSave.isCompleted) firstSave.complete();
        if (position == 45000 && !resumedSave.isCompleted) resumedSave.complete();
      },
    );
    expect(session.playlist, isNull);
    await firstSave.future.timeout(const Duration(seconds: 8));
    final persisted = VideoPlaybackRecords(file: recordsFile)..refresh();
    addTearDown(persisted.dispose);
    expect(persisted.records.single.positionMs, 37000);

    transport = 'PAUSED_PLAYBACK';
    await pausedSample.future.timeout(const Duration(seconds: 8));
    transport = 'PLAYING';
    clock = '00:00:45';
    await resumedSave.future.timeout(const Duration(seconds: 8));
    expect(saved, [37000, 45000]);

    final release = Completer<void>();
    releaseSample = release;
    final older = session.positionInfo();
    try {
      await delayedSample.future.timeout(const Duration(seconds: 4));
      clock = '00:00:48';
      await session.positionInfo();
    } finally {
      release.complete();
    }
    await older;
    session.savePlaybackProgress();
    expect(saved, [37000, 45000, 48000]);

    clock = '00:00:51';
    await manager.stop(expected: session);
    expect(saved, [37000, 45000, 48000, 51000]);
    persisted.refresh();
    expect(persisted.records.single.positionMs, 51000);
  });

  test('keeps one cast session while switching and advancing episodes', () async {
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    final directory = await Directory.systemTemp.createTemp('lightly-cast-');
    addTearDown(() => directory.delete(recursive: true));
    final recordsFile = File.fromUri(directory.uri.resolve('video-playback-records.json'));
    final history = VideoPlaybackRecords(file: recordsFile);
    addTearDown(history.dispose);
    final files = [
      for (final episode in [1, 2, 10])
        await File.fromUri(
          directory.uri.resolve('第$episode集.mp4'),
        ).writeAsBytes([episode]),
    ];
    final recording = VideoPlaybackRecording(history, files.first.path);
    final playlist = (await VideoPlaylist.load(files.first.path))!;
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final servedUris = <String>[];
    final playedSpeeds = <String>[];
    final seeks = <String>[];
    final sampledNearEnd = Completer<void>();
    var transport = 'STOPPED';
    var clock = '00:00:15';
    var volume = 25;
    var rejectNextPlay = false;
    renderer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final action = request.headers
          .value('SOAPACTION')!
          .split('#')
          .last
          .replaceAll('"', '');
      final response = request.response;
      if (action == 'Play' && rejectNextPlay) {
        rejectNextPlay = false;
        response.statusCode = HttpStatus.internalServerError;
      } else {
        if (action == 'Play') {
          transport = 'PLAYING';
          playedSpeeds.add(RegExp(r'<Speed>([^<]+)').firstMatch(body)![1]!);
        }
        if (action == 'SetAVTransportURI') {
          servedUris.add(RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!);
        }
        if (action == 'Seek') {
          seeks.add(RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!);
        }
        if (action == 'SetVolume') {
          volume = int.parse(RegExp(r'<DesiredVolume>(\d+)</DesiredVolume>')
              .firstMatch(body)![1]!);
        }
        if (action == 'GetPositionInfo' &&
            clock == '00:00:59' &&
            !sampledNearEnd.isCompleted) {
          sampledNearEnd.complete();
        }
        response.write(
          '<response><CurrentTransportState>$transport</CurrentTransportState>'
          '<CurrentSpeed>${playedSpeeds.lastOrNull ?? '1'}</CurrentSpeed>'
          '<CurrentVolume>$volume</CurrentVolume>'
          '<TrackDuration>00:01:00</TrackDuration><RelTime>$clock</RelTime></response>',
        );
      }
      await response.close();
    });
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${renderer.port}/description.xml',
    )!;
    final progress = {files[1].path: 9000};
    final session = await manager.start(
      device: device,
      media: files.first.path,
      title: '第1集',
      page: '',
      playlist: playlist,
      resumePosition: (path) => progress[path] ?? 0,
      savePlayback: (path, position, settings) {
        if (position != null) progress[path] = position;
        recording.savePlayback(path, position, settings);
      },
      onPlaybackStarted: recording.start,
    );
    expect(playlist.items.map((item) => item.name), [
      '第1集.mp4',
      '第2集.mp4',
      '第10集.mp4',
    ]);
    expect(playlist.adjacent(forward: false), isNull);
    await session.position();
    session.savePlaybackProgress();
    expect(history.records.first.positionMs, 15000);
    final original = session.mediaUrl;
    await session.setPlaybackSpeed(CastPlaybackSpeed.fast);

    rejectNextPlay = true;
    await expectLater(session.playPlaylistItem(1), throwsStateError);
    expect(session.mediaUrl, original);
    expect(servedUris.last, original);
    expect(playlist.currentIndex, 0);
    expect(playedSpeeds.last, '3/2');
    expect(session.playbackSpeed, CastPlaybackSpeed.fast);
    expect(history.records.map((record) => record.path), [files.first.path]);

    await session.playPlaylistItem(1);
    expect(manager.session, same(session));
    expect(session.title, '第2集.mp4');
    expect(session.media, files[1].path);
    expect(progress[files.first.path], 15000);
    expect(seeks.last, '00:00:09');
    expect(servedUris.last, session.mediaUrl);
    expect(playedSpeeds.last, '3/2');
    expect(session.playbackSpeed, CastPlaybackSpeed.fast);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(Uri.parse(session.mediaUrl));
    expect(await (await request.close()).expand((chunk) => chunk).toList(), [
      2,
    ]);

    clock = '00:00:59';
    await sampledNearEnd.future.timeout(const Duration(seconds: 5));
    final advanced = Completer<void>();
    void checkEpisode() {
      if (session.media == files.last.path && !advanced.isCompleted) {
        advanced.complete();
      }
    }

    session.addListener(checkEpisode);
    transport = 'STOPPED';
    await advanced.future.timeout(const Duration(seconds: 8));
    session.removeListener(checkEpisode);
    expect(playlist.currentIndex, 2);
    expect(progress[files[1].path], 0);
    expect(playedSpeeds.last, '3/2');
    expect(session.playbackSpeed, CastPlaybackSpeed.fast);
    final persisted = VideoPlaybackRecords(file: recordsFile)..refresh();
    addTearDown(persisted.dispose);
    expect(persisted.records.map((record) => record.path), [
      for (final file in files.reversed) file.path,
    ]);
    expect(persisted.records.first.title, '第10集.mp4');
    expect(persisted.records[1].positionMs, 0);
    expect(playlist.adjacent(forward: true), isNull);
    session.setPlaylistMode(VideoPlaylistMode.repeat);
    expect(playlist.adjacent(forward: true), 0);
    clock = '00:00:23';
    await session.setVolume(0);
    expect(history.records.first.castSettings?.volume, 0);
    volume = 56;
    expect(await manager.stop(expected: session), const Duration(seconds: 23));
    expect(progress[files.last.path], 23000);
    persisted.refresh();
    final resume = persisted.records.first;
    expect(resume.positionMs, 23000);
    expect(resume.castSettings, (speed: CastPlaybackSpeed.fast, volume: 56));
    expect(manager.session, isNull);
    volume = 12;
    final replay = await manager.start(
      device: device,
      media: resume.path!,
      title: resume.title,
      page: '',
      position: Duration(milliseconds: resume.positionMs!),
      initialSettings: resume.castSettings,
      resumeActiveMedia: true,
    );
    expect(seeks.last, '00:00:23');
    expect(replay.playbackSpeed, CastPlaybackSpeed.fast);
    expect(volume, 56);

    clock = '00:00:32';
    final recast = await manager.start(
      device: device,
      media: resume.path!,
      title: resume.title,
      page: '',
      position: Duration(milliseconds: resume.positionMs!),
      initialSettings: (speed: CastPlaybackSpeed.slower, volume: 12),
      resumeActiveMedia: true,
    );
    expect(seeks.last, '00:00:32');
    expect(recast.playbackSpeed, CastPlaybackSpeed.fast);
    expect(volume, 56);
  });


  test('loops a completed live cast at the selected speed when the TV pauses', () async {
    final directory = await Directory.systemTemp.createTemp('lightly-cast-loop-');
    addTearDown(() => directory.delete(recursive: true));
    final first = File.fromUri(directory.uri.resolve('01.mp4'));
    final sample = await Process.run('ffmpeg', [
      '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=size=160x90:rate=24',
      '-f', 'lavfi', '-i', 'sine=frequency=440',
      '-t', '9', '-c:v', 'libx264', '-preset', 'ultrafast',
      '-c:a', 'aac', first.path,
    ]);
    expect(sample.exitCode, 0, reason: '${sample.stderr}');
    final last = await first.copy(File.fromUri(directory.uri.resolve('02.mp4')).path);
    final playlist = (await VideoPlaylist.load(last.path))!
      ..setMode(VideoPlaylistMode.repeat);

    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final downloads = <String, Future<void>>{};
    Future<void> readStream(String address) async {
      final response = await (await client.getUrl(Uri.parse(address))).close();
      await response.drain<void>();
    }

    var address = '';
    var transport = 'STOPPED';
    var explicitPausePolls = 0;
    final paused = Completer<void>();
    tv.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final action = request.headers.value('SOAPACTION')!.split('#').last
          .replaceAll('"', '');
      final response = request.response;
      if (action == 'Play') {
        if (!body.contains('<Speed>1</Speed>')) {
          response.statusCode = HttpStatus.internalServerError;
          await response.close();
          return;
        }
        transport = 'PLAYING';
        if (address.endsWith('.ts')) {
          final stream = address;
          downloads.putIfAbsent(stream, () => readStream(stream));
        }
      } else if (action == 'SetAVTransportURI') {
        address = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
      } else if (action == 'Pause') {
        transport = 'PAUSED_PLAYBACK';
      }
      final live = address.endsWith('.ts');
      response.write(
        '<response><CurrentTransportState>$transport</CurrentTransportState>'
        '<CurrentSpeed>1</CurrentSpeed><TrackURI>$address</TrackURI>'
        '<TrackDuration>${live ? '00:00:00' : '00:00:09'}</TrackDuration>'
        '<RelTime>${live ? '00:00:00' : '00:00:06'}</RelTime></response>',
      );
      await response.close();
      if (action == 'GetTransportInfo' &&
          transport == 'PAUSED_PLAYBACK' &&
          ++explicitPausePolls == 3) {
        paused.complete();
      }
    });
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${tv.port}/description.xml',
    )!;
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final started = <String>[];
    final session = await manager.start(
      device: device,
      media: last.path,
      title: '02.mp4',
      page: '',
      playlist: playlist,
      onPlaybackStarted: (media, _, {positionMs}) => started.add(media),
    );
    await session.setTranscodeResolution(CastTranscodeResolution.compatible);
    await session.setPlaybackSpeed(CastPlaybackSpeed.fast);
    expect(session.transcodesVideo, isTrue);
    final original = session.mediaUrl;
    await downloads[original]!;
    await session.pause();
    await paused.future.timeout(const Duration(seconds: 8));
    expect(session.mediaUrl, original);
    expect(started, [last.path]);

    await session.resume();
    await Future<void>.delayed(const Duration(seconds: 2));
    final switched = Completer<void>();
    session.addListener(() {
      if (session.media == first.path && !switched.isCompleted) {
        switched.complete();
      }
    });
    transport = 'PAUSED_PLAYBACK';
    await switched.future.timeout(const Duration(seconds: 8));
    expect(playlist.currentIndex, 0);
    expect(started, [last.path, first.path]);
    expect(session.playbackSpeed, CastPlaybackSpeed.fast);
    expect(session.transcodesVideo, isTrue);
    expect(session.transcodeResolution, CastTranscodeResolution.compatible);
    await downloads[session.mediaUrl]!;
  }, skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1');

  test('hands off a paused cast and keeps the original on failure', () async {
    final original = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => original.close(force: true));
    final replacement = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => replacement.close(force: true));
    final directory = await Directory.systemTemp.createTemp('lightly-cast-');
    addTearDown(directory.delete);
    final video = await File.fromUri(
      directory.uri.resolve('episode.mp4'),
    ).writeAsBytes([1, 2, 3]);
    addTearDown(video.delete);

    final actions = <String>[];
    var rejectPlay = true;
    var seekTarget = '';
    var castUri = '';
    void listen(HttpServer server, String name) {
      var state = 'STOPPED';
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final action = request.headers.value('SOAPACTION')!.split('#').last
            .replaceAll('"', '');
        actions.add('$name:$action');
        final response = request.response;
        if (server == replacement && action == 'Play' && rejectPlay) {
          response.statusCode = HttpStatus.internalServerError;
        } else {
          if (action == 'Play') state = 'PLAYING';
          if (action == 'Pause') state = 'PAUSED_PLAYBACK';
          if (action == 'Stop') state = 'STOPPED';
          if (server == replacement && action == 'SetAVTransportURI') {
            castUri = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
          }
          if (server == replacement && action == 'Seek') {
            seekTarget = RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!;
          }
          response.write(
            '<response><CurrentTransportState>$state</CurrentTransportState>'
            '<TrackDuration>00:01:00</TrackDuration>'
            '<RelTime>00:00:23</RelTime></response>',
          );
        }
        await response.close();
      });
    }

    CastDevice deviceFor(HttpServer server) => parseDeviceDescription(
      description,
      'http://127.0.0.1:${server.port}/description.xml',
    )!;

    listen(original, 'original');
    listen(replacement, 'replacement');
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final source = deviceFor(original);
    final target = deviceFor(replacement);
    var disposedMedia = 0;
    final session = await manager.start(
      device: source,
      media: video.path,
      title: 'Episode',
      page: '',
      disposeMedia: () async {
        disposedMedia++;
      },
      playlist: (await VideoPlaylist.load(video.path))!,
    );
    final playlist = session.playlist!;
    session.setPlaylistMode(VideoPlaylistMode.repeat);
    await session.pause();
    final originalUrl = session.mediaUrl;

    await expectLater(
      manager.switchDevice(expected: session, device: target),
      throwsStateError,
    );
    expect(manager.session, same(session));
    expect(session.device, source);
    expect(session.mediaUrl, originalUrl);
    expect(await session.transportState(), 'PAUSED_PLAYBACK');
    expect(actions, contains('replacement:Stop'));
    expect(actions, isNot(contains('original:Stop')));

    rejectPlay = false;
    actions.clear();
    await manager.switchDevice(expected: session, device: target);
    expect(manager.session, same(session));
    expect(session.device, target);
    expect(disposedMedia, 0);
    expect(session.media, video.path);
    expect(session.playlist, same(playlist));
    expect(playlist.mode, VideoPlaylistMode.repeat);
    expect(session.mediaUrl, isNot(originalUrl));
    expect(castUri, session.mediaUrl);
    expect(seekTarget, '00:00:23');
    expect(actions, containsAllInOrder([
      'replacement:SetAVTransportURI',
      'replacement:Play',
      'replacement:Seek',
      'replacement:Pause',
      'original:Stop',
    ]));
    expect(await session.transportState(), 'PAUSED_PLAYBACK');

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(Uri.parse(castUri));
    expect(await (await request.close()).expand((chunk) => chunk).toList(), [
      1, 2, 3,
    ]);
    await manager.stop(expected: session);
    expect(manager.session, isNull);
    expect(disposedMedia, 1);
    expect(actions.last, 'replacement:Stop');
  });
}
