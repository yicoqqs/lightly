import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'bookmark_store.dart';
import 'browser_passwords.dart';
import 'browser_sync_merge.dart';
import 'browser_sync_state.dart';
import 'browser_sync_scheduler.dart';
import 'browser_sync_conflicts.dart';
import 'browser_profile_reset.dart';
import 'download_settings.dart';
import 'quark_session_sync.dart';

export 'browser_sync_merge.dart';
export 'browser_sync_conflicts.dart' show SyncConflictItem, SyncConflictOption;

const syncCredentialId = 'ffffffffffffffffffffffffffffffff';
const syncFileName = 'clear-download-sync-v1.json';
const syncDevicePrefix = 'clear-download-sync-v2-';
const maxSyncFileBytes = 900000;
const _maxSyncPlainBytes = 64 * 1024 * 1024;
const _vault = MethodChannel('clear_download/browser_passwords');

class SyncCipher {
  static final _cipher = AesGcm.with256bits();

  static Future<SecretKey> _key(String password, List<int> salt) => Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: 210000,
    bits: 256,
  ).deriveKey(secretKey: SecretKey(utf8.encode(password)), nonce: salt);

  static Future<String> encrypt(Map<String, dynamic> data, String password) =>
      compute(_encryptSyncPayload, (data, password));

  static Future<String> _encrypt(
    Map<String, dynamic> data,
    String password,
  ) async {
    final salt = _cipher.newNonce();
    final plain = utf8.encode(syncCanonical(data));
    if (plain.length > _maxSyncPlainBytes) {
      throw const FormatException('Sync data exceeds local limit');
    }
    final compressed = plain.length >= 65536 ? gzip.encode(plain) : plain;
    final useCompression = compressed.length < plain.length;
    final box = await _cipher.encrypt(
      useCompression ? compressed : plain,
      secretKey: await _key(password, salt),
    );
    return jsonEncode({
      'version': useCompression ? 2 : 1,
      if (useCompression) 'compression': 'gzip',
      'salt': base64Encode(salt),
      'nonce': base64Encode(box.nonce),
      'mac': base64Encode(box.mac.bytes),
      'data': base64Encode(box.cipherText),
    });
  }

  static Future<Map<String, dynamic>> decrypt(String value, String password) =>
      compute(_decryptSyncPayload, (value, password));

  static Future<Map<String, dynamic>> _decrypt(
    String value,
    String password,
  ) async {
    final data = jsonDecode(value) as Map;
    if (data['version'] != 1 && data['version'] != 2) {
      throw const FormatException('Unsupported sync version');
    }
    final salt = base64Decode(data['salt'] as String);
    final nonce = base64Decode(data['nonce'] as String);
    final mac = base64Decode(data['mac'] as String);
    if (salt.length != 12 || nonce.length != 12 || mac.length != 16) {
      throw const FormatException('Invalid encrypted sync data');
    }
    final bytes = await _cipher.decrypt(
      SecretBox(
        base64Decode(data['data'] as String),
        nonce: nonce,
        mac: Mac(mac),
      ),
      secretKey: await _key(password, salt),
    );
    List<int> plain = bytes;
    if (data['version'] == 2) {
      if (data['compression'] != 'gzip') {
        throw const FormatException('Unknown sync compression');
      }
      final sink = _LimitedSyncSink();
      final decoder = gzip.decoder.startChunkedConversion(sink);
      decoder.add(bytes);
      decoder.close();
      plain = sink.bytes.takeBytes();
    }
    if (plain.length > _maxSyncPlainBytes) {
      throw const FormatException('Sync data exceeds local limit');
    }
    return Map<String, dynamic>.from(jsonDecode(utf8.decode(plain)) as Map);
  }
}

class _LimitedSyncSink implements Sink<List<int>> {
  final bytes = BytesBuilder(copy: false);
  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > _maxSyncPlainBytes) {
      throw const FormatException('Expanded sync data exceeds local limit');
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}

Future<String> _encryptSyncPayload((Map<String, dynamic>, String) input) =>
    SyncCipher._encrypt(input.$1, input.$2);

Future<Map<String, dynamic>> _decryptSyncPayload((String, String) input) =>
    SyncCipher._decrypt(input.$1, input.$2);

class GistSyncApi {
  GistSyncApi(this.platform, this.token, this.id);
  final String platform;
  final String token;
  final String id;

