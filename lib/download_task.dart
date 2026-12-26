part of 'main.dart';

enum DownloadFilter {
  all('全部任务'),
  active('下载中'),
  waiting('排队中'),
  paused('已暂停'),
  failed('失败及中断');

  const DownloadFilter(this.label);
  final String label;
}

String? _browserDownloadAddress(String address) {
  final uri = Uri.tryParse(address);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return address;
}

class DownloadTask {
  DownloadTask(this.source, this.kind);
  String source;
  final String kind;
  _NewDownloadInput? _newDownloadInput;
  String? gid;
  int? _browserFileTransferId;
  bool _browserFileSizeUnknown = false;
  bool get _isBrowserFileDownload => kind == '浏览器下载';
  String? submissionId;
  int refreshDelay = 0;
  int? queuePosition;
  bool get needsStatus =>
      pendingAction == null &&
      !submitting &&
      gid != null &&
      state != 'complete' &&
      (state != 'error' || _checkRestoredQuarkFailure);
  int connectionFailures = 0;
  bool submitting = false;

  bool get canResubmit =>
      kind == 'ED2K' ||
      source.startsWith('magnet:') ||
      (const {'HTTP 文件', '抖音视频', 'B 站视频', '下载任务'}.contains(kind) &&
          (source.startsWith('https://') || source.startsWith('http://')));

  void markMissing() {
    gid = null;
    outputPath = null;
    state = 'error';
    queuePosition = null;
    errorMessage = canResubmit ? '下载引擎中找不到任务，可重试' : '任务已失效，请重新选择文件或分享链接';
    speed = '';
    downloadBytesPerSecond = 0;
  }

  List<int>? torrentBytes;
  List<int>? torrentFileIndices;
  ({String torrent, List<int> indices})? magnetSelection;
  String state = '正在提交';
  double progress = 0;
  bool checkingLocalFiles = false;
  String speed = '';
  int downloadBytesPerSecond = 0;
  String progressDetail = '';
  // These fields are valid only for the latest live engine status.
  int? _remoteVerificationGeneration;
  bool _quarkRetryOriginal = false;
  bool _checkRestoredQuarkFailure = false;
  String? _verificationDetail;
  String get _displayProgress => _verificationDetail ?? progressDetail;
  int _statusRevision = 0;
  String? _pendingAction;
  String? get pendingAction => _pendingAction;
  set pendingAction(String? value) {
    if (value != null) {
      // Even a completed action invalidates earlier in-flight status queries.
      _statusRevision++;
      _remoteVerificationGeneration = null;
      _verificationDetail = null;
    }
    _pendingAction = value;
  }

