enum CloudPlatform {
  quark('夸克网盘'),
  uc('UC 网盘'),
  xunlei('迅雷网盘'),
  c139('139 网盘'),
  pan123('123 云盘'),
  pan115('115 网盘'),
  ilanzou('蓝奏云优享版'),
  lanzou('蓝奏云');

  const CloudPlatform(this.label);
  final String label;

  bool get hasNativeSharePreview =>
      this == uc || this == lanzou;
  bool get hasDirectSharePreview => this == quark || hasNativeSharePreview;
}

class CloudShare {
  const CloudShare(this.platform, this.uri, this.id, this.passcode);

  final CloudPlatform platform;
  final Uri uri;
  final String id;
  final String? passcode;

  static final _url = RegExp(
    r'''https?://[^\s，。；）<>"']+''',
    caseSensitive: false,
  );
  static final _textCode = RegExp(
    r'(?:提取码|访问码|密码)\s*[:：]?\s*([a-zA-Z0-9]{4,8})\b',
  );
  static final _downloadSource = RegExp(
    r'''https?://[^\s，。；）<>"']+|(?:magnet|ed2k):''',
    caseSensitive: false,
  );
  static final _simpleId = RegExp(r'^[a-zA-Z0-9]+$');
  static final _shareId = RegExp(r'^[a-zA-Z0-9_-]+$');
  static final _xunleiCode = RegExp(r'^[a-zA-Z0-9]+$');
  static final _pan123Key = RegExp(r'^[a-zA-Z0-9]+-[a-zA-Z0-9]+$');
  static final _pan115Code = RegExp(r'^sw[a-zA-Z0-9]+$', caseSensitive: false);
  static final _pan115Command = RegExp(
    r'^(sw[a-zA-Z0-9]{8,})-([a-zA-Z0-9]{4,8})$',
    caseSensitive: false,
  );
  static final _c139Id = RegExp(r'(?:^|/)w/i/([a-zA-Z0-9_-]+)(?:$|[/?])');
  static final _ilanzouHost = RegExp(r'(?:^|\.)ilanzou\.(?:com|net|org|cn)$');
  static final _lanzouHost = RegExp(
    r'(?:^|\.)(?:lanzou[a-z0-9-]*|lan[zs]o[ux])\.(?:com|net|org|cn)$',
  );
  static const _pan123Hosts = {
    '123pan.com',
    '123pan.cn',
    '123865.com',
    '123865.cn',
  };
  static const _pan115Hosts = {'115.com', '115cdn.com', '115rc.com'};

  static CloudShare? parse(String text) {
    for (final match in _url.allMatches(text)) {
      final raw = match[0]!.replaceFirst(RegExp(r'[,;\)\]\}]+$'), '');
      final uri = Uri.tryParse(raw);
      if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) continue;
      final suffix = text.substring(match.end);
      final nextUrl = _url.firstMatch(suffix);
      final share = _parseUri(
        uri,
        _textCode.firstMatch(suffix.substring(0, nextUrl?.start))?.group(1),
      );
      if (share != null) return share;
    }
    return null;
  }

  // 迅雷的复制内容可能把链接、提取码和使用说明分到多行。
  static CloudShare? singleXunleiPaste(String text) {
    if (_downloadSource.allMatches(text).take(2).length != 1) return null;
    final share = parse(text);
    return share?.platform == CloudPlatform.xunlei ? share : null;
  }

  static CloudShare? singlePreviewPaste(String text) {
    if (_downloadSource.allMatches(text).take(2).length != 1) return null;
    final share = parse(text);
    return share?.platform.hasDirectSharePreview == true ? share : null;
  }

  static CloudShare? _parseUri(Uri uri, String? textCode) {
    final host = uri.host.toLowerCase();
    final bareHost = host.startsWith('www.') ? host.substring(4) : host;
    final path = uri.pathSegments.where((part) => part.isNotEmpty).toList();
    final id = path.length == 2 && path.first == 's' ? path.last : '';
    final query = uri.queryParameters;
    final code = query['pwd'] ?? textCode;
    CloudShare? share(CloudPlatform platform, RegExp pattern, String value) =>
        pattern.hasMatch(value) ? CloudShare(platform, uri, value, code) : null;

    switch (host) {
      case 'pan.quark.cn':
        return share(CloudPlatform.quark, _simpleId, id);
      case 'drive.uc.cn':
        return share(CloudPlatform.uc, _simpleId, id);
      case 'pan.xunlei.com':
        if (!_shareId.hasMatch(id) || uri.hasPort) return null;
        final passcode = [query['pass_code'], query['pwd'], textCode]
            .whereType<String>()
            .map((value) => value.trim())
            .where(_xunleiCode.hasMatch)
            .firstOrNull;
        return CloudShare(CloudPlatform.xunlei, uri, id, passcode);
      case 'yun.139.com':
        if (!uri.path.startsWith('/shareweb/')) return null;
        final matched = _c139Id.firstMatch('${uri.path}/${uri.fragment}');
        return share(CloudPlatform.c139, _shareId, matched?.group(1) ?? '');
    }
    if (_pan123Hosts.contains(bareHost)) {
      final key = uri.path == '/api/srr' ? query['sk'] ?? '' : id;
      return share(CloudPlatform.pan123, _pan123Key, key);
    }
    if (host.endsWith('.share.123pan.cn') &&
        path.length == 2 &&
        path.first == '123pan') {
      return share(CloudPlatform.pan123, _shareId, path.last);
    }
    if (_pan115Hosts.contains(bareHost)) {
      if (_pan115Code.hasMatch(id)) {
        return CloudShare(
          CloudPlatform.pan115,
          uri,
          id,
          query['password'] ?? textCode,
        );
      }
      final command = path.length == 1
          ? _pan115Command.firstMatch(path.single)
          : null;
      return command == null
          ? null
          : CloudShare(CloudPlatform.pan115, uri, command[1]!, command[2]);
    }
    final isPremium = _ilanzouHost.hasMatch(host);
    if (isPremium || _lanzouHost.hasMatch(host)) {
      final value = isPremium ? id : (path.length == 1 ? path.single : '');
      if (!(isPremium ? _shareId : _simpleId).hasMatch(value)) return null;
      return CloudShare(
        isPremium ? CloudPlatform.ilanzou : CloudPlatform.lanzou,
        uri,
        value,
        query['pwd'] ??
            query['pass'] ??
            query['passcode'] ??
            query['password'] ??
            textCode,
      );
    }
    return null;
  }
}
