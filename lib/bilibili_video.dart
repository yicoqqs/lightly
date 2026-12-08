import 'dart:convert';
import 'dart:io';

class BilibiliLink {
  const BilibiliLink(this.uri, this.id, this.page);

  final Uri uri;
  final String? id;
  final int page;
  static final _url = RegExp(
    r'https?://[^\s\u3000，。！？；、“”‘’（）<>]+',
    caseSensitive: false,
  );
  static final _video = RegExp(r'^/video/(BV[A-Za-z0-9]{10}|av\d+)/?$');
  static const _hosts = {'www.bilibili.com', 'm.bilibili.com', 'bilibili.com'};

  static bool isUnsupportedWork(Uri uri) =>
      _hosts.contains(uri.host) &&
      (uri.path.startsWith('/bangumi/play/') ||
          uri.path.startsWith('/cheese/play/'));

  static BilibiliLink? parse(String text) {
    for (final match in _url.allMatches(text)) {
      final uri = Uri.tryParse(
        match[0]!.replaceFirst(RegExp(r'[.,!;:)\]]+$'), ''),
      );
      if (uri == null ||
          uri.userInfo.isNotEmpty ||
          uri.port != (uri.scheme == 'https' ? 443 : 80)) {
        continue;
      }
      if (uri.host == 'b23.tv' &&
          RegExp(r'^/[A-Za-z0-9]+/?$').hasMatch(uri.path)) {
        return BilibiliLink(Uri.https(uri.host, uri.path), null, 1);
      }
      if (!_hosts.contains(uri.host)) {
        continue;
      }
      final id = _video.firstMatch(uri.path)?[1];
      if (id == null) continue;
      final page = int.tryParse(uri.queryParameters['p'] ?? '') ?? 1;
      final selected = page > 0 ? page : 1;
      return BilibiliLink(
        Uri.https('www.bilibili.com', '/video/$id', {
          if (selected > 1) 'p': '$selected',
        }),
        id,
        selected,
      );
    }
    return null;
  }
}

typedef BilibiliPart = ({int cid, int index, String title});
typedef BilibiliMedia = ({
  Uri url,
  Uri? audioUrl,
  List<Uri> audioBackups,
  int size,
  int qualityCode,
  Map<int, String> qualities,
});

class BilibiliVideo {
  const BilibiliVideo(
    this.id,
    this.title,
    this.author,
    this.parts,
    this.initialPart,
  );

  final String id;
  final String title;
  final String author;
  final List<BilibiliPart> parts;
  final int initialPart;

  static BilibiliVideo fromJson(Map<String, dynamic> data, int page) {
    final id = data['bvid'];
    if (id is! String || !RegExp(r'^BV[A-Za-z0-9]{10}$').hasMatch(id)) {
      throw const FormatException('B 站没有返回有效的作品编号');
    }
    final parts = <BilibiliPart>[];
    for (final row in data['pages'] as List? ?? const []) {
      if (row is! Map) continue;
      if (row['cid'] case final int cid when cid > 0) {
        parts.add((
          cid: cid,
          index: parts.length + 1,
          title: '${row['part'] ?? ''}',
        ));
      }
    }
    if (data['cid'] case final int cid when cid > 0 && parts.isEmpty) {
      parts.add((cid: cid, index: 1, title: ''));
    }
    if (parts.isEmpty) throw const FormatException('找不到可用的视频分 P');
    final title = data['title'] as String?;
    return BilibiliVideo(
      id,
      title == null || title.trim().isEmpty ? id : title.trim(),
      (data['owner'] as Map?)?['name'] as String? ?? '',
      parts,
      page.clamp(1, parts.length) - 1,
    );
  }
}

class BilibiliClient {
  BilibiliClient({this.cookie = ''})
    : _http = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  final HttpClient _http;
  final String cookie;
  static const _agent =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile Safari/604.1';

  Future<HttpClientResponse> _get(Uri uri) async {
    final request = await _http
        .getUrl(uri)
        .timeout(const Duration(seconds: 10));
    request.followRedirects = false;
    request.headers.set(HttpHeaders.userAgentHeader, _agent);
    request.headers.set(HttpHeaders.refererHeader, 'https://www.bilibili.com/');
    if (uri.host == 'api.bilibili.com' && cookie.isNotEmpty) {
      request.headers.set(HttpHeaders.cookieHeader, cookie);
    }
    return request.close().timeout(const Duration(seconds: 10));
  }

