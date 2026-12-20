import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clear_download/cast_dialog.dart';
import 'package:clear_download/cast_preparation.dart';
import 'package:clear_download/dlna_cast.dart' show CastDevice;

import 'package:clear_download/download_engine.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/main.dart';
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
  final fileRemovals = <String>[];
  final statusRequests = <String>[];
  final diagnosticRequests = <String>[];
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
    return super.status(gid);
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
  Future<Uri> previewUri(String gid) async {
    previewRequests.add(gid);
    // Never invoke an external player, even when cancellation regresses.
    throw StateError('Unexpected preview');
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
    await tester.tap(find.byTooltip('更多操作'));
    // The task row also recognizes double clicks.
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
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
    testWidgets('restore both download limits when saving fails at $failAt', (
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
      await tester.ensureVisible(find.text('保存设置'));
      await tester.tap(find.text('保存设置'));
      await tester.pumpAndSettle();
      expect(find.textContaining('无法保存下载设置'), findsOneWidget);
      expect(engine.httpLimitKiB, 0);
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
