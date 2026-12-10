import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'cast_server.dart';
import 'cast_video_format.dart';
import 'video_playlist.dart';

/// A DLNA MediaRenderer found on the local network.
class CastDevice {
  const CastDevice({
    required this.name,
    required this.model,
    required this.manufacturer,
    required this.location,
    required this.controlUrl,
    required this.serviceType,
    this.renderingControlUrl,
    this.renderingControlType,
  });

  final String name;
  final String model;
  final String manufacturer;
  final Uri location;
  final Uri controlUrl;
  final String serviceType;
  final Uri? renderingControlUrl;
  final String? renderingControlType;

  String get host => controlUrl.host;

  Map<String, Object?> toJson() => {
    'name': name,
    'model': model,
    'manufacturer': manufacturer,
    'location': location.toString(),
    'controlUrl': controlUrl.toString(),
    'serviceType': serviceType,
    'renderingControlUrl': renderingControlUrl?.toString(),
    'renderingControlType': renderingControlType,
  };

  static CastDevice? fromJson(Map<String, Object?> json) {
    final control = Uri.tryParse(json['controlUrl'] as String? ?? '');
    if (control == null) return null;
    return CastDevice(
      name: json['name'] as String? ?? '',
      model: json['model'] as String? ?? '',
      manufacturer: json['manufacturer'] as String? ?? '',
      location:
          Uri.tryParse(json['location'] as String? ?? '') ?? control,
      controlUrl: control,
      serviceType:
          json['serviceType'] as String? ??
          'urn:schemas-upnp-org:service:AVTransport:1',
      renderingControlUrl: Uri.tryParse(
        json['renderingControlUrl'] as String? ?? '',
      ),
      renderingControlType: json['renderingControlType'] as String?,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CastDevice && other.controlUrl == controlUrl;

  @override
  int get hashCode => controlUrl.hashCode;

  @override
  String toString() => name;
}

/// Discovers DLNA renderers with SSDP and describes them with their UPnP
/// device description document.
class DlnaDiscovery {
  DlnaDiscovery({this.timeout = const Duration(seconds: 6)});

  final Duration timeout;

  Stream<CastDevice> discover({CastDevice? recent}) {
    final controller = StreamController<CastDevice>();
    unawaited(_run(controller, recent));
    return controller.stream;
  }

  Future<void> _run(
    StreamController<CastDevice> controller,
    CastDevice? recent,
  ) async {
    Timer? pumpTimer;
    Timer? finishTimer;
    final locations = <String>{};
    final seen = <String>{};
    final devices = <CastDevice>{};
    final resolving = <Future<void>>[];
    final sockets = <RawDatagramSocket>[];
    final listeners = <StreamSubscription<RawSocketEvent>>[];

    void publish(CastDevice device) {
      if (!controller.isClosed && devices.add(device)) controller.add(device);
    }

    if (recent != null) {
      const probeTimeout = Duration(seconds: 2);
      resolving.add(
        describeDevice(recent.location.toString(), timeout: probeTimeout)
            .timeout(probeTimeout, onTimeout: () => null)
            .then((device) {
              if (device != null && device == recent) publish(device);
            }),
      );
    }

    void collect(RawDatagramSocket socket) {
      listeners.add(
        socket.listen((event) {
          if (event != RawSocketEvent.read) return;
          while (true) {
            final datagram = socket.receive();
            if (datagram == null) break;
            final text = utf8.decode(datagram.data, allowMalformed: true);
            final upper = text.toUpperCase();
            if (!upper.startsWith('HTTP/1.1 200') &&
                !upper.startsWith('NOTIFY')) {
              continue;
            }
            final location = _headerValue(text, 'location');
            if (location == null || !location.startsWith('http')) continue;
            locations.add(location);
          }
        }),
      );
    }

    void search() {
      const multicast = '239.255.255.250';
      for (final target in [
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        if (Platform.isWindows) 'urn:schemas-upnp-org:service:AVTransport:1',
        'ssdp:all',
      ]) {
        final message =
            'M-SEARCH * HTTP/1.1\r\n'
            'HOST: $multicast:1900\r\n'
            'MAN: "ssdp:discover"\r\n'
            'MX: 2\r\n'
            'ST: $target\r\n'
            '\r\n';
        for (final socket in sockets) {
          try {
            socket.send(
              utf8.encode(message),
              InternetAddress(multicast),
              1900,
            );
          } catch (_) {
            // A missing multicast route must not stop the other probes.
          }
        }
      }
    }

    void pump() {
      if (controller.isClosed) return;
      for (final location in locations) {
        if (!seen.add(location)) continue;
        resolving.add(
          describeDevice(location)
              .then((device) {
                if (device != null) publish(device);
              })
              .catchError((Object _) {}),
        );
      }
    }

    Future<void> closeAll() async {
      for (final listener in listeners) {
        await listener.cancel();
      }
      for (final socket in sockets) {
        socket.close();
      }
    }

    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final multicast = InternetAddress('239.255.255.250');
      for (final interface in interfaces) {
        for (final address in interface.addresses.where(
          (candidate) =>
              candidate.type == InternetAddressType.IPv4 &&
              !candidate.isLoopback,
        )) {
          try {
            final socket = await RawDatagramSocket.bind(address, 0);
            socket.broadcastEnabled = true;
            try {
              if (Platform.isWindows) {
                // A local bind sets the source address; Windows can still
                // choose a different outgoing interface for multicast traffic.
                socket.setRawOption(
                  RawSocketOption(
                    RawSocketOption.levelIPv4,
                    RawSocketOption.IPv4MulticastInterface,
                    address.rawAddress,
                  ),
                );
                socket.multicastHops = 2;
              } else {
                socket.joinMulticast(multicast, interface);
              }
            } catch (_) {
              // Continue using the system's route if the option is unavailable.
            }
            sockets.add(socket);
            collect(socket);
          } catch (_) {
            // This interface may be down; the others still cover the LAN.
          }
        }
      }
      if (sockets.isEmpty) {
        final socket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          0,
        );
        socket.broadcastEnabled = true;
        sockets.add(socket);
        collect(socket);
      }

      search();
      final repeatA = Timer(const Duration(milliseconds: 400), search);
      final repeatB = Timer(const Duration(milliseconds: 1200), search);
      pumpTimer = Timer.periodic(
        const Duration(milliseconds: 200),
        (_) => pump(),
      );
      finishTimer = Timer(timeout, () async {
        repeatA.cancel();
        repeatB.cancel();
        pumpTimer?.cancel();
        await closeAll();
        pump();
        await Future.wait(resolving);
        if (!controller.isClosed) await controller.close();
      });
    } catch (error, stack) {
      pumpTimer?.cancel();
      finishTimer?.cancel();
      await closeAll();
      await Future.wait(resolving);
      if (!controller.isClosed) {
        controller.addError(error, stack);
        await controller.close();
      }
    }
  }