  Future<BilibiliLink> _expand(BilibiliLink link) async {
    for (var hop = 0; hop < 5; hop++) {
      if (link.id != null) return link;
      final response = await _get(link.uri);
      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.drain<void>().timeout(const Duration(seconds: 4));
      if (!response.isRedirect || location == null) break;
      final redirect = link.uri.resolve(location);
      if (BilibiliLink.isUnsupportedWork(redirect)) {
        throw const FormatException('当前支持普通 B 站视频，番剧和课程暂未接入');
      }
      final next = BilibiliLink.parse(redirect.toString());
      if (next == null) break;
      link = next;
    }
    if (link.id != null) return link;
    throw const FormatException('无法展开 B 站短链，请尝试完整作品链接');
  }

  Future<Map<String, dynamic>> _api(
    String path,
    Map<String, String> query,
  ) async {
    final response = await _get(Uri.https('api.bilibili.com', path, query));
    if (response.statusCode == 412) {
      throw const FormatException('B 站暂时拒绝解析请求，请稍后重试');
    }
    if (response.statusCode != 200) {
      throw FormatException('B 站请求失败（HTTP ${response.statusCode}）');
    }
    final text = await response
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 10));
    final data = jsonDecode(text) as Map<String, dynamic>;
    if (data['code'] != 0 || data['data'] is! Map<String, dynamic>) {
      throw FormatException(
        'B 站暂未返回可用数据：${data['message'] ?? data['code'] ?? '未知错误'}',
      );
    }
    return data['data'] as Map<String, dynamic>;
  }

  Future<BilibiliVideo> inspect(BilibiliLink link) async {
    final resolved = await _expand(link).timeout(const Duration(seconds: 20));
    final id = resolved.id!;
    return BilibiliVideo.fromJson(
      await _api(
        '/x/web-interface/view',
        id.startsWith('BV') ? {'bvid': id} : {'aid': id.substring(2)},
      ),
      resolved.page,
    );
  }

  Future<String> accountName() async {
    final data = await _api('/x/web-interface/nav', {});
    final name = data['uname'];
    if (data['isLogin'] != true || name is! String || name.trim().isEmpty) {
      throw const FormatException('B 站登录未生效，请重新登录');
    }
    return name;
  }

  Future<BilibiliMedia> media(
    BilibiliVideo video,
    BilibiliPart part, {
    int? quality,
    bool progressiveOnly = false,
  }) async {
    final query = {
      'bvid': video.id,
      'cid': '${part.cid}',
      'qn': '${quality ?? (cookie.isEmpty ? 80 : 127)}',
      'fnver': '0',
    };
    if (cookie.isNotEmpty && !progressiveOnly) {
      final data = await _api('/x/player/playurl', {
        ...query,
        'fnval': '4048',
        'fourk': '1',
      });
      final dash = parseDash(data, requested: quality);
      if (dash != null) return dash;
    }
    return parseMedia(
      await _api('/x/player/playurl', {
        ...query,
        'fnval': '1',
        'platform': 'html5',
        'high_quality': '1',
      }),
    );
  }

  static BilibiliMedia? parseDash(Map<String, dynamic> data, {int? requested}) {
    _rejectPreview(data);
    final dash = data['dash'] as Map?;
    if (dash == null) return null;
    final tracks = <int, ({Uri url, bool avc, int bitrate})>{};
    for (final entry in dash['video'] as List? ?? const []) {
      if (entry is! Map || entry['id'] is! int) continue;
      final code = entry['id'] as int;
      final url = _trackUrl(entry, entry['baseUrl'] ?? entry['base_url']);
      if (code <= 0 || url == null) continue;
      final avc = entry['codecid'] == 7;
      final bitrate = entry['bandwidth'] as int? ?? 0;
      final current = tracks[code];
      if (current == null ||
          (avc && !current.avc) ||
          (avc == current.avc && bitrate > current.bitrate)) {
        tracks[code] = (url: url, avc: avc, bitrate: bitrate);
      }
    }
    var audio = const <Uri>[];
    var audioBitrate = -1;
    for (final entry in dash['audio'] as List? ?? const []) {
      if (entry is! Map) continue;
      final urls = _trackUrls(entry, entry['baseUrl'] ?? entry['base_url']);
      final bitrate = entry['bandwidth'] as int? ?? 0;
      if (urls.isNotEmpty && bitrate > audioBitrate) {
        audio = urls;
        audioBitrate = bitrate;
      }
    }
    if (tracks.isEmpty || audio.isEmpty) return null;
    final codes = tracks.keys.toList()..sort((a, b) => b.compareTo(a));
    final code = requested == null
        ? codes.first
        : codes.firstWhere(
            (value) => value <= requested,
            orElse: () => codes.last,
          );
    return (
      url: tracks[code]!.url,
      audioUrl: audio.first,
      audioBackups: audio.skip(1).take(8).toList(growable: false),
      size: 0,
      qualityCode: code,
      qualities: {for (final value in codes) value: qualityLabel(value)},
    );
  }

  static void _rejectPreview(Map<String, dynamic> data) {
    if (data['is_preview'] == 1 || data['is_preview'] == true) {
      throw const FormatException('B 站只提供试看，无法下载完整视频');
    }
  }

  static BilibiliMedia parseMedia(Map<String, dynamic> data) {
    _rejectPreview(data);
    final items = data['durl'] as List?;
    if (items == null || items.isEmpty) {
      throw const FormatException('B 站未返回公开视频直链，作品可能需要登录或购买');
    }
    if (items.length != 1) throw const FormatException('该作品只提供多段视频，暂无法保存为单个文件');
    final item = items.single as Map;
    final url = _trackUrl(item, item['url']);
    if (url == null) throw const FormatException('B 站返回了不支持的媒体地址');
    final quality = data['quality'] as int? ?? 0;
    final offered = <int, String>{};
    final restricted = <int>{};
    for (final format in data['support_formats'] as List? ?? const []) {
      if (format is! Map || format['quality'] is! int) continue;
      final code = format['quality'] as int;
      if (format['need_login'] == true ||
          format['need_login'] == 1 ||
          format['need_vip'] == true ||
          format['need_vip'] == 1) {
        restricted.add(code);
      }
      if (code > 0 && code <= quality) offered[code] = qualityLabel(code);
    }
    for (final code in data['accept_quality'] as List? ?? const []) {
      if (code is int && code > 0 && code <= quality) {
        offered.putIfAbsent(code, () => qualityLabel(code));
      }
    }
    offered.removeWhere((code, _) => restricted.contains(code));
    offered[quality] = qualityLabel(quality);
    final codes = offered.keys.toList()..sort((a, b) => b.compareTo(a));
    return (
      url: url,
      audioUrl: null,
      audioBackups: const [],
      size: item['size'] as int? ?? 0,
      qualityCode: quality,
      qualities: {for (final code in codes) code: offered[code]!},
    );
  }

  static Uri? _trackUrl(Map track, Object? primary) =>
      _trackUrls(track, primary).firstOrNull;

  static List<Uri> _trackUrls(Map track, Object? primary) {
    final urls = track['backupUrl'] ?? track['backup_url'];
    return {
      for (final candidate in [primary, if (urls is List) ...urls])
        if (_mediaUrl(candidate) case final url?) url,
    }.toList(growable: false);
  }

  static Uri? _mediaUrl(Object? value) {
    if (value is! String) return null;
    var url = Uri.tryParse(value);
    if (url?.scheme == 'http') url = url!.replace(scheme: 'https', port: 443);
    const domains = [
      'bilivideo.com',
      'bilivideo.cn',
      'bilibili.com',
      'biliapi.net',
    ];
    if (url == null ||
        url.scheme != 'https' ||
        url.userInfo.isNotEmpty ||
        url.port != 443 ||
        !domains.any(
          (domain) => url!.host == domain || url.host.endsWith('.$domain'),
        )) {
      return null;
    }
    return url;
  }

  static String qualityLabel(int code) => switch (code) {
    6 => '240P',
    16 => '360P',
    32 => '480P',
    64 => '720P',
    74 => '720P 60帧',
    80 => '1080P',
    112 => '1080P 高码率',
    116 => '1080P 60帧',
    120 => '4K',
    125 => 'HDR',
    126 => '杜比视界',
    127 => '8K',
    _ => '当前可用画质',
  };

  void close() => _http.close(force: true);
}
