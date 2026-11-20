import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cast_server.dart';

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

  Stream<CastDevice> discover() {
    final controller = StreamController<CastDevice>();
    unawaited(_run(controller));
    return controller.stream;
  }

  Future<void> _run(StreamController<CastDevice> controller) async {
    Timer? pumpTimer;
    Timer? finishTimer;
    final locations = <String>{};
    final seen = <String>{};
    final resolving = <Future<void>>[];
    final sockets = <RawDatagramSocket>[];
    final listeners = <StreamSubscription<RawSocketEvent>>[];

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
      for (final target in const [
        'urn:schemas-upnp-org:device:MediaRenderer:1',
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
                if (device != null && !controller.isClosed) {
                  controller.add(device);
                }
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
              socket.joinMulticast(multicast, interface);
            } catch (_) {
              // Notifications are best-effort; M-SEARCH replies are unicast.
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
    if (response.statusCode != 200) {
      await response.drain<void>();
      return null;
    }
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
    return base.resolve(value);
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
      await seek(from);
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

/// One active cast: the local media server plus the renderer session.
class CastSession {
  CastSession._(this.device, this._controller, this._server);

  final CastDevice device;
  final DlnaController _controller;
  final CastServer _server;

  String get mediaUrl => _server.playUrl;

  Future<void> pause() => _controller.pause();

  Future<void> resume() => _controller.play();

  Future<void> seek(Duration position) => _controller.seek(position);

  Future<void> setVolume(int level) => _controller.setVolume(level);

  Future<int?> getVolume() => _controller.getVolume();

  Future<({Duration? position, Duration? duration})> positionInfo() =>
      _controller.positionInfo();

  Future<String> transportState() => _controller.transportState();

  Future<Duration?> position() => _controller.position();

  Future<void> stop() async {
    try {
      await _controller.stop();
    } catch (_) {
      // The TV may already be offline or playing something else.
    }
    await _controller.dispose();
    await _server.close();
  }
}

/// Owns the current cast so the toolbar and the in-page button share it.
class CastManager {
  CastManager._();

  static final CastManager instance = CastManager._();

  CastSession? _session;
  CastSession? get session => _session;

  /// The most recently used device, persisted across launches.
  CastDevice? get lastDevice {
    try {
      final file = _castDeviceFile();
      if (!file.existsSync()) return null;
      final data = jsonDecode(file.readAsStringSync());
      return CastDevice.fromJson(Map<String, Object?>.from(data as Map));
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
  }) async {
    await stop();
    final server = await CastServer.start(
      media: media,
      page: page,
      title: title,
      host: device.host,
    );
    final controller = DlnaController(device);
    try {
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
    final session = CastSession._(device, controller, server);
    _session = session;
    unawaited(_saveDevice(device));
    return session;
  }

  /// Stops the current cast, returning the TV position at the moment it
  /// stopped (best effort) so the caller can resume local playback there.
  Future<Duration?> stop() async {
    final session = _session;
    _session = null;
    if (session == null) return null;
    Duration? position;
    try {
      position = await session.position();
    } catch (_) {
      // Reading the position must not block stopping.
    }
    await session.stop();
    return position;
  }

  Future<void> _saveDevice(CastDevice device) async {
    try {
      final file = _castDeviceFile();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(device.toJson()));
    } catch (_) {
      // Persistence is best-effort.
    }
  }

  static File _castDeviceFile() {
    final local = Platform.environment['LOCALAPPDATA'];
    final base = local == null
        ? Directory.systemTemp
        : Directory('$local${Platform.pathSeparator}ClearDownload');
    return File('${base.path}${Platform.pathSeparator}cast-device.json');
  }

  static String _nameOf(String url) => Uri.parse(url).pathSegments.last;
}
