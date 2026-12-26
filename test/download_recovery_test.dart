import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clear_download/cast_dialog.dart';
import 'package:clear_download/cast_preparation.dart';
import 'package:clear_download/dlna_cast.dart' show CastDevice;

import 'package:clear_download/download_engine.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/main.dart';
import 'package:clear_download/quark_share.dart' show SharePreviewClient;
import 'package:clear_download/task_history.dart';
import 'package:clear_download/video_playback_records.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'completed_files_fixture.dart';

import 'widget_test.dart' show FakeDownloadEngine;

class _Settings extends DownloadSettingsStore {
  _Settings() : super.memory();

  bool readOnly = false;

  @override
  void save(DownloadSettings settings) {
    if (readOnly) throw const FileSystemException('Read-only directory');
    super.save(settings);
  }
}

class _History extends TaskHistoryStore {
  _History() : super.memory();

  int saveCalls = 0;
  bool readOnly = false;

  @override
  Future<void> save(List<Map<String, dynamic>> tasks) async {
    saveCalls++;
    if (readOnly) throw const FileSystemException('Cannot write task history');
    await super.save(tasks);
  }
}

class _RecoveryEngine extends FakeDownloadEngine {
  final replacements = <List<Object?>>[];
  final skips = <List<Object?>>[];
  bool verifying = false;
  bool backgroundCheck = false;
  Map<String, dynamic> verification = {};
  Completer<void>? delayReplacement;
  Completer<void>? delayStatus;
  int delayedBatches = 0;
  bool failReplacement = false;

  @override
  Future<dynamic> call(String method, [List<Object?> params = const []]) async {
    switch (method) {
      case 'replaceHttpSource':
        replacements.add(params);
        if (delayReplacement case final pending?) await pending.future;
        if (failReplacement) throw StateError('引擎拒绝更新');
        verifying = false;
        verification = {};
        return params[1];
      case 'skipHttpVerification':
        skips.add(params);
        verifying = false;
        verification = {};
        return params[0];
      default:
        return super.call(method, params);
    }
  }

  @override
  Future<Map<String, Map<String, dynamic>>> httpProgress(List<String> ids) async {
    if (delayStatus == null) return const {};
    delayedBatches++;
    return {for (final gid in ids) gid: await status(gid)};
  }

  final fileRemovals = <String>[];
  final statusRequests = <String>[];
  final diagnosticRequests = <String>[];
  int shareClientRequests = 0;
  bool failCleanup = false;
  String? missing;
  int offlineRequests = 0;
  String? lastSubmissionId;
  void Function()? onAccepted;
  int? rejectedTaskLimit;

  @override
  Future<void> setDownloadTaskLimit(int limit) {
    if (limit == rejectedTaskLimit) throw StateError('Engine rejected limit');
    return super.setDownloadTaskLimit(limit);
  }

  @override
  Future<String> add(
    String source, {
    String? directory,
    String? filename,
    int connections = 8,
    String? sha256,
    String? submissionId,
  }) async {
    lastSubmissionId = submissionId;
    final gid = await super.add(
      source,
      directory: directory,
      filename: filename,
      connections: connections,
      sha256: sha256,
      submissionId: submissionId,
    );
    onAccepted?.call();
    return gid;
  }

  @override
  Future<Map<String, dynamic>> status(String gid) async {
    statusRequests.add(gid);
    if (gid == missing) throw const DownloadTaskNotFound();
    if (offlineRequests > 0) {
      offlineRequests--;
      throw const SocketException('Engine offline');
    }
    final data = await super.status(gid);
    if (backgroundCheck) {
      data.addAll({
        'verificationPhase': 'background',
        'integrityStatus': '后台校验 28% · 42.5 MiB/s · 预计剩余 7 分 18 秒',
        'activeConnections': 4,
        'configuredConnections': 8,
      });
    }
    if (verifying) {
      data.addAll({
        'verifyingContent': true,
        'integrityStatus': '正在校验续传内容 54% · 15.2 MiB/s',
        'downloadSpeed': '0',
        'activeConnections': 0,
        'configuredConnections': 8,
      });
    }
    data.addAll(verification);
    if (delayStatus case final pending?) await pending.future;
    return data;
  }

  String? failRemove;
  Completer<void>? delayRemove;
  @override
  Future<void> remove(String gid) async {
    if (delayRemove case final pending?) await pending.future;
    if (gid == failRemove) throw StateError('模拟引擎忙');
    await super.remove(gid);
    if (gid == missing) throw const DownloadTaskNotFound();
  }

  @override
  Future<void> removeHttpFiles(String gid) async {
    fileRemovals.add(gid);
    if (failCleanup) throw const FileSystemException('File is busy');
  }

  @override
  Future<Map<String, dynamic>> diagnostics(String gid) async {
    diagnosticRequests.add(gid);
    return {
      'status': currentStatus,
      'configuredConnections': 16,
      'retryCount': 2,
    };
  }

  @override
  Future<SharePreviewClient> openQuarkPreviewClient() async {
    shareClientRequests++;
    throw StateError('播放本地片段不应重新验证夸克分享');
  }

  @override
  Future<Uri> previewUri(String gid) async {
    previewRequests.add(gid);
    // Never invoke an external player, even when cancellation regresses.
    throw StateError('视频开头尚未下载，请先续传');
  }
}

const _video = {'source': 'https://example.test/video.mp4', 'kind': 'HTTP 文件'};