  static String? _headerValue(String text, String name) {
    for (final line in const LineSplitter().convert(text)) {
      final index = line.indexOf(':');
      if (index <= 0) continue;
      if (line.substring(0, index).trim().toLowerCase() == name) {
        return line.substring(index + 1).trim();
      }
    }
    return null;
  }
}

/// Fetches and parses one UPnP device description.
Future<CastDevice?> describeDevice(
  String location, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final request = await client.getUrl(Uri.parse(location));
    final response = await request.close().timeout(timeout);
    if (response.statusCode != 200) return null;
    final xml = await utf8.decoder.bind(response).join().timeout(timeout);
    return parseDeviceDescription(xml, location);
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Parses a UPnP description document. Exposed for tests.
CastDevice? parseDeviceDescription(String xml, String location) {
  final base = Uri.tryParse(location);
  if (base == null) return null;
  final services = _controlUrls(xml);
  final transportType = services.keys.firstWhere(
    (type) => type.contains('AVTransport'),
    orElse: () => '',
  );
  if (transportType.isEmpty) return null;
  final control = _resolveUri(base, services[transportType]!);
  if (control == null) return null;
  final renderingType = services.keys.firstWhere(
    (type) => type.contains('RenderingControl'),
    orElse: () => '',
  );
  final renderingControl = renderingType.isEmpty
      ? null
      : _resolveUri(base, services[renderingType]!);
  final name = _unescape(_tag(xml, 'friendlyName'))?.trim();
  return CastDevice(
    name: name == null || name.isEmpty ? base.host : name,
    model: _unescape(_tag(xml, 'modelName')) ?? '',
    manufacturer: _unescape(_tag(xml, 'manufacturer')) ?? '',
    location: base,
    controlUrl: control,
    serviceType: transportType,
    renderingControlUrl: renderingControl,
    renderingControlType: renderingType.isEmpty ? null : renderingType,
  );
}

Map<String, String> _controlUrls(String xml) {
  final result = <String, String>{};
  for (final match in RegExp(
    r'<service[\s>][\s\S]*?</service\s*>',
    caseSensitive: false,
  ).allMatches(xml)) {
    final block = match.group(0) ?? '';
    final type = _tag(block, 'serviceType')?.trim() ?? '';
    final control = _tag(block, 'controlURL')?.trim() ?? '';
    if (type.isNotEmpty && control.isNotEmpty) {
      result[type] = control;
    }
  }
  return result;
}

Uri? _resolveUri(Uri base, String value) {
  try {
    // Some TVs publish an underscore-prefixed URN as a relative HTTP path.
    // Mark it as relative so the colon isn't parsed as a URI scheme.
    final path = value.startsWith('_urn:') ? './$value' : value;
    return base.resolve(path);
  } catch (_) {
    return null;
  }
}

String? _tag(String xml, String tag) {
  final match = RegExp(
    '<\\s*$tag(?:\\s[^>]*)?>([\\s\\S]*?)<\\s*/\\s*$tag\\s*>',
    caseSensitive: false,
  ).firstMatch(xml);
  return match?.group(1);
}

String? _unescape(String? value) {
  if (value == null) return null;
  return value
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&#39;', "'")
      .replaceAllMapped(
        RegExp(r'&#(\d+);'),
        (match) => String.fromCharCode(int.parse(match.group(1)!)),
      )
      .replaceAllMapped(
        RegExp(r'&#x([0-9a-fA-F]+);'),
        (match) => String.fromCharCode(int.parse(match.group(1)!, radix: 16)),
      )
      .replaceAll('&amp;', '&');
}

String escapeXml(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

const _renderingService = 'urn:schemas-upnp-org:service:RenderingControl:1';

/// Issues AVTransport SOAP calls against a discovered renderer.
class DlnaController {
  DlnaController(this.device);

  final CastDevice device;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6);

  Future<void> setMedia({
    required String url,
    required String title,
    required String mime,
  }) => _action('SetAVTransportURI', {
    'InstanceID': '0',
    'CurrentURI': url,
    'CurrentURIMetaData': _metadata(title: title, url: url, mime: mime),
  });

  Future<void> play({Duration? from}) async {
    await _action('Play', {'InstanceID': '0', 'Speed': '1'});
    if (from != null && from > const Duration(seconds: 1)) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      try {
        await seek(from);
      } catch (_) {
        // Some renderers accept Play before they support seeking.
      }
    }
  }

  Future<void> pause() => _action('Pause', {'InstanceID': '0'});

  Future<void> stop() => _action('Stop', {'InstanceID': '0'});

  Future<void> seek(Duration position) => _action('Seek', {
    'InstanceID': '0',
    'Unit': 'REL_TIME',
    'Target': _clock(position),
  });

  Future<String> transportState() async {
    final body = await _action('GetTransportInfo', {'InstanceID': '0'});
    return _tag(body, 'CurrentTransportState')?.trim() ?? '';
  }

  Future<({Duration? position, Duration? duration})> positionInfo() async {
    final body = await _action('GetPositionInfo', {'InstanceID': '0'});
    return (
      position: _parseClock(_tag(body, 'RelTime')?.trim()),
      duration: _parseClock(_tag(body, 'TrackDuration')?.trim()),
    );
  }

  Future<Duration?> position() async => (await positionInfo()).position;

  Future<void> setVolume(int level) async {
    final url = device.renderingControlUrl;
    if (url == null) return;
    await _actionAt(url, _renderingService, 'SetVolume', {
      'InstanceID': '0',
      'Channel': 'Master',
      'DesiredVolume': '${level.clamp(0, 100)}',
    });
  }

  Future<int?> getVolume() async {
    final url = device.renderingControlUrl;
    if (url == null) return null;
    final body = await _actionAt(url, _renderingService, 'GetVolume', {
      'InstanceID': '0',
      'Channel': 'Master',
    });
    return int.tryParse(_tag(body, 'CurrentVolume')?.trim() ?? '');
  }

  Future<void> dispose() async => _client.close(force: true);

  Future<String> _action(String action, Map<String, String> arguments) =>
      _actionAt(device.controlUrl, device.serviceType, action, arguments);

  Future<String> _actionAt(
    Uri url,
    String service,
    String action,
    Map<String, String> arguments,
  ) async {
    final body =
        '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/" '
        'xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">'
        '<s:Body><u:$action xmlns:u="${escapeXml(service)}">'
        '${arguments.entries.map((entry) => '<${entry.key}>${escapeXml(entry.value)}</${entry.key}>').join()}'
        '</u:$action></s:Body></s:Envelope>';
    final request = await _client.postUrl(url);
    request.headers.set(
      HttpHeaders.contentTypeHeader,
      'text/xml; charset="utf-8"',
    );
    request.headers.set('SOAPACTION', '"$service#$action"');
    final bytes = utf8.encode(body);
    request.headers.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close().timeout(
      const Duration(seconds: 8),
    );
    final text = await utf8.decoder.bind(response).join().timeout(
      const Duration(seconds: 8),
    );
    if (response.statusCode != 200) {
      final description =
          _unescape(_tag(text, 'errorDescription'))?.trim() ??
          'HTTP ${response.statusCode}';
      throw StateError(description);
    }
    return text;
  }

  static String _metadata({
    required String title,
    required String url,
    required String mime,
  }) =>
      '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
      '<item id="0" parentID="-1" restricted="1">'
      '<dc:title>${escapeXml(title)}</dc:title>'
      '<upnp:class>object.item.videoItem</upnp:class>'
      '<res protocolInfo="http-get:*:${escapeXml(mime)}:*">${escapeXml(url)}</res>'
      '</item></DIDL-Lite>';

  static String _clock(Duration value) {
    final seconds = value.inSeconds.clamp(0, 24 * 60 * 60);
    final hours = (seconds ~/ 3600).toString().padLeft(2, '0');
    final minutes = ((seconds % 3600) ~/ 60).toString().padLeft(2, '0');
    final rest = (seconds % 60).toString().padLeft(2, '0');
    return '$hours:$minutes:$rest';
  }

  static Duration? _parseClock(String? value) {
    if (value == null || value.isEmpty) return null;
    final parts = value.split(':');
    if (parts.length != 3) return null;
    final hours = int.tryParse(parts[0]);
    final minutes = int.tryParse(parts[1]);
    final seconds = double.tryParse(parts[2]);
    if (hours == null || minutes == null || seconds == null) return null;
    return Duration(
      hours: hours,
      minutes: minutes,
      seconds: seconds.floor(),
    );
  }
}

