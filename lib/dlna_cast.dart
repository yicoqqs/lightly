import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:flutter/foundation.dart';

import 'cast_preparation.dart';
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
    this.udn,
    this.connectionUrl,
    this.connectionType,
    this.renderingControlUrl,
    this.renderingControlType,
  });

  final String name;
  final String model;
  final String manufacturer;
  final Uri location;
  final Uri controlUrl;
  final String serviceType;
  final String? udn;
  final Uri? connectionUrl;
  final String? connectionType;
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
    if (udn != null) 'udn': udn,
    if (connectionUrl != null) 'connectionUrl': connectionUrl.toString(),
    if (connectionType != null) 'connectionType': connectionType,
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
      udn: json['udn'] as String?,
      connectionUrl: switch (json['connectionUrl']) {
        String url when url.isNotEmpty => Uri.tryParse(url),
        _ => null,
      },
      connectionType: json['connectionType'] as String?,
      renderingControlUrl: switch (json['renderingControlUrl']) {
        String url when url.isNotEmpty => Uri.tryParse(url),
        _ => null,
      },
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
  final connection = services.keys.where((type) => type.contains('ConnectionManager')).firstOrNull;
  final name = _unescape(_tag(xml, 'friendlyName'))?.trim();
  return CastDevice(
    name: name == null || name.isEmpty ? base.host : name,
    udn: _unescape(_tag(xml, 'UDN'))?.trim(),
    model: _unescape(_tag(xml, 'modelName')) ?? '',
    manufacturer: _unescape(_tag(xml, 'manufacturer')) ?? '',
    location: base,
    controlUrl: control,
    serviceType: transportType,
    connectionType: connection,
    connectionUrl: connection == null ? null : _resolveUri(base, services[connection]!),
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
  const prefix = r'(?:[\w.-]+:)?';
  final match = RegExp(
    '<\\s*$prefix$tag(?:\\s[^>]*)?>([\\s\\S]*?)<\\s*/\\s*$prefix$tag\\s*>',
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

enum CastPlaybackSpeed {
  slower(0.75, '3/4'),
  normal(1, '1'),
  faster(1.25, '5/4'),
  fast(1.5, '3/2'),
  doubleSpeed(2, '2');

  const CastPlaybackSpeed(this.rate, this._transportValue);

  final double rate;
  final String _transportValue;

  String get label => rate == rate.toInt() ? '${rate.toInt()}×' : '$rate×';
}

typedef CastPlaybackSettings = ({CastPlaybackSpeed speed, int? volume});

class CastPlaybackSpeedUnsupported implements Exception {
  const CastPlaybackSpeedUnsupported();
}

class _DlnaCommandRejected extends StateError {
  _DlnaCommandRejected(super.message, this.code);

  final int? code;
}

class CastTranscodeFailed extends StateError {
  CastTranscodeFailed(super.message);
}

class _CastPositionNotConfirmed implements Exception {
  const _CastPositionNotConfirmed();
}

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
    String dlnaFeatures = '*',
    Duration? duration,
  }) => _action('SetAVTransportURI', {
    'InstanceID': '0',
    'CurrentURI': url,
    'CurrentURIMetaData': _metadata(
      title: title,
      url: url,
      mime: mime,
      dlnaFeatures: dlnaFeatures,
      duration: duration,
    ),
  });

  Future<void> setServerMedia(CastServer server, String title) => setMedia(
    url: server.playUrl,
    title: title,
    mime: server.contentType,
    dlnaFeatures: server.dlnaFeatures,
    duration: server.resourceDuration,
  );

  Future<void> play({
    Duration? from,
    CastPlaybackSpeed speed = CastPlaybackSpeed.normal,
  }) async {
    try {
      await _action('Play', {'InstanceID': '0', 'Speed': speed._transportValue});
    } on _DlnaCommandRejected {
      if (speed == CastPlaybackSpeed.normal) rethrow;
      // Some TVs return a generic fault instead of the speed-specific code.
      throw const CastPlaybackSpeedUnsupported();
    }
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

  Future<Duration?> _seekAndReadPosition(
    Duration position, {
    Uri? expectedTrack,
    Duration? previousPosition,
    CastPreparation? preparation,
  }) async {
    final target = Duration(seconds: position.inSeconds);
    try {
      preparation?.check();
      await seek(target);
      for (var attempt = 0; attempt < 4; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 350));
        }
        preparation?.check();
        final info = await positionInfo();
        preparation?.check();
        final track = info.track;
        if (expectedTrack != null &&
            track != null &&
            track.hasScheme &&
            track.path != expectedTrack.path) {
          continue;
        }
        final actual = info.position;
        if (actual != null &&
            (target == Duration.zero || actual > Duration.zero) &&
            (target.inSeconds == previousPosition?.inSeconds ||
                actual != previousPosition) &&
            (actual - target).abs() <= const Duration(seconds: 2)) {
          return actual;
        }
      }
    } on _DlnaCommandRejected {
      // The local video can be restarted with a stream starting near the target.
    }
    return null;
  }

  Future<Duration> _confirmStartPosition(
    CastServer server,
    Duration position, {
    bool retryWhileLoading = false,
    CastPreparation? preparation,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 700));
    preparation?.check();
    final track = Uri.parse(server.playUrl);
    var actual = await _seekAndReadPosition(
      position, expectedTrack: track, preparation: preparation,
    );
    if (actual == null && retryWhileLoading) {
      await Future<void>.delayed(const Duration(milliseconds: 350));
      preparation?.check();
      actual = await _seekAndReadPosition(
        position, expectedTrack: track, preparation: preparation,
      );
    }
    if (actual == null) throw const _CastPositionNotConfirmed();
    return actual;
  }

  Future<String> transportState() async {
    final body = await _action('GetTransportInfo', {'InstanceID': '0'});
    return _tag(body, 'CurrentTransportState')?.trim() ?? '';
  }

  Future<double?> _reportedPlaybackRate() async {
    try {
      final body = await _action('GetTransportInfo', {'InstanceID': '0'});
      final parts = _tag(body, 'CurrentSpeed')?.trim().split('/');
      if (parts == null || parts.length > 2) return null;
      final numerator = double.tryParse(parts.first);
      final denominator = parts.length == 1 ? 1 : double.tryParse(parts.last);
      if (numerator == null || denominator == null || denominator == 0) {
        return null;
      }
      final rate = numerator / denominator;
      return rate.isFinite && rate > 0 ? rate : null;
    } catch (_) {
      // Some renderers accept Play without reporting the current speed.
      return null;
    }
  }

  Future<void> _verifyPlaybackSpeed(CastPlaybackSpeed speed) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final rate = await _reportedPlaybackRate();
      if (rate == speed.rate ||
          (rate == null && speed == CastPlaybackSpeed.normal)) {
        return;
      }
      if (rate == null || attempt == 1) break;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw const CastPlaybackSpeedUnsupported();
  }

  Future<({Duration? position, Duration? duration, Uri? track})>
  positionInfo() async {
    final body = await _action('GetPositionInfo', {'InstanceID': '0'});
    return (
      position: _parseClock(_tag(body, 'RelTime')?.trim()) ??
          _parseClock(_tag(body, 'AbsTime')?.trim()),
      duration: _parseClock(_tag(body, 'TrackDuration')?.trim()),
      track: Uri.tryParse(_unescape(_tag(body, 'TrackURI'))?.trim() ?? ''),
    );
  }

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
    // Some renderers close the socket after replying without advertising it.
    // Do not reuse that connection for the next AVTransport command.
    request.persistentConnection = false;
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
    final code = int.tryParse(_tag(text, 'errorCode')?.trim() ?? '');
    if (response.statusCode != 200 || code != null) {
      final description =
          _unescape(_tag(text, 'errorDescription'))?.trim() ??
          'HTTP ${response.statusCode}';
      throw _DlnaCommandRejected(description, code);
    }
    return text;
  }

  static String _metadata({
    required String title,
    required String url,
    required String mime,
    required String dlnaFeatures,
    required Duration? duration,
  }) =>
      '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
      '<item id="0" parentID="-1" restricted="1">'
      '<dc:title>${escapeXml(title)}</dc:title>'
      '<upnp:class>object.item.videoItem</upnp:class>'
      '<res protocolInfo="http-get:*:${escapeXml(mime)}:${escapeXml(dlnaFeatures)}"'
      '${duration == null ? '' : ' duration="${_metadataDuration(duration)}"'}>'
      '${escapeXml(url)}</res>'
      '</item></DIDL-Lite>';

  static String _metadataDuration(Duration duration) =>
      '${_clock(duration)}.${(duration.inMilliseconds % 1000).toString().padLeft(3, '0')}';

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
    if (hours == null ||
        minutes == null ||
        seconds == null ||
        !seconds.isFinite ||
        hours < 0 ||
        minutes < 0 ||
        seconds < 0) {
      return null;
    }
    return Duration(
      hours: hours,
      minutes: minutes,
      milliseconds: (seconds * 1000).round(),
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

/// Only events observed on the renderer. User-initiated Stop has its own flow.
enum CastEndReason { completed, stopped, replaced, disconnected, nextUnavailable }

typedef CastDiagnostics = ({
  String transport,
  int consecutiveFailures,
  DateTime? lastResponse,
  bool reconnecting,
  int? latencyMs,
});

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

typedef CastPositionInfo = ({
  Duration? position,
  Duration? duration,
  Duration? televisionPosition,
  Duration? televisionDuration,
  bool estimated,
});

Duration _encoderStart(Duration position, Duration? duration) {
  if (duration == null || position < duration) return position;
  // Leave time for the encoder to produce at least one frame.
  const tail = Duration(seconds: 1);
  return duration > tail ? duration - tail : Duration.zero;
}

class _CastStreamClock {
  final _playingTime = Stopwatch();
  Duration _anchor = Duration.zero;
  double _rate = 1;

  Duration get position => _anchor + Duration(
    milliseconds: (_playingTime.elapsed.inSeconds * _rate * 1000).round(),
  );

  void anchor(Duration position) {
    _anchor = position;
    _playingTime.reset();
  }

  void setRate(double rate) {
    if (rate == _rate) return;
    anchor(position);
    _rate = rate;
  }

  void setPlaying(bool playing) {
    if (playing) {
      _playingTime.start();
    } else {
      _playingTime.stop();
    }
  }
}

// The remote, playlist and checkpoint timers often fire in the same frame.
// Share only periodic reads. Commands and the final checkpoint read directly.
class _PollReading<T> {
  Future<T>? _reading;
  final _age = clock.stopwatch();

  Future<T> read(Future<T> Function() query) {
    final pending = _reading;
    if (pending != null && (!_age.isRunning || _age.elapsedMilliseconds < 400)) {
      return pending;
    }
    _age
      ..stop()
      ..reset();
    return _reading = query().whenComplete(_age.start);
  }
}

class _CastPoll {
  final position = _PollReading<CastPositionInfo>();
  final transport = _PollReading<String>();
  final volume = _PollReading<int?>();
}

extension CastSessionPolling on CastSession {
  static final _readings = Expando<_CastPoll>();
  _CastPoll get _poll => _readings[this] ??= _CastPoll();

  Future<CastPositionInfo> pollPosition() => _poll.position.read(positionInfo);
  Future<String> pollTransport() => _poll.transport.read(transportState);
  Future<int?> pollVolume() => _poll.volume.read(getVolume);

  void invalidatePoll() => _readings[this] = null;
}

enum CastHdrMode {
  auto('自动'), native('原生 HDR'), sdr('HDR 转 SDR');

  const CastHdrMode(this.label);
  final String label;
}

// Only use explicit renderer declarations. HEVC support alone says nothing
// about the display, and an omitted capability is not a negative answer.
class _HdrPolicy {
  _HdrPolicy(this.device) {
    try {
      final values = jsonDecode(_file.readAsStringSync());
      if (values is Map) {
        mode = CastHdrMode.values.where((m) => m.name == values[_key]).firstOrNull ?? mode;
      }
    } on IOException {
      // First run or unavailable profile.
    } on FormatException {
      // Keep automatic mode for malformed preferences.
    }
  }

  final CastDevice device;
  CastHdrMode mode = CastHdrMode.auto;
  String? _sink;
  String get _key => device.udn?.trim().isNotEmpty == true
      ? device.udn!.trim() : '${device.host}/${device.model}';
  File get _file => CastManager.instance.hdrPreferencesForTest ??
      File.fromUri(CastManager._castDeviceFile().parent.uri.resolve('cast-hdr.json'));

  void save() {
    try {
      final file = _file;
      file.parent.createSync(recursive: true);
      final values = file.existsSync() ? jsonDecode(file.readAsStringSync()) : {};
      if (values is! Map) return;
      values[_key] = mode.name;
      final temp = File('${file.path}.$pid.tmp');
      temp.writeAsStringSync(jsonEncode(values), flush: true);
      temp.renameSync(file.path);
    } on IOException {
      // A profile write failure must not interrupt playback.
    } on FormatException {
      // Leave unreadable preferences intact.
    }
  }

  Future<bool> convert(CastHdr hdr) async {
    if (_sink == null) {
      _sink = '';
      final url = device.connectionUrl;
      final type = device.connectionType;
      if (url != null && url.host == device.host && type != null) {
        final controller = DlnaController(device);
        try {
          final body = await controller._actionAt(url, type, 'GetProtocolInfo', {})
              .timeout(const Duration(milliseconds: 1200));
          _sink = _unescape(_tag(body, 'Sink'))?.toUpperCase() ?? '';
        } catch (_) {
          // Optional service, frequently missing on TV boxes.
        } finally {
          await controller.dispose();
        }
      }
    }
    return forceSdr;
  }

  bool get forceSdr {
    if (mode != CastHdrMode.auto) return mode == CastHdrMode.sdr;
    final sink = _sink ?? '';
    return RegExp(r'\bSDR[ _-]ONLY\b|\bHDR=(?:0|FALSE)\b').hasMatch(sink) &&
        !RegExp(r'HDR10|HLG|SMPTE2084').hasMatch(sink);
  }

  bool preserve(CastHdr? hdr) => mode == CastHdrMode.native ||
      (mode == CastHdrMode.auto && (hdr == CastHdr.hlg
          ? (_sink ?? '').contains('HLG')
          : RegExp(r'HDR10|SMPTE2084').hasMatch(_sink ?? '')));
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
    required CastTranscodeResolution resolution,
    String? rejoinedState,
    Future<void> Function()? disposeMedia,
    VideoPlaylist? playlist,
    int Function(String)? resumePosition,
    void Function(String, int?, CastPlaybackSettings)? savePlayback,
    void Function(String media, String title, {int? positionMs})? onPlaybackStarted,
  }) : _playlist = playlist,
       _media = media,
       _title = title,
       _lastPosition = position,
       _transcodeResolution = resolution,
       _webMode = rejoinedState != null
           ? WebCastMode.direct
           : webVideo ? WebCastMode.original : null,
       _directUrl = webVideo ? _directMediaUrl(media, page) : null,
       _disposeMedia = disposeMedia,
       _resumePosition = resumePosition,
       _savePlayback = savePlayback,
       _onPlaybackStarted = onPlaybackStarted {
    _setTransportState(rejoinedState ?? 'PLAYING');
    _sawPlayback = rejoinedState != null;
    _pausedByApp = rejoinedState == 'PAUSED_PLAYBACK';
    _rejoined = rejoinedState != null;
    _endWatch = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(checkRenderer());
    });
    if (savePlayback != null) {
      _progressWatch = Timer.periodic(const Duration(seconds: 5), (_) {
        unawaited(_savePeriodicProgress());
      });
    }
  }

  DlnaController _controller;
  late _HdrPolicy _hdrPolicy = _HdrPolicy(device);
  CastHdr? get sourceHdr => _server.hdr;
  CastHdrMode get hdrMode => _hdrPolicy.mode;

  Future<void> setHdrMode(CastHdrMode mode) async {
    if (!active || switching || sourceHdr == null || mode == hdrMode) return;
    final policy = _hdrPolicy;
    final previous = policy.mode;
    final volume = _lastVolume;
    policy.mode = mode;
    try {
      final convert = policy.forceSdr ||
          (_playbackSpeed != CastPlaybackSpeed.normal &&
              transcodesVideo && !policy.preserve(sourceHdr));
      if (convert != (_server.transcode?.toneMaps ?? false) ||
          (_playbackSpeed == CastPlaybackSpeed.normal && transcodesVideo && !convert)) {
        await _changeLocalStream(preferOriginal: !policy.forceSdr);
        if (!active) return;
        if (volume != null && identical(policy, _hdrPolicy)) {
          try {
            await _setVolume(volume);
          } catch (_) {
            // Some renderers do not implement volume control.
          }
        }
      }
      policy.save();
    } catch (_) {
      policy.mode = previous;
      rethrow;
    } finally {
      if (active) notifyListeners();
    }
  }
  CastServer _server;
  VideoPlaylist? _playlist;
  final int Function(String)? _resumePosition;
  final void Function(String, int?, CastPlaybackSettings)? _savePlayback;
  final void Function(String media, String title, {int? positionMs})?
      _onPlaybackStarted;
  final Future<void> Function()? _disposeMedia;
  final String? _directUrl;
  WebCastMode? _webMode;
  Future<CastVideoFormat?>? _videoFormat;
  DateTime? _formatFailedAt;
  int _formatRetries = 0;
  static const _previewRetrySeconds = [10, 60, 180];
  String _media;
  String _title;
  Duration? _lastPosition;
  CastTimeSeek? _positionSeek;
  int _positionRevision = 0;
  int _pollSequence = 0;
  int _lastPositionSample = 0;
  int _lastTransportSample = 0;
  int _lastVolumeSample = 0;
  int? _lastVolume;
  Duration? _lastDuration;
  String? _lastTransport;
  final _streamClock = _CastStreamClock();
  CastPlaybackSpeed _playbackSpeed = CastPlaybackSpeed.normal;
  CastTranscodeResolution _transcodeResolution;
  Timer? _endWatch;
  Timer? _progressWatch;
  ({int? positionMs, Duration? duration, CastPlaybackSettings settings})?
      _lastSavedPlayback;
  Future<void>? _pendingChange;
  bool _closing = false;
  bool _checkingEnd = false;
  bool _checkingProgress = false;
  bool _sawPlayback = false;
  bool _pausedByApp = false;
  int _endChecks = 0;
  bool _handledEnd = false;
  String? _pendingEpisodeTitle;
  String? _playlistError;
  int _failures = 0;
  DateTime? _lostAt;
  DateTime? _lastResponse;
  int? _latencyMs;
  int _stoppedChecks = 0;
  int? _foreignSample;
  int _trackSample = 0;
  bool _anotherTrack = false;
  bool _lastTrackVerified = false;
  bool _rejoined = false;

  void Function(CastEndReason reason)? onEnded;
  int? get cachedVolume => _lastVolume;
  CastDiagnostics get diagnostics => (
    transport: _lastTransport ?? '',
    consecutiveFailures: _failures,
    lastResponse: _lastResponse,
    reconnecting: _failures > 0 || _anotherTrack,
    latencyMs: _latencyMs,
  );

  CastDevice get device => _controller.device;
  String get mediaUrl => _webMode == WebCastMode.direct ? _directUrl! : _server.playUrl;
  String get media => _media;
  String get title => _title;
  Duration? get cachedSourcePosition => _cachedPlaybackPosition();
  Duration? get cachedSourceDuration => _lastDuration ?? _server.sourceDuration;
  bool get active => !_closing;
  bool get switching => _pendingChange != null;
  String? get pendingEpisodeTitle => _pendingEpisodeTitle;
  bool get reachedEnd => _handledEnd;
  VideoPlaylist? get playlist => _playlist;
  String? get playlistError => _playlistError;
  WebCastMode? get webMode => _webMode;
  bool get canDirectCast => _directUrl != null;
  bool get isDownloadPreview => _webMode == null && _server.isDownloadPreview;
  bool get previewInterrupted => isDownloadPreview && _server.previewInterrupted;
  bool get previewBuffering => isDownloadPreview && !_pausedByApp &&
      !previewInterrupted && (_server.previewBuffering || _lastTransport == 'TRANSITIONING');
  bool get canSetPlaybackSpeed =>
      isDownloadPreview ||
      (_webMode == null && File(_media).isAbsolute && isWindowsVideoFileName(_media));
  CastPlaybackSpeed get playbackSpeed => _playbackSpeed;
  bool get usesSoftwareSpeed => _server.transcode != null;
  bool get transcodesAudioOnly => _server.copiesVideo && !_server.copiesAudio;
  bool get transcodesVideo => usesSoftwareSpeed && !_server.copiesVideo;
  CastTranscode? get streamTranscode => _server.transcode;
  double? get transcodeSpeed => transcodesVideo ? _server.transcodeSpeed : null;
  CastTranscodeResolution get transcodeResolution => _transcodeResolution;

  Future<CastVideoFormat?> get videoFormat {
    final cached = _videoFormat;
    final failedAt = _formatFailedAt;
    if (cached != null && (failedAt == null || !active)) return cached;
    final uri = _webMediaUri(_media);
    final preview = _webMode == null && uri != null &&
        uri.host == '127.0.0.1' && uri.path.startsWith('/preview/');
    // The remote and the background renderer poll share the same probe.
    // Limit retries while a newly started download is missing its header.
    if (cached != null && failedAt != null) {
      if (!preview || _formatRetries >= _previewRetrySeconds.length ||
          clock.now().difference(failedAt).inSeconds < _previewRetrySeconds[_formatRetries]) {
        return cached;
      }
      _formatRetries++;
    }
    _formatFailedAt = null;
    final name = _title.toLowerCase();
    late final Future<CastVideoFormat?> probe;
    final server = _server;
    // A transcoding server exposes the output TS. Inspecting that URL would
    // consume another encoder and report the output format as the source.
    final read = isDownloadPreview
        ? server.previewFormat(retry: failedAt != null)
        : probeCastVideo(
            uri != null ? server.inspectionUrl : _media,
            remote: uri != null,
            sequential: preview && (name.endsWith('.mkv') || name.endsWith('.webm')),
          );
    probe = read.then((format) {
      if (identical(_videoFormat, probe) && !hasCastVideoDetails(format)) {
        _formatFailedAt = clock.now();
      }
      if (active && identical(server, _server) && isDownloadPreview &&
          failedAt != null && server.hdr != null) {
        unawaited(_applyPreviewHdr(server));
      }
      return format;
    });
    return _videoFormat = probe;
  }

  void retryVideoFormat() {
    if (!active || _formatFailedAt == null) return;
    _videoFormat = null;
  }

  Future<void> _applyPreviewHdr(CastServer server) async {
    final convert = await _hdrPolicy.convert(server.hdr!);
    if (!active || !identical(server, _server)) return;
    notifyListeners();
    if (switching || previewInterrupted || !convert || server.transcode?.toneMaps == true) return;
    try {
      await _changeLocalStream();
    } catch (_) {
      // Keep the original stream available if the newly downloaded tracks
      // can be inspected but the requested position cannot yet be read.
    }
  }

  Future<void> pause() async {
    await _checkControl(confirm: !switching);
    await _controller.pause();
    _pausedByApp = true;
    _setTransportState('PAUSED_PLAYBACK');
  }

  void _setTransportState(String state, {int? sample}) {
    if (sample == null) invalidatePoll();
    _lastTransportSample = sample ?? ++_pollSequence;
    _lastTransport = state;
    if (state == 'PLAYING') _pausedByApp = false;
    _streamClock.setPlaying(state == 'PLAYING' && !previewBuffering && !previewInterrupted);
  }

  void _setPlaybackSpeed(CastPlaybackSpeed speed) {
    _playbackSpeed = speed;
    _streamClock.setRate(_rendererSpeed.rate);
  }

  Future<void> _pauseAfterPlay() async {
    for (var attempt = 0; ; attempt++) {
      try {
        await pause();
        return;
      } on _DlnaCommandRejected catch (error) {
        // A renderer may still be buffering after accepting Play.
        if (attempt == 3 || error.code != 701 || !active) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
    }
  }

  Future<void> resume() async {
    await _checkControl(confirm: true);
    await _playAtSpeed(_rendererSpeed);
  }

  /// An old URI may be reported briefly after switching. Recheck before a
  /// command instead of acting on another controller's media.
  Future<void> _checkControl({bool confirm = false}) async {
    if (!active) throw StateError('投屏已结束');
    if (_anotherTrack || _failures != 0 || _rejoined ||
        (confirm && _lastTrackVerified)) {
      final expected = mediaUrl;
      final track = (await _controller.positionInfo().timeout(
        const Duration(seconds: 2),
      )).track;
      if (!active || expected != mediaUrl) throw StateError('投屏已变更');
      final matches = _matchesTrack(track);
      if (matches == false) _anotherTrack = true;
      if (matches != true) {
        throw StateError('无法确认电视正在播放此视频，请重新连接');
      }
      _anotherTrack = false;
      _foreignSample = null;
    }
  }

  bool? _matchesTrack(Uri? track) {
    if (track == null || track.host.isEmpty ||
        (track.scheme != 'http' && track.scheme != 'https')) {
      return null;
    }
    final expected = Uri.parse(mediaUrl);
    if (track == expected) return true;
    // A TV can report the current HLS segment instead of the playlist.
    if (_webMode == WebCastMode.direct) return false;
    final segments = track.pathSegments;
    return track.origin == expected.origin &&
        segments.length >= 3 && segments[0] == 'cast' &&
        segments[1] == expected.pathSegments[1] && segments[2] == 'proxy';
  }

  CastPlaybackSpeed get _rendererSpeed =>
      transcodesVideo ? CastPlaybackSpeed.normal : _playbackSpeed;

  Future<void> _playAtSpeed(CastPlaybackSpeed speed) async {
    await _controller.play(speed: speed);
    _setTransportState('PLAYING');
    _handledEnd = false;
    _endChecks = 0;
  }

  CastPlaybackSpeed? _failedSpeed;
  int? _failedVolume;

  String? get restoreWarning {
    final failures = [
      if (_failedSpeed != null) '倍速 ${_failedSpeed!.label}',
      if (_failedVolume != null) '音量 $_failedVolume%',
    ];
    return failures.isEmpty ? null : '未能恢复${failures.join('、')}';
  }

  int _restoreRevision = 0;
  bool _restoring = false;
  bool get restoringSettings => _restoring;
  Future<void> _settingsReady = Future.value();
  Future<void> get settingsReady => _settingsReady;

  void _invalidateRestore() {
    _restoreRevision++;
    _restoring = false;
    _failedVolume = null;
    _failedSpeed = null;
  }

  Future<void> restoreSettings(CastPlaybackSettings settings, {Duration? position}) async {
    final revision = ++_restoreRevision;
    bool current() => active && revision == _restoreRevision;
    _restoring = true;
    try {
      try {
        await _changePlaybackSpeed(settings.speed, startPosition: position);
        if (!current()) return;
        _failedSpeed = _playbackSpeed == settings.speed ? null : settings.speed;
      } catch (_) {
        if (!current()) return;
        _failedSpeed = settings.speed;
      }
      if (settings.volume case final volume? when device.renderingControlUrl != null) {
        try {
          await _setVolume(volume);
        } catch (_) {
          if (current()) _failedVolume = volume;
        }
      }
    } finally {
      if (current()) {
        _restoring = false;
        notifyListeners();
      }
    }
  }

  Future<void> retryRestore() async {
    if (_failedSpeed case final speed?) await setPlaybackSpeed(speed);
    if (_failedVolume case final volume?) await setVolume(volume);
  }

  Future<void> setPlaybackSpeed(CastPlaybackSpeed speed) async {
    await _changePlaybackSpeed(speed);
    if (_playbackSpeed == speed) _failedSpeed = null;
  }

  Future<void> _changePlaybackSpeed(
    CastPlaybackSpeed speed, {
    Duration? startPosition,
  }) async {
    if (!active ||
        switching ||
        !canSetPlaybackSpeed ||
        speed == _playbackSpeed) {
      return;
    }
    final change = Completer<void>();
    _pendingChange = change.future;
    notifyListeners();
    try {
      final (current, paused) = await (
        startPosition == null ? _readPosition() : Future.value(startPosition),
        _readPaused(_controller, _lastTransport == 'PAUSED_PLAYBACK'),
      ).wait;
      if (!active) return;
      await _checkControl();
      final position = current ?? Duration.zero;
      final tryOriginal = transcodesVideo;
      var restoreOnError = false;
      if (!tryOriginal) {
        try {
          await _playAtSpeed(speed);
          restoreOnError = true;
          await _controller._verifyPlaybackSpeed(speed);
          if (!active) return;
          if (paused) await _pauseAfterPlay();
          _setPlaybackSpeed(speed);
          return;
        } on CastPlaybackSpeedUnsupported {
          // The selected speed will need a new stream.
        } catch (_) {
          if (active && restoreOnError) {
            await _restoreServer(_server, position, paused);
          }
          rethrow;
        }
      }
      await _replaceLocalStream(
        speed,
        position,
        position,
        paused,
        tryOriginal: tryOriginal,
        restoreOnError: restoreOnError,
      );
    } finally {
      invalidatePoll();
      _pendingChange = null;
      change.complete();
      if (active && _playbackSpeed == speed) savePlaybackProgress();
      notifyListeners();
    }
  }

  Future<Duration?> seek(Duration position) async {
    if (!active || switching) return null;
    if (canSetPlaybackSpeed) {
      return _changeLocalStream(position: position);
    }
    final server = _server;
    final mode = _webMode;
    await _checkControl(confirm: true);
    await _controller.seek(position);
    if (identical(server, _server) && mode == _webMode && !switching) {
      _positionRevision++;
      invalidatePoll();
      _lastPosition = position;
      return position;
    }
    return null;
  }

  Future<void> setTranscodeResolution(CastTranscodeResolution resolution) async {
    if (!active ||
        switching ||
        !canSetPlaybackSpeed ||
        resolution == _transcodeResolution) {
      return;
    }
    if (transcodesVideo) {
      await _changeLocalStream(resolution: resolution);
    } else {
      _transcodeResolution = resolution;
      notifyListeners();
    }
  }

  Future<Duration?> _changeLocalStream({
    bool preferOriginal = false,
    Duration? position,
    CastTranscodeResolution? resolution,
  }) async {
    if (!active || switching) return null;
    final change = Completer<void>();
    _pendingChange = change.future;
    _positionRevision++;
    notifyListeners();
    try {
      final retry = previewInterrupted;
      final (current, paused) = await (
        retry ? Future.value(cachedSourcePosition) : _readPosition(),
        retry ? Future.value(_pausedByApp) :
            _readPaused(_controller, _lastTransport == 'PAUSED_PLAYBACK'),
      ).wait;
      final previousPosition = current ?? _lastPosition ?? Duration.zero;
      if (!active) return null;
      await _checkControl();
      final seekOriginal = !retry && _server.canSeekBytes;
      final settings = _server.transcode;
      if (seekOriginal &&
          position != null &&
          (settings == null || position >= settings.start)) {
        final target = settings == null
            ? position
            : Duration(seconds: (settings.streamTime(position).inMicroseconds /
                Duration.microsecondsPerSecond).round());
        final actual = await _seekOriginal(
          target,
          settings?.streamTime(previousPosition) ?? previousPosition,
          paused,
        );
        if (actual != null) {
          _streamClock.anchor(actual);
          return _lastPosition = settings?.sourceTime(actual) ?? actual;
        }
      }
      await _replaceLocalStream(
        _playbackSpeed,
        position ?? previousPosition,
        previousPosition,
        paused,
        resolution: resolution,
        tryOriginal: preferOriginal || !transcodesVideo,
        remuxAtPosition: position != null && !retry,
        restoreOnError: seekOriginal && position != null,
      );
      return active ? _lastPosition : null;
    } finally {
      invalidatePoll();
      _pendingChange = null;
      change.complete();
      notifyListeners();
    }
  }

  Future<Duration?> _seekOriginal(
    Duration position,
    Duration previousPosition,
    bool paused,
  ) async {
    final track = Uri.parse(_server.playUrl);
    Future<Duration?> seek() => _controller._seekAndReadPosition(
      position,
      expectedTrack: track,
      previousPosition: previousPosition,
    );

    var actual = await seek();
    final speed = _rendererSpeed;
    if (speed == CastPlaybackSpeed.normal || !active) return actual;
    try {
      if (actual == null) {
        // Some renderers only honor Seek at their normal playback speed.
        await _controller.play();
        actual = await seek();
        if (actual == null || !active) return null;
      } else if (await _controller._reportedPlaybackRate() == speed.rate) {
        return actual;
      }
      await _controller.play(speed: speed);
      await _controller._verifyPlaybackSpeed(speed);
      if (paused) await _pauseAfterPlay();
      final restored = (await _controller.positionInfo()).position;
      if (restored != null &&
          (restored - actual).abs() <= const Duration(seconds: 2)) {
        return restored;
      }
    } on CastPlaybackSpeedUnsupported {
      // Start a new stream from the requested position instead.
    } on _DlnaCommandRejected {
      // The renderer may reject Play while it is moving to the new position.
    }
    return null;
  }

  Future<void> setVolume(int level) async {
    if (_restoring) {
      _restoreRevision++;
      _restoring = false;
    }
    await _setVolume(level);
  }

  Future<void> _setVolume(int level) async {
    if (!active) return;
    final revision = _restoreRevision;
    final controller = _controller;
    if (controller.device.renderingControlUrl == null) return;
    final sample = ++_pollSequence;
    final volume = level.clamp(0, 100);
    await _checkControl(confirm: true);
    if (!active || !identical(controller, _controller)) return;
    await controller.setVolume(volume);
    if (!active || revision != _restoreRevision || !identical(controller, _controller)) return;
    invalidatePoll();
    if (identical(controller, _controller) && sample > _lastVolumeSample) {
      _lastVolumeSample = sample;
      _lastVolume = volume;
      _failedVolume = null;
      if (active) savePlaybackProgress();
    }
  }

  Future<int?> getVolume() async {
    final controller = _controller;
    final sample = ++_pollSequence;
    final revision = _restoreRevision;
    final volume = await controller.getVolume();
    if (!active || revision != _restoreRevision || _restoring) return null;
    if (volume != null && volume >= 0 && volume <= 100 &&
        identical(controller, _controller) && sample > _lastVolumeSample) {
      _lastVolumeSample = sample;
      _lastVolume = volume;
    }
    return volume;
  }

  Future<void> _sampleVolume({bool periodic = false}) async {
    try {
      await (periodic ? pollVolume() : getVolume());
    } catch (_) {
      // Some renderers don't support GetVolume.
    }
  }

  static const _positionDeadline = Duration(milliseconds: 350);
  static const _volumeDeadline = Duration(milliseconds: 250);

  Future<void> _sampleForResume() async {
    // These reads are best effort. A slow RenderingControl service must not
    // prevent picking up at the last confirmed position.
    final volume = _sampleVolume().timeout(_volumeDeadline, onTimeout: () {});
    try {
      await positionInfo().timeout(_positionDeadline);
    } catch (_) {
      // positionInfo only updates the cache for the same media and revision.
    }
    await volume;
  }

  Future<CastPositionInfo> positionInfo() async {
    final server = _server;
    final seek = server.remoteSeek;
    final mode = _webMode;
    final revision = _positionRevision;
    final sample = ++_pollSequence;
    final wasSwitching = switching;
    final info = await _sourcePositionInfo(server);
    if (active &&
        !_handledEnd &&
        identical(server, _server) &&
        mode == _webMode &&
        identical(seek, server.remoteSeek) &&
        revision == _positionRevision &&
        sample > _lastPositionSample &&
        !wasSwitching &&
        !switching) {
      _lastPositionSample = sample;
      _rememberPosition(info, seek);
      if (info.duration case final duration? when duration > Duration.zero) {
        _lastDuration = duration;
      }
    }
    return info;
  }

  Future<String> transportState() async {
    final server = _server;
    final mode = _webMode;
    final revision = _positionRevision;
    final sample = ++_pollSequence;
    final state = await _controller.transportState();
    if (active &&
        identical(server, _server) &&
        mode == _webMode &&
        revision == _positionRevision &&
        sample > _lastTransportSample &&
        !switching) {
      _setTransportState(state, sample: sample);
    }
    return state;
  }

  Future<Duration?> position() async => (await positionInfo()).position;

  Future<CastPositionInfo> _sourcePositionInfo(CastServer server) async {
    final requestedSeek = server.remoteSeek;
    final expected = mediaUrl;
    final sample = ++_pollSequence;
    final info = await _controller.positionInfo();
    final transcode = server.transcode;
    final matches = _matchesTrack(info.track);
    if (sample > _trackSample && expected == mediaUrl && identical(server, _server)) {
      _trackSample = sample;
      _lastTrackVerified = matches == true;
      if (matches != null) _anotherTrack = !matches;
      if (matches == true) _foreignSample = null;
    }
    if (matches == false || _anotherTrack || server.previewInterrupted) {
      // The TV may still be reporting the previous URL just after switching.
      return (
        position: server.previewInterrupted ? cachedSourcePosition : _lastPosition ?? transcode?.start,
        duration: cachedSourceDuration,
        televisionPosition: null,
        televisionDuration: null,
        estimated: false,
      );
    }
    if (transcode == null) {
      final reportedDuration = info.duration;
      final duration = reportedDuration != null &&
              reportedDuration > Duration.zero
          ? reportedDuration
          : cachedSourceDuration ??
              (canSetPlaybackSpeed ? (await videoFormat)?.duration : null);
      return (
        position: info.position,
        duration: duration,
        televisionPosition: info.position,
        televisionDuration: info.duration,
        estimated: false,
      );
    }
    final length = cachedSourceDuration ?? (await videoFormat)?.duration ??
        (info.duration == null || info.duration == Duration.zero
            ? null
            : transcode.sourceTime(info.duration!));
    final seek = server.remoteSeek;
    final newSeek = seek != null && !identical(seek, _positionSeek);
    final reportedDuration = info.duration;
    var elapsed = info.position;
    if (elapsed == Duration.zero &&
        (reportedDuration == null || reportedDuration <= Duration.zero)) {
      // Several renderers return zero for both clocks for a live stream.
      elapsed = null;
    }
    if (seek != null) {
      final clockAdvance = Duration(
        microseconds: (seek.age.inMicroseconds * _rendererSpeed.rate).round(),
      );
      const clockTolerance = Duration(milliseconds: 750);
      if (!identical(seek, requestedSeek) ||
          elapsed == null ||
          elapsed < seek.position - clockTolerance ||
          elapsed > seek.position + clockAdvance + clockTolerance) {
        // The receiver may still be returning the clock from before the seek.
        elapsed = null;
      }
    }
    final estimated = elapsed == null;
    elapsed ??= newSeek ? seek.position : _streamClock.position;
    final streamDuration = server.resourceDuration;
    if (estimated && streamDuration != null && elapsed > streamDuration) {
      elapsed = streamDuration;
    }
    var position = transcode.sourceTime(elapsed);
    final last = _lastPosition;
    if (!server.isIndexed && !newSeek && last != null && position < last) {
      // The position can briefly reset while the same stream is buffering.
      position = last;
    }
    if (length != null && position > length) {
      position = length;
    }
    return (
      position: position,
      duration: length,
      televisionPosition: elapsed,
      televisionDuration: reportedDuration != null && reportedDuration > Duration.zero
          ? reportedDuration
          : estimated
          ? streamDuration
          : null,
      estimated: estimated,
    );
  }

  Future<CastServer> _startTranscodedStream(
    CastPlaybackSpeed speed,
    Duration position,
    CastTranscodeResolution resolution, {
    bool? preserveHdr,
  }) async {
    if (isDownloadPreview && !hasCastVideoDetails(await videoFormat)) {
      // Do not silently encode a still-unidentified HDR track as SDR.
      retryVideoFormat();
      if (!hasCastVideoDetails(await videoFormat)) {
        throw CastTranscodeFailed('视频参数尚未下载，请稍后重试');
      }
    }
    final settings = CastTranscode(
      hdr: sourceHdr,
      preserveHdr: preserveHdr ?? _hdrPolicy.preserve(sourceHdr),
      start: position,
      rate: speed.rate,
      resolution: resolution,
      sourceDuration: _lastDuration,
    );
    return _server.transcodeFrom(
      device.host,
      resolution == CastTranscodeResolution.source
          ? settings.withSourceFormat(await videoFormat)
          : settings,
    );
  }

  Future<void> _replaceLocalStream(
    CastPlaybackSpeed speed,
    Duration position,
    Duration previousPosition,
    bool paused, {
    CastTranscodeResolution? resolution,
    bool tryOriginal = false,
    bool remuxAtPosition = false,
    bool restoreOnError = false,
  }) async {
    if (!active) return;
    _lastDuration ??= _server.sourceDuration ?? (await videoFormat)?.duration;
    position = _encoderStart(position, _lastDuration);
    if (!active) return;
    final previous = _server;
    final nextResolution = resolution ?? _transcodeResolution;
    final normal = speed == CastPlaybackSpeed.normal;
    CastServer? next;
    var changingRenderer = restoreOnError;
    try {
      Duration? resumedAt;
      if ((normal || tryOriginal) && !(sourceHdr != null && _hdrPolicy.forceSdr)) {
        var remux = remuxAtPosition;
        try {
          while (active) {
            final original = await previous.forDevice(
              device.host,
              position: position,
              remux: remux,
              indexCopy: previous.isIndexed,
            );
            next = original;
            if (!active) return;
            changingRenderer = true;
            try {
              resumedAt = await _playServer(
                original,
                _title,
                position,
                paused,
                speed: speed,
                verifySpeed: true,
                verifyPosition: original.transcode == null,
              );
              break;
            } on _CastPositionNotConfirmed {
              await original.close().catchError((Object _) {});
              next = null;
              if (remux) rethrow;
              remux = true;
            }
          }
        } catch (_) {
          if (normal && !isDownloadPreview) throw CastTranscodeFailed('无法从当前进度恢复原画');
          await next?.close().catchError((Object _) {});
          next = null;
        }
      }
      if (!active) return;
      if (next == null) {
        try {
          next = await _startTranscodedStream(speed, position, nextResolution);
        } catch (_) {
          if (isDownloadPreview) throw CastTranscodeFailed('暂时无法转码，请检查下载进度后重试');
          throw CastTranscodeFailed(sourceHdr == null
              ? '电脑无法生成倍速视频'
              : '电脑无法转换 HDR 视频，请尝试切换 HDR 模式');
        }
        if (!active) return;
        changingRenderer = true;
        resumedAt = await _playServer(next, _title, position, paused);
      }
      _server = next;
      next = null;
      _setPlaybackSpeed(speed);
      _transcodeResolution = nextResolution;
      _lastPosition = resumedAt;
      _streamClock.anchor(Duration.zero);
      _setTransportState(paused ? 'PAUSED_PLAYBACK' : 'PLAYING');
      _endChecks = 0;
      _sawPlayback = false;
      _handledEnd = false;
      await previous.close().catchError((Object _) {});
    } catch (_) {
      if (active && changingRenderer) {
        await _restoreServer(previous, previousPosition, paused);
      }
      rethrow;
    } finally {
      await next?.close().catchError((Object _) {});
    }
  }

  Future<Duration?> _playServer(
    CastServer server,
    String title,
    Duration? position,
    bool paused, {
    CastPlaybackSpeed speed = CastPlaybackSpeed.normal,
    bool verifySpeed = false,
    bool verifyPosition = false,
  }) async {
    final stream = server.copiesVideo ? '原画续播' : '电脑转码';
    var failure = '电视未接收$stream地址';
    var resumedAt = server.transcode?.start ?? position;
    try {
      await _setMedia(server, title);
      failure = '电视未接受$stream的播放指令';
      await _controller.play(
        from: server.transcode == null && !verifyPosition ? position : null,
        speed: verifySpeed ? CastPlaybackSpeed.normal : speed,
      );
      if (server.transcode != null) {
        failure = '电视未开始读取$stream视频';
        await server.waitForTranscodeClient();
      }
      if (verifyPosition && position != null && server.canSeekBytes) {
        final settings = server.transcode;
        final target = settings?.streamTime(position) ?? position;
        if (target.inSeconds > 0) {
          final actual = await _controller._confirmStartPosition(server, target);
          resumedAt = settings?.sourceTime(actual) ?? actual;
        }
      }
      if (verifySpeed) {
        if (speed != CastPlaybackSpeed.normal) {
          await _controller.play(speed: speed);
        }
        await _controller._verifyPlaybackSpeed(speed);
      }
      if (paused) {
        failure = '电视加载$stream视频后未能恢复暂停';
        await _pauseAfterPlay();
      }
      return resumedAt;
    } on CastPlaybackSpeedUnsupported {
      rethrow;
    } catch (_) {
      if (server.transcode != null) throw CastTranscodeFailed(failure);
      rethrow;
    }
  }

  Future<void> _restoreServer(
    CastServer previous,
    Duration? position,
    bool paused,
  ) async {
    CastServer? replacement;
    try {
      if (previous.transcode case final transcode?
          when position != null && (!previous.isIndexed || position < transcode.start)) {
        replacement = transcode.copyVideo
            ? await previous.forDevice(
                device.host,
                position: position,
                remux: true,
                indexCopy: previous.isIndexed,
              )
            : await _startTranscodedStream(
                _playbackSpeed,
                position,
                transcode.resolution,
                preserveHdr: transcode.preserveHdr,
              );
      }
      final speed = _rendererSpeed;
      final restoreNative = previous.transcode == null &&
          canSetPlaybackSpeed &&
          speed != CastPlaybackSpeed.normal;
      final resumedAt = await _playServer(
        replacement ?? previous,
        _title,
        position,
        paused,
        speed: speed,
        verifySpeed: restoreNative || replacement?.copiesVideo == true,
        verifyPosition: restoreNative || (replacement == null && previous.isIndexed),
      );
      if (replacement != null) {
        _server = replacement;
        _lastPosition = resumedAt;
        _streamClock.anchor(Duration.zero);
        replacement = null;
        await previous.close();
      } else if (previous.isIndexed && resumedAt != null) {
        _lastPosition = resumedAt;
        _streamClock.anchor(previous.transcode!.streamTime(resumedAt));
      }
      _setTransportState(paused ? 'PAUSED_PLAYBACK' : 'PLAYING');
    } catch (_) {
      // Recovery is best-effort if the TV has gone offline.
    } finally {
      await replacement?.close().catchError((Object _) {});
    }
  }

  Future<void> refreshPlaylist() async {
    final previous = _playlist;
    if (!active || switching || previous == null) return;
    final server = _server;
    final refreshed = await VideoPlaylist.load(_media);
    if (!active ||
        switching ||
        !identical(server, _server) ||
        refreshed == null ||
        listEquals(previous.items, refreshed.items)) {
      return;
    }
    _playlist = refreshed
      ..verifyMedia = previous.verifyMedia
      ..setMode(previous.mode);
    notifyListeners();
  }

  void setPlaylistMode(VideoPlaylistMode mode) {
    if (!active || switching || _playlist == null) return;
    _playlist!.setMode(mode);
    notifyListeners();
  }

  Future<void> playPlaylistItem(int index) => _changeEpisode(index);

  void _notifyPlaybackStarted() {
    _lastSavedPlayback = null;
    try {
      _onPlaybackStarted?.call(
        _media,
        _title,
        positionMs: _lastPosition?.inMilliseconds ?? 0,
      );
    } catch (error) {
      debugPrint('无法保存投屏播放记录：$error');
    }
  }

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
    final item = list.items[index];
    _pendingEpisodeTitle = item.name;
    notifyListeners();
    CastServer? next;
    final previous = _server;
    var changingRenderer = false;
    try {
      if (!await File(item.path).exists()) {
        if (!naturalEnd) throw const FileSystemException('视频文件不存在');
        _playlistError = '下一集文件不存在，请检查文件位置';
        return;
      }
      final verify = list.verifyMedia;
      if (verify != null && !await verify(item.path)) {
        _playlistError = '文件已变更，请从播放记录重新确认';
        return;
      }
      if (!active) return;
      _invalidateRestore();
      _positionRevision++;
      final previousPosition = naturalEnd ? null : await _readPosition();
      final resume = naturalEnd && index == list.currentIndex
          ? Duration.zero
          : Duration(milliseconds: _resumePosition?.call(item.path) ?? 0);
      final speed = _playbackSpeed;
      final original = await CastServer.start(
        media: item.path,
        hdrPolicy: _hdrPolicy.convert,
        hdrRate: speed.rate,
        hdrResolution: _transcodeResolution,
        page: '',
        title: item.name,
        host: device.host,
        position: resume,
      );
      next = original;
      if (!active) return;
      await _checkControl();
      changingRenderer = true;
      CastVideoFormat? format;
      Duration? duration;
      Duration? resumedAt;
      try {
        final toneMapped = original.transcode?.toneMaps == true;
        resumedAt = await _playServer(
          original,
          item.name,
          resume,
          false,
          speed: toneMapped ? CastPlaybackSpeed.normal : speed,
          verifySpeed: !toneMapped && speed != CastPlaybackSpeed.normal,
        );
      } on CastPlaybackSpeedUnsupported {
        format = await probeCastVideo(item.path, remote: false);
        duration = format?.duration;
        if (!active) return;
        final start = _encoderStart(resume, duration);
        next = await original.transcodeFrom(
          device.host,
          CastTranscode(
            start: start,
            hdr: original.hdr,
            preserveHdr: _hdrPolicy.preserve(original.hdr),
            rate: speed.rate,
            resolution: _transcodeResolution,
            sourceDuration: duration,
          ).withSourceFormat(format),
        );
        try {
          if (!active) return;
          resumedAt = await _playServer(next, item.name, start, false);
        } finally {
          await original.close().catchError((Object _) {});
        }
      }
      if (!active) return;
      _persistPlayback(previousPosition);
      _server = next;
      next = null;
      _media = item.path;
      _videoFormat = hasCastVideoDetails(format) ? Future.value(format) : null;
      _formatFailedAt = null;
      _formatRetries = 0;
      _title = item.name;
      list.currentIndex = index;
      _lastPosition = resumedAt;
      _lastDuration = duration;
      _setPlaybackSpeed(speed);
      _streamClock.anchor(Duration.zero);
      _setTransportState('PLAYING');
      _endChecks = 0;
      _sawPlayback = false;
      _handledEnd = false;
      _notifyPlaybackStarted();
      _persistPlayback(_lastPosition);
      try {
        await previous.close();
      } catch (_) {
        // The TV already switched to the new source.
      }
    } catch (error) {
      if (active && changingRenderer && next != null && !naturalEnd) {
        await _restoreServer(
          previous,
          _lastPosition,
          _lastTransport == 'PAUSED_PLAYBACK',
        );
      }
      _playlistError = !naturalEnd
          ? '无法切换视频，请重试'
          : error is _DlnaCommandRejected
          ? '电视未接受下一集的播放请求'
          : '无法自动切换视频，请手动选择';
      rethrow;
    } finally {
      try {
        await next?.close();
      } finally {
        _pendingEpisodeTitle = null;
        invalidatePoll();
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
      await _checkControl();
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
      _rejoined = false;
      _lastPosition = position;
      _setTransportState(paused ? 'PAUSED_PLAYBACK' : 'PLAYING');
    } finally {
      invalidatePoll();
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
    await controller.setMedia(url: url, title: title, mime: _server.contentType);
    await controller.play(from: position);
    if (paused) await controller.pause();
  }

  Future<void> _switchDevice(CastDevice device) async {
    if (switching) throw StateError('正在切换投屏，请稍后重试');
    _invalidateRestore();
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
      await _checkControl();
      final policy = _HdrPolicy(device);
      final server = await previousServer.forDevice(
        device.host,
        hdrPolicy: policy.convert,
        hdrResolution: _transcodeResolution,
        position: position,
        remux: previousServer.isIndexed,
        indexCopy: previousServer.isIndexed,
      );
      final controller = DlnaController(device);
      final url = _webMode == WebCastMode.direct ? _directUrl! : server.playUrl;
      var accepted = false;
      try {
        if (_webMode == WebCastMode.direct) {
          await controller.setMedia(url: url, title: title, mime: server.contentType);
        } else {
          await controller.setServerMedia(server, title);
        }
        accepted = true;
        await controller.play(from: server.transcode == null ? position : null);
        if (server.transcode != null) await server.waitForTranscodeClient();
        if (paused) await controller.pause();
      } catch (_) {
        await _releaseCastDevice(controller, server, stop: accepted);
        rethrow;
      }

      // The other TV may have changed tracks while this one was buffering.
      var stopPrevious = true;
      try {
        await _checkControl(confirm: true);
      } catch (_) {
        stopPrevious = false;
      }
      _controller = controller;
      _hdrPolicy = policy;
      _rejoined = false;
      _anotherTrack = _lastTrackVerified = false;
      _foreignSample = null;
      _lostAt = null;
      _stoppedChecks = _failures = 0;
      _lastResponse = null;
      _latencyMs = null;
      _lastVolume = null;
      _server = server;
      _lastPosition = server.transcode?.start ?? position;
      _streamClock.anchor(Duration.zero);
      _setTransportState(paused ? 'PAUSED_PLAYBACK' : 'PLAYING');
      _endChecks = 0;
      _setPlaybackSpeed(CastPlaybackSpeed.normal);
      _sawPlayback = false;
      _handledEnd = false;
      await _releaseCastDevice(previousController, previousServer, stop: stopPrevious);
    } finally {
      invalidatePoll();
      _pendingChange = null;
      change.complete();
      notifyListeners();
    }
  }

  /// Independent of the remote tab. A failed poll never restarts a stream.
  Future<void> checkRenderer() async {
    if (!active || switching || _checkingEnd) return;
    _checkingEnd = true;
    final server = _server;
    final mode = _webMode;
    final revision = _positionRevision;
    try {
      // A narrow remote can leave the details panel collapsed permanently.
      // Keep HDR detection alive even when the TV already reports a duration.
      if (isDownloadPreview && !previewInterrupted) unawaited(videoFormat);
      final timer = clock.stopwatch()..start();
      const deadline = Duration(seconds: 4);
      final (state, info) = await (
        pollTransport().timeout(deadline).onError((Object _, StackTrace _) => ''),
        pollPosition().timeout(deadline).then<CastPositionInfo?>(
          (info) => info, onError: (Object _, StackTrace _) => null,
        ),
      ).wait;
      if (!active || switching || !identical(server, _server) ||
          mode != _webMode || revision != _positionRevision) {
        return;
      }
      final now = clock.now();
      if (state.isEmpty && info == null) {
        _streamClock.setPlaying(false);
        _stoppedChecks = _endChecks = 0;
        _latencyMs = null;
        _lostAt ??= now;
        _failures++;
        if (now.difference(_lostAt!) >= const Duration(minutes: 1)) {
          await _endFromRenderer(CastEndReason.disconnected);
        } else {
          notifyListeners();
        }
        return;
      }
      _failures = 0;
      _lostAt = null;
      _lastResponse = now;
      _latencyMs = timer.elapsedMilliseconds;
      if (_anotherTrack) {
        // Two independent observations distinguish a takeover from the old
        // URI some TVs still report immediately after a stream change.
        _stoppedChecks = _endChecks = 0;
        _streamClock.setPlaying(false);
        if (info != null && _foreignSample != null && _foreignSample != _trackSample) {
          await _endFromRenderer(CastEndReason.replaced);
        } else {
          if (info != null) _foreignSample = _trackSample;
          notifyListeners();
        }
        return;
      }
      notifyListeners();
      if (!active || switching || _lastTransport != state) return;
      if (previewInterrupted || previewBuffering) {
        // The downloader may still be fetching a missing range. Do not mark
        // the episode complete or lose the last usable retry position.
        _streamClock.setPlaying(false);
        _stoppedChecks = _endChecks = 0;
        return;
      }
      final stopped = state == 'STOPPED' || state == 'NO_MEDIA_PRESENT';
      if (stopped) {
        _stoppedChecks++;
      } else {
        _stoppedChecks = 0;
      }
      if (state == 'PLAYING') {
        _endChecks = 0;
        _sawPlayback = true;
        _handledEnd = false;
        return;
      }
      final paused = state == 'PAUSED_PLAYBACK';
      final streamedToEnd = server.transcodeReachedEnd;
      if (_handledEnd || (!stopped && (!paused || _pausedByApp))) {
        _endChecks = 0;
        return;
      }
      final duration = _lastDuration;
      var position = _lastPosition;
      // Some TVs finish a live stream by pausing and report no useful clock.
      // Only use the estimated position when the encoder delivered a clean EOF.
      final useEstimate = streamedToEnd &&
          (info == null || info.estimated || info.televisionPosition == Duration.zero);
      if (server.transcode case final transcode? when useEstimate) {
        final estimate = transcode.sourceTime(_streamClock.position);
        if (position == null || estimate > position) position = estimate;
      }
      final tolerance = !paused
          ? const Duration(seconds: 5)
          : useEstimate
          ? const Duration(seconds: 2)
          : Duration.zero;
      if ((!_sawPlayback && !streamedToEnd) ||
          position == null ||
          duration == null ||
          position <= Duration.zero ||
          position < duration - tolerance) {
        _endChecks = 0;
        // Loading can temporarily look like STOPPED before the first frame.
        if (_stoppedChecks >= (_sawPlayback ? 2 : 5)) {
          await _endFromRenderer(CastEndReason.stopped);
        }
        return;
      }
      if (++_endChecks < 2) return;
      _handledEnd = true;
      _lastPosition = Duration.zero;
      _persistPlayback(Duration.zero);
      if (playlist?.nextOnEnd case final next?) {
        try {
          await _changeEpisode(next, naturalEnd: true);
        } finally {
          // Both a declined file check and an exception leave the finished
          // episode active. Release it once, after the switch has unwound.
          if (onEnded != null && active && _handledEnd && identical(server, _server)) {
            await _endFromRenderer(
              _anotherTrack ? CastEndReason.replaced : CastEndReason.nextUnavailable,
            );
          }
        }
      } else {
        await _endFromRenderer(CastEndReason.completed);
      }
    } catch (_) {
      _endChecks = 0;
    } finally {
      _checkingEnd = false;
    }
  }

  Future<void> _endFromRenderer(CastEndReason reason) {
    // The standalone route and non-Windows tabs don't own a close callback.
    // Preserve their existing replay/close controls until the user leaves.
    if (onEnded == null) {
      notifyListeners();
      return Future.value();
    }
    final manager = CastManager.instance;
    final server = _server;
    final mode = _webMode;
    return manager._changeSession(() async {
      if (onEnded == null || !identical(manager.session, this) || !active || switching ||
          !identical(server, _server) || mode != _webMode) {
        return;
      }
      manager._session = null;
      try {
        await _finish(stopRenderer: false);
      } finally {
        onEnded?.call(reason);
      }
    });
  }

  Future<void> _setMedia(CastServer server, String title) =>
      _controller.setServerMedia(server, title);

  void _rememberPosition(CastPositionInfo info, CastTimeSeek? seek) {
    final newSeek = seek != null && !identical(seek, _positionSeek);
    if (info.estimated && !newSeek) return;
    final position = info.position;
    if (position != null &&
        (position > Duration.zero || _lastPosition == null || newSeek)) {
      _lastPosition = position;
      _positionSeek = seek;
      final elapsed = info.televisionPosition;
      if (usesSoftwareSpeed && elapsed != null) _streamClock.anchor(elapsed);
    }
  }

  Future<Duration?> _readPosition() async {
    if (_handledEnd) return _lastPosition;
    try {
      final server = _server;
      final seek = server.remoteSeek;
      final revision = _positionRevision;
      final info = await _sourcePositionInfo(server);
      if (!identical(server, _server) || revision != _positionRevision) {
        return _cachedPlaybackPosition();
      }
      if (info.duration case final duration? when duration > Duration.zero) {
        _lastDuration = duration;
      }
      if (identical(seek, server.remoteSeek)) {
        _rememberPosition(info, seek);
        if (info.estimated && info.position != null) return info.position;
      } else if (info.position != null) {
        return info.position;
      }
    } catch (_) {
      // A renderer may stop reporting its final playback time.
      return _cachedPlaybackPosition();
    }
    return _lastPosition;
  }

  Duration? _cachedPlaybackPosition() {
    if (_handledEnd) return Duration.zero;
    var position = _lastPosition;
    if (_server.transcode case final transcode?) {
      final estimate = transcode.sourceTime(_streamClock.position);
      if (position == null || estimate > position) position = estimate;
    }
    if (position == null) return null;
    final duration = _lastDuration;
    return duration != null && position > duration ? duration : position;
  }

  void savePlaybackProgress() {
    if (!active || switching) return;
    _persistPlayback(_cachedPlaybackPosition());
  }

  Future<void> _savePeriodicProgress() async {
    if (!active || switching || _checkingProgress) return;
    _checkingProgress = true;
    final server = _server;
    final seek = server.remoteSeek;
    final revision = _positionRevision;
    try {
      final (info, state, _) = await (
        pollPosition(),
        usesSoftwareSpeed
            ? pollTransport().onError((Object _, StackTrace _) => '')
            : Future.value(''),
        _sampleVolume(periodic: true),
      ).wait;
      if (!active ||
          switching ||
          !identical(server, _server) ||
          !identical(seek, server.remoteSeek) ||
          revision != _positionRevision) {
        return;
      }
      // Only estimate progress when the renderer's transport state is known.
      if (info.estimated ? state.isNotEmpty : info.televisionPosition != null) {
        savePlaybackProgress();
      } else {
        _persistPlayback(null);
      }
    } catch (_) {
      // Retry on the next checkpoint if sampling or saving fails.
    } finally {
      _checkingProgress = false;
    }
  }

  CastPlaybackSettings get _playbackSettings =>
      (speed: _playbackSpeed, volume: _lastVolume);

  void _persistPlayback(Duration? position) {
    final save = _savePlayback;
    if (save == null) return;
    final playback = (
      positionMs: position?.inMilliseconds ?? _lastSavedPlayback?.positionMs,
      duration: cachedSourceDuration,
      settings: _playbackSettings,
    );
    if (playback == _lastSavedPlayback) return;
    try {
      save(_media, playback.positionMs, playback.settings);
      _lastSavedPlayback = playback;
    } catch (error) {
      debugPrint('无法保存投屏播放进度：$error');
    }
  }

  Future<int?> _finalVolume() async {
    if (_savePlayback == null || device.renderingControlUrl == null) return null;
    try {
      final value = await _controller.getVolume().timeout(_volumeDeadline);
      return value != null && value >= 0 && value <= 100 ? value : null;
    } catch (_) {
      return null;
    }
  }

  Future<Duration?> _finish({bool stopRenderer = true}) async {
    _closing = true;
    _invalidateRestore();
    _endWatch?.cancel();
    _progressWatch?.cancel();
    notifyListeners();
    await _pendingChange;
    // Volume is optional and may never be reported. Issue Stop as soon as
    // position is known, even while the final volume sample is outstanding.
    var position = _cachedPlaybackPosition();
    if (stopRenderer) {
      final volume = _finalVolume();
      final requireMatch = _rejoined || _failures != 0 || _lastTrackVerified;
      _lastTrackVerified = false;
      position = await _readPosition().timeout(
        _positionDeadline, onTimeout: _cachedPlaybackPosition,
      );
      if (!_anotherTrack && (!requireMatch || _lastTrackVerified)) {
        try {
          await _controller.stop();
        } catch (_) {
          // The TV may already be offline.
        }
        _lastVolume = await volume ?? _lastVolume;
      }
    }
    _persistPlayback(position);
    await _controller.dispose();
    try {
      await _server.close();
    } finally {
      await _disposeMedia?.call();
    }
    return position;
  }
}

