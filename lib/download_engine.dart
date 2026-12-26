import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import 'amule_engine.dart';
import 'desktop_paths.dart';
import 'download_settings.dart';
import 'ed2k_engine.dart';
import 'quark_share.dart';

class DownloadTaskNotFound implements Exception {
  const DownloadTaskNotFound();
  @override
  String toString() => '下载引擎中已不存在此任务';
}

/// One Rust process handles HTTP, magnet links, and torrent files.
class DownloadEngine {
  late final AmuleEngine _amule = AmuleEngine(
    onProcessStarted: _onEd2kProcessStarted,
  );
  final Future<void> Function(Process)? _onEd2kProcessStarted;
  final _client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  final String secret;
  final bool _external;
  int _port;
  int? _ownedPid;
  Future<void>? _ready;

  DownloadEngine({Future<void> Function(Process)? onEd2kProcessStarted})
    : _onEd2kProcessStarted = onEd2kProcessStarted,
      _external =
          (Platform.environment['CLEAR_DOWNLOAD_RPC_SECRET'] ?? '').isNotEmpty,
      secret =
          Platform.environment['CLEAR_DOWNLOAD_RPC_SECRET'] ?? _newSecret(),
      _port =
          int.tryParse(Platform.environment['CLEAR_DOWNLOAD_RPC_PORT'] ?? '') ??
          16800;

  static String _newSecret() {
    final random = Random.secure();
    return 'cd_${base64UrlEncode(List<int>.generate(32, (_) => random.nextInt(256))).replaceAll('=', '')}';
  }

  Future<void> ensureReady() => _ready ??= _start().catchError((Object error) {
    _ready = null;
    throw error;
  });

  int _httpLimitBytes = 0;
  HttpVerification? _httpVerification;
  bool _supportsHttpVerification = true;
  bool get supportsHttpVerification => _supportsHttpVerification;
  int _taskLimit = 3;

  Future<void> resetConfiguredLimits() async {
    _httpLimitBytes = 0;
    _httpVerification = HttpVerification.smart;
    _taskLimit = 3;
    if (_ready == null) return;
    await call('setHttpDownloadLimit', [0]);
    await setHttpVerification(HttpVerification.smart);
    await call('setDownloadTaskLimit', [3]);
  }

  Future<void> setDownloadTaskLimit(int limit) async {
    final previous = _taskLimit;
    _taskLimit = limit;
    try {
      await call('setDownloadTaskLimit', [limit]);
    } catch (_) {
      _taskLimit = previous;
      rethrow;
    }
  }

  Future<void> setHttpDownloadLimit(int kibPerSecond) async {
    final bytes = kibPerSecond * 1024;
    await call('setHttpDownloadLimit', [bytes]);
    _httpLimitBytes = bytes;
  }

  Future<void> setHttpVerification(HttpVerification mode) async {
    await call('setHttpVerification', [mode.name]);
    _httpVerification = mode;
  }

  Future<void> _restoreHttpSettings() async {
    if (_httpLimitBytes > 0) {
      await _callAt(_port, 'setHttpDownloadLimit', [_httpLimitBytes]);
    }
    if (_httpVerification case final mode?) {
      await _callAt(_port, 'setHttpVerification', [mode.name]);
    }
  }