Future<bool> _readPaused(DlnaController controller, bool fallback) async {
  try {
    return switch (await controller.transportState()) {
      'PAUSED_PLAYBACK' => true,
      'PLAYING' => false,
      _ => fallback,
    };
  } catch (_) {
    return fallback;
  }
}

Future<void> _releaseCastDevice(
  DlnaController controller,
  CastServer server, {
  required bool stop,
}) async {
  if (stop) {
    try {
      await controller.stop();
    } catch (_) {
      // A disconnected renderer cannot acknowledge Stop.
    }
  }
  await controller.dispose();
  try {
    await server.close();
  } catch (_) {
    // A failed cleanup must not undo the active device selection.
  }
}

enum WebCastMode { original, direct }

Uri? _webMediaUri(String media) {
  final uri = Uri.tryParse(media);
  return uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty
      ? uri
      : null;
}

String? _directMediaUrl(String media, String page) {
  final pageHost = Uri.tryParse(page)?.host.toLowerCase() ?? '';
  const relayOnlySites = ['bilibili.com', 'douyin.com', 'iesdouyin.com'];
  // These sources can require the browser headers supplied by the relay.
  if (relayOnlySites.any(
    (site) => pageHost == site || pageHost.endsWith('.$site'),
  )) {
    return null;
  }
  final uri = _webMediaUri(media);
  if (uri == null ||
      uri.host == 'localhost' ||
      InternetAddress.tryParse(uri.host)?.isLoopback == true) {
    return null;
  }
  return uri.toString();
}