  Future<Map<String, dynamic>> request(
    String method, [
    String? content,
    String fileName = syncFileName,
  ]) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final uri = platform == 'github'
          ? Uri.https('api.github.com', '/gists/$id')
          : Uri.https('gitee.com', '/api/v5/gists/$id', {
              'access_token': token,
            });
      final request = await client
          .openUrl(method, uri)
          .timeout(const Duration(seconds: 20));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'ClearDownload-Sync');
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (platform == 'github') {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
        request.headers.set('X-GitHub-Api-Version', '2022-11-28');
      }
      if (content != null) {
        request.headers.contentType = ContentType.json;
        request.write(
          jsonEncode({
            if (platform == 'gitee') 'access_token': token,
            'files': {
              fileName: {'content': content},
            },
          }),
        );
      }
      final response = await request.close().timeout(
        const Duration(seconds: 25),
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final retryHeader = response.headers.value('retry-after');
        Duration? retryAfter;
        if (retryHeader != null) {
          final seconds = int.tryParse(retryHeader);
          if (seconds != null && seconds >= 0) {
            retryAfter = Duration(seconds: seconds);
          } else {
            try {
              retryAfter = HttpDate.parse(
                retryHeader,
              ).difference(DateTime.now());
            } catch (_) {
              /* Ignore an invalid header. */
            }
          }
        }
        final limited =
            response.statusCode == 429 ||
            response.statusCode == 403 &&
                (retryHeader != null ||
                    response.headers.value('x-ratelimit-remaining') == '0');
        if (limited && retryAfter == null) {
          final reset = int.tryParse(
            response.headers.value('x-ratelimit-reset') ?? '',
          );
          if (reset != null) {
            retryAfter = DateTime.fromMillisecondsSinceEpoch(
              reset * 1000,
            ).difference(DateTime.now());
          }
        }
        await response.drain<void>().timeout(const Duration(seconds: 15));
        throw SyncFailure(
          limited
              ? '请求过于频繁，将稍后重试'
              : switch (response.statusCode) {
                  401 || 403 => 'Key 无效或没有读写代码片段的权限',
                  404 => '找不到代码片段，请检查平台、ID 和访问权限',
                  429 => '请求过于频繁，请稍后重试',
                  _ => '服务返回错误（${response.statusCode}）',
                },
          retryable: limited || ![401, 403, 404].contains(response.statusCode),
          retryAfter: retryAfter,
        );
      }
      var size = 0;
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 15))) {
        size += chunk.length;
        if (size > 8 * 1024 * 1024) throw SyncFailure('同步内容超过 8 MB');
        bytes.addAll(chunk);
      }
      return Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map);
    } on SocketException {
      throw SyncFailure('无法连接同步服务，请检查网络');
    } on TimeoutException {
      throw SyncFailure('连接超时，请稍后重试');
    } finally {
      client.close(force: true);
    }
  }

  String? content(Map<String, dynamic> gist, [String fileName = syncFileName]) {
    final files = gist['files'] as Map?;
    final file = files?[fileName] as Map?;
    if (file == null) return null;
    if (file['truncated'] == true || file['content'] is! String) {
      throw SyncFailure('远端同步文件被截断，请检查代码片段');
    }
    return file['content'] as String;
  }
}

class SyncFailure implements Exception {
  SyncFailure(this.message, {this.retryable = true, this.retryAfter});
  final String message;
  final bool retryable;
  final Duration? retryAfter;
}

class _LocalSyncChanged implements Exception {}

class BrowserSync extends ChangeNotifier {
  BrowserSync(
    this.directory, {
    GistSyncApi Function(String, String, String)? apiFactory,
    Future<void> Function()? clearLocalPasswords,
    QuarkSessionStore? quarkSessions,
  }) : _apiFactory = apiFactory ?? GistSyncApi.new,
       _quarkSessions = quarkSessions,
       _clearLocalPasswords =
           clearLocalPasswords ?? _clearSavedPasswordsInBackground;
  final Directory directory;
  final GistSyncApi Function(String, String, String) _apiFactory;
  final Future<void> Function() _clearLocalPasswords;
  final QuarkSessionStore? _quarkSessions;
  bool clearingLocalData = false;
  static const _deviceFileConflictMessage =
      '设备同步文件发生冲突，请检查是否复制了整份用户数据目录';
  bool _deviceFileConflict = false;
  int _localDataRevision = 0;
  int get localDataRevision => _localDataRevision;
  int _appliedDataRevision = 0;
  int get appliedDataRevision => _appliedDataRevision;
  void notifyLocalDataReset() {
    _localDataRevision++;
    notifyListeners();
  }

  String platform = 'github';
  String gistId = '';
  String token = '';
  String password = '';
  bool automatic = true;
  bool busy = false;
  bool loaded = false;
  String status = '配置后可同步设置、书签、网站密码和夸克会话';
  DateTime? lastSync;
  List<String> conflicts = [];
  SyncConflictReview? _conflictReview;
  int _conflictRevision = 0;
  int get conflictRevision => _conflictRevision;
  List<SyncConflictItem> get conflictItems =>
      _conflictReview?.items ?? const [];
  bool get autoPaused =>
      !busy && automatic && configured && _lastAttempt == SyncAttempt.blocked;
  late final _scheduler = BrowserSyncScheduler(
    run: _runAutomatic,
    onChanged: notifyListeners,
  );
  StreamSubscription<FileSystemEvent>? _watch;
  Timer? _localScan;
  String _localFingerprint = '';
  SyncAttempt _lastAttempt = SyncAttempt.success;
  DateTime? get nextSync => _scheduler.nextAttempt;
  bool get backingOff => _scheduler.backingOff;
  Map<String, dynamic> _base = {};
  final _remoteCache = <String, SyncState>{};
  bool _disposed = false;
  bool _expectsSavedConfig = false;
  String? _configurationId;
  int _configurationRevision = 0;
  int get configurationRevision => _configurationRevision;
  bool get hasLocalSyncInfo =>
      configured ||
      [
        _config,
        _baseline,
        _stateFile,
        _outbox,
        File('${directory.path}/sync-device.json'),
        _pending,
      ].any((file) => file.existsSync());

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  File get _config => File('${directory.path}/sync-config.json');
  File get _baseline => File('${directory.path}/sync-baseline.json');
  File get _stateFile => File('${directory.path}/sync-state-v2.json');
  File get _outbox => File('${directory.path}/sync-outbox-v2.json');
  File get _pending => File('${directory.path}/sync-pending.json');
  File get _device => File('${directory.path}/sync-device.json');
  File get _lock => File('${directory.path}/sync-run');
  bool get configured =>
      token.isNotEmpty && password.isNotEmpty && gistId.isNotEmpty;

