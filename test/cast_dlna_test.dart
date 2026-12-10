import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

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
        if (action == 'Play') transport = 'PLAYING';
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

    rejectNextPlay = true;
    await expectLater(session.playPlaylistItem(1), throwsStateError);
    expect(session.mediaUrl, original);
    expect(servedUris.last, original);
    expect(playlist.currentIndex, 0);

    await session.playPlaylistItem(1);
    expect(manager.session, same(session));
    expect(session.title, '第2集.mp4');
    expect(session.media, files[1].path);
    expect(progress[files.first.path], 15000);
    expect(seeks.last, '00:00:09');
    expect(servedUris.last, session.mediaUrl);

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