/// Owns the current cast so the toolbar and the in-page button share it.
class CastManager {
  CastManager._();

  static final CastManager instance = CastManager._();

  @visibleForTesting
  File? hdrPreferencesForTest;

  CastTranscodeResolution defaultResolution = CastTranscodeResolution.source;
  bool restoreSpeed = true;
  bool restoreVolume = true;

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

  static Future<String> mediaFingerprint(String url) async {
    final normalized = Uri.parse(url).toString();
    final digest = await Sha256().hash(utf8.encode(normalized));
    return base64Url.encode(digest.bytes);
  }

  /// Recover control of an already playing direct URL, never start a new cast.
  /// Do the reads outside the lifecycle queue so Stop/new playback takes priority.
  Future<CastSession?> rejoinDirect({
    required CastDevice device,
    required String mediaFingerprint,
    required String title,
  }) async {
    final lifecycle = _lifecycle;
    final udn = device.udn;
    if (_session != null || udn == null || udn.isEmpty) return null;
    await lifecycle;
    if (!identical(lifecycle, _lifecycle) || _session != null) return null;
    const deadline = Duration(seconds: 3);
    final live = await describeDevice(device.location.toString(), timeout: deadline)
        .timeout(deadline, onTimeout: () => null);
    if (live == null || live != device || live.udn != udn ||
        !identical(lifecycle, _lifecycle)) {
      return null;
    }

    final controller = DlnaController(live);
    CastServer? server;
    var attached = false;
    try {
      final timer = clock.stopwatch()..start();
      final (state, info) = await (
        controller.transportState(),
        controller.positionInfo(),
      ).wait.timeout(deadline);
      if (state != 'PLAYING' && state != 'PAUSED_PLAYBACK') return null;
      final url = _directMediaUrl(info.track?.toString() ?? '', '');
      if (url == null || await CastManager.mediaFingerprint(url) != mediaFingerprint ||
          !identical(lifecycle, _lifecycle)) {
        return null;
      }
      timer.stop();
      // Keep the same standby relay as a regular direct session so the user
      // can still switch modes. This does not contact the source or the TV.
      server = await CastServer.start(
        media: url, page: '', title: title, host: live.host,
      );
      if (!identical(lifecycle, _lifecycle) || _session != null) return null;
      final session = CastSession._(
        controller, server,
        media: url, page: '', title: title, position: info.position,
        webVideo: true, rejoinedState: state, resolution: defaultResolution,
      )
        .._lastDuration = info.duration
        .._lastResponse = clock.now()
        .._latencyMs = timer.elapsedMilliseconds;
      attached = true;
      return _session = session;
    } catch (_) {
      return null;
    } finally {
      if (!attached) {
        await controller.dispose();
        await server?.close();
      }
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
    void Function(String path, int? positionMs, CastPlaybackSettings settings)? savePlayback,
    void Function(String media, String title, {int? positionMs})? onPlaybackStarted,
    CastPlaybackSettings? initialSettings,
    CastTranscodeResolution? initialResolution,
    bool resumeActiveMedia = false,
    CastPreparation? preparation,
  }) => _changeSession(() async {
    preparation?.report('正在检查视频格式…');
    final current = _session;
    final resumeCurrent =
        resumeActiveMedia &&
        current != null &&
        (current.media == media ||
            (File(current.media).isAbsolute &&
                File(media).isAbsolute &&
                videoPathKey(current.media) == videoPathKey(media)));
    var startPosition = position;
    var settings = initialSettings;
    if (resumeCurrent) {
      // Keep the current session usable if preparing its replacement fails.
      preparation?.check();
      if (current._pendingChange case final pending?) {
        preparation?.report('正在等待当前投屏操作完成…');
        await (preparation?.waitFor(pending) ?? pending);
      }
      preparation?.report('正在读取当前投屏进度…');
      final sample = current._sampleForResume();
      await (preparation?.waitFor(sample) ?? sample);
      startPosition = current.cachedSourcePosition ?? position;
      settings = current._playbackSettings;
      preparation?.report('正在检查视频格式…');
    }
    final policy = _HdrPolicy(device);
    var server = await CastServer.start(
      media: media,
      allowDownloadPreview: !webVideo,
      hdrPolicy: !webVideo && page.isEmpty &&
          (isWindowsVideoFileName(media) || isCastDownloadPreviewUrl(media))
          ? policy.convert : null,
      hdrResolution: initialResolution ?? defaultResolution,
      page: page,
      title: title,
      host: device.host,
      mime: mime,
      upstreamHeaders: upstreamHeaders,
      upstreamProxy: upstreamProxy,
      position: startPosition,
      indexCopy: !webVideo && page.isEmpty && (startPosition?.inSeconds ?? 0) > 0,
      preparation: preparation,
    );
    final controller = DlnaController(device);
    var accepted = false;
    var resumedAt = server.transcode?.start ?? startPosition;
    final confirmPosition =
        !webVideo &&
        page.isEmpty &&
        server.transcode == null &&
        startPosition != null &&
        startPosition.inSeconds > 0;

    Future<void> playServer({Duration? from}) async {
      preparation?.report(accepted ? '正在发送兼容视频…' : '正在连接 ${device.name}…');
      await controller.setServerMedia(server, title);
      accepted = true;
      preparation?.accepted = true;
      preparation?.check();
      await controller.play(from: from);
      preparation?.report('电视已接收，正在确认播放…');
      if (server.transcode != null) {
        final connected = server.waitForTranscodeClient();
        await (preparation?.waitForClient(connected) ?? connected);
      }
    }

    try {
      preparation?.check();
      final previous = _session;
      if (previous != null) {
        _session = null;
        await previous._finish();
      }
      await playServer(
        from: server.transcode == null && !confirmPosition ? startPosition : null,
      );
      if (confirmPosition) {
        final time =
            '${startPosition.inMinutes}:${startPosition.inSeconds.remainder(60).toString().padLeft(2, '0')}';
        preparation?.report('电视已接收，正在恢复到 $time…');
        try {
          resumedAt = await controller._confirmStartPosition(
            server,
            startPosition,
            retryWhileLoading: true,
            preparation: preparation,
          );
        } on _CastPositionNotConfirmed {
          preparation?.report('电视未确认进度，正在检查兼容模式…');
          final original = server;
          try {
            server = await original.forDevice(
              device.host,
              position: startPosition,
              remux: true,
              indexCopy: true,
              preparation: preparation,
            );
          } on CastPreparationException {
            rethrow;
          } catch (_) {
            throw CastTranscodeFailed('无法从当前进度开始投屏');
          }
          try {
            await playServer();
            resumedAt = server.transcode?.start;
          } finally {
            await original.close().catchError((Object _) {});
          }
        }
      }
      preparation?.commit();
    } catch (_) {
      await _releaseCastDevice(controller, server, stop: accepted);
      preparation?.check();
      rethrow;
    }
    final session = CastSession._(
      controller,
      server,
      media: media,
      page: page,
      title: title,
      position: resumedAt,
      disposeMedia: disposeMedia,
      webVideo: webVideo,
      resolution: initialResolution ?? defaultResolution,
      playlist: playlist,
      resumePosition: resumePosition,
      savePlayback: savePlayback,
      onPlaybackStarted: onPlaybackStarted,
    );
    session._hdrPolicy = policy;
    _session = session;
    session._notifyPlaybackStarted();
    if (settings != null && (restoreSpeed || restoreVolume)) {
      session._settingsReady = session.restoreSettings(
        (
          speed: restoreSpeed ? settings.speed : CastPlaybackSpeed.normal,
          volume: restoreVolume ? settings.volume : null,
        ),
        position: startPosition ?? resumedAt,
      );
      // A picker can hand off to the remote immediately. Headless callers
      // retain their previous contract of waiting for the settings.
      if (preparation == null) await session.settingsReady;
    }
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
    return session._finish();
  });

  /// A direct rejoin finished after its window disappeared. Leave the TV
  /// playing and avoid disturbing any replacement session.
  Future<void> detach({required CastSession expected}) => _changeSession(() async {
    if (!identical(_session, expected)) return;
    _session = null;
    await expected._finish(stopRenderer: false);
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

}