  Future<void> initialize() async {
    try {
      if (_config.existsSync()) {
        _expectsSavedConfig = true;
        final config = jsonDecode(_config.readAsStringSync()) as Map;
        if (config['disconnected'] == true) {
          _forgetConnection('同步已停止，请点击断开同步完成本机信息清理');
          loaded = true;
          notifyListeners();
          return;
        }
        _configurationId = config['generation'] as String?;
        platform = config['platform'] == 'gitee' ? 'gitee' : 'github';
        gistId = config['id'] as String? ?? '';
        automatic = config['automatic'] != false;
        _deviceFileConflict = config['deviceFileConflict'] == true;
        if (_deviceFileConflict) status = _deviceFileConflictMessage;
        lastSync = DateTime.tryParse(config['lastSync'] as String? ?? '');
        try {
          final secret = await _vault.invokeMethod<String>('read', {
            'id': syncCredentialId,
          });
          final fields = jsonDecode(secret!) as Map;
          token = fields['token'] as String;
          password = fields['password'] as String;
        } on PlatformException {
          status = '请重新输入 Key 和同步密码';
        }
        if (configured && (_stateFile.existsSync() || _baseline.existsSync())) {
          final hasState = _stateFile.existsSync();
          final saved = await SyncCipher.decrypt(
            await (hasState ? _stateFile : _baseline).readAsString(),
            password,
          );
          _base = _syncDocuments(
            hasState ? Map<String, dynamic>.from(saved['baseline'] as Map) : saved,
          );
        }
      }
    } catch (_) {
      status = '同步配置读取失败，请重新保存配置';
    }
    loaded = true;
    notifyListeners();
    _schedule();
  }

