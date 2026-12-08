import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const quarkSessionSyncKey = 'cloud-session:quark';
final syncedQuarkSessionRevision = ValueNotifier<int>(0);

typedef QuarkSession = ({String nickname, String cookie});

QuarkSession? decodeQuarkSession(Object? value) {
  if (value == null) return null;
  if (value is Map) {
    final nickname = value['nickname'];
    final cookie = value['cookie'];
    if (nickname is String &&
        nickname.trim().isNotEmpty &&
        nickname.length <= 512 &&
        cookie is String &&
        cookie.isNotEmpty &&
        cookie.length <= 16_384 &&
        cookie.codeUnits.every((unit) => unit >= 0x20 && unit <= 0x7e)) {
      return (nickname: nickname, cookie: cookie);
    }
  }
  throw const FormatException('无效的夸克同步会话');
}

Map<String, String>? encodeQuarkSession(QuarkSession? session) =>
    session == null
    ? null
    : {'nickname': session.nickname, 'cookie': session.cookie};

abstract interface class QuarkSessionStore {
  File? get changeFile;

  Future<QuarkSession?> read();

  Future<bool> replace(QuarkSession? expected, QuarkSession? next);

  Future<void> clear();
}

class LocalQuarkSessionStore implements QuarkSessionStore {
  LocalQuarkSessionStore(this.profileDirectory);

  final Directory profileDirectory;

  String get _desktopStateDirectory =>
      Platform.environment['CLEAR_DOWNLOAD_ENGINE_STATE_DIR'] ??
      Platform.environment['CLEAR_DOWNLOAD_HTTP_STATE_DIR'] ??
      '${profileDirectory.path}${Platform.pathSeparator}http-tasks';

  @override
  File get changeFile => File(
    '$_desktopStateDirectory/${Platform.isLinux || Platform.isMacOS ? 'quark-session-changed' : 'quark-account.dpapi'}',
  );

  @override
  Future<QuarkSession?> read() async =>
      decodeQuarkSession(await _desktopAccount('read'));

  @override
  Future<bool> replace(QuarkSession? expected, QuarkSession? next) async {
    final arguments = {
      'expected': encodeQuarkSession(expected),
      'next': encodeQuarkSession(next),
    };
    final applied = await _desktopAccount('replace', arguments);
    if (applied is! bool) {
      throw PlatformException(code: 'quark_session_response');
    }
    if (applied) syncedQuarkSessionRevision.value++;
    return applied;
  }

  @override
  Future<void> clear() async {
    await _desktopAccount('clear');
    syncedQuarkSessionRevision.value++;
  }

  Future<Object?> _desktopAccount(
    String action, [
    Map<String, Object?>? arguments,
  ]) async {
    final override =
        Platform.environment['CLEAR_DOWNLOAD_ENGINE_PATH'] ??
        Platform.environment['CLEAR_DOWNLOAD_HTTP_ENGINE_PATH'];
    final engine =
        override ??
        '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}'
            'clear_http_engine${Platform.isWindows ? '.exe' : ''}';
    late final Process process;
    try {
      process = await Process.start(engine, [
        '--quark-session',
        _desktopStateDirectory,
        action,
      ]);
    } on ProcessException {
      throw PlatformException(code: 'quark_session_storage');
    }
    // Pass account data over stdin, where it won't appear in process arguments.
    final response = Future.wait<Object?>([
      process.stdout.transform(utf8.decoder).join(),
      process.exitCode,
      process.stderr.drain<void>(),
    ]);
    try {
      if (arguments != null)
        process.stdin.add(utf8.encode(jsonEncode(arguments)));
      await process.stdin.close();
      final values = await response.timeout(
        Platform.isLinux
            ? const Duration(minutes: 2)
            : const Duration(seconds: 10),
      );
      if (values[1] != 0)
        throw PlatformException(code: 'quark_session_storage');
      return jsonDecode(values[0] as String);
    } on TimeoutException {
      process.kill();
      throw PlatformException(code: 'quark_session_storage');
    }
  }
}