  Future<void> _start() async {
    if (_external) {
      await _callAt(_port, 'getVersion');
      await _restoreHttpSettings();
      await _callAt(_port, 'setDownloadTaskLimit', [_taskLimit]);
      return;
    }
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      throw StateError('当前平台尚未接入下载引擎');
    }
    final appDir = File(Platform.resolvedExecutable).parent;
    final override =
        Platform.environment['CLEAR_DOWNLOAD_ENGINE_PATH'] ??
        Platform.environment['CLEAR_DOWNLOAD_HTTP_ENGINE_PATH'];
    final binary = File(
      override ??
          '${appDir.path}${Platform.pathSeparator}'
              'clear_http_engine${Platform.isWindows ? '.exe' : ''}',
    );
    if (!await binary.exists()) throw StateError('程序目录缺少 Rust 下载引擎');
    final local = desktopDataPath;
    if (local == null) throw StateError('无法确定用户数据目录');
    final stateDir = Directory(
      Platform.environment['CLEAR_DOWNLOAD_ENGINE_STATE_DIR'] ??
          Platform.environment['CLEAR_DOWNLOAD_HTTP_STATE_DIR'] ??
          '$local${Platform.pathSeparator}http-tasks',
    );
    await stateDir.create(recursive: true);
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _port = socket.port;
    await socket.close();
    try {
      final process = await Process.start(
        binary.path,
        ['$_port', secret, stateDir.path, '$_taskLimit', if (Platform.isMacOS) '$pid'],
        mode: Platform.isMacOS ? ProcessStartMode.normal : ProcessStartMode.detached,
      );
      if (Platform.isMacOS) {
        unawaited(process.stdin.close());
        unawaited(process.stdout.drain<void>());
        unawaited(process.stderr.drain<void>());
      }
      _ownedPid = process.pid;
    } on ProcessException {
      throw StateError('无法启动 Rust 下载引擎');
    }
    Object? lastError;
    for (var attempt = 0; attempt < 40; attempt++) {
      try {
        await _callAt(_port, 'getVersion').timeout(const Duration(seconds: 1));
        await _restoreHttpSettings();
        if (Platform.isWindows && override == null) {
          await _launchWatchdog(appDir, _ownedPid!, _port);
        }
        return;
      } catch (error) {
        lastError = error;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    if (_ownedPid case final pid?) Process.killPid(pid);
    _ownedPid = null;
    throw StateError('Rust 下载引擎未响应：$lastError');
  }

  Future<void> _launchWatchdog(
    Directory appDir,
    int enginePid,
    int port,
  ) async {
    final launcher = File(
      '${appDir.path}${Platform.pathSeparator}start-engine-watchdog.ps1',
    );
    if (!await launcher.exists()) {
      Process.killPid(enginePid);
      throw StateError('程序目录缺少下载引擎守护脚本');
    }
    final windows = Platform.environment['WINDIR'] ?? r'C:\Windows';
    final powershell = File(
      '$windows${Platform.pathSeparator}System32${Platform.pathSeparator}'
      'WindowsPowerShell${Platform.pathSeparator}v1.0${Platform.pathSeparator}powershell.exe',
    );
    final result = await Process.run(powershell.path, [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      launcher.path,
      '-ParentPid',
      '$pid',
      '-EnginePid',
      '$enginePid',
      '-Port',
      '$port',
      '-Secret',
      secret,
    ]);
    if (result.exitCode != 0) {
      Process.killPid(enginePid);
      throw StateError('无法启动下载引擎守护进程');
    }
  }

  Future<dynamic> call(String method, [List<Object?> params = const []]) async {
    await ensureReady();
    try {
      return await _callAt(_port, method, params);
    } on SocketException {
      if (_external || method.startsWith('add')) rethrow;
      _ready = null;
      _ownedPid = null;
      await ensureReady();
      return _callAt(_port, method, params);
    }
  }

  Future<dynamic> _callAt(
    int port,
    String method, [
    List<Object?> params = const [],
  ]) async {
    final request = await _client
        .postUrl(Uri.parse('http://127.0.0.1:$port/jsonrpc'))
        .timeout(const Duration(seconds: 5));
    request.headers.contentType = ContentType.json;
    final payload = utf8.encode(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 'clear',
        'method': 'clear.$method',
        'params': ['token:$secret', ...params],
      }),
    );
    request.contentLength = payload.length;
    request.add(payload);
    final response = await request.close().timeout(
      Duration(
        seconds: switch (method) {
          'resolveMagnet' => 65,
          'resolveQuarkShareLink' => 25,
          'previewCloudShare' => 60,
          'validateUcAccount' => 20,
          _ => 10,
        },
      ),
    );
    final body =
        jsonDecode(
              await utf8.decoder
                  .bind(response)
                  .join()
                  .timeout(const Duration(seconds: 10)),
            )
            as Map<String, dynamic>;
    if (body['error'] != null) {
      final message =
          (body['error'] as Map?)?['message']?.toString() ?? '请检查任务状态';
      // An older external engine can still list and resume existing jobs.
      if (message.trim() == '不支持的操作：$method') {
        if (method == 'findPartialSource') return null;
        if (method == 'partialLinkPolicy') return {'mode': 'legacy'};
      }
      if (method == 'setHttpVerification' &&
          message.trim() == '不支持的操作：setHttpVerification') {
        _supportsHttpVerification = false;
        return null;
      }
      if (message.trim() == '任务不存在') throw const DownloadTaskNotFound();
      if (method == 'previewReady') throw StateError(message);
      throw StateError('下载引擎操作失败：$message');
    }
    if (method == 'setHttpVerification') _supportsHttpVerification = true;
    return body['result'];
  }

  Future<String> add(
    String source, {
    String? submissionId,
    String? directory,
    int connections = 8,
    String? sha256,
    String? filename,
  }) async {
    final options = <String, String>{
      if (submissionId != null) 'submissionId': submissionId,
      if (directory != null) 'dir': directory,
      'split': '${connections.clamp(1, DownloadSettings.maxTaskConnections)}',
      if (sha256 != null && sha256.isNotEmpty) 'sha256': sha256,
      if (filename != null && filename.isNotEmpty) 'out': filename,
    };
    return await call('addUri', [
          [source],
          options,
        ])
        as String;
  }

  Future<String> addDouyinVideo(
    String source, {
    String? submissionId,
    required String directory,
    required int connections,
    required String title,
  }) async =>
      await call('addUri', [
            [source],
            {
              'dir': directory,
              'split': '${connections.clamp(1, DownloadSettings.maxTaskConnections)}',
              if (submissionId != null) 'submissionId': submissionId,
              'douyinTitle': title,
            },
          ])
          as String;

  Future<String> addBilibiliVideo(
    String source, {
    String? submissionId,
    required String directory,
    required int connections,
    required String title,
    String? audio,
    List<String> audioBackups = const [],
  }) async =>
      await call('addUri', [
            [source],
            {
              'dir': directory,
              'split': '${connections.clamp(1, DownloadSettings.maxTaskConnections)}',
              if (submissionId != null) 'submissionId': submissionId,
              'bilibiliTitle': title,
              if (audio != null) 'bilibiliAudio': audio,
              if (audioBackups.isNotEmpty) 'bilibiliAudioBackups': audioBackups,
            },
          ])
          as String;

  Future<({String nickname, String cookie})?> bilibiliSession() async {
    final account = await call('getBilibiliSession') as Map?;
    if (account == null) return null;
    return (
      nickname: account['nickname'] as String,
      cookie: account['cookie'] as String,
    );
  }

  Future<void> saveBilibiliSession(String nickname, String cookie) async {
    await call('setBilibiliSession', [nickname, cookie]);
  }

  Future<void> clearBilibiliSession() async {
    await call('clearBilibiliSession');
  }

  Future<String> addAmuleEd2k(String source, {required String directory}) =>
      _amule.add(source, directory);

  Future<String> addQuarkFile(
    String source, {
    String? submissionId,
    required String directory,
    required int connections,
    required QuarkShareSession? session,
    required QuarkShareEntry file,
  }) async =>
      await call(session == null ? 'addQuarkCloudFile' : 'addQuarkShareFile', [
            [source],
            {
              'dir': directory,
              'split': '${connections.clamp(1, DownloadSettings.maxTaskConnections)}',
              if (submissionId != null) 'submissionId': submissionId,
            },
            _quarkFileInfo(session, file),
          ])
          as String;

  Future<SharePreviewClient> openQuarkPreviewClient() async {
    final cookie = Platform.isWindows || Platform.isMacOS
        ? await quarkPreviewCookie()
        : null;
    return QuarkShareClient(cookie: cookie);
  }

  Future<void> resumeQuarkShare(
    String gid,
    QuarkShareSession session,
    QuarkShareEntry file,
  ) async {
    final result = await call('resumeQuarkShare', [
      gid,
      Uri.https('pan.quark.cn', '/s/${session.id}').toString(),
      _quarkFileInfo(session, file),
    ]);
    if (result != gid) throw StateError('未能确认原下载任务，请刷新后重试');
  }

  Future<void> replaceQuarkShare(
    String gid,
    String previousSource,
    int generation,
    QuarkShareSession session,
    QuarkShareEntry file,
  ) async {
    final result = await call('replaceQuarkShare', [
      gid,
      previousSource,
      generation,
      Uri.https('pan.quark.cn', '/s/${session.id}').toString(),
      _quarkFileInfo(session, file),
    ]);
    if (result != gid) throw StateError('原下载任务已变化，请刷新后重试');
  }

  Future<void> replaceQuarkDirect(
    String gid,
    String previousSource,
    int generation,
    String url,
  ) async {
    final result = await call('replaceQuarkDirect', [
      gid, previousSource, generation, url,
    ]);
    if (result != gid) throw StateError('原下载任务已变化，请刷新后重试');
  }

  Future<String> addCloudShareFile(
    String source, {
    String? submissionId,
    required String directory,
    required int connections,
    required String passcode,
    required QuarkShareEntry file,
  }) async =>
      await call('addCloudShareFile', [
            [source],
            {
              'dir': directory,
              'split': '${connections.clamp(1, DownloadSettings.maxTaskConnections)}',
              if (submissionId != null) 'submissionId': submissionId,
            },
            _cloudShareFile(file, passcode),
          ])
          as String;

  static Map<String, Object> _cloudShareFile(
    QuarkShareEntry file,
    String passcode,
  ) => {
    'id': file.id,
    'name': file.name,
    'size': file.size,
    'directory': file.parentId,
    'passcode': passcode,
  };

  Future<String> resolveQuarkShareLink(
    String source,
    QuarkShareSession session,
    QuarkShareEntry file,
  ) async =>
      await call('resolveQuarkShareLink', [
            source,
            _quarkFileInfo(session, file),
          ])
          as String;

  Map<String, Object> _quarkFileInfo(
    QuarkShareSession? session,
    QuarkShareEntry file,
  ) => {
    'id': file.id,
    if (session != null) 'token': file.token,
    if (session != null) 'session': session.token,
    if (session != null) 'parentId': file.parentId,
    'name': file.name,
    'size': file.size,
  };

  Future<Map<String, dynamic>> inspectTorrent(List<int> bytes) async =>
      Map<String, dynamic>.from(
        await call('inspectTorrent', [base64Encode(bytes)]),
      );

  Future<String> addTorrent(
    List<int> bytes, {
    String? directory,
    List<int>? fileIndices,
  }) async =>
      await call('addTorrent', [
            base64Encode(bytes),
            <String>[],
            {
              if (directory != null) 'dir': directory,
              if (fileIndices != null) 'onlyFiles': fileIndices,
            },
          ])
          as String;

  Future<Map<String, dynamic>> resolveMagnet(String source) async =>
      Map<String, dynamic>.from(await call('resolveMagnet', [source]));

  Future<String> addSelectedMagnet(
    String source, {
    required String directory,
    required String torrent,
    required List<int> fileIndices,
  }) async =>
      await call('addUri', [
            [source],
            {'dir': directory, 'torrent': torrent, 'onlyFiles': fileIndices},
          ])
          as String;

  Future<List<Map<String, dynamic>>> pending() async {
    final active = (await call('tellActive') as List).map(
      (item) => Map<String, dynamic>.from(item as Map),
    );
    final waiting = (await call('tellWaiting', [0, 1000]) as List).map(
      (item) => Map<String, dynamic>.from(item as Map),
    );
    return [...active, ...waiting];
  }

  // Unknown IDs are queried individually to distinguish a missing task from
  // an older engine that has no batch endpoint.
  Future<Map<String, Map<String, dynamic>>> httpProgress(List<String> ids) async {
    if (ids.isEmpty || _ready == null) return const {};
    final updates = await call('tellHttpProgress', [ids]) as List;
    return {
      for (final update in updates.whereType<Map<String, dynamic>>())
        update['gid'] as String: update,
    };
  }

  Future<Map<String, dynamic>> status(String gid) async {
    try {
      if (gid.startsWith('amule-')) return await _amule.status(gid);
      if (gid.startsWith('ed2k-')) throw const DownloadTaskNotFound();
      return Map<String, dynamic>.from(
        await call('tellStatus', [gid, if (gid.startsWith('http-')) 'summary']),
      );
    } on Ed2kTaskMissing {
      throw const DownloadTaskNotFound();
    }
  }

  Future<Map<String, dynamic>> diagnostics(String gid) async =>
      Map<String, dynamic>.from(await call('tellStatus', [gid]));

  Future<void> removeHttpFiles(String gid) async {
    await call('removeHttpFiles', [gid]);
  }

  Future<Uri> previewUri(String gid) async {
    await call('previewReady', [gid]);
    final hash = await Sha256().hash(utf8.encode('preview:$secret:$gid'));
    final token = hash.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return Uri.http('127.0.0.1:$_port', '/preview/$gid/$token');
  }

  Future<void> changeConnections(String gid, int count) async =>
      call('changeConnections', [gid, count]);

  Future<void> pause(String gid) async {
    try {
      if (gid.startsWith('amule-')) return await _amule.pause(gid);
      if (gid.startsWith('ed2k-')) throw const DownloadTaskNotFound();
      await call('pause', [gid]);
    } on Ed2kTaskMissing {
      throw const DownloadTaskNotFound();
    }
  }

  Future<String?> quarkAccount() async =>
      await call('getQuarkAccount') as String?;
  Future<String?> quarkPreviewCookie() async =>
      await call('getQuarkPreviewCookie') as String?;
  Future<String> saveQuarkAccount(String nickname, String cookie) async =>
      await call('setQuarkAccount', [nickname, cookie]) as String;
  Future<void> clearQuarkAccount() async => call('clearQuarkAccount');

  Future<String> replaceHttpSource(
    String gid,
    String url, {
    bool skipRemoteVerification = false,
  }) async =>
      await call('replaceHttpSource', [gid, url, if (skipRemoteVerification) true])
          as String;

  Future<void> skipHttpVerification(String gid, int generation) async {
    final result = await call('skipHttpVerification', [gid, generation]);
    if (result != gid) throw StateError('引擎未确认跳过本次远程核对');
  }

  Future<void> resume(String gid) async {
    try {
      if (gid.startsWith('amule-')) return await _amule.resume(gid);
      if (gid.startsWith('ed2k-')) throw const DownloadTaskNotFound();
      await call('unpause', [gid]);
    } on Ed2kTaskMissing {
      throw const DownloadTaskNotFound();
    }
  }

  Future<void> remove(String gid) async {
    try {
      if (gid.startsWith('amule-')) return await _amule.remove(gid);
      if (gid.startsWith('ed2k-')) throw const DownloadTaskNotFound();
      await call('remove', [gid]);
    } on Ed2kTaskMissing {
      throw const DownloadTaskNotFound();
    }
  }

  void dispose() {
    _amule.dispose();
    if (_ownedPid == null) {
      _client.close(force: true);
      return;
    }
    _callAt(_port, 'shutdown').catchError((Object _) {}).whenComplete(() {
      _client.close(force: true);
    });
  }
}