/// One active cast: the local media server plus the renderer session.
class CastSession extends ChangeNotifier {
  CastSession._(
    this._controller,
    this._server, {
    required String media,
    required String page,
    required String title,
    required Duration? position,
    required bool webVideo,
    Future<void> Function()? disposeMedia,
    VideoPlaylist? playlist,
    int Function(String)? resumePosition,
    void Function(String, int)? savePosition,
  }) : _playlist = playlist,
       _media = media,
       _title = title,
       _lastPosition = position,
       _webMode = webVideo ? WebCastMode.original : null,
       _directUrl = webVideo ? _directMediaUrl(media, page) : null,
       _disposeMedia = disposeMedia,
       _resumePosition = resumePosition,
       _savePosition = savePosition {
    if (playlist != null) {
      _endWatch = Timer.periodic(const Duration(seconds: 2), (_) {
        unawaited(_checkEnd());
      });
    }
  }

  DlnaController _controller;
  CastServer _server;
  String? _mime;
  VideoPlaylist? _playlist;
  final int Function(String)? _resumePosition;
  final void Function(String, int)? _savePosition;
  final Future<void> Function()? _disposeMedia;
  final String? _directUrl;
  WebCastMode? _webMode;
  Future<CastVideoFormat?>? _videoFormat;
  String _media;
  String _title;
  Duration? _lastPosition;
  Duration? _lastDuration;
  String? _lastTransport;
  Timer? _endWatch;
  Future<void>? _pendingChange;
  bool _closing = false;
  bool _checkingEnd = false;
  bool _sawPlayback = false;
  int _endChecks = 0;
  bool _handledEnd = false;
  String? _playlistError;

