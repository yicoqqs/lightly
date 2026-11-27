import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'desktop_paths.dart';
import 'ed2k_engine.dart';
import 'ed2k_process.dart';

class AmuleEngine {
  AmuleEngine({this.onProcessStarted});

  final Future<void> Function(Process)? onProcessStarted;
  final _random = Random.secure();
  Process? _process;
  Future<void>? _ready;
  bool _disposed = false;
  late String _password;
  late int _port;
  late File _cli;
  late Directory _root;
  List<String>? _queue;
  DateTime? _sampledAt;
  final _jobsBusy = <String, Future<void>>{};

  String _path(String base, String name) =>
      '$base${Platform.pathSeparator}$name';

  Future<void> _start() async {
    final local = desktopDataPath;
    final mac = Platform.isMacOS;
    if ((!Platform.isWindows && !mac) || local == null || _disposed) {
      throw StateError('当前平台无法启动 aMule');
    }
    final bundled = _path(
      _path(File(Platform.resolvedExecutable).parent.path, 'amule'),
      'bin',
    );
    final suffix = mac ? '' : '.exe';
    final bin =
        Platform.environment['CLEAR_DOWNLOAD_AMULE_BIN'] ??
        (mac && !File(_path(bundled, 'amuled')).existsSync()
            ? '/usr/local/bin'
            : bundled);
    final daemon = File(_path(bin, 'amuled$suffix'));
    _cli = File(_path(bin, 'amulecmd$suffix'));
    if (!daemon.existsSync() || !_cli.existsSync()) {
      throw StateError(
        mac ? '请先安装 aMule 的 amuled 和 amulecmd' : '程序目录缺少 aMule 下载引擎',
      );
    }
    _root = Directory(
      Platform.environment['CLEAR_DOWNLOAD_AMULE_STATE_DIR'] ??
          _path(local, 'amule'),
    );
    await _root.create(recursive: true);
    if (!mac) {
      await stopOrphanedEd2kProcesses(
        executable: 'amuled.exe',
        storage: _root.path,
      );
    }
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _port = socket.port;
    await socket.close();
    _password = List.generate(
      24,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final hash = mac
        ? await Process.run('/sbin/md5', ['-q', '-s', _password])
        : await Process.run('powershell.exe', [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            "[BitConverter]::ToString([Security.Cryptography.MD5]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes('$_password'))).Replace('-','').ToLowerInvariant()",
          ]);
    final md5 = '${hash.stdout}'.trim();
    if (hash.exitCode != 0 || !RegExp(r'^[a-f0-9]{32}$').hasMatch(md5)) {
      throw StateError('无法初始化 aMule 控制接口');
    }
    await File(_path(_root.path, 'amule.conf')).writeAsString(
      '[eMule]\nConnectToED2K=1\nConnectToKad=1\nAutoconnect=0\nReconnect=1\n'
      'Port=47662\nUDPPort=47672\nUDPEnable=1\n'
      '[ExternalConnect]\nAcceptExternalConnections=1\nECAddress=127.0.0.1\n'
      'ECPort=$_port\nECPassword=$md5\n[WebServer]\nEnabled=0\n',
    );
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      await Future.wait(
        ['nodes.dat', 'server.met'].map((name) async {
          final file = File(_path(_root.path, name));
          if (await file.exists()) return;
          try {
            final request = await http.getUrl(
              Uri.https('upd.emule-security.org', '/$name'),
            );
            final response = await request.close().timeout(
              const Duration(seconds: 5),
            );
            if (response.statusCode != 200 ||
                response.contentLength > 1048576) {
              return;
            }
            final data = await response
                .fold<List<int>>([], (bytes, chunk) {
                  if (bytes.length + chunk.length > 1048576) {
                    throw const FormatException();
                  }
                  return bytes..addAll(chunk);
                })
                .timeout(const Duration(seconds: 5));
            if (data.length >= 5 && data.first != 60) {
              await file.writeAsBytes(data);
            }
          } on Exception {
            // The daemon can still connect using its available bootstrap data.
          }
        }),
      );
    } finally {
      http.close(force: true);
    }
    if (_disposed) throw StateError('aMule 引擎已关闭');
    final hasServerList = File(_path(_root.path, 'server.met')).existsSync();
    final process = await Process.start(daemon.path, [
      '--config-dir',
      _root.path,
    ]);
    _process = process;
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    unawaited(
      process.exitCode.then((_) {
        if (_process == process) {
          _process = null;
          _ready = null;
        }
      }),
    );
    try {
      await onProcessStarted?.call(process);
      for (
        var attempt = 0;
        attempt < 30 && !_disposed && _process == process;
        attempt++
      ) {
        try {
          await _command('Status');
        } on StateError {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        if (!hasServerList) {
          await _command('Add ed2k://|server|45.82.80.155|5687|/');
        }
        await _command('Connect');
        return;
      }
      throw StateError('aMule 下载引擎未就绪');
    } catch (_) {
      process.kill();
      rethrow;
    }
  }

  Future<void> _ensureReady() async {
    if (_disposed) throw StateError('aMule 引擎已关闭');
    await (_ready ??= _start().catchError((Object error) {
      _ready = null;
      throw error;
    }));
  }

  Future<String> _command(String command) async {
    final process = await Process.start(_cli.path, [
      '-h',
      '127.0.0.1',
      '-p',
      '$_port',
      '-P',
      _password,
      '-l',
      'en_US',
      '-c',
      command,
    ]);
    final results =
        await Future.wait<Object?>([
          process.stdout
              .transform(const Utf8Decoder(allowMalformed: true))
              .join(),
          process.stderr.drain<Object?>(),
          process.exitCode,
        ]).timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            process.kill();
            throw StateError('aMule 控制命令超时');
          },
        );
    final output = results.first as String;
    if (results.last != 0 || !output.contains('Connection established')) {
      throw StateError('无法连接 aMule 下载引擎');
    }
    return output;
  }

  File _record(String hash) => File(_path(_root.path, '$hash.json'));
  File _incoming(String hash) =>
      File(_path(_path(_root.path, 'Incoming'), '$hash.download'));

  Future<void> _save(String hash, Map<String, dynamic> job) async {
    final record = _record(hash);
    final temp = File('${record.path}.tmp');
    await temp.writeAsString(jsonEncode(job), flush: true);
    await temp.rename(record.path);
  }

  Future<Map<String, dynamic>> _job(String hash) async {
    final file = _record(hash);
    if (!await file.exists()) throw Ed2kTaskMissing();
    return Map<String, dynamic>.from(
      jsonDecode(await file.readAsString()) as Map,
    );
  }

  Future<T> _withJob<T>(String hash, Future<T> Function() action) async {
    final prior = _jobsBusy[hash] ?? Future<void>.value();
    final result = prior.then((_) => action());
    final barrier = result.then<void>((_) {}, onError: (Object _) {});
    _jobsBusy[hash] = barrier;
    try {
      return await result;
    } finally {
      if (identical(_jobsBusy[hash], barrier)) _jobsBusy.remove(hash);
    }
  }

  Future<String> add(String source, String directory) async {
    final link = Ed2kLink.parse(source);
    if (link == null) throw StateError('不是有效的 ED2K 文件链接');
    final parts = source.trim().split('|');
    final hash = parts[4].toUpperCase();
    return _withJob(hash, () => _add(hash, parts, link, directory));
  }

  Future<String> _add(
    String hash,
    List<String> parts,
    Ed2kLink link,
    String directory,
  ) async {
    await _ensureReady();
    if (_record(hash).existsSync()) throw StateError('这个文件已在 aMule 任务列表中');
    var name = link.name
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .replaceFirst(RegExp(r'[ .]+$'), '');
    if (name.isEmpty ||
        RegExp(
          r'^(CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³])(?:\.|$)',
          caseSensitive: false,
        ).hasMatch(name)) {
      name = '_$name';
    }
    await _save(hash, {
      'directory': directory,
      'name': name,
      'size': link.size,
    });
    parts[0] = 'ed2k://';
    parts[1] = 'file';
    parts[2] = '$hash.download';
    try {
      final output = await _command('Add ${parts.join('|')}');
      if (!output.contains('Operation was successful')) {
        throw StateError('aMule 未接受该文件链接');
      }
    } catch (_) {
      await _record(hash).delete();
      rethrow;
    }
    _queue = null;
    return 'amule-$hash';
  }

  Future<String?> _queueRow(String hash) async {
    if (_queue == null ||
        DateTime.now().difference(_sampledAt!).inMilliseconds > 700) {
      _queue = const LineSplitter().convert(await _command('Show DL'));
      _sampledAt = DateTime.now();
    }
    final index = _queue!.indexWhere((line) => line.startsWith(' > $hash '));
    return index >= 0 && index + 1 < _queue!.length ? _queue![index + 1] : null;
  }

  Future<Map<String, dynamic>> status(String gid) {
    final hash = gid.substring(6);
    return _withJob(hash, () => _status(hash));
  }

  Future<Map<String, dynamic>> _status(String hash) async {
    await _ensureReady();
    final job = await _job(hash);
    final directory = job['directory'] as String;
    final size = job['size'] as int;
    final source = _incoming(hash);
    final row = await _queueRow(hash);
    var output = job['output'] as String?;
    var complete =
        output != null &&
        await File(output).exists() &&
        await File(output).length() == size;
    if (!complete && await source.exists() && await source.length() == size) {
      if (output == null || await File(output).exists()) {
        final name = job['name'] as String;
        output = _path(directory, name);
        if (await File(output).exists()) {
          output = _path(directory, '$hash-$name');
        }
        if (await File(output).exists()) throw StateError('下载目录中已有同名文件');
        job['output'] = output;
        await _save(hash, job);
      }
      await Directory(directory).create(recursive: true);
      try {
        await source.rename(output);
      } on FileSystemException {
        final temp = File(_path(directory, '$hash.clear-part'));
        await source.copy(temp.path);
        await temp.rename(output);
        try {
          await source.delete();
        } on FileSystemException {
          // The completed file is already in the requested directory.
        }
      }
      complete = true;
    }
    final progress = row == null
        ? null
        : RegExp(r'\[([\d.]+)%\]').firstMatch(row);
    final speed = row == null
        ? null
        : RegExp(r'([\d.]+)\s*([kKmMgG]?)B/s').firstMatch(row);
    final unit = switch (speed?[2]?.toLowerCase()) {
      'k' => 1024,
      'm' => 1048576,
      'g' => 1073741824,
      _ => 1,
    };
    final done = complete
        ? size
        : (((double.tryParse(progress?[1] ?? '') ?? 0) / 100) * size).floor();
    final state = complete
        ? 'complete'
        : row == null
        ? 'error'
        : row.contains('Paused') || row.contains('Stopped')
        ? 'paused'
        : row.contains('Error')
        ? 'error'
        : row.contains('Downloading')
        ? 'active'
        : 'waiting';
    return {
      'status': state,
      'dir': directory,
      'totalLength': size,
      'completedLength': done,
      'downloadSpeed': ((double.tryParse(speed?[1] ?? '') ?? 0) * unit).round(),
      if (state == 'error') 'errorMessage': 'aMule 未找到可继续的任务或下载发生错误',
      if (complete)
        'files': [
          {'path': output},
        ],
    };
  }

  Future<void> _action(String gid, String action) async {
    await _ensureReady();
    final hash = gid.substring(6);
    await _job(hash);
    final output = await _command('$action $hash');
    if (output.contains('Unknown command') || output.contains('Failed')) {
      throw StateError('aMule 无法执行任务操作');
    }
    _queue = null;
  }

  Future<void> pause(String gid) =>
      _withJob(gid.substring(6), () => _action(gid, 'Pause'));
  Future<void> resume(String gid) =>
      _withJob(gid.substring(6), () => _action(gid, 'Resume'));
  Future<void> remove(String gid) {
    final hash = gid.substring(6);
    return _withJob(hash, () => _remove(gid, hash));
  }

  Future<void> _remove(String gid, String hash) async {
    await _ensureReady();
    await _job(hash);
    if (await _queueRow(hash) != null) await _action(gid, 'Cancel');
    final incoming = _incoming(hash);
    if (await incoming.exists()) await incoming.delete();
    await _record(hash).delete();
  }

  void dispose() {
    _disposed = true;
    final process = _process;
    if (process != null) {
      unawaited(
        _command('Shutdown').then<void>(
          (_) {},
          onError: (Object _) {
            process.kill();
          },
        ),
      );
    }
  }
}
