import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:clear_download/cast_server.dart' show CastTranscodeResolution;
import 'package:clear_download/dlna_cast.dart';
import 'package:clear_download/video_playlist.dart';

void main() {
  const description = '''
<?xml version="1.0" encoding="utf-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
    <friendlyName>&#23458;&#21381;&#30005;&#35270;</friendlyName>
    <manufacturer>Xiaomi</manufacturer>
    <modelName>Mi TV 4A</modelName>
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

  test('adjusts local cast speed without reloading or losing pause', () async {
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    final directory = await Directory.systemTemp.createTemp('cast-speed-');
    addTearDown(() => directory.delete(recursive: true));
    final video = await File.fromUri(directory.uri.resolve('video.mp4'))
        .writeAsBytes([1, 2, 3]);
    var transport = 'STOPPED';
    var currentSpeed = '1';
    var mediaLoads = 0;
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
        seekTargets.add(RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!);
      }
      response.write(
        '<response><CurrentTransportState>$transport</CurrentTransportState>'
        '<CurrentSpeed>$currentSpeed</CurrentSpeed></response>',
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
    await session.seek(const Duration(seconds: 22));
    expect(seekTargets, ['00:00:22']);
    await session.setPlaybackSpeed(CastPlaybackSpeed.normal);
    expect(session.playbackSpeed, CastPlaybackSpeed.normal);
    expect(requestedSpeeds, ['1', '3/2', '3/2', '1']);
    expect(mediaLoads, 1);
  });

  test('streams a software speed, maps progress and restores the original', () async {
    final directory = await Directory.systemTemp.createTemp('cast-transcode-');
    addTearDown(() => directory.delete(recursive: true));
    final video = File.fromUri(directory.uri.resolve('video.mp4'));
    final sample = await Process.run('ffmpeg', [
      '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=1440x800:rate=60',
      '-f', 'lavfi', '-i', 'sine=frequency=440', '-t', '12',
      '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'aac', video.path,
    ]);
    expect(sample.exitCode, 0, reason: '${sample.stderr}');
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    var state = 'STOPPED';
    var clock = '00:00:04';
    var streaming = false;
    var rejectNextStream = false;
    var waitingToPause = true;
    var pauseRetries = 0;
    var address = '';
    final playSpeeds = <String>[];
    final originalSeeks = <String>[];
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final streams = <String, Future<File>>{};
    Future<File> downloadStream(String url) async {
      final response = await (await client.getUrl(Uri.parse(url))).close();
      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers.contentType?.mimeType, 'video/mpeg');
      final received = File.fromUri(
        directory.uri.resolve('received-${Uri.parse(url).port}.ts'),
      );
      await response.pipe(received.openWrite());
      return received;
    }
    tv.listen((request) async {
      expect(request.headers.value(HttpHeaders.connectionHeader), 'close');
      final action = request.headers.value('SOAPACTION')!.split('#').last
          .replaceAll('"', '');
      final body = await utf8.decoder.bind(request).join();
      final response = request.response;
      switch (action) {
        case 'SetAVTransportURI':
          address = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
          streaming = address.endsWith('.ts');
          if (streaming) {
            expect(body, contains('http-get:*:video/mpeg:*'));
            clock = '00:00:00';
          }
        case 'Play':
          final speed = RegExp(r'<Speed>([^<]+)').firstMatch(body)![1]!;
          playSpeeds.add(speed);
          if (speed == '3/2') {
            response.statusCode = HttpStatus.internalServerError;
            // Some renderers reject non-1× Play with no UPnP error code.
            response.write('Action failed');
            await response.close();
            return;
          }
          if (streaming && rejectNextStream) {
            rejectNextStream = false;
            response.statusCode = HttpStatus.internalServerError;
            await response.close();
            return;
          }
          if (streaming) {
            streams.putIfAbsent(address, () => downloadStream(address));
          }
          state = 'PLAYING';
        case 'Pause':
          if (streaming && waitingToPause) {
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
          clock = RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!;
          originalSeeks.add(clock);
      }
      response.write(
        '<response><CurrentTransportState>$state</CurrentTransportState>'
        '<CurrentSpeed>1</CurrentSpeed><RelTime>$clock</RelTime>'
        '<TrackDuration>${streaming ? '00:00:00' : '00:00:12'}</TrackDuration>'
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
    await session.setPlaybackSpeed(CastPlaybackSpeed.fast);
    expect(session.usesSoftwareSpeed, isTrue);
    expect(await session.transportState(), 'PAUSED_PLAYBACK');
    expect(playSpeeds, ['1', '3/2', '1']);
    expect(pauseRetries, 1);
    final firstStream = session.mediaUrl;
    final received = await streams[firstStream]!;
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
    ));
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
    final sourceResolutionStream = await streams[session.mediaUrl]!;
    final dimensions = await Process.run('ffprobe', [
      '-v', 'error', '-select_streams', 'v:0',
      '-show_entries', 'stream=width,height', '-of', 'json',
      sourceResolutionStream.path,
    ]);
    expect(dimensions.exitCode, 0, reason: '${dimensions.stderr}');
    final sourcePicture = (jsonDecode(dimensions.stdout as String)['streams'] as List).single;
    expect(sourcePicture, containsPair('width', 1440));
    expect(sourcePicture, containsPair('height', 800));
    await session.resume();
    await session.setPlaybackSpeed(CastPlaybackSpeed.doubleSpeed);
    expect(session.mediaUrl, isNot(firstStream));
    expect(await session.position(), const Duration(seconds: 7));
    expect(playSpeeds.last, '1');
    expect(playSpeeds, isNot(contains('2')));
    await session.seek(const Duration(seconds: 5));
    expect(await session.position(), const Duration(seconds: 5));
    expect(originalSeeks, isEmpty);
    clock = '00:00:01';
    await session.setPlaybackSpeed(CastPlaybackSpeed.normal);
    expect(session.usesSoftwareSpeed, isFalse);
    expect(session.transcodeResolution, CastTranscodeResolution.source);
    expect(originalSeeks, ['00:00:07']);
    await session.setPlaybackSpeed(CastPlaybackSpeed.faster);
    expect(playSpeeds, contains('5/4'));
    expect(session.usesSoftwareSpeed, isTrue);
    expect(await session.position(), const Duration(seconds: 7));
    await Future.wait(streams.values);
  }, skip: Platform.environment['LIGHTLY_TEST_TRANSCODE'] != '1'
      ? 'Requires FFmpeg and FFprobe on PATH'
      : false);

  test('keeps one cast session while switching and advancing episodes', () async {
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    final directory = await Directory.systemTemp.createTemp('lightly-cast-');
    addTearDown(() => directory.delete(recursive: true));
    final files = [
      for (final episode in [1, 2, 10])
        await File.fromUri(
          directory.uri.resolve('第$episode集.mp4'),
        ).writeAsBytes([episode]),
    ];
    final playlist = (await VideoPlaylist.load(files.first.path))!;
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final servedUris = <String>[];
    final playedSpeeds = <String>[];
    final seeks = <String>[];
    final sampledNearEnd = Completer<void>();
    var transport = 'STOPPED';
    var clock = '00:00:15';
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
        if (action == 'GetPositionInfo' &&
            clock == '00:00:59' &&
            !sampledNearEnd.isCompleted)
          sampledNearEnd.complete();
        response.write(
          '<response><CurrentTransportState>$transport</CurrentTransportState>'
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
      savePosition: (path, position) => progress[path] = position,
    );
    expect(playlist.items.map((item) => item.name), [
      '第1集.mp4',
      '第2集.mp4',
      '第10集.mp4',
    ]);
    expect(playlist.adjacent(forward: false), isNull);
    final original = session.mediaUrl;
    await session.setPlaybackSpeed(CastPlaybackSpeed.fast);

    rejectNextPlay = true;
    await expectLater(session.playPlaylistItem(1), throwsStateError);
    expect(session.mediaUrl, original);
    expect(servedUris.last, original);
    expect(playlist.currentIndex, 0);
    expect(playedSpeeds.last, '3/2');
    expect(session.playbackSpeed, CastPlaybackSpeed.fast);

    await session.playPlaylistItem(1);
    expect(manager.session, same(session));
    expect(session.title, '第2集.mp4');
    expect(session.media, files[1].path);
    expect(progress[files.first.path], 15000);
    expect(seeks.last, '00:00:09');
    expect(servedUris.last, session.mediaUrl);
    expect(playedSpeeds.last, '1');
    expect(session.playbackSpeed, CastPlaybackSpeed.normal);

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
      if (session.media == files.last.path && !advanced.isCompleted)
        advanced.complete();
    }

    session.addListener(checkEpisode);
    transport = 'STOPPED';
    await advanced.future.timeout(const Duration(seconds: 8));
    session.removeListener(checkEpisode);
    expect(playlist.currentIndex, 2);
    expect(progress[files[1].path], 0);
    expect(playlist.adjacent(forward: true), isNull);
    session.setPlaylistMode(VideoPlaylistMode.repeat);
    expect(playlist.adjacent(forward: true), 0);
    clock = '00:00:23';
    expect(await manager.stop(expected: session), const Duration(seconds: 23));
    expect(progress[files.last.path], 23000);
    expect(manager.session, isNull);
  });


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