  CastDevice get device => _controller.device;
  String get mediaUrl => _webMode == WebCastMode.direct ? _directUrl! : _server.playUrl;
  String get media => _media;
  String get title => _title;
  bool get active => !_closing;
  bool get switching => _pendingChange != null;
  VideoPlaylist? get playlist => _playlist;
  String? get playlistError => _playlistError;
  WebCastMode? get webMode => _webMode;
  bool get canDirectCast => _directUrl != null;

  Future<CastVideoFormat?> get videoFormat {
    final remote = _webMediaUri(_media) != null;
    return _videoFormat ??= probeCastVideo(
      remote ? _server.inspectionUrl : _media,
      remote: remote,
    );
  }

  Future<void> pause() async {
    await _controller.pause();
    _lastTransport = 'PAUSED_PLAYBACK';
  }

  Future<void> resume() async {
    await _controller.play();
    _lastTransport = 'PLAYING';
    _handledEnd = false;
    _endChecks = 0;
  }

  Future<void> seek(Duration position) async {
    final server = _server;
    final mode = _webMode;
    await _controller.seek(position);
    if (identical(server, _server) && mode == _webMode && !switching) {
      _lastPosition = position;
    }
  }

  Future<void> setVolume(int level) => _controller.setVolume(level);

  Future<int?> getVolume() => _controller.getVolume();

  Future<({Duration? position, Duration? duration})> positionInfo() async {
    final server = _server;
    final mode = _webMode;
    final info = await _controller.positionInfo();
    if (identical(server, _server) && mode == _webMode && !switching) {
      if (info.position case final position?
          when position > Duration.zero || _lastPosition == null) {
        _lastPosition = position;
      }
      if (info.duration case final duration? when duration > Duration.zero) {
        _lastDuration = duration;
      }
    }
    return info;
  }

