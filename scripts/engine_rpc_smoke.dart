import 'dart:io';

import 'package:clear_download/download_engine.dart';

Future<void> main() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final content = List<int>.generate(8 * 1024 * 1024, (index) => index % 251);
  var rangeRequests = 0;
  server.listen((request) async {
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = content.length - 1;
    if (range != null && request.uri.path != '/single.bin') {
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      if (match != null) {
        start = int.parse(match.group(1)!);
        if (match.group(2)!.isNotEmpty) end = int.parse(match.group(2)!);
        end = end.clamp(start, content.length - 1);
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${content.length}',
        );
        rangeRequests++;
      }
    }
    request.response.headers.set(HttpHeaders.etagHeader, '"smoke-v1"');
    request.response.contentLength = end - start + 1;
    try {
      for (var offset = start; offset <= end; offset += 16384) {
        request.response.add(
          content.sublist(offset, (offset + 16384).clamp(0, end + 1)),
        );
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await request.response.close();
    } catch (_) {
      // The client intentionally closes the probe response after its headers.
    }
  });

  final engine = DownloadEngine();
  try {
    final directory = Platform.environment['CLEAR_DOWNLOAD_TEST_DIR'];
    if (directory == null) throw StateError('缺少测试目录');
    await engine.ensureReady();
    final gid = await engine.add(
      'http://127.0.0.1:${server.port}/smoke.bin',
      directory: directory,
      connections: 4,
    );
    if (!gid.startsWith('http-')) throw StateError('HTTP 任务未路由到 Rust 核心');
    Map<String, dynamic>? status;
    for (var attempt = 0; attempt < 100; attempt++) {
      status = await engine.status(gid);
      if (int.parse('${status['completedLength']}') > 65536) break;
      if (status['status'] == 'error') {
        throw StateError('${status['errorMessage']}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (status == null || int.parse('${status['completedLength']}') <= 65536) {
      throw StateError('Rust HTTP 引擎未开始下载');
    }
    final active = status['activeConnections'] as int?;
    if (active == null || active < 2 || active > 4) {
      throw StateError('并发连接统计异常：$active');
    }
    if (status['retryCount'] != 0 || status['rangeSupported'] != true) {
      throw StateError('HTTP 诊断信息异常');
    }
    for (final count in [16, 32, 8, if (Platform.isWindows) 2048]) {
      await engine.changeConnections(gid, count);
      final changed = await engine.status(gid);
      if (changed['configuredConnections'] != count) {
        throw StateError('动态连接数未生效');
      }
    }
    await engine.pause(gid);
    if ((await engine.status(gid))['status'] != 'paused') {
      throw StateError('暂停失败');
    }
    await engine.resume(gid);
    for (var attempt = 0; attempt < 200; attempt++) {
      status = await engine.status(gid);
      if (status['status'] == 'complete') break;
      if (status['status'] == 'error') {
        throw StateError('${status['errorMessage']}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (status?['status'] != 'complete') throw StateError('HTTP 下载超时');
    final file = File('$directory${Platform.pathSeparator}smoke.bin');
    if (!await file.exists()) throw StateError('下载文件缺失');
    final downloaded = await file.readAsBytes();
    if (downloaded.length != content.length) throw StateError('下载文件长度错误');
    for (var i = 0; i < content.length; i++) {
      if (downloaded[i] != content[i]) throw StateError('下载文件内容损坏，位置 $i');
    }
    if (rangeRequests < 2) throw StateError('没有使用 HTTP 分段');
    final singleGid = await engine.add(
      'http://127.0.0.1:${server.port}/single.bin',
      directory: directory,
      connections: Platform.isWindows ? 2048 : 4,
    );
    if (Platform.isWindows &&
        (await engine.status(singleGid))['configuredConnections'] != 2048) {
      throw StateError('新建任务未保留 2048 个连接的配置');
    }
    for (var attempt = 0; attempt < 300; attempt++) {
      final single = await engine.status(singleGid);
      if (single['status'] == 'complete') break;
      if (single['status'] == 'error') {
        throw StateError('无分段下载失败：${single['errorMessage']}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final single = File('$directory${Platform.pathSeparator}single.bin');
    if (!await single.exists() || await single.length() != content.length) {
      throw StateError('不支持分段的服务器下载失败');
    }
    stdout.writeln('PASS: Rust HTTP 分段、暂停续传、无分段回退和文件内容');
  } finally {
    await server.close(force: true);
    engine.dispose();
  }
}