  String? _streamStatus;
  Future<void>? _streamDownload;
  String? errorMessage;
  String? filename;
  String? outputPath;
  String? downloadDirectory;
  int? cloudFolderDepth;
  int? connections;
  final speedSamples = <int>[];
  String? expectedSha256;
  String? bilibiliAudio;
  List<String> bilibiliAudioBackups = const [];
  String? hlsPage;
  String? hlsTaskId;
  int? youtubeHeight;
  HlsDownloadControl? hlsControl;
  bool hlsProgressIndeterminate = false;
  int? completedAt;
  Map<String, String> completedFiles = const {};
  static final _ids = Random.secure();
  // Engine IDs and paths may be reused or change across a retry.
  late String recordId =
      '${DateTime.now().microsecondsSinceEpoch}-${_ids.nextInt(1 << 32)}';
  int playbackRevision = 0;
  // Playback approval is independent of the right to recycle a download.
  String? playbackIdentity;
  int playbackPositionMs = 0;
  VideoTrackPreference? playbackTracks;
  factory DownloadTask.fromRecord(Map<String, dynamic> record) {
    final task = DownloadTask(
      record['source'] as String? ?? '',
      record['kind'] as String? ?? '下载任务',
    );
    if (record['recordId'] case final String id when id.isNotEmpty) {
      task.recordId = id;
    }
    if (record case {
      'downloadInputId': final String id,
      'downloadInputAddress': final String address,
    } when id.isNotEmpty && address.isNotEmpty) {
      task._newDownloadInput = _NewDownloadInput(id, address);
    }
    if (record['playbackRevision'] case final int revision when revision > 0) {
      task.playbackRevision = revision;
    }
    task.gid = record['gid'] as String?;
    task.state = record['state'] as String? ?? 'waiting';
    task.submissionId = record['submissionId'] as String?;
    final rawProgress = record['progress'];
    final progress = rawProgress == null
        ? 0.0
        : double.tryParse('$rawProgress');
    if (progress == null || !progress.isFinite) {
      throw const FormatException('无效的下载进度');
    }
    task.progress = progress.clamp(0.0, 1.0);
    task.progressDetail = record['progressDetail'] as String? ?? '';
    task.errorMessage = record['errorMessage'] as String?;
    // Failed tasks normally don't poll. Reconcile the saved error with the
    // engine once, including direct-link failures from older versions.
    task._checkRestoredQuarkFailure = task._failedQuarkShare != null &&
        (task.errorMessage?.startsWith('未更换夸克下载直链') == true ||
            task.errorMessage?.contains('HTTP 412') == true);
    // Old browser downloads have no engine task to restore.
    if (record['browserSharePage'] is String &&
        ['active', 'waiting', 'paused'].contains(task.state)) {
      task.state = 'error';
      task.progressDetail = '';
      task.errorMessage = '此分享下载任务已停止支持';
    }
    if (task._isBrowserFileDownload &&
        const {'active', 'paused', 'waiting', '正在提交'}.contains(task.state)) {
      task.state = 'error';
      task.errorMessage = '上次浏览器下载已中断';
    }
    task.filename = record['filename'] as String?;
    task.outputPath = record['outputPath'] as String?;
    task.downloadDirectory = record['downloadDirectory'] as String?;
    task.cloudFolderDepth = record['cloudFolderDepth'] as int?;
    task.connections = record['connections'] as int?;
    task.expectedSha256 = record['expectedSha256'] as String?;
    task.bilibiliAudio = record['bilibiliAudio'] as String?;
    if (record['bilibiliAudioBackups'] case final List urls) {
      task.bilibiliAudioBackups = urls.whereType<String>().toList();
    }
    task.hlsPage = record['hlsPage'] as String?;
    task.hlsTaskId = record['hlsTaskId'] as String?;
    task.youtubeHeight = record['youtubeHeight'] as int?;
    if (task.hlsPage != null &&
        !['complete', 'error', 'paused'].contains(task.state)) {
      task.state = 'paused';
      task.progressDetail = '上次下载中断，可继续';
    }
    task.completedAt = record['completedAt'] as int?;
    if (record['completedFiles'] case final Map stamps) {
      task.completedFiles = {
        for (final entry in stamps.entries)
          if (entry.key is String && entry.value is String)
            entry.key as String: entry.value as String,
      };
    }
    if (record['playbackIdentity'] case final String identity
        when identity.isNotEmpty) {
      task.playbackIdentity = identity;
    }
    final playbackPosition = record['playbackPositionMs'];
    if (playbackPosition is int && playbackPosition > 0) {
      task.playbackPositionMs = playbackPosition;
    }
    final trackRecord = record['playbackTracks'];
    if (trackRecord is Map) {
      final audio = trackRecord['audio'];
      final subtitle = trackRecord['subtitle'];
      final external = trackRecord['externalSubtitle'];
      task.playbackTracks = (
        audio: audio is int && audio > 0 ? audio : null,
        subtitle: subtitle is int && subtitle >= 0 ? subtitle : null,
        externalSubtitle: external is String && external.isNotEmpty
            ? external
            : null,
      );
    }
    if (task.isLegacyEd2k && task.state != 'complete') {
      task.state = 'error';
      task.errorMessage = 'Gopeed 已移除，重试可用 aMule 从头下载';
    }
    return task;
  }

  bool get isLegacyEd2k => gid?.startsWith('ed2k-') == true;

  Map<String, dynamic> playbackRecord() => {
    if (playbackRevision > 0) 'playbackRevision': playbackRevision,
    if (playbackIdentity != null) 'playbackIdentity': playbackIdentity,
    if (playbackPositionMs > 0) 'playbackPositionMs': playbackPositionMs,
    if (playbackTracks case final tracks?)
      'playbackTracks': {
        'audio': tracks.audio,
        'subtitle': tracks.subtitle,
        'externalSubtitle': tracks.externalSubtitle,
      },
  };