  Future<String> transportState() async {
    final server = _server;
    final mode = _webMode;
    final state = await _controller.transportState();
    if (identical(server, _server) && mode == _webMode && !switching) {
      _lastTransport = state;
    }
    return state;
  }

  Future<Duration?> position() => _controller.position();

  Future<void> refreshPlaylist() async {
    final previous = _playlist;
    if (!active || switching || previous == null) return;
    final server = _server;
    final refreshed = await VideoPlaylist.load(_media);
    if (!active ||
        switching ||
        !identical(server, _server) ||
        refreshed == null ||
        listEquals(previous.items, refreshed.items))
      return;
    _playlist = refreshed..setMode(previous.mode);
    notifyListeners();
  }

  void setPlaylistMode(VideoPlaylistMode mode) {
    if (!active || switching || _playlist == null) return;
    _playlist!.setMode(mode);
    notifyListeners();
  }

  Future<void> playPlaylistItem(int index) => _changeEpisode(index);

  Future<void> _changeEpisode(int index, {bool naturalEnd = false}) async {
    final list = playlist;
    if (!active ||
        switching ||
        list == null ||
        index < 0 ||
        index >= list.items.length ||
        (!naturalEnd && index == list.currentIndex)) {
      return;
    }
    final change = Completer<void>();
    _pendingChange = change.future;
    _playlistError = null;
    notifyListeners();
    CastServer? next;
    final previous = _server;
    var changingRenderer = false;
    try {
      final item = list.items[index];
      if (!await File(item.path).exists()) {
        throw const FileSystemException('视频文件不存在');
      }
      final previousPosition = naturalEnd ? null : await _readPosition();
      next = await CastServer.start(
        media: item.path,
        page: '',
        title: item.name,
        host: device.host,
      );
      final resume = naturalEnd && index == list.currentIndex
          ? Duration.zero
          : Duration(milliseconds: _resumePosition?.call(item.path) ?? 0);
      changingRenderer = true;
      await _setMedia(next, item.name);
      await _controller.play(from: resume);
      if (previousPosition != null)
        _savePosition?.call(_media, previousPosition.inMilliseconds);
      _server = next;
      next = null;
      _media = item.path;
      _videoFormat = null;
      _title = item.name;
      _mime = null;
      list.currentIndex = index;
      _lastPosition = resume;
      _lastDuration = null;
      _lastTransport = null;
      _endChecks = 0;
      _sawPlayback = false;
      _handledEnd = false;
      try {
        await previous.close();
      } catch (_) {
        // The TV already switched to the new source.
      }
    } catch (_) {
      if (changingRenderer && next != null && !naturalEnd) {
        try {
          await _setMedia(previous, _title, mime: _mime);
          await _controller.play(from: _lastPosition);
          if (_lastTransport == 'PAUSED_PLAYBACK') await _controller.pause();
        } catch (_) {
          // The original source remains available for another attempt.
        }
      }
      _playlistError = naturalEnd ? '无法自动切换视频，请手动选择' : '无法切换视频，请重试';
      rethrow;
    } finally {
      try {
        await next?.close();
      } finally {
        _pendingChange = null;
        change.complete();
        notifyListeners();
      }
    }
  }

  Future<void> setWebMode(WebCastMode mode) async {
    if (_webMode == null || _webMode == mode) return;
    if (!active || switching || (mode == WebCastMode.direct && !canDirectCast)) {
      throw StateError('当前视频无法切换投屏模式');
    }
    final change = Completer<void>();
    _pendingChange = change.future;
    notifyListeners();
    try {
      final controller = _controller;
      final previousUrl = mediaUrl;
      final nextUrl = mode == WebCastMode.direct ? _directUrl! : _server.playUrl;
      final (position, paused) = await (
        _readPosition(),
        _readPaused(controller, _lastTransport == 'PAUSED_PLAYBACK'),
      ).wait;
      if (!active) return;
      try {
        await _playAddress(controller, nextUrl, position, paused);
      } catch (_) {
        try {
          await _playAddress(controller, previousUrl, position, paused);
        } catch (_) {
          // The previous source remains available for another attempt.
        }
        rethrow;
      }
      _webMode = mode;
      _lastPosition = position;
      _lastTransport = paused ? 'PAUSED_PLAYBACK' : 'PLAYING';
    } finally {
      _pendingChange = null;
      change.complete();
      notifyListeners();
    }
  }

