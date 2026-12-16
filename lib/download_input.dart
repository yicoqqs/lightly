part of 'main.dart';

// The original paste can contain a share code or a video description. Keep
// it separate from the transient media URL or per-file URL used by the engine.
class _NewDownloadInput {
  _NewDownloadInput(this.id, this.address);

  final String id;
  final String address;
  bool recorded = false;

  _NewDownloadInput? get pending => recorded ? null : this;
}

List<DownloadTask> _parseNewDownloads(
  String text, {
  required String directory,
  required int connections,
  required bool recordInput,
  String? url,
  String? suggestedName,
}) {
  if (CloudShare.singleXunleiPaste(text) case final share?) {
    return [DownloadTask(text, share.platform.label)];
  }
  if (!isValidDownloadDirectory(directory)) {
    throw const FormatException('请输入完整的下载目录路径');
  }

  DownloadTask create(String source, String kind, String original) {
    final task = DownloadTask(source, kind)
      ..downloadDirectory = directory
      ..connections = kind == 'ED2K' ? null : connections;
    if (recordInput) {
      task._newDownloadInput = _NewDownloadInput(task.recordId, original);
    }
    return task;
  }

  final batch = <DownloadTask>[];
  final seen = <String>{};
  final lines = CloudShare.singlePreviewPaste(text) == null
      ? const LineSplitter().convert(text)
      : [text];
  final hasVideo = lines.any(
    (line) =>
        DouyinLink.parse(line) != null || BilibiliLink.parse(line) != null,
  );
  final sourcePattern = RegExp(
    r'https?://|magnet:|ed2k:',
    caseSensitive: false,
  );
  for (final (index, line) in lines.indexed) {
    final source = line.trim();
    if (source.isEmpty) continue;
    if (CloudShare.singlePreviewPaste(source) case final share?) {
      if (seen.add(share.uri.toString())) {
        batch.add(create(source, share.platform.label, source));
      }
      continue;
    }
    final douyin = DouyinLink.parse(source);
    final bilibili = BilibiliLink.parse(source);
    if (douyin != null || bilibili != null) {
      final work = (douyin?.uri ?? bilibili!.uri).toString();
      if (seen.add(work)) {
        batch.add(create(work, douyin != null ? '抖音视频' : 'B 站视频', source));
      }
      continue;
    }
    if (hasVideo && !sourcePattern.hasMatch(source)) continue;
    if (!seen.add(source)) continue;
    if (source.toLowerCase().startsWith('ed2k:')) {
      final link = Ed2kLink.parse(source);
      if (link == null) {
        throw FormatException('第 ${index + 1} 行不是有效的 ED2K 文件链接');
      }
      batch.add(create(source, 'ED2K', source)..filename = link.name);
      continue;
    }
    if (CloudShare.parse(source) case final share?) {
      batch.add(create(source, share.platform.label, source));
      continue;
    }
    final uri = Uri.tryParse(source);
    if (uri != null && BilibiliLink.isUnsupportedWork(uri)) {
      throw const FormatException('当前支持普通 B 站视频，番剧和课程暂未接入');
    }
    if (uri == null ||
        !(const ['http', 'https'].contains(uri.scheme) && uri.host.isNotEmpty ||
            uri.scheme == 'magnet' && uri.queryParameters.containsKey('xt'))) {
      throw FormatException('第 ${index + 1} 行请输入有效的 HTTP、磁力或 ED2K 链接');
    }
    final host = uri.host.toLowerCase();
    final sharePath = uri.pathSegments.firstOrNull;
    if ((host == 'pan.baidu.com' && sharePath == 's') ||
        (const {
              'alipan.com',
              'www.alipan.com',
              'aliyundrive.com',
              'www.aliyundrive.com',
            }.contains(host) &&
            (sharePath == 's' || sharePath == 't'))) {
      throw const FormatException('此版本不再支持此网盘的分享链接');
    }
    final kind = uri.scheme == 'magnet'
        ? '磁力链接'
        : host == 'pan.quark.cn'
        ? '夸克网盘'
        : 'HTTP 文件';
    batch.add(
      create(source, kind, source)
        ..filename = source == url && kind == 'HTTP 文件' ? suggestedName : null,
    );
  }
  return batch;
}