  Map<String, dynamic> toRecord() => {
    'recordId': recordId,
    'source': source,
    if (_newDownloadInput case final input?) ...{
      'downloadInputId': input.id,
      'downloadInputAddress': input.address,
    },
    'kind': kind,
    'gid': gid,
    if (submissionId != null) 'submissionId': submissionId,
    'state': state,
    'progress': progress,
    'progressDetail': progressDetail,
    'errorMessage': errorMessage,
    'filename': filename,
    'outputPath': outputPath,
    'downloadDirectory': downloadDirectory,
    if (cloudFolderDepth != null) 'cloudFolderDepth': cloudFolderDepth,
    'connections': connections,
    'expectedSha256': expectedSha256,
    if (bilibiliAudio != null) 'bilibiliAudio': bilibiliAudio,
    if (bilibiliAudioBackups.isNotEmpty)
      'bilibiliAudioBackups': bilibiliAudioBackups,
    if (hlsPage != null) 'hlsPage': hlsPage,
    if (hlsTaskId != null) 'hlsTaskId': hlsTaskId,
    if (youtubeHeight != null) 'youtubeHeight': youtubeHeight,
    'completedAt': completedAt,
    if (completedFiles.isNotEmpty) 'completedFiles': completedFiles,
    ...playbackRecord(),
    if (kind == 'ED2K') 'ed2kBackend': isLegacyEd2k ? 'gopeed' : 'amule',
  };

  String? get downloadLink {
    if (_isBrowserFileDownload) return _browserDownloadAddress(source);
    if (kind == 'ED2K') return source;
    final uri = Uri.tryParse(source);
    if (uri == null) return null;
    if ((uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty) {
      return source;
    }
    return uri.scheme == 'magnet' ? source : null;
  }

  bool get hasEngineTask =>
      gid?.startsWith('http-') == true ||
      gid?.startsWith('bt-') == true ||
      gid?.startsWith('amule-') == true;

  CloudShare? get expiredQuarkShare =>
      isExpiredQuarkShare(errorMessage) ? _failedQuarkShare : null;

  CloudShare? get _retryableQuarkShare =>
      _quarkRetryOriginal ? _failedQuarkShare : expiredQuarkShare;

  CloudShare? get _failedQuarkShare {
    if (state != 'error' ||
        kind != CloudPlatform.quark.label ||
        gid?.startsWith('http-') != true) {
      return null;
    }
    final share = CloudShare.parse(source);
    return share?.platform == CloudPlatform.quark ? share : null;
  }

  String get displayName {
    if (filename != null && filename!.isNotEmpty) return filename!;
    if (kind == '种子文件') return source;
    if (kind == '磁力链接') return '正在获取磁力资源信息';
    final uri = Uri.tryParse(source);
    final name = uri?.pathSegments.where((part) => part.isNotEmpty).lastOrNull;
    return name == null || name.isEmpty ? kind : name;
  }

  String get engineLabel {
    if (kind == 'ED2K') {
      return isLegacyEd2k ? 'ED2K · Gopeed（旧任务）' : 'ED2K · aMule';
    }
    if (gid?.startsWith('http-') == true) return 'HTTP · Rust';
    if (gid?.startsWith('bt-') == true) return 'BT · Rust';
    if (gid != null) return '旧版任务';
    if (kind == '磁力链接' || kind == '磁力 / BT' || kind == '种子文件') {
      return 'BT · Rust';
    }
    return kind;
  }

  bool get inQueue => state != 'complete';
  DownloadFilter get filter => switch (state) {
    'active' => DownloadFilter.active,
    'waiting' || '正在提交' => DownloadFilter.waiting,
    'paused' => DownloadFilter.paused,
    _ => DownloadFilter.failed,
  };

  String get statusLabel {
    if (pendingAction != null) return pendingAction!;
    if (_streamStatus != null) return _streamStatus!;
    if (checkingLocalFiles && state == 'active') return '正在校验本地文件';
    if (state == 'error') {
      if (_quarkRetryOriginal) {
        if (errorMessage?.contains('HTTP 412') == true) {
          return '夸克拒绝了直链请求（HTTP 412），进度已保留。点击重试可用原分享续传';
        }
        if (errorMessage?.contains('新链接的文件大小不匹配或不支持分段续传') == true) {
          return '上次未能确认直链是否支持续传，进度已保留。点击重试可用原分享续传';
        }
      }
      if (expiredQuarkShare != null) return '夸克分享凭证已过期，点击重试可重新验证并续传';
      return errorMessage?.isNotEmpty == true ? '下载失败：$errorMessage' : '下载失败';
    }
    if (state == 'active' && progress == 0 && speed == '0 B/s') {
      if (kind == '磁力链接' || kind == '磁力 / BT' || kind == '种子文件') {
        return progressDetail.isEmpty ? '正在寻找节点或获取种子信息' : '等待节点数据';
      }
      return progressDetail.isEmpty ? '正在连接源站' : '等待源站数据';
    }
    return const {
          'active': '下载中',
          'waiting': '排队中',
          'paused': '已暂停',
          'complete': '已完成',
          'removed': '已移除',
        }[state] ??
        state;
  }
}
