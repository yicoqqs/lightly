import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

class DouyinLink {
  const DouyinLink._(this.uri);

  final Uri uri;
  bool get isShortLink => uri.host == 'v.douyin.com';
  static final _url = RegExp(
    r'https?://[^\s\u3000，。！？；、“”‘’（）<>]+',
    caseSensitive: false,
  );
  static final _work = RegExp(r'^/(?:share/)?(video|note)/(\d{8,30})/?$');
  static final _workId = RegExp(r'^\d{8,30}$');
  static final _short = RegExp(r'^/[A-Za-z0-9]+/?$');
  static const _hosts = {
    'www.douyin.com',
    'douyin.com',
    'v.douyin.com',
    'www.iesdouyin.com',
    'iesdouyin.com',
  };

  static DouyinLink? parse(String text) {
    for (final match in _url.allMatches(text)) {
      final candidate = Uri.tryParse(
        match.group(0)!.replaceFirst(RegExp(r'[.,!;:)\]]+$'), ''),
      );
      if (candidate == null ||
          !_hosts.contains(candidate.host) ||
          candidate.userInfo.isNotEmpty ||
          candidate.port != (candidate.scheme == 'https' ? 443 : 80)) {
        continue;
      }
      final work = _work.firstMatch(candidate.path);
      if (work != null) {
        return DouyinLink._(
          Uri.https('www.douyin.com', '/${work[1]}/${work[2]}'),
        );
      }
      if ((candidate.host == 'www.douyin.com' ||
              candidate.host == 'douyin.com') &&
          (candidate.path == '/jingxuan' || candidate.path == '/jingxuan/')) {
        final ids = candidate.queryParametersAll['modal_id'];
        if (ids != null && ids.length == 1 && _workId.hasMatch(ids.single)) {
          return DouyinLink._(
            Uri.https('www.douyin.com', '/video/${ids.single}'),
          );
        }
      }
      if (candidate.host == 'v.douyin.com' && _short.hasMatch(candidate.path)) {
        return DouyinLink._(Uri.https(candidate.host, candidate.path));
      }
    }
    return null;
  }

  Future<Uri> resolveWork() async {
    if (!isShortLink) return uri;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      var current = uri;
      for (var hop = 0; hop < 6; hop++) {
        final request = await client
            .getUrl(current)
            .timeout(const Duration(seconds: 8));
        request.followRedirects = false;
        request.headers.set(
          HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile Safari/604.1',
        );
        final response = await request.close().timeout(
          const Duration(seconds: 8),
        );
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (!response.isRedirect || location == null) break;
        final redirect = current.resolve(location);
        final link = parse(redirect.toString());
        if (link == null) break;
        if (link.uri.host == 'www.douyin.com') return link.uri;
        current = link.uri;
      }
      throw const FormatException('无法展开抖音短链接，请试试完整作品链接');
    } finally {
      client.close(force: true);
    }
  }
}

typedef DouyinQuality = ({Uri url, int width, int height});

class DouyinVideo {
  const DouyinVideo(this.options, this.title, this.author);

  final List<DouyinQuality> options;
  final String title;
  final String author;

  static const _channel = MethodChannel('clear_download/douyin');
  static int _nextRequestId = 0;

  static String newRequestId() => (++_nextRequestId).toString();

  static Future<bool> signIn() async =>
      await const MethodChannel(
        'clear_download/quark_login',
      ).invokeMethod<bool>('openDouyin') ??
      false;

  static Future<DouyinVideo> resolve(
    DouyinLink link, {
    required String requestId,
    required bool Function() cancelled,
    void Function()? onReadingWork,
  }) async {
    if (!Platform.isWindows && !Platform.isAndroid && !Platform.isMacOS) {
      throw const FormatException('当前平台暂未接入抖音解析');
    }
    final work = await link.resolveWork().timeout(const Duration(seconds: 15));
    if (!work.path.startsWith('/video/')) {
      throw const FormatException('当前支持抖音视频作品，图文作品暂不支持');
    }
    if (cancelled()) throw const FormatException('解析已取消');
    onReadingWork?.call();
    final script = await rootBundle.loadString('assets/douyin_video.js');
    if (cancelled()) throw const FormatException('解析已取消');
    final result = await _channel.invokeMethod<String>('resolve', {
      'requestId': requestId,
      'url': work.toString(),
      'script': script,
    });
    if (result == null) throw const FormatException('没有找到可下载的视频');
    return fromJson(jsonDecode(result));
  }

  static Future<void> cancel(String requestId) async {
    if (Platform.isWindows || Platform.isAndroid || Platform.isMacOS) {
      await _channel.invokeMethod<void>('cancel', {'requestId': requestId});
    }
  }

  static DouyinVideo fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('没有找到可下载的视频');
    }
    final byResolution =
        <int, ({DouyinQuality option, int bitrate, bool avc})>{};
    for (final entry
        in json['options'] is List ? json['options'] as List : const []) {
      if (entry is! Map) continue;
      final url = _mediaUrl(entry['url']);
      final width = entry['width'];
      final height = entry['height'];
      if (url == null ||
          width is! int ||
          height is! int ||
          width <= 0 ||
          height <= 0) {
        continue;
      }
      final resolution = width < height ? width : height;
      final bitrate = entry['bitrate'] is int ? entry['bitrate'] as int : 0;
      final avc = entry['codec'] == 'h264' || entry['codec'] == 'avc';
      final previous = byResolution[resolution];
      if (previous == null ||
          (avc && !previous.avc) ||
          (avc == previous.avc && bitrate > previous.bitrate)) {
        byResolution[resolution] = (
          option: (url: url, width: width, height: height),
          bitrate: bitrate,
          avc: avc,
        );
      }
    }
    final resolutions = byResolution.keys.toList()
      ..sort((a, b) => b.compareTo(a));
    final options = [
      for (final resolution in resolutions) byResolution[resolution]!.option,
    ];
    if (options.isEmpty) {
      final fallback = _mediaUrl(json['url']);
      final variants = json['options'];
      final firstVariant = variants is List
          ? variants
                .whereType<Map>()
                .map((entry) => _mediaUrl(entry['url']))
                .whereType<Uri>()
                .firstOrNull
          : null;
      final url = fallback ?? firstVariant;
      if (url == null) throw const FormatException('抖音返回了无法下载的媒体地址');
      options.add((url: url, width: 0, height: 0));
    }
    final title = json['title'];
    final author = json['author'];
    return DouyinVideo(
      options,
      title is String && title.trim().isNotEmpty ? title.trim() : '抖音视频',
      author is String ? author.trim() : '',
    );
  }

  static Uri? _mediaUrl(Object? value) {
    final url = value is String ? Uri.tryParse(value) : null;
    const domains = [
      'douyinvod.com',
      'douyin.com',
      'bytecdn.cn',
      'bytecdn.com',
      'byteimg.com',
      'byteimg.cn',
      'ibytedtos.com',
      'snssdk.com',
      'amemv.com',
    ];
    if (url == null ||
        url.scheme != 'https' ||
        url.userInfo.isNotEmpty ||
        url.port != 443 ||
        !domains.any(
          (domain) => url.host == domain || url.host.endsWith('.$domain'),
        )) {
      return null;
    }
    return url;
  }
}
