import 'dart:convert';
import 'dart:io';

import 'cloud_share.dart';

// Keep the supplied URL intact. Re-encoding a signed query can invalidate it.
bool isQuarkDownloadLink(String input) {
  if (input.length > 32768 ||
      RegExp(r'[\s\\#\x00-\x1f\x7f]').hasMatch(input) ||
      !RegExp(
        r'^https://dl(?:-[a-z0-9-]+)?\.drive\.quark\.cn/[^/?]',
        caseSensitive: false,
      ).hasMatch(input)) {
    return false;
  }
  final uri = Uri.tryParse(input);
  return uri != null && uri.path.length > 1 && !uri.hasPort &&
      uri.userInfo.isEmpty && !uri.hasFragment;
}

class QuarkShareException implements Exception {
  const QuarkShareException(this.message);

  final String message;

  @override
  String toString() => message;
}

class QuarkShareSession {
  const QuarkShareSession(this.id, this.token, this.title);

  final String id;
  final String token;
  final String title;
}

class QuarkShareEntry {
  const QuarkShareEntry({
    required this.id,
    required this.name,
    required this.isDirectory,
    required this.size,
    required this.token,
    this.parentId = '0',
  });

  final String id;
  final String name;
  final bool isDirectory;
  final int size;
  final String token;
  final String parentId;
}

typedef QuarkQuota = ({int used, int total});

abstract interface class SharePreviewClient {
  Future<QuarkShareSession> open(CloudShare share, {String? passcode});
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  });
  void close();
}

class QuarkShareClient implements SharePreviewClient {
  QuarkShareClient({Uri? endpoint, this.cookie})
    : _endpoint = endpoint ?? Uri.https('drive-pc.quark.cn');

  static const _timeout = Duration(seconds: 15);
  final Uri _endpoint;
  final String? cookie;
  final _http = HttpClient()..connectionTimeout = _timeout;

  @override
  void close() => _http.close(force: true);

  Future<QuarkQuota> quota() async {
    if (cookie?.isNotEmpty != true) {
      throw const QuarkShareException('请先连接夸克账号');
    }
    final data = await _request(
      'member',
      query: {'fetch_subscribe': 'true', '_ch': 'home'},
    );
    final used = int.tryParse('${data['use_capacity']}');
    final total = int.tryParse('${data['total_capacity']}');
    if (used == null || used < 0 || total == null || total <= 0) {
      throw const QuarkShareException('夸克未返回有效的容量数据');
    }
    return (used: used, total: total);
  }

  Future<String> accountNickname(String credential) async {
    final (status, response) = await _send(
      Uri.https('pan.quark.cn', '/account/info'),
      credential: credential,
    );
    final data = response['data'];
    final nickname = data is Map ? data['nickname'] : null;
    if (status != 200 ||
        response['success'] != true ||
        nickname is! String ||
        nickname.trim().isEmpty) {
      throw const QuarkShareException('夸克未确认登录，请重新登录并导入当前 Cookie');
    }
    return nickname.trim();
  }

  @override
  Future<QuarkShareSession> open(CloudShare share, {String? passcode}) async {
    if (share.platform != CloudPlatform.quark) {
      throw ArgumentError('分享链接必须来自夸克网盘');
    }
    final data = await _request(
      'share/sharepage/token',
      body: {
        'pwd_id': share.id,
        'passcode': passcode ?? share.passcode ?? '',
        'support_visit_limit_private_share': true,
      },
    );
    final token = data['stoken'];
    if (token is! String || token.isEmpty) {
      throw const QuarkShareException('未获取到夸克分享凭证');
    }
    final title = data['title'];
    return QuarkShareSession(share.id, token, title is String ? title : '');
  }

