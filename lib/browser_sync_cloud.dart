part of 'browser_sync.dart';

typedef _CloudSnapshot = ({
  SyncState state,
  String fileName,
  SyncState? sharedState,
  String? content,
  Map<String, String> obsolete,
});

typedef _CloudFile = ({SyncState state, bool shared});

final _legacyDeviceFile = RegExp('^$syncDevicePrefix[a-f0-9]{32}\\.json\$');

extension _SingleFileSync on BrowserSync {
  Future<Map<String, dynamic>> _getCloudGist(GistSyncApi api) async {
    final gist = await api.request('GET');
    if (gist['truncated'] == true) {
      throw SyncFailure('代码片段文件列表不完整，已停止同步');
    }
    return gist;
  }

  Future<_CloudSnapshot> _readCloud(GistSyncApi api) async {
    final gist = await _getCloudGist(api);
    final files = gist['files'] as Map? ?? const {};
    final names =
        files.keys
            .cast<String>()
            .where(
              (name) =>
                  name == syncSharedFileName ||
                  _legacyDeviceFile.hasMatch(name),
            )
            .toList()
          ..sort();
    if (names.length > 512) throw SyncFailure('同步文件数量超过限制');
    final hasVersionedFiles = names.isNotEmpty;
    if (files.containsKey(syncFileName)) names.add(syncFileName);

    final syncFiles = <String, String>{};
    final usedCacheKeys = <String>{};
    String? sharedName;
    SyncState? sharedState;
    var state = SyncState();
    for (final name in names) {
      final content = api.content(gist, name)!;
      final cacheKey = '$name:$content';
      var file = _remoteCache[cacheKey];
      if (file == null) {
        try {
          file = await _decodeCloudFile(name, content);
        } on SecretBoxAuthenticationError {
          // A v1 snapshot is already obsolete when a versioned file exists.
          // Leave it untouched if the current password cannot authenticate it.
          if (name == syncFileName && hasVersionedFiles) continue;
          rethrow;
        } on FormatException {
          if (name == syncFileName && hasVersionedFiles) continue;
          rethrow;
        }
        _remoteCache[cacheKey] = file;
      }
      usedCacheKeys.add(cacheKey);
      syncFiles[name] = content;
      if (file.shared && (sharedName == null || name == syncSharedFileName)) {
        sharedName = name;
        sharedState = file.state;
      }
      // An old, unversioned snapshot must not resurrect deleted entries.
      if (name != syncFileName || file.shared || !hasVersionedFiles) {
        state = state.merge(file.state);
      }
    }
    _remoteCache.removeWhere((key, _) => !usedCacheKeys.contains(key));

    var fileName = sharedName ?? syncSharedFileName;
    if (sharedName == null && api._newFileLimitReached(files.length)) {
      if (syncFiles.isEmpty) {
        throw SyncFailure('Gitee 代码片段已满（10 个文件），无法创建共享同步文件', retryable: false);
      }
      // Reuse one occupied slot so a full Gist can migrate without first
      // deleting data. The encrypted payload marks this file as shared.
      fileName = syncFiles.keys.first;
    }
    final content = syncFiles.remove(fileName);
    return (
      state: state,
      fileName: fileName,
      sharedState: sharedState,
      content: content,
      obsolete: syncFiles,
    );
  }

  Future<_CloudFile> _decodeCloudFile(String name, String content) async {
    final payload = await SyncCipher.decrypt(content, password);
    final shared = payload['shared'] == true;
    if (name == syncFileName && !shared) {
      final documents = BrowserSync._syncDocuments(payload);
      _validate(documents);
      return (state: SyncState.legacy(documents), shared: false);
    }
    if (!shared &&
        (name == syncSharedFileName ||
            payload['device'] !=
                name.substring(syncDevicePrefix.length, name.length - 5))) {
      throw const FormatException('Invalid sync file identity');
    }
    final state = BrowserSync._syncState(payload);
    _validate(BrowserSync._syncDocuments(expandSyncRecords(state.values())));
    return (state: state, shared: shared);
  }

  Future<void> _writeSharedCloud(
    GistSyncApi api,
    _CloudSnapshot cloud,
    SyncState state,
    Map<String, dynamic> local,
  ) async {
    final sharedState = cloud.sharedState;
    final changed =
        sharedState != null &&
        syncCanonical(state.toJson()) != syncCanonical(sharedState.toJson());
    final migrating =
        sharedState == null &&
        (cloud.content != null ||
            cloud.obsolete.isNotEmpty ||
            state.records.isNotEmpty);
    if (!changed && !migrating && cloud.obsolete.isEmpty) return;

    var expected = cloud.content;
    if (changed || migrating) {
      final payload = await SyncCipher.encrypt({
        ...state.toJson(),
        'shared': true,
      }, password);
      final size = utf8.encode(payload).length;
      if (size > maxSyncFileBytes) {
        throw SyncFailure(
          '同步数据加密压缩后仍为 ${(size / 1024).ceil()} KB，超过单文件上限，已保留本地数据',
          retryable: false,
        );
      }
      // Keep changes available to retry if the server commits but the
      // response is lost.
      _write(
        _outbox,
        await SyncCipher.encrypt({
          'state': state.toJson(),
          'baseline': local,
        }, password),
      );
      await api.request('PATCH', payload, cloud.fileName);
      expected = payload;
    }

    final confirmed = await _confirmSharedUpload(
      api,
      cloud.fileName,
      expected!,
    );
    final obsolete = <String>[];
    for (final entry in cloud.obsolete.entries) {
      final latest = api.content(confirmed, entry.key);
      if (latest == null) continue;
      if (!_sameCloudPayload(latest, entry.value)) {
        throw SyncFailure('迁移期间旧同步文件有更新，将重新合并后再清理');
      }
      obsolete.add(entry.key);
    }
    if (obsolete.isEmpty) return;

    await api.request('PATCH', null, cloud.fileName, obsolete);
    final latest = await _getCloudGist(api);
    if (api.content(latest, cloud.fileName) == null ||
        obsolete.any(
          (name) => (latest['files'] as Map?)?.containsKey(name) == true,
        )) {
      throw SyncFailure('云端暂未确认旧同步文件已清理，将稍后重试');
    }
  }

  Future<Map<String, dynamic>> _confirmSharedUpload(
    GistSyncApi api,
    String name,
    String expected,
  ) async {
    for (final delay in const [
      Duration.zero,
      Duration(milliseconds: 250),
      Duration(milliseconds: 750),
    ]) {
      if (delay != Duration.zero) await Future<void>.delayed(delay);
      final gist = await _getCloudGist(api);
      if (_sameCloudPayload(api.content(gist, name), expected)) return gist;
    }
    throw SyncFailure('云端暂未确认上传，已保留本机修改，请稍后重试');
  }
}

bool _sameCloudPayload(String? first, String? second) {
  if (first == second) return true;
  if (first == null || second == null) return false;
  try {
    return syncCanonical(jsonDecode(first)) ==
        syncCanonical(jsonDecode(second));
  } on FormatException {
    return false;
  }
}