void main() {
  test('URL file names decode once without changing the download URL', () {
    for (final entry in {
      '100%25.mp4': '100%.mp4',
      '%2520.mp4': '%20.mp4',
      '%E8%BD%BB%20video.mp4': '轻 video.mp4',
      '': 'HTTP 文件',
    }.entries) {
      final url = 'https://example.test/${entry.key}?source=original';
      final task = DownloadTask(url, 'HTTP 文件');
      expect(task.displayName, entry.value);
      expect(task.downloadLink, url);
    }
  });

  test(
    'legacy progress strings are parsed and invalid progress is rejected',
    () {
      expect(
        DownloadTask.fromRecord({..._video, 'progress': '0.9'}).progress,
        0.9,
      );
      expect(DownloadTask.fromRecord({..._video, 'progress': 2}).progress, 1.0);
      for (final bad in ['Infinity', 'NaN', 'invalid']) {
        expect(
          () => DownloadTask.fromRecord({..._video, 'progress': bad}),
          throwsFormatException,
        );
      }
    },
  );

  late Directory directory;
  late _History history;
  late _RecoveryEngine engine;
  late _Settings settings;
  setUp(() {
    directory = Directory.systemTemp.createTempSync('lightly-recovery-');
    history = _History();
    engine = _RecoveryEngine();
    settings = _Settings()
      ..save(DownloadSettings(directory: directory.path, connections: 8));
  });
  tearDown(() => directory.deleteSync(recursive: true));

  for (final damaged in {
    'JSON': utf8.encode('[{"source":'),
    'UTF-8': [...utf8.encode('[{"source":"'), 0xe8, 0xbd],
  }.entries) {
    test(
      'truncated ${damaged.key} preserves the original and loads the last snapshot',
      () async {
        final file = File.fromUri(directory.uri.resolve('tasks.json'));
        final old = TaskHistoryStore(file);
        const before = {'filename': 'first.zip', 'state': 'complete'};
        const after = {'filename': 'after.zip', 'state': 'complete'};
        await old.save([before]);
        await TaskHistoryStore(file).save([before, after]);
        file.writeAsBytesSync(damaged.value);
        final recovered = TaskHistoryStore(file);
        final rows = recovered.load();
        expect(recovered.recoveredSnapshot, isTrue);
        expect(rows, [before, after]);
        await recovered.save(rows);
        expect(TaskHistoryStore(file).load(), [before, after]);
        final originals = directory.listSync().whereType<File>().where(
          (entry) => entry.path.startsWith('${file.path}.damaged-'),
        );
        expect(originals.single.readAsBytesSync(), damaged.value);
      },
    );
  }

  Future<void> openDownloads(
    WidgetTester tester, {
    ValueNotifier<int>? badge,
    VideoPlaybackRecords? records,
  }) async {
    await tester.binding.setSurfaceSize(const Size(1100, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: settings,
          downloadTaskCount: badge,
          playbackRecords: records,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openTaskMenu(WidgetTester tester) async {
    await tester.tap(find.byTooltip('更多操作').first);
    // The task row also recognizes double clicks.
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
  }

  const skipLabel = '跳过本次远程核对';
  const newUrl = 'https://example.test/video.mp4?token=fresh';
  const remote = {
    'canSkipRemoteVerification': true,
    'verificationGeneration': 42,
    'verificationPhase': 'remote',
  };

  Future<void> openVerification(WidgetTester tester, {String phase = 'remote'}) async {
    await history.save([
      {..._video, 'gid': 'http-check', 'state': 'active'},
    ]);
    engine
      ..currentStatus = 'active'
      ..verifying = true
      ..verification = {...remote, 'verificationPhase': phase};
    await openDownloads(tester);
    await tester.pump(const Duration(seconds: 2));
  }

  Future<void> openSkipDialog(WidgetTester tester) async {
    await tester.tap(find.byTooltip(skipLabel));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
  }

  Future<void> openReplacement(WidgetTester tester) async {
    await openTaskMenu(tester);
    await tester.tap(find.text('更新下载链接'));
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(
      find.widgetWithText(CheckboxListTile, skipLabel),
    ).value, isFalse);
    expect(find.text('校验并继续'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '新下载链接'), newUrl);
  }

  Future<void> remove(WidgetTester tester, {required bool files}) async {
    await openTaskMenu(tester);
    await tester.tap(find.text('移除任务'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
      isFalse,
    );
    if (files) {
      await tester.tap(find.text('同时删除本地文件'));
      await tester.pump();
    }
    await tester.runAsync(
      () => tester.tap(find.widgetWithText(FilledButton, '删除')),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('remove only keeps files and releases the engine task', (
    tester,
  ) async {
    await history.save([
      {..._video, 'gid': 'http-1', 'state': 'waiting'},
    ]);
    await openDownloads(tester);
    await remove(tester, files: false);
    expect(engine.removedTasks, ['http-1']);
    expect(engine.fileRemovals, isEmpty);
    expect(history.load(), isEmpty);
  });

  testWidgets('更新失败任务的直链会复用原任务并保存新地址', (tester) async {
    await history.save([
      {..._video, 'gid': 'http-model', 'state': 'error'},
    ]);
    await openDownloads(tester);
    await openTaskMenu(tester);
    await tester.tap(find.text('更新下载链接'));
    await tester.pumpAndSettle();
    final field = find.widgetWithText(TextField, '新下载链接');
    await tester.enterText(field, 'file:///invalid');
    await tester.tap(find.text('校验并继续'));
    await tester.pumpAndSettle();
    expect(engine.replacements, isEmpty);
    const url = 'https://example.test/new/model.gguf';
    await tester.enterText(field, url);
    await tester.tap(find.text('校验并继续'));
    await tester.pumpAndSettle();
    expect(engine.replacements, [
      ['http-model', url],
    ]);
    expect(history.load().single['source'], url);
    expect(history.load().single['gid'], 'http-model');
  });

  testWidgets('正在下载时取消换链不暂停，跳过远程核对仅在本次提交生效', (tester) async {
    await openVerification(tester);
    await openReplacement(tester);
    await tester.tap(find.text(skipLabel));
    await tester.pumpAndSettle();
    expect(find.textContaining('文件会拼接错误'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(engine.pausedTasks, isEmpty);
    expect(engine.replacements, isEmpty);
    expect(engine.skips, isEmpty);
    expect(history.load().single['source'], _video['source']);
    expect(history.load().single['state'], 'active');
    expect(find.byTooltip(skipLabel), findsOneWidget);

    await openReplacement(tester);
    await tester.tap(find.text(skipLabel));
    await tester.pumpAndSettle();
    await tester.tap(find.text('直接续传'));
    await tester.pumpAndSettle();
    expect(engine.replacements, [
      ['http-check', newUrl, true],
    ]);
    expect(engine.pausedTasks, isEmpty);
    expect(engine.resumedTasks, isEmpty);
    expect(engine.skips, isEmpty);
    expect(history.load().single['source'], newUrl);
    expect(history.load().single, isNot(contains('skipRemoteVerification')));
    await openReplacement(tester);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('排队任务可换链，提交期间禁用重复操作，失败保留原地址', (tester) async {
    final pending = Completer<void>();
    engine
      ..delayReplacement = pending
      ..failReplacement = true;
    await history.save([
      {..._video, 'gid': 'http-queued', 'state': 'waiting'},
    ]);
    await openDownloads(tester);
    await openReplacement(tester);
    await tester.tap(find.text('校验并继续'));
    await tester.pumpAndSettle();
    await openTaskMenu(tester);
    final action = tester.widget<PopupMenuItem<String>>(
      find.widgetWithText(PopupMenuItem<String>, '更新下载链接'),
    );
    expect(action.enabled, isFalse);
    await tester.tapAt(const Offset(10, 10));
    pending.complete();
    await tester.pumpAndSettle();
    expect(engine.replacements, [
      ['http-queued', newUrl],
    ]);
    expect(engine.pausedTasks, isEmpty);
    expect(history.load().single['source'], _video['source']);
    expect(find.textContaining('更新下载链接失败'), findsOneWidget);
  });

  testWidgets('暂停任务仍可更新直链，但不能直接跳过远程核对', (tester) async {
    await history.save([
      {..._video, 'gid': 'http-paused', 'state': 'paused'},
    ]);
    engine
      ..currentStatus = 'paused'
      ..verification = remote;
    await openDownloads(tester);
    await tester.pump(const Duration(seconds: 2));
    expect(find.byTooltip(skipLabel), findsNothing);
    await openTaskMenu(tester);
    expect(find.text('更新下载链接'), findsOneWidget);
    expect(find.text(skipLabel), findsNothing);
  });

  testWidgets('远程核对行快捷入口需要确认，菜单按当前代次跳过并继续下载', (tester) async {
    await openVerification(tester);
    await openSkipDialog(tester);
    expect(find.textContaining('同一文件的同一版本'), findsOneWidget);
    expect(find.textContaining('本次已校验且未改动的本地分段会直接复用'), findsOneWidget);
    expect(find.textContaining('本地分段校验无法证明'), findsOneWidget);
    expect(find.textContaining('文件大小和下载范围'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(engine.skips, isEmpty);
    await openTaskMenu(tester);
    await tester.tap(find.text(skipLabel));
    await tester.pumpAndSettle();
    await tester.tap(find.text('直接续传'));
    await tester.pumpAndSettle();
    expect(engine.skips, [
      ['http-check', 42],
    ]);
    expect(engine.replacements, isEmpty);
    expect(engine.pausedTasks, isEmpty);
    expect(engine.resumedTasks, isEmpty);
    expect(find.byTooltip(skipLabel), findsNothing);
    expect(find.textContaining('正在校验续传内容'), findsNothing);
    final saved = history.load().single;
    expect(saved, isNot(contains('verificationGeneration')));
    expect(saved, isNot(contains('canSkipRemoteVerification')));
    expect(saved['source'], _video['source']);
  });

  testWidgets('流式核对代次改变时拒绝旧确认，重新确认只发送新代次', (tester) async {
    await openVerification(tester, phase: 'stream');
    await openSkipDialog(tester);
    engine.verification = {...remote, 'verificationGeneration': 43};
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.text('直接续传'));
    await tester.pumpAndSettle();
    expect(engine.skips, isEmpty);
    expect(find.textContaining('本次远程核对已结束'), findsOneWidget);
    await openSkipDialog(tester);
    await tester.tap(find.text('直接续传'));
    await tester.pumpAndSettle();
    expect(engine.skips, [
      ['http-check', 43],
    ]);
  });

  testWidgets('旧引擎、无效代次、本地和后台校验都隐藏跳过入口', (tester) async {
    await openVerification(tester);
    for (final fields in <Map<String, dynamic>>[
      {},
      {...remote, 'verificationGeneration': '42'},
      {...remote, 'canSkipRemoteVerification': false},
      {...remote, 'verificationPhase': 'local'},
      {...remote, 'verificationPhase': 'background'},
      {...remote, 'verificationPhase': 'final'},
    ]) {
      engine.verification = fields;
      await tester.pump(const Duration(seconds: 2));
      expect(find.byTooltip(skipLabel), findsNothing, reason: '$fields');
    }
    await openTaskMenu(tester);
    expect(find.text(skipLabel), findsNothing);
  });

  testWidgets('网盘任务不显示普通直链的换链和跳过按钮', (tester) async {
    await history.save([
      {..._video, 'kind': '夸克网盘', 'gid': 'http-cloud', 'state': 'active'},
    ]);
    engine
      ..currentStatus = 'active'
      ..verification = remote;
    await openDownloads(tester);
    await tester.pump(const Duration(seconds: 2));
    expect(find.byTooltip(skipLabel), findsNothing);
    await openTaskMenu(tester);
    expect(find.text('更新下载链接'), findsNothing);
    expect(find.text(skipLabel), findsNothing);
  });

  testWidgets('跳过后丢弃此前发出的单条校验状态查询', (tester) async {
    await openVerification(tester);
    final oldStatus = Completer<void>();
    engine.delayStatus = oldStatus;
    final previousRequests = engine.statusRequests.length;
    await tester.pump(const Duration(seconds: 2));
    expect(engine.statusRequests.length, greaterThan(previousRequests));
    await openSkipDialog(tester);
    await tester.tap(find.text('直接续传'));
    await tester.pumpAndSettle();
    expect(engine.skips, hasLength(1));
    oldStatus.complete();
    await tester.pump();
    await tester.pump();
    expect(find.byTooltip(skipLabel), findsNothing);
    expect(find.textContaining('正在校验续传内容'), findsNothing);
  });

  testWidgets('换链后丢弃此前发出的批量错误状态', (tester) async {
    await history.save([
      {..._video, 'gid': 'http-first', 'state': 'active'},
      {'source': 'https://example.test/second.zip', 'gid': 'http-second', 'state': 'active'},
    ]);
    engine.currentStatus = 'active';
    await openDownloads(tester);
    final oldStatus = Completer<void>();
    engine
      ..currentStatus = 'error'
      ..delayStatus = oldStatus;
    await tester.pump(const Duration(seconds: 2));
    expect(engine.delayedBatches, 1);
    await openTaskMenu(tester);
    await tester.tap(find.text('更新下载链接'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '新下载链接'), newUrl);
    engine.currentStatus = 'active';
    await tester.tap(find.text('校验并继续'));
    await tester.pumpAndSettle();
    expect(engine.replacements, [
      ['http-first', newUrl],
    ]);
    oldStatus.complete();
    await tester.pump();
    await tester.pump();
    final task = history.load().firstWhere((row) => row['gid'] == 'http-first');
    expect(task['source'], newUrl);
    expect(task['state'], isNot('error'));
    expect(find.byTooltip('重试'), findsNothing);
  });

  testWidgets('换链校验时显示校验速度和已下载量，隐藏空闲连接数', (tester) async {
    await history.save([
      {..._video, 'gid': 'http-verify', 'state': 'active'},
    ]);
    engine
      ..currentStatus = 'active'
      ..verifying = true;
    await openDownloads(tester);
    await tester.pump(const Duration(seconds: 2));
    final row = tester.widget<Text>(find.textContaining('正在校验续传内容 54%'));
    expect(row.data, contains('15.2 MiB/s · 已下载'));
    expect(row.data, isNot(contains('0 B/s')));
    expect(row.data, isNot(contains('连接 0/8')));
  });

  testWidgets('后台校验显示剩余时间和下载速度', (tester) async {
    await history.save([
      {..._video, 'gid': 'http-parallel', 'state': 'active'},
    ]);
    engine
      ..currentStatus = 'active'
      ..backgroundCheck = true;
    await openDownloads(tester);
    await tester.pump(const Duration(seconds: 2));
    final row = tester.widget<Text>(find.textContaining('后台校验 28%'));
    expect(row.data, contains('预计剩余 7 分 18 秒'));
    expect(row.data, contains('42.5 MiB/s'));
    expect('/s'.allMatches(row.data!).length, 2);
  });

  testWidgets('request full HTTP diagnostics only when opening the report', (
    tester,
  ) async {
    await history.save([
      {..._video, 'gid': 'http-report', 'state': 'waiting'},
    ]);
    await openDownloads(tester);
    await tester.pump(const Duration(seconds: 2));
    expect(engine.statusRequests, contains('http-report'));
    expect(engine.diagnosticRequests, isEmpty);
    await openTaskMenu(tester);
    await tester.tap(find.text('下载诊断'));
    await tester.pumpAndSettle();
    expect(engine.diagnosticRequests, ['http-report']);
    final report = jsonDecode(
      tester.widget<SelectableText>(find.byType(SelectableText)).data!,
    );
    expect(report['connections'], 16);
    expect(report['retries'], 2);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(SelectableText), findsNothing);
  });

  testWidgets('a missing HTTP task cannot delete an unrelated output path', (
    tester,
  ) async {
    final unrelated = File.fromUri(directory.uri.resolve('video.mp4'))
      ..writeAsStringSync('unrelated file');
    engine.missing = 'http-missing';
    await history.save([
      {
        ..._video,
        'gid': engine.missing,
        'state': 'waiting',
        'outputPath': unrelated.path,
      },
    ]);
    await openDownloads(tester);
    await remove(tester, files: true);
    expect(history.load(), isEmpty);
    expect(unrelated.readAsStringSync(), 'unrelated file');
  });

  testWidgets(
    'a completed HTTP task missing from the engine deletes only its final file',
    (tester) async {
      final output = File.fromUri(directory.uri.resolve('video.mp4'))
        ..writeAsStringSync('finished');
      final unrelated = File('${output.path}.aria2')
        ..writeAsStringSync('another download');
      useFixtureRecycleBin(directory);
      engine.missing = 'http-finished';
      await history.save([
        {
          ..._video,
          'gid': engine.missing,
          'state': 'complete',
          'outputPath': output.path,
          'completedFiles': {output.path: fixtureStamp(output)},
          'downloadDirectory': directory.path,
        },
      ]);
      await openDownloads(tester);
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();
      await remove(tester, files: true);
      final timer = Stopwatch()..start();
      while (history.load().isNotEmpty &&
          timer.elapsed < const Duration(seconds: 5)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();
      }
      expect(history.load(), isEmpty);
      expect(output.existsSync(), isFalse);
      expect(unrelated.readAsStringSync(), 'another download');
    },
  );

  testWidgets(
    'BT completion while the list is stale leaves the published path alone',
    (tester) async {
      useFixtureRecycleBin(directory);
      final file = File.fromUri(directory.uri.resolve('video.mp4'))
        ..writeAsStringSync('retained');
      engine.currentStatus = 'paused';
      engine.outputPath = file.path;
      await history.save([
        {
          'source': 'magnet:?xt=urn:btih:example',
          'kind': '磁力 / BT',
          'gid': 'bt-sample',
          'state': 'paused',
          'outputPath': file.path,
          'downloadDirectory': directory.path,
        },
      ]);
      await openDownloads(tester);
      engine.currentStatus = 'complete';
      await remove(tester, files: true);
      expect(history.load(), isEmpty);
      expect(file.readAsStringSync(), 'retained');
    },
  );

  testWidgets(
    'batch removal submits one snapshot and reports per-item failure',
    (tester) async {
      await history.save([
        for (var i = 0; i < 100; i++)
          {'state': 'complete', 'gid': 'http-$i', 'filename': 'sample-$i.zip'},
      ]);
      await openDownloads(tester);
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      history.saveCalls = 0;
      engine.failRemove = 'http-31';
      final blocked = engine.delayRemove = Completer<void>();
      await tester.tap(find.widgetWithText(FilledButton, '仅移除任务'));
      await tester.pumpAndSettle();
      expect(find.textContaining('正在移除任务'), findsOneWidget);
      blocked.complete();
      await tester.pumpAndSettle();
      expect(history.saveCalls, 1);
      expect(history.load().single['gid'], 'http-31');
      expect(find.textContaining('成功 99 项，失败 1 项'), findsOneWidget);
      await tester.tap(find.text('失败明细'));
      await tester.pumpAndSettle();
      expect(find.text('模拟引擎忙'), findsOneWidget);
      await tester.tap(find.text('关闭').last);
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'replacement must be approved before cast and cannot inherit cleanup rights',
    (tester) async {
      useFixtureRecycleBin(directory);
      final original = File.fromUri(directory.uri.resolve('video.mp4'))
        ..writeAsStringSync('first video');
      final path = original.path;
      final stamp = fixtureStamp(original);
      await history.save([
        {
          ..._video,
          'filename': 'video.mp4',
          'gid': 'http-video',
          'state': 'complete',
          'downloadDirectory': directory.path,
          'outputPath': path,
          'completedFiles': {path: stamp},
          'playbackPositionMs': 632000,
        },
      ]);
      original.renameSync('$path.original');
      final replacement = File(path)..writeAsStringSync('different video');
      await openDownloads(tester);
      final dynamic state = tester.state(find.byType(DownloadHome));
      final DownloadTask task = state.tasks.single;
      var casts = 0;
      late CastStartDialog selectedPicker;
      late Future<void> pending;
      Future<void> tryCast() async {
        await tester.runAsync(() async {
          pending =
              state.playTask(
                    task,
                    castDirectly: true,
                    showCastPicker: (CastStartDialog picker) async {
                      selectedPicker = picker;
                      casts++;
                    },
                  )
                  as Future<void>;
        });
        for (
          var i = 0;
          i < 50 && find.text('视频文件已变更').evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pumpAndSettle();
        }
      }

      await tryCast();
      expect(find.text('视频文件已变更'), findsOneWidget);
      expect(casts, 0);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      await tester.runAsync(() => pending.timeout(const Duration(seconds: 2)));
      expect(task.playbackPositionMs, 632000);
      await tryCast();
      await tester.tap(find.widgetWithText(FilledButton, '从头投屏'));
      await tester.pumpAndSettle();
      await tester.runAsync(() => pending.timeout(const Duration(seconds: 2)));
      expect(casts, 1);
      expect(task.playbackPositionMs, 0);
      expect(task.playbackIdentity, fixtureStamp(replacement));
      expect(task.completedFiles[path], stamp);
      expect(
        history.load().single['playbackIdentity'],
        fixtureStamp(replacement),
      );

      // A second replacement while the picker is open must not reach Play.
      replacement.writeAsStringSync('a third file arrived while choosing a TV');
      final context = tester.element(find.byType(DownloadHome));
      final local = Uri.http('127.0.0.1:0', '/unused');
      final message = await tester.runAsync(
        () => selectedPicker.onDevice(
          context,
          CastDevice(
            name: '模拟电视',
            model: '',
            manufacturer: '',
            location: local,
            controlUrl: local,
            serviceType: 'AVTransport',
          ),
          CastPreparation((_) {}),
        ),
      );
      expect(message, contains('视频文件已变更'));
    },
  );

  testWidgets('video task progress updates from history and hides unplayed rows', (tester) async {
    final records = VideoPlaybackRecords();
    addTearDown(records.dispose);
    final path = File.fromUri(directory.uri.resolve('video.mp4')).path;
    await history.save([{
      ..._video, 'gid': 'http-video', 'state': 'complete',
      'outputPath': path, 'filename': 'video.mp4',
    }]);
    await openDownloads(tester, records: records);
    await tester.tap(find.text('已完成').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('播放到'), findsNothing);
    records.recordPlayback(path, 'video.mp4', positionMs: 632000, durationMs: 3800000);
    await tester.pumpAndSettle();
    expect(find.text('播放到 10:32 / 1:03:20'), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator));
    expect(bar.value, closeTo(632 / 3800, 0.001));
    records.recordPlayback(path, 'video.mp4', positionMs: 3800000, durationMs: 3800000);
    await tester.pumpAndSettle();
    expect(find.text('已播完 · 1:03:20'), findsOneWidget);
    records.recordPlayback(path, 'video.mp4', positionMs: 0);
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('delete menu preselects files and requires legacy confirmation', (tester) async {
    useFixtureRecycleBin(directory);
    final file = File.fromUri(directory.uri.resolve('video.mp4'))..writeAsStringSync('finished');
    await history.save([{
      ..._video, 'gid': 'http-finished', 'state': 'complete',
      'outputPath': file.path, 'downloadDirectory': directory.path,
    }]);
    await openDownloads(tester);
    await tester.tap(find.text('已完成').first);
    await tester.pumpAndSettle();
    for (final cancel in [true, false]) {
      await openTaskMenu(tester);
      await tester.tap(find.text('删除任务和文件'));
      await tester.pumpAndSettle();
      expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value, isTrue);
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      expect(find.text('确认删除无标识文件？'), findsOneWidget);
      expect(file.existsSync(), isTrue);
      expect(history.load(), isNotEmpty);
      if (cancel) {
        await tester.tap(find.widgetWithText(OutlinedButton, '取消'));
      } else {
        await tester.runAsync(() => tester.tap(find.text(
          Platform.isWindows ? '确认移入回收站' : '确认永久删除',
        )));
      }
      await tester.pumpAndSettle();
      expect(file.existsSync(), cancel);
      expect(history.load().isNotEmpty, cancel);
    }
  });

  for (final legacy in [true, false]) {
    testWidgets('protect completed file after replacement (legacy: $legacy)', (
      tester,
    ) async {
      useFixtureRecycleBin(directory);
      final file = File.fromUri(directory.uri.resolve('video.mp4'))
        ..writeAsStringSync('finished');
      engine.missing = 'http-finished';
      await history.save([
        {
          ..._video,
          'gid': engine.missing,
          'state': 'complete',
          'outputPath': file.path,
          if (!legacy) 'completedFiles': {file.path: fixtureStamp(file)},
          'downloadDirectory': directory.path,
        },
      ]);
      await openDownloads(tester);
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();
      await openTaskMenu(tester);
      await tester.tap(find.text('移除任务'));
      await tester.pumpAndSettle();
      expect(find.text(file.path), findsOneWidget);
      final check = tester.widget<CheckboxListTile>(
        find.byType(CheckboxListTile),
      );
      expect(check.value, isFalse);
      expect(check.onChanged, isNotNull);
      await tester.tap(find.text('同时删除本地文件'));
      if (legacy) {
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '删除'));
        await tester.pumpAndSettle();
      }
      final originalPath = file.path;
      file.renameSync('$originalPath.old');
      final replacement = File(originalPath)
        ..writeAsStringSync('different content');
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => tester.tap(
          find.widgetWithText(FilledButton, legacy
              ? (Platform.isWindows ? '确认移入回收站' : '确认永久删除') : '删除'),
        ),
      );
      await tester.pumpAndSettle();
      expect(replacement.readAsStringSync(), 'different content');
      expect(history.load(), isEmpty);
    });
  }

  for (final state in ['paused', 'error']) {
    testWidgets(
      'delete HTTP task in $state state without touching a same-name file',
      (tester) async {
        final unrelated = File.fromUri(directory.uri.resolve('video.mp4'))
          ..writeAsStringSync('created by a different program');
        engine.currentStatus = state;
        engine.outputPath = unrelated.path;
        await history.save([
          {
            ..._video,
            'gid': 'http-2',
            'state': state,
            'outputPath': unrelated.path,
          },
        ]);
        await openDownloads(tester);
        await remove(tester, files: true);
        expect(engine.fileRemovals, ['http-2']);
        expect(history.load(), isEmpty);
        expect(unrelated.readAsStringSync(), 'created by a different program');
      },
    );
  }

  testWidgets('failed file cleanup keeps the task available for retry', (
    tester,
  ) async {
    engine.failCleanup = true;
    await history.save([
      {..._video, 'gid': 'http-3', 'state': 'waiting'},
    ]);
    await openDownloads(tester);
    await remove(tester, files: true);
    expect(history.load().single['gid'], 'http-3');
    expect(find.textContaining('删除失败'), findsOneWidget);
    engine.failCleanup = false;
    await tester.pump(const Duration(seconds: 6));
    await remove(tester, files: true);
    expect(engine.fileRemovals, ['http-3', 'http-3']);
    expect(history.load(), isEmpty);
  });

  Future<void> submitUrl(WidgetTester tester, String url) async {
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    await tester.enterText(
      find
          .descendant(of: find.byType(Dialog), matching: find.byType(TextField))
          .first,
      url,
    );
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'a lost submission reply recovers the accepted task without sending it twice',
    (tester) async {
      const url = 'https://example.test/accepted.zip';
      Map<String, dynamic>? savedBeforeReply;
      engine.currentStatus = 'complete';
      engine.onAccepted = () {
        savedBeforeReply = history.load().single;
        throw const SocketException('Lost reply');
      };
      await openDownloads(tester);
      await submitUrl(tester, url);
      expect(savedBeforeReply?['state'], '正在提交');
      expect(savedBeforeReply?['gid'], isNull);
      expect(savedBeforeReply?['submissionId'], isNotNull);
      expect(savedBeforeReply?['submissionId'], engine.lastSubmissionId);
      final gid = 'http-r-${engine.lastSubmissionId}';
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(engine.statusRequests, [gid]);
      expect(engine.submittedHttpUrls, [url]);
      expect(history.load().single['gid'], gid);
      expect(history.load().single['state'], 'complete');
    },
  );

  testWidgets(
    'failed history writes block HTTP submission until a manual retry',
    (tester) async {
      const url = 'https://example.test/blocked.zip';
      await openDownloads(tester);
      history.readOnly = true;
      await submitUrl(tester, url);
      await tester.pump(const Duration(seconds: 2));
      expect(engine.submittedHttpUrls, isEmpty);
      expect(engine.statusRequests, isEmpty);
      expect(history.load(), isEmpty);
      expect(find.textContaining('任务历史保存失败'), findsOneWidget);
      history.readOnly = false;
      await tester.tap(find.byTooltip('重试'));
      await tester.pumpAndSettle();
      expect(engine.submittedHttpUrls, [url]);
      expect(history.load().single['source'], url);
      expect(history.load().single['submissionId'], engine.lastSubmissionId);
      expect(find.textContaining('任务历史保存失败'), findsNothing);
    },
  );

  testWidgets(
    'a bad row does not prevent loading later rows or saving new tasks',
    (tester) async {
      await history.save([
        {'filename': 'first.zip', 'state': 'complete'},
        {..._video, 'progress': '0.9', 'state': 'paused'},
        {
          'source': 42,
          'filename': ['invalid'],
        },
        {'filename': 'last.zip', 'state': 'complete'},
      ]);
      await openDownloads(tester);
      await submitUrl(tester, 'https://example.test/after.zip');
      expect(engine.lastSubmissionId, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(
        history.load().singleWhere(
          (r) => r['source'] == 'https://example.test/after.zip',
        )['submissionId'],
        engine.lastSubmissionId,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await openDownloads(tester);
      expect(find.text('after.zip'), findsOneWidget);
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();
      expect(find.text('first.zip'), findsOneWidget);
      expect(find.text('last.zip'), findsOneWidget);
    },
  );

  testWidgets(
    'interrupted submissions reconcile by ID even for identical URLs',
    (tester) async {
      const one = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      const two = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      await history.save([
        for (final id in [one, two])
          {
            ..._video,
            'submissionId': id,
            'filename': '$id.mp4',
            'state': '正在提交',
          },
      ]);
      engine.pendingResponse = () => [
        for (final id in [two, one, one])
          {
            ..._video,
            'submissionId': id,
            'gid': 'http-r-$id',
            'status': 'waiting',
          },
      ];
      await openDownloads(tester);
      final restored = history.load();
      expect(restored, hasLength(2));
      for (final id in [one, two]) {
        final task = restored.singleWhere((row) => row['submissionId'] == id);
        expect(task['gid'], 'http-r-$id');
        expect(task['filename'], '$id.mp4');
        expect(task['state'], 'waiting');
      }
      expect(engine.submittedHttpUrls, isEmpty);
    },
  );

  testWidgets('an unconfirmed legacy submission requires a manual retry', (
    tester,
  ) async {
    await history.save([
      {..._video, 'state': '正在提交'},
    ]);
    await openDownloads(tester);
    expect(history.load().single['state'], 'error');
    expect(engine.submittedHttpUrls, isEmpty);
    await tester.tap(find.byTooltip('重试'));
    await tester.pumpAndSettle();
    expect(engine.submittedHttpUrls, [_video['source']]);
    expect(history.load().single['state'], 'waiting');
  });

  testWidgets(
    'legacy queue entries without an engine ID are not left waiting',
    (tester) async {
      await history.save([
        for (final state in ['active', 'paused', 'waiting', '连接中断'])
          {..._video, 'state': state},
      ]);
      await openDownloads(tester);
      expect(history.load(), hasLength(4));
      expect(history.load().every((row) => row['state'] == 'error'), isTrue);
      expect(engine.submittedHttpUrls, isEmpty);
    },
  );

  testWidgets('a missing HTTP task stops polling and can be resubmitted', (
    tester,
  ) async {
    engine.missing = 'http-missing';
    await history.save([
      {..._video, 'gid': engine.missing, 'state': 'active'},
    ]);
    await openDownloads(tester);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(engine.statusRequests, ['http-missing']);
    expect(history.load().single['state'], 'error');
    await tester.tap(find.byTooltip('重试'));
    await tester.pumpAndSettle();
    expect(engine.submittedHttpUrls, [_video['source']]);
    expect(engine.resumedTasks, isEmpty);
    expect(history.load().single['gid'], 'http-test-1');
  });

  for (final state in ['error', 'paused']) {
    final expired = state == 'error';
    final label = expired ? '夸克分享过期' : 'HTTP 下载暂停';
    testWidgets('$label时只播放已下载部分，缺片头不自动续传', (tester) async {
      final gid = 'http-video-$state';
      engine
        ..currentStatus = state
        ..verification = {'totalLength': '500', 'completedLength': '200'};
      await history.save([
        {
          if (expired) ...{
            'source': 'https://pan.quark.cn/s/example',
            'kind': '夸克网盘',
            'errorMessage': '分享的stoken过期',
          } else
            ..._video,
          'filename': 'movie.mkv',
          'gid': gid,
          'progress': 0.4,
          'state': state,
        },
      ]);
      await openDownloads(tester);
      final before = history.load().single;
      final action = find.byTooltip(expired ? '重试并续传' : '继续');
      expect(action, findsOneWidget);
      await tester.tap(find.byTooltip('播放已下载部分'));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();

      expect(engine.previewRequests, [gid]);
      expect(engine.shareClientRequests, 0);
      expect(engine.resumedTasks, isEmpty);
      expect(engine.pausedTasks, isEmpty);
      expect(engine.submittedHttpUrls, isEmpty);
      expect(find.textContaining('视频开头尚未下载，请先续传'), findsOneWidget);
      expect(action, findsOneWidget);
      expect(find.byTooltip('播放已下载部分'), findsOneWidget);
      expect(history.load().single, before);
    });
  }

  testWidgets(
    'a long preview wait offers to continue without restarting the task',
    (tester) async {
      engine.currentStatus = 'waiting';
      await history.save([
        {..._video, 'gid': 'http-video', 'state': 'waiting'},
      ]);
      await openDownloads(tester);
      await tester.tap(find.byTooltip('边下边看'));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(seconds: 91));
      await tester.pumpAndSettle();
      await tester.tap(find.text('继续等待'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('取消等待播放'), findsOneWidget);
      await tester.tap(find.byTooltip('取消等待播放'));
      await tester.pump(const Duration(milliseconds: 750));
      expect(engine.previewRequests, isEmpty);
      expect(engine.submittedHttpUrls, isEmpty);
      expect(engine.pausedTasks, isEmpty);
    },
  );

  testWidgets('cancel queued playback without pausing the download', (
    tester,
  ) async {
    await history.save([
      {..._video, 'gid': 'http-video', 'state': 'waiting'},
    ]);
    await openDownloads(tester);
    await tester.tap(find.byTooltip('边下边看'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('取消等待播放'));
    await tester.pump(const Duration(milliseconds: 600));
    engine.currentStatus = 'active';
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.byTooltip('边下边看'), findsOneWidget);
    expect(history.load().single['state'], 'active');
    expect(engine.pausedTasks, isEmpty);
    expect(engine.previewRequests, isEmpty);
  });

  testWidgets(
    'filtering includes failed tasks in the badge and clears hidden selections',
    (tester) async {
      final badge = ValueNotifier<int>(0);
      addTearDown(badge.dispose);
      await history.save([
        {..._video, 'gid': 'http-queued', 'state': 'waiting'},
        {
          'source': 'https://example.test/failed.zip',
          'gid': 'http-failed',
          'state': 'error',
          'errorMessage': 'Request timed out',
        },
        {'filename': 'done.zip', 'state': 'complete'},
      ]);
      await openDownloads(tester, badge: badge);
      expect(badge.value, 2);
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);

      await tester.tap(find.text('失败 1'));
      await tester.pumpAndSettle();
      expect(find.text('已选 0 项'), findsOneWidget);
      expect(find.text('video.mp4'), findsNothing);
      expect(find.text('failed.zip'), findsOneWidget);
      expect(badge.value, 2);

      await tester.tap(find.byTooltip('重试'));
      await tester.pumpAndSettle();
      expect(engine.resumedTasks, ['http-failed']);
      expect(find.text('failed.zip'), findsNothing);
      expect(find.text('没有匹配的下载任务'), findsOneWidget);
      expect(badge.value, 2);

      await tester.tap(find.byTooltip('筛选下载任务'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.ancestor(
          of: find.textContaining('全部任务'),
          matching: find.byType(CheckedPopupMenuItem<DownloadFilter>),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('video.mp4'), findsOneWidget);
      expect(find.text('failed.zip'), findsOneWidget);
      expect(find.text('done.zip'), findsNothing);
    },
  );

  for (final failAt in ['engine', 'settings store']) {
    testWidgets('restore limits and verification when saving fails at $failAt', (
      tester,
    ) async {
      await openDownloads(tester);
      settings.readOnly = failAt == 'settings store';
      if (failAt == 'engine') engine.rejectedTaskLimit = 12;
      await tester.tap(find.text('下载设置').first);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, '全局 HTTP 限速（KiB/s）'),
        '512',
      );
      tester
          .widget<DropdownButtonFormField<int>>(
            find.byType(DropdownButtonFormField<int>),
          )
          .onChanged!(12);
      await tester.pump();
      await tester.ensureVisible(find.text('严格校验'));
      await tester.tap(find.text('严格校验'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('保存设置'));
      await tester.tap(find.text('保存设置'));
      await tester.pumpAndSettle();
      expect(find.textContaining('无法保存下载设置'), findsOneWidget);
      expect(engine.httpLimitKiB, 0);
      expect(engine.httpVerification, HttpVerification.smart);
      expect(settings.load().httpVerification, HttpVerification.smart);
      expect(engine.taskLimit, 3);
      expect(settings.load().httpLimitKiB, 0);
      expect(settings.load().taskLimit, 3);
    });
  }

  testWidgets(
    'temporary connection failures back off and recover the same task',
    (tester) async {
      engine.offlineRequests = 2;
      engine.currentStatus = 'active';
      await history.save([
        {..._video, 'gid': 'http-temporary', 'state': 'waiting'},
      ]);
      await openDownloads(tester);
      expect(history.load().single['state'], '连接中断');
      await tester.pump(const Duration(seconds: 1));
      expect(engine.statusRequests, ['http-temporary']);
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(history.load().single['state'], 'active');
      expect(history.load().single['gid'], 'http-temporary');
      expect(engine.submittedHttpUrls, isEmpty);
    },
  );
}