  Future<void> _playAddress(
    DlnaController controller,
    String url,
    Duration? position,
    bool paused,
  ) async {
    await controller.setMedia(url: url, title: title, mime: _mediaMime);
    await controller.play(from: position);
    if (paused) await controller.pause();
  }

  String get _mediaMime =>
      _mime ?? CastServer.contentTypeFor(CastManager._nameOf(_server.playUrl));

  Future<void> _switchDevice(CastDevice device) async {
    if (switching) throw StateError('正在切换投屏，请稍后重试');
    final change = Completer<void>();
    _pendingChange = change.future;
    notifyListeners();
    final previousController = _controller;
    final previousServer = _server;
    try {
      final (position, paused) = await (
        _readPosition(),
        _readPaused(previousController, _lastTransport == 'PAUSED_PLAYBACK'),
      ).wait;
      final server = await previousServer.forDevice(device.host);
      final controller = DlnaController(device);
      final url = _webMode == WebCastMode.direct ? _directUrl! : server.playUrl;
      var accepted = false;
      try {
        await controller.setMedia(
          url: url,
          title: title,
          mime: _mediaMime,
        );
        accepted = true;
        await controller.play(from: position);
        if (paused) await controller.pause();
      } catch (_) {
        await _releaseCastDevice(controller, server, stop: accepted);
        rethrow;
      }

      _controller = controller;
      _server = server;
      _lastPosition = position;
      _lastTransport = paused ? 'PAUSED_PLAYBACK' : 'PLAYING';
      _endChecks = 0;
      _sawPlayback = false;
      _handledEnd = false;
      await _releaseCastDevice(previousController, previousServer, stop: true);
    } finally {
      _pendingChange = null;
      change.complete();
      notifyListeners();
    }
  }

  Future<void> _checkEnd() async {
    if (!active || switching || _checkingEnd) return;
    _checkingEnd = true;
    final server = _server;
    try {
      final state = await transportState();
      if (!active || switching || !identical(server, _server)) return;
      if (state != 'STOPPED') {
        _endChecks = 0;
        if (state == 'PLAYING') {
          _sawPlayback = true;
          _handledEnd = false;
          await positionInfo();
        }
        return;
      }
      final position = _lastPosition;
      final duration = _lastDuration;
      // Some TVs report STOPPED after a manual stop or reset the clock to zero.
      // Advance only after playback was observed near the end of the file.
      if (!_sawPlayback ||
          _handledEnd ||
          position == null ||
          duration == null ||
          position <= Duration.zero ||
          position < duration - const Duration(seconds: 5) ||
          ++_endChecks < 2) {
        return;
      }
      _handledEnd = true;
      _lastPosition = Duration.zero;
      _savePosition?.call(_media, 0);
      if (playlist?.nextOnEnd case final next?) {
        await _changeEpisode(next, naturalEnd: true);
      }
    } catch (_) {
      _endChecks = 0;
    } finally {
      _checkingEnd = false;
    }
  }

  Future<void> _setMedia(CastServer server, String title, {String? mime}) =>
      _controller.setMedia(
        url: server.playUrl,
        title: title,
        mime: mime ?? CastServer.contentTypeFor(
          Uri.parse(server.playUrl).pathSegments.last,
        ),
      );

  Future<Duration?> _readPosition() async {
    if (_handledEnd) return _lastPosition;
    try {
      final position = await _controller.position();
      if (position != null &&
          (position > Duration.zero || _lastPosition == null)) {
        return _lastPosition = position;
      }
    } catch (_) {
      // A renderer may stop reporting its final playback time.
    }
    return _lastPosition;
  }

  Future<Duration?> _finish({required bool readPosition}) async {
    _closing = true;
    _endWatch?.cancel();
    notifyListeners();
    await _pendingChange;
    final position = readPosition || playlist != null
        ? await _readPosition()
        : null;
    try {
      await _controller.stop();
    } catch (_) {
      // The TV may already be offline or playing something else.
    }
    await _controller.dispose();
    try {
      await _server.close();
    } finally {
      await _disposeMedia?.call();
    }
    if (position != null) _savePosition?.call(_media, position.inMilliseconds);
    return position;
  }
}