  void _schedule() {
    _scheduler.stop();
    unawaited(_watch?.cancel());
    _watch = null;
    _localScan?.cancel();
    if (_disposed || !configured || !automatic) return;
    directory.createSync(recursive: true);
    _localFingerprint = _fingerprint();
    try {
      _watch = directory.watch().listen(
        (event) {
          bool relevant(String path) => [
            ..._files,
            'passwords-changed',
            'quark-session-changed',
          ].contains(path.replaceAll('\\', '/').split('/').last);
          if (!busy && _expectsSavedConfig && !_savedConnectionMatches()) {
            _forgetConnection('同步已在其他窗口断开或更新，请重新配置');
            return;
          }
          if (relevant(event.path) ||
              event is FileSystemMoveEvent &&
                  event.destination != null &&
                  relevant(event.destination!)) {
            _localFingerprint = _fingerprint();
            _scheduler.localChanged();
          }
        },
        onError: (Object _) {
          /* Metadata scan remains available. */
        },
      );
    } on FileSystemException {
      /* Metadata scan remains available. */
    }
    // No password reads here. This also handles dropped/unsupported watch events.
    _localScan = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!busy && _expectsSavedConfig && !_savedConnectionMatches()) {
        _forgetConnection('同步已在其他窗口断开或更新，请重新配置');
        return;
      }
      final current = _fingerprint();
      if (current != _localFingerprint) {
        _localFingerprint = current;
        _scheduler.localChanged();
      }
    });
    _scheduler.start();
  }

  String _fingerprint() => [
    for (final file in [
      for (final name in [..._files, 'passwords-changed'])
        File('${directory.path}/$name'),
      if (_quarkSessions?.changeFile case final file?) file,
    ])
      (() {
        final stat = file.statSync();
        return '${file.path}:${stat.type}:${stat.size}:${stat.modified.microsecondsSinceEpoch}';
      })(),
  ].join('|');

  Future<SyncAttempt> _runAutomatic(bool localOnly) async {
    if (_disposed || !automatic || !configured) return SyncAttempt.blocked;
    if (busy) return SyncAttempt.retry;
    if (localOnly) {
      try {
        if (syncCanonical(await _snapshot()) == syncCanonical(_base) &&
            !_outbox.existsSync() &&
            !_pending.existsSync()) {
          return SyncAttempt.unchanged;
        }
      } catch (_) {
        status = '读取本机同步数据失败，将稍后重试';
        notifyListeners();
        return SyncAttempt.retry;
      }
    }
    await synchronize(automaticRun: true);
    return _lastAttempt;
  }

  Future<void> configure({
    required String newPlatform,
    required String newId,
    required String newToken,
    required String newPassword,
    required bool newAutomatic,
  }) async {
    if (busy) throw SyncFailure('同步正在进行，请稍后保存配置', retryable: false);
    if (!['github', 'gitee'].contains(newPlatform) ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(newId) ||
        newToken.trim().isEmpty ||
        newPassword.length < 8 ||
        utf8
                .encode(
                  jsonEncode({'token': newToken, 'password': newPassword}),
                )
                .length >
            2560) {
      throw SyncFailure('请填写有效的 ID、Key 和至少 8 位同步密码');
    }
    directory.createSync(recursive: true);
    final configLock = _lock.openSync(mode: FileMode.append);
    try {
      configLock.lockSync(FileLock.exclusive, 0, 1);
      if (_config.existsSync() &&
          (jsonDecode(_config.readAsStringSync()) as Map)['disconnected'] ==
              true) {
        throw SyncFailure('请先点击断开同步完成本机信息清理', retryable: false);
      }
      final changed =
          platform != newPlatform || gistId != newId || password != newPassword;
      if (changed &&
          (_pending.existsSync() || _outbox.existsSync())) {
        throw SyncFailure('上次同步尚未完成，请先使用原配置完成同步');
      }
      try {
        await _vault.invokeMethod<void>('save', {
          'id': syncCredentialId,
          'site': 'https://sync.clear-download.invalid',
          'username': 'sync',
          'password': jsonEncode({
            'token': newToken.trim(),
            'password': newPassword,
          }),
        });
      } on PlatformException catch (error) {
        if (error.code != 'linux_credential_store') rethrow;
        throw SyncFailure(error.message ?? '无法保存本机同步凭据');
      }
      if (_configurationId == null ||
          changed ||
          token != newToken.trim() ||
          automatic != newAutomatic) {
        final random = Random.secure();
        _configurationId = List.generate(
          16,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
      }
      platform = newPlatform;
      gistId = newId;
      token = newToken.trim();
      password = newPassword;
      automatic = newAutomatic;
      if (changed) {
        _deviceFileConflict = false;
        conflicts = [];
        _conflictReview = null;
        _conflictRevision++;
        _remoteCache.clear();
        _base = {};
        lastSync = null;
        if (_baseline.existsSync()) _baseline.deleteSync();
        if (_stateFile.existsSync()) _stateFile.deleteSync();
      }
      _saveConfig();
      _configurationRevision++;
      status = '配置已保存';
      notifyListeners();
    } finally {
      configLock.closeSync();
    }
    _schedule();
  }

  bool _savedConnectionMatches() {
    try {
      if (!_config.existsSync()) return false;
      final data = jsonDecode(_config.readAsStringSync()) as Map;
      final matches = data['disconnected'] != true &&
          data['platform'] == platform &&
          data['id'] == gistId &&
          data['generation'] == _configurationId &&
          (data['automatic'] != false) == automatic;
      if (matches) _deviceFileConflict = data['deviceFileConflict'] == true;
      return matches;
    } catch (_) {
      return false;
    }
  }

  void _forgetConnection(String message) {
    token = password = gistId = '';
    platform = 'github';
    automatic = true;
    _expectsSavedConfig = false;
    _configurationId = null;
    _deviceFileConflict = false;
    _configurationRevision++;
    _base = {};
    _remoteCache.clear();
    conflicts = [];
    _conflictReview = null;
    _conflictRevision++;
    lastSync = null;
    _lastAttempt = SyncAttempt.blocked;
    status = message;
    _scheduler.stop();
    unawaited(_watch?.cancel());
    _watch = null;
    _localScan?.cancel();
    notifyListeners();
  }

  Future<void> disconnect() async {
    if (_disposed) return;
    if (busy) throw SyncFailure('同步正在进行，请完成后再断开', retryable: false);
    RandomAccessFile? lock;
    busy = true;
    clearingLocalData = true;
    status = '正在断开同步并清除本机数据…';
    notifyListeners();
    try {
      await directory.create(recursive: true);
      lock = await _lock.open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive, 0, 1);
      // A durable disabled marker prevents any other window from uploading
      // with cached credentials, including if cleanup is interrupted.
      await compute(writeDisabledSyncMarker, directory.path);
      _forgetConnection('正在清除本机同步数据和登录会话…');
      await _clearLocalPasswords();
      await _quarkSessions?.clear();
      final downloadDefaults = DownloadSettings.defaults().toJson();
      if (Platform.isAndroid) downloadDefaults.remove('directory');
      final revision = await compute(_resetBrowserFiles, (directory.path, downloadDefaults));
      browserProfileResets.value = (
        directory: directory.path,
        revision: revision,
      );
      await compute(finishLocalBrowserReset, directory.path);
      // Keep only the empty coordination lock; unlinking a locked file would
      // allow a second process to create a different lock at the same path.
      status = '已断开同步，本机同步数据和登录会话已清除，设置已恢复默认';
    } on FileSystemException {
      if (token.isNotEmpty) {
        throw SyncFailure('其他窗口正在同步或本机文件无法写入，请稍后再断开', retryable: false);
      }
      status = '同步已停止，部分本机数据未清除，请再次断开重试';
      throw SyncFailure(status, retryable: false);
    } on PlatformException {
      status = '同步已停止，本机凭据未能全部清除，请再次断开重试';
      throw SyncFailure(status, retryable: false);
    } on SyncFailure catch (error) {
      status = '同步已停止，${error.message}';
      rethrow;
    } catch (_) {
      status = '断开同步未完成，请再次点击断开同步重试';
      throw SyncFailure(status, retryable: false);
    } finally {
      if (lock != null) await lock.close();
      busy = false;
      clearingLocalData = false;
      _localDataRevision++;
      notifyListeners();
    }
  }

  void _write(File file, String content) {
    withProfileFileWriteLock(file, () => _replaceFile(file, content));
  }

  void _replaceFile(File file, String content) {
    final temp = File('${file.path}.$pid.tmp');
    temp.writeAsStringSync(content, flush: true);
    temp.renameSync(file.path);
  }

  void _saveConfig() {
    _write(
      _config,
      jsonEncode({
        'platform': platform,
        'id': gistId,
        'automatic': automatic,
        if (_deviceFileConflict) 'deviceFileConflict': true,
        if (_configurationId != null) 'generation': _configurationId,
        'lastSync': lastSync?.toUtc().toIso8601String(),
      }),
    );
    _expectsSavedConfig = true;
  }

  static const _downloadSettingsFile = 'settings.json';
  static const _downloadSettingsKey = 'file:$_downloadSettingsFile';
  static final _downloadDirectoryRecord = jsonEncode([
    _downloadSettingsKey,
    'directory',
  ]);

  static const _files = [
    'browser-settings.json',
    'bookmarks-bar.json',
    _downloadSettingsFile,
    'bookmarks.json',
  ];

  static Object? _syncFileContents(String name, Object? data) {
    if (name != _downloadSettingsFile || data is! Map) return data;
    final settings = Map<String, dynamic>.from(data)..remove('directory');
    return settings.isEmpty ? null : settings;
  }

  static Map<String, dynamic> _syncDocuments(Map<String, dynamic> documents) {
    if (!documents.containsKey(_downloadSettingsKey)) return documents;
    final settings = _syncFileContents(
      _downloadSettingsFile,
      documents[_downloadSettingsKey],
    );
    return {
      for (final entry in documents.entries)
        if (entry.key != _downloadSettingsKey) entry.key: entry.value,
      if (settings != null) _downloadSettingsKey: settings,
    };
  }

  static SyncState _syncState(Map data) =>
      SyncState.fromJson(data)..records.remove(_downloadDirectoryRecord);

  Future<Map<String, dynamic>> _snapshot() async {
    final result = <String, dynamic>{};
    for (final name in _files) {
      final file = File('${directory.path}/$name');
      if (file.existsSync()) {
        final data = _syncFileContents(name, jsonDecode(file.readAsStringSync()));
        if (data != null || name != _downloadSettingsFile) {
          result['file:$name'] = data;
        }
      }
    }
    for (final login in await loadBrowserLogins()) {
      final secret = await _vault.invokeMethod<String>('read', {
        'id': login.id,
      });
      if (secret == null) throw SyncFailure('读取本机密码失败');
      result['login:${jsonEncode([login.site, login.username])}'] = {
        'site': login.site,
        'username': login.username,
        'password': secret,
      };
    }
    final quark = await _quarkSessions?.read();
    if (quark != null) result[quarkSessionSyncKey] = encodeQuarkSession(quark);
    return result;
  }

  void _validate(Map<String, dynamic> records) {
    for (final entry in records.entries) {
      if (entry.key.startsWith('file:')) {
        if (!_files.contains(entry.key.substring(5))) {
          throw const FormatException();
        }
        if (entry.key != 'file:bookmarks-bar.json' && entry.value is! Map) {
          throw const FormatException();
        }
        if (entry.key == 'file:bookmarks-bar.json' && entry.value is! bool) {
          throw const FormatException();
        }
        if (entry.key == 'file:bookmarks.json') {
          final data = entry.value as Map;
          final bookmarks = data['bookmarks'];
          if (bookmarks is Map) {
            if (data['folders'] is! List ||
                data['locations'] is! Map ||
                !(data['folders'] as List).every((item) => item is String) ||
                !(data['locations'] as Map).values.every(
                  (item) => item is String,
                ) ||
                !bookmarks.values.every((item) => item is String)) {
              throw const FormatException();
            }
            if (data.containsKey('icons') &&
                (data['icons'] is! Map ||
                    !(data['icons'] as Map).values.every(
                      (item) => item is String,
                    ))) {
              throw const FormatException();
            }
          } else if (!data.values.every((item) => item is String)) {
            throw const FormatException();
          }
        }
      } else if (entry.key == quarkSessionSyncKey) {
        if (_quarkSessions == null || decodeQuarkSession(entry.value) == null) {
          throw const FormatException('无法在当前设备应用夸克同步会话');
        }
      } else if (entry.key.startsWith('login:')) {
        final record = entry.value as Map;
        final uri = Uri.parse(record['site'] as String);
        final user = record['username'] as String;
        final secret = record['password'] as String;
        if (!['http', 'https'].contains(uri.scheme) ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty ||
            uri.origin != record['site'] ||
            uri.origin.length > 256 ||
            user.length > 513 ||
            secret.isEmpty ||
            utf8.encode(secret).length > 2560 ||
            entry.key != 'login:${jsonEncode([record['site'], user])}') {
          throw const FormatException();
        }
      } else {
        throw const FormatException();
      }
    }
  }

  Future<void> _apply(
    Map<String, dynamic> before,
    Map<String, dynamic> after, {
    bool restoring = false,
  }) async {
    _validate(after);
    // The encrypted journal survives a partial credential/file write.
    final oldSession = decodeQuarkSession(before[quarkSessionSyncKey]);
    final newSession = decodeQuarkSession(after[quarkSessionSyncKey]);
    final sessionChanged = oldSession != newSession;
    final previousJournal = !restoring && sessionChanged && _pending.existsSync()
        ? _pending.readAsStringSync()
        : null;
    if (!restoring) {
      _write(
        _pending,
        await SyncCipher.encrypt({'before': before, 'after': after}, password),
      );
    }
    if (sessionChanged &&
        !await _quarkSessions!.replace(oldSession, newSession)) {
      // No local write was applied, so retain only an earlier recovery log.
      if (!restoring) {
        if (previousJournal == null) {
          _pending.deleteSync();
        } else {
          _write(_pending, previousJournal);
        }
      }
      throw _LocalSyncChanged();
    }
    final logins = await loadBrowserLogins();
    for (final entry in after.entries.where(
      (entry) => entry.key.startsWith('login:'),
    )) {
      if (syncCanonical(before[entry.key]) == syncCanonical(entry.value)) {
        continue;
      }
      final record = entry.value as Map;
      final matching = logins.where(
        (login) =>
            login.site == record['site'] &&
            login.username == record['username'],
      );
      if (matching.isEmpty) {
        await saveBrowserLogin(
          site: record['site'] as String,
          username: record['username'] as String,
          password: record['password'] as String,
        );
      } else {
        for (final login in matching) {
          await _vault.invokeMethod<void>('save', {'id': login.id, ...record});
        }
      }
    }
    for (final login in logins) {
      final key = 'login:${jsonEncode([login.site, login.username])}';
      if (before.containsKey(key) && !after.containsKey(key)) {
        await _vault.invokeMethod<void>('delete', {'id': login.id});
      }
    }
    for (final name in _files) {
      final key = 'file:$name';
      if (syncCanonical(before[key]) == syncCanonical(after[key])) continue;
      final file = File('${directory.path}/$name');
      withProfileFileWriteLock(file, () {
        final actual = file.existsSync() ? jsonDecode(file.readAsStringSync()) : null;
        if (syncCanonical(_syncFileContents(name, actual)) !=
            syncCanonical(before[key])) {
          throw _LocalSyncChanged();
        }
        if (name == _downloadSettingsFile &&
            actual is Map &&
            actual.containsKey('directory')) {
          _replaceFile(
            file,
            jsonEncode({
              ...?(after[key] as Map?),
              'directory': actual['directory'],
            }),
          );
        } else if (after.containsKey(key)) {
          _replaceFile(file, jsonEncode(after[key]));
        } else if (file.existsSync()) {
          file.deleteSync();
        }
      });
    }
    if (!restoring && _pending.existsSync()) _pending.deleteSync();
    _appliedDataRevision++;
  }

  Future<void> synchronize({
    bool? preferLocal,
    bool automaticRun = false,
    Map<String, String>? resolutions,
  }) => _synchronize(
    preferLocal: preferLocal,
    automaticRun: automaticRun,
    resolutions: resolutions,
  );

  Future<void> restoreFromCloud() => _synchronize(restoreCloud: true);

  Future<void> _synchronize({
    bool? preferLocal,
    bool automaticRun = false,
    Map<String, String>? resolutions,
    bool restoreCloud = false,
  }) async {
    if (_disposed || busy || !configured) return;
    if (!automaticRun) _scheduler.stop();
    _lastAttempt = SyncAttempt.blocked;
    final reviewed = _conflictReview;
    var reviewChanged = false;
    busy = true;
    conflicts = [];
    status = restoreCloud ? '正在从云端恢复…' : '正在同步…';
    notifyListeners();
    RandomAccessFile? lock;
    try {
      directory.createSync(recursive: true);
      lock = _lock.openSync(mode: FileMode.append);
      lock.lockSync(FileLock.exclusive, 0, 1);
      if (_expectsSavedConfig && !_savedConnectionMatches()) {
        _forgetConnection('同步已在其他窗口断开或更新，请重新配置');
        return;
      }
      final journal = !restoreCloud && _pending.existsSync()
          ? await SyncCipher.decrypt(await _pending.readAsString(), password)
          : null;
      if (journal?['restoreDevice'] != null) {
        restoreCloud = true;
        await _finishCloudRestore(journal!);
        return;
      }
      if (restoreCloud) {
        final api = _apiFactory(platform, token, gistId);
        final cloud = await _readCloud(api);
        if (!cloud.hasData) {
          throw SyncFailure('云端暂无可恢复的同步数据', retryable: false);
        }
        _validate(_syncDocuments(expandSyncRecords(cloud.state.values())));
        final restore = {
          'restoreDevice': _newDeviceId(),
          'state': cloud.state.toJson(),
        };
        // Resume this confirmed restore before any later sync can upload.
        _write(_pending, await SyncCipher.encrypt(restore, password));
        await _finishCloudRestore(restore);
        return;
      }
      if (automaticRun && _deviceFileConflict) {
        status = _deviceFileConflictMessage;
        return;
      }
      if (_baseline.existsSync() && !_stateFile.existsSync()) {
        _base = _syncDocuments(
          await SyncCipher.decrypt(await _baseline.readAsString(), password),
        );
      }
      if (journal != null) {
        final now = await _snapshot();
        final recovered = mergeSyncRecords(
          _syncDocuments(Map<String, dynamic>.from(journal['before'] as Map)),
          now,
          _syncDocuments(Map<String, dynamic>.from(journal['after'] as Map)),
          preferLocal: preferLocal,
        );
        await _apply(now, recovered);
      }
      var observed = SyncState();
      String? previousCheckpoint;
      if (_stateFile.existsSync()) {
        previousCheckpoint = await _stateFile.readAsString();
        final checkpoint = await SyncCipher.decrypt(
          previousCheckpoint,
          password,
        );
        observed = _syncState(checkpoint['state'] as Map);
        _base = _syncDocuments(
          Map<String, dynamic>.from(checkpoint['baseline'] as Map),
        );
      }
      final savedStateCanonical = syncCanonical(observed.toJson());
      if (_outbox.existsSync()) {
        observed = observed.merge(
          _syncState(
            await SyncCipher.decrypt(await _outbox.readAsString(), password),
          ),
        );
      }
      final local = await _snapshot();
      _validate(local);
      final device = _deviceId();
      final fileName = '$syncDevicePrefix$device.json';
      final api = _apiFactory(platform, token, gistId);
      final cloud = await _readCloud(
        api,
        expectDeviceFiles: previousCheckpoint != null && observed.records.isNotEmpty,
      );
      final remote = cloud.state;
      if (!cloud.hasData && _base.isNotEmpty) {
        throw SyncFailure('远端同步文件被移除，已保留本地数据');
      }
      final flatLocal = flattenSyncRecords(local);
      // Local edits carry only previously observed clocks: reading the latest
      // remote snapshot must not turn an offline edit into a later causal edit.
      final edited = observed.edit(
        device,
        flattenSyncRecords(_base),
        flatLocal,
        minimumCounter: remote.clock[device] ?? 0,
      );
      var state = remote.merge(edited);
      final unresolved = state.conflicts;
      if (unresolved.isNotEmpty) {
        final review = SyncConflictReview(state, flatLocal, device);
        if (_conflictReview?.signature != review.signature) _conflictRevision++;
        _conflictReview = review;
        if (resolutions != null) {
          if (reviewed == null ||
              reviewed.signature != review.signature ||
              !review.accepts(resolutions)) {
            reviewChanged = true;
            throw SyncConflict(unresolved);
          }
        } else if (preferLocal == null) {
          throw SyncConflict(unresolved);
        }
        state = state.resolve(
          device,
          resolutions != null
              ? review.selectedValues(resolutions)
              : preferLocal!
              ? flatLocal
              : remote.values(),
          unresolved,
        );
      }
      final merged = _syncDocuments(expandSyncRecords(state.values()));
      _validate(merged);
      if (syncCanonical(local) != syncCanonical(await _snapshot())) {
        throw _LocalSyncChanged();
      }
      final publish =
          !cloud.hasDeviceFiles && state.records.isNotEmpty ||
          _outbox.existsSync() ||
          syncCanonical(edited.toJson()) != syncCanonical(observed.toJson()) ||
          unresolved.isNotEmpty;
      if (publish) {
        final payload = await SyncCipher.encrypt({
          ...state.toJson(),
          'device': device,
        }, password);
        if (utf8.encode(payload).length > maxSyncFileBytes) {
          throw SyncFailure(
            '同步数据加密压缩后仍为 ${(utf8.encode(payload).length / 1024).ceil()} KB，超过单文件上限，已保留本地数据',
            retryable: false,
          );
        }
        // PATCH only this device's file. Other devices can upload concurrently
        // without replacing this file, even when their initial GET was stale.
        // Persist the exact causal context before the request: the server may
        // commit successfully even if the client never receives its response.
        _write(_outbox, payload);
        await api.request('PATCH', payload, fileName);
        if (api.content(await api.request('GET'), fileName) != payload) {
          _deviceFileConflict = true;
          _saveConfig();
          throw SyncFailure(_deviceFileConflictMessage, retryable: false);
        }
      }
      final current = await _snapshot();
      if (syncCanonical(current) != syncCanonical(local)) {
        throw _LocalSyncChanged();
      }
      if (syncCanonical(local) != syncCanonical(merged)) {
        await _apply(local, merged);
      }
      final checkpoint = {'state': state.toJson(), 'baseline': merged};
      if (previousCheckpoint == null ||
          savedStateCanonical != syncCanonical(state.toJson()) ||
          syncCanonical(_base) != syncCanonical(merged)) {
        _write(_stateFile, await SyncCipher.encrypt(checkpoint, password));
      }
      if (!_baseline.existsSync() ||
          syncCanonical(_base) != syncCanonical(merged)) {
        _write(_baseline, await SyncCipher.encrypt(merged, password));
      }
      _completeSync(merged, '同步成功');
    } on SyncConflict catch (error) {
      conflicts = error.keys;
      final reviewKeys =
          _conflictReview?.items.map((item) => item.key).toList() ?? <String>[];
      reviewKeys.sort();
      if (syncCanonical(reviewKeys) != syncCanonical([...error.keys]..sort())) {
        _conflictReview = null;
        _conflictRevision++;
      }
      status = reviewChanged ? '冲突内容已变化，请重新检查并选择' : '两端有不同修改，请逐项选择保留的版本';
    } on SyncFailure catch (error) {
      status = error.message;
      _lastAttempt = error.retryable && !restoreCloud
          ? SyncAttempt.retry
          : SyncAttempt.blocked;
      _scheduler.retryAfter = error.retryAfter;
    } on _LocalSyncChanged {
      status = restoreCloud
          ? '恢复期间本机数据发生变化，请再次点「以云端为准」'
          : '本地数据已变更，将合并最新修改后重试';
      _lastAttempt = restoreCloud ? SyncAttempt.blocked : SyncAttempt.deferred;
    } on SecretBoxAuthenticationError {
      status = '同步密码不一致，或远端文件已损坏';
    } on FileSystemException {
      status = '同步数据正在被其他窗口使用，或本地无法写入';
      _lastAttempt = restoreCloud ? SyncAttempt.blocked : SyncAttempt.retry;
    } on PlatformException catch (error) {
      status = error.code == 'linux_credential_store'
          ? error.message ?? '无法读写本机凭据'
          : '无法读写本机凭据，请稍后重试';
    } catch (_) {
      status = '同步失败，请检查远端文件格式和配置';
    } finally {
      lock?.closeSync();
      busy = false;
      if (!automaticRun && !_disposed && automatic && configured) {
        _scheduler.resumeAfterManual(_lastAttempt);
      }
      notifyListeners();
    }
  }

  Future<({SyncState state, bool hasDeviceFiles, bool hasData})> _readCloud(
    GistSyncApi api, {
    bool expectDeviceFiles = false,
  }) async {
    final gist = await api.request('GET');
    if (gist['truncated'] == true) {
      throw SyncFailure('代码片段文件列表不完整，已停止同步');
    }
    final names = ((gist['files'] as Map?)?.keys.cast<String>() ?? const <String>[])
        .where((name) => RegExp('^$syncDevicePrefix[a-f0-9]{32}\\.json\$').hasMatch(name))
        .toList()
      ..sort();
    if (names.length > 512) throw SyncFailure('同步设备数量超过限制');
    if (names.isEmpty) {
      if (expectDeviceFiles) {
        throw SyncFailure('远端设备同步文件被移除，已保留本地数据');
      }
      _remoteCache.clear();
      final legacy = api.content(gist);
      if (legacy == null) {
        return (state: SyncState(), hasDeviceFiles: false, hasData: false);
      }
      final documents = _syncDocuments(await SyncCipher.decrypt(legacy, password));
      _validate(documents);
      return (state: SyncState.legacy(documents), hasDeviceFiles: false, hasData: true);
    }

    var remote = SyncState();
    final usedCacheKeys = <String>{};
    for (final name in names) {
      final encrypted = api.content(gist, name)!;
      final cacheKey = '$name:$encrypted';
      usedCacheKeys.add(cacheKey);
      var shard = _remoteCache[cacheKey];
      if (shard == null) {
        final payload = await SyncCipher.decrypt(encrypted, password);
        if (payload['device'] !=
            name.substring(syncDevicePrefix.length, name.length - 5)) {
          throw const FormatException('Device identity mismatch');
        }
        shard = _syncState(payload);
        _validate(expandSyncRecords(shard.values()));
        _remoteCache[cacheKey] = shard;
      }
      remote = remote.merge(shard);
    }
    _remoteCache.removeWhere((key, _) => !usedCacheKeys.contains(key));
    return (state: remote, hasDeviceFiles: true, hasData: true);
  }

  Future<void> _finishCloudRestore(Map<String, dynamic> journal) async {
    final state = _syncState(journal['state'] as Map);
    final device = journal['restoreDevice'] as String;
    _validateDeviceId(device);
    final remote = _syncDocuments(expandSyncRecords(state.values()));
    _validate(remote);
    final local = await _snapshot();
    if (syncCanonical(local) != syncCanonical(remote)) {
      await _apply(local, remote, restoring: true);
    }
    _write(_stateFile, await SyncCipher.encrypt({
      'state': state.toJson(),
      'baseline': remote,
    }, password));
    _write(_baseline, await SyncCipher.encrypt(remote, password));
    _write(_device, jsonEncode({'id': device}));
    _completeSync(remote, '已按云端数据恢复');
    _pending.deleteSync();
  }

  void _completeSync(Map<String, dynamic> merged, String message) {
    _base = merged;
    if (_outbox.existsSync()) _outbox.deleteSync();
    _deviceFileConflict = false;
    lastSync = DateTime.now();
    _saveConfig();
    status = message;
    conflicts = [];
    _conflictReview = null;
    _conflictRevision++;
    _lastAttempt = SyncAttempt.success;
    _localFingerprint = _fingerprint();
  }

  String _deviceId() {
    if (_device.existsSync()) {
      final id = jsonDecode(_device.readAsStringSync())['id'] as String;
      _validateDeviceId(id);
      return id;
    }
    final id = _newDeviceId();
    _write(_device, jsonEncode({'id': id}));
    return id;
  }

  static void _validateDeviceId(String id) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) throw const FormatException();
  }

  static String _newDeviceId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  @override
  void dispose() {
    _disposed = true;
    _scheduler.stop();
    unawaited(_watch?.cancel());
    _localScan?.cancel();
    super.dispose();
  }
}

String _resetBrowserFiles((String, Map<String, dynamic>) request) =>
    resetLocalBrowserFiles(request.$1, downloadSettings: request.$2);

Future<void> _clearSavedPasswordsInBackground() async {
  if (Platform.isLinux || Platform.isMacOS) {
    await _vault.invokeMethod<void>('clear');
    return;
  }
  final executable = File(
    '${File(Platform.resolvedExecutable).parent.path}/lightly_cleanup.exe',
  );
  if (!Platform.isWindows || !await executable.exists()) {
    throw SyncFailure('缺少本机清理工具，请完整安装新版程序', retryable: false);
  }
  final result = await Process.run(executable.path, [
    '--clear-login-credentials',
  ]);
  if (result.exitCode != 0) {
    throw SyncFailure(
      result.exitCode == 3 ? '密码清理工具正在工作，请稍后重试' : '本机密码未能全部删除，请重试',
      retryable: false,
    );
  }
}