  @override
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  }) => _listPages('share/sharepage/detail', {
    'pwd_id': session.id,
    'stoken': session.token,
    'pdir_fid': directory,
    'ver': '2',
    'force': '0',
    '_size': '100',
    '_fetch_banner': '0',
    '_fetch_share': '0',
    'fetch_relate_conversation': '0',
    '_fetch_total': '1',
    '_sort': 'file_type:asc,file_name:asc',
  });

  Future<List<QuarkShareEntry>> listCloud({String directory = '0'}) {
    if (cookie == null || cookie!.isEmpty) {
      throw const QuarkShareException('请先连接夸克账号');
    }
    return _listPages('file/sort', {
      'uc_param_str': '',
      'pdir_fid': directory,
      '_size': '50',
      '_fetch_total': '1',
      '_fetch_sub_dirs': '0',
      '_sort': 'file_type:asc,updated_at:desc',
      'fetch_all_file': '1',
      'fetch_risk_file_name': '1',
    });
  }

  Future<List<QuarkShareEntry>> _listPages(
    String endpoint,
    Map<String, String> parameters,
  ) async {
    final entries = <String, QuarkShareEntry>{};
    for (var page = 1; page <= 200; page++) {
      final data = await _request(
        endpoint,
        query: {...parameters, '_page': '$page'},
      );
      final list = data['list'];
      if (list is! List) {
        throw const QuarkShareException('夸克响应缺少文件列表');
      }
      final previousCount = entries.length;
      for (final item in list.whereType<Map<String, dynamic>>()) {
        final id = item['fid'];
        final fileName = item['file_name'];
        final name = fileName is String && fileName.isNotEmpty
            ? fileName
            : item['fname'];
        if (id is! String || id.isEmpty || name is! String || name.isEmpty) {
          continue;
        }
        entries.putIfAbsent(
          id,
          () => QuarkShareEntry(
            id: id,
            name: name,
            isDirectory: item['dir'] == true,
            parentId: parameters['pdir_fid'] ?? '0',
            size: (int.tryParse('${item['size']}') ?? 0).clamp(
              0,
              0x7fffffffffffffff,
            ),
            token: item['share_fid_token'] is String
                ? item['share_fid_token'] as String
                : '',
          ),
        );
      }
      if (entries.length == previousCount) return entries.values.toList();
    }
    throw const QuarkShareException('目录超出可预览的分页上限');
  }

  Future<Map<String, dynamic>> _request(
    String path, {
    Map<String, String> query = const {},
    Map<String, Object>? body,
  }) async {
    final uri = _endpoint.replace(
      path: '/1/clouddrive/$path',
      queryParameters: {'pr': 'ucpro', 'fr': 'pc', ...query},
    );
    final (status, decoded) = await _send(uri, body: body, credential: cookie);
    if (status != 200 || decoded['status'] != 200) {
      if (cookie != null &&
          (status == 401 || status == 403 || decoded['code'] == 31001)) {
        throw const QuarkShareException('夸克会话不可用，请在「我的网盘」重新连接');
      }
      final message = decoded['message'];
      throw QuarkShareException(
        message is String && message.isNotEmpty
            ? message
            : '无法读取夸克分享（HTTP $status）',
      );
    }
    final data = decoded['data'];
    if (data is! Map<String, dynamic>) {
      throw const QuarkShareException('夸克响应缺少分享数据');
    }
    return data;
  }

  Future<(int, Map<String, dynamic>)> _send(
    Uri uri, {
    Map<String, Object>? body,
    String? credential,
  }) async {
    final request = await _http
        .openUrl(body == null ? 'GET' : 'POST', uri)
        .timeout(_timeout);
    request.followRedirects = false;
    request.headers
      ..set('Origin', 'https://pan.quark.cn')
      ..set(HttpHeaders.refererHeader, 'https://pan.quark.cn/')
      ..set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
        'AppleWebKit/537.36 quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 '
        'Electron/18.3.5.12-a038f7b798 Safari/537.36 Channel/pckk_other_ch',
      );
    if (credential != null) {
      request.headers.set(HttpHeaders.cookieHeader, credential);
    }
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close().timeout(_timeout);
    final text = await utf8.decoder.bind(response).join().timeout(_timeout);
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      throw QuarkShareException('夸克返回了无法识别的响应（HTTP ${response.statusCode}）');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const QuarkShareException('夸克响应格式有误');
    }
    return (response.statusCode, decoded);
  }
}