/// Owns the current cast so the toolbar and the in-page button share it.
class CastManager {
  CastManager._();

  static final CastManager instance = CastManager._();

  CastSession? _session;
  CastSession? get session => _session;
  Future<void> _lifecycle = Future.value();

  Future<T> _changeSession<T>(Future<T> Function() change) {
    final pending = _lifecycle.then((_) => change());
    _lifecycle = pending.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return pending;
  }

  /// The most recently used device, persisted across launches.
  CastDevice? get lastDevice {
    try {
      final file = _castDeviceFile();
      if (!file.existsSync()) return null;
      final data = jsonDecode(file.readAsStringSync());
      final device = CastDevice.fromJson(Map<String, Object?>.from(data as Map));
      return device != null && !_isLocalOnly(device) ? device : null;
    } catch (_) {
      return null;
    }
  }

  Future<CastSession> start({
    required CastDevice device,
    required String media,
    required String page,
    required String title,
    Duration? position,
    String? mime,
    Map<String, String> upstreamHeaders = const {},
    String? upstreamProxy,
    Future<void> Function()? disposeMedia,
    bool webVideo = false,
    VideoPlaylist? playlist,
    int Function(String path)? resumePosition,
    void Function(String path, int positionMs)? savePosition,
  }) => _changeSession(() async {
    final server = await CastServer.start(
      media: media,
      page: page,
      title: title,
      host: device.host,
      mime: mime,
      upstreamHeaders: upstreamHeaders,
      upstreamProxy: upstreamProxy,
    );
    final controller = DlnaController(device);
    try {
      final previous = _session;
      if (previous != null) {
        _session = null;
        await previous._finish(readPosition: false);
      }
      await controller.setMedia(
        url: server.playUrl,
        title: title,
        mime: mime ?? CastServer.contentTypeFor(_nameOf(server.playUrl)),
      );
      await controller.play(from: position);
    } catch (error) {
      await controller.dispose();
      await server.close();
      rethrow;
    }
    final session = CastSession._(
      controller,
      server,
      media: media,
      page: page,
      title: title,
      position: position,
      disposeMedia: disposeMedia,
      webVideo: webVideo,
      playlist: playlist,
      resumePosition: resumePosition,
      savePosition: savePosition,
    ).._mime = mime;
    _session = session;
    unawaited(_saveDevice(device));
    return session;
  });

  Future<void> switchDevice({
    required CastSession expected,
    required CastDevice device,
  }) => _changeSession(() async {
    if (!identical(_session, expected) || !expected.active) {
      throw StateError('投屏已结束');
    }
    if (expected.device == device) return;
    await expected._switchDevice(device);
    unawaited(_saveDevice(device));
  });

  /// Stops the current cast, returning the TV position at the moment it
  /// stopped (best effort) so the caller can resume local playback there.
  Future<Duration?> stop({CastSession? expected}) => _changeSession(() async {
    final session = _session;
    if (session == null ||
        (expected != null && !identical(session, expected))) {
      return null;
    }
    _session = null;
    return session._finish(readPosition: true);
  });

  Future<void> _saveDevice(CastDevice device) async {
    if (_isLocalOnly(device)) return;
    try {
      final file = _castDeviceFile();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(device.toJson()));
    } catch (_) {
      // Persistence is best-effort.
    }
  }

  static bool _isLocalOnly(CastDevice device) =>
      Platform.isWindows &&
      (device.host == 'localhost' ||
          InternetAddress.tryParse(device.host)?.isLoopback == true);

  static File _castDeviceFile() {
    final local = Platform.environment['LOCALAPPDATA'];
    final base = local == null
        ? Directory.systemTemp
        : Directory('$local${Platform.pathSeparator}ClearDownload');
    return File('${base.path}${Platform.pathSeparator}cast-device.json');
  }

  static String _nameOf(String url) => Uri.parse(url).pathSegments.last;
}
