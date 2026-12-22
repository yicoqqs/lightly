import 'dart:async';
import 'dart:io';

import 'package:clear_download/cloud_session_row.dart';
import 'package:clear_download/main.dart';
import 'package:clear_download/douyin_video.dart';
import 'package:clear_download/douyin_video_dialog.dart';
import 'package:clear_download/download_engine.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/floating_dialog.dart';
import 'package:clear_download/task_history.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'completed_files_fixture.dart';

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  test('keeps history for retired browser downloads', () {
    final record = <String, dynamic>{
      'source': 'https://example.test/share',
      'browserSharePage': 'https://example.test/share',
      'filename': 'archive.zip',
      'outputPath': 'archive.zip',
    };
    final interrupted = DownloadTask.fromRecord({...record, 'state': 'active'});
    final completed = DownloadTask.fromRecord({...record, 'state': 'complete'});

    expect(interrupted.state, 'error');
    expect(interrupted.errorMessage, '此分享下载任务已停止支持');
    expect(completed.state, 'complete');
    expect(completed.toRecord()['outputPath'], 'archive.zip');
  });

  final newTaskFields = find.descendant(
    of: find.byType(Dialog),
    matching: find.byType(TextField),
  );
  late Directory downloadDirectory;
  setUpAll(() {
    downloadDirectory = Directory.systemTemp.createTempSync(
      'clear_download_widgets_',
    );
  });
  tearDownAll(() => downloadDirectory.deleteSync());

  DownloadSettingsStore testSettings() => DownloadSettingsStore.memory()
    ..save(DownloadSettings(directory: downloadDirectory.path, connections: 8));

  Future<void> pumpUntil(WidgetTester tester, bool Function() ready) async {
    final timeout = Stopwatch()..start();
    do {
      await tester.pumpAndSettle();
      if (ready()) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    } while (timeout.elapsed < const Duration(seconds: 2));
  }

  Future<void> verifyTaskSelection(WidgetTester tester, int taskCount) async {
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      expect(find.text('批量操作'), findsNothing);
      expect(find.text('退出批量操作'), findsNothing);
    } else {
      await tester.tap(find.text('批量操作'));
      await tester.pumpAndSettle();
    }
    expect(find.byType(Checkbox), findsNWidgets(taskCount));
    expect(find.text('全选'), findsOneWidget);
    expect(find.text('已选 0 项'), findsOneWidget);
  }

  testWidgets('retries pending recovery and persists each task once', (
    tester,
  ) async {
    const source = 'https://example.com/recovered.zip';
    const gid = 'http-recovered';
    final engine = FakeDownloadEngine();
    final history = TaskHistoryStore.memory();
    final settings = DownloadSettingsStore.memory()
      ..save(
        DownloadSettings(
          directory: downloadDirectory.path,
          connections: 8,
          httpLimitKiB: 512,
          httpVerification: HttpVerification.strict,
          taskLimit: 2,
        ),
      );
    var attempts = 0;
    var available = false;
    engine.pendingResponse = () {
      attempts++;
      if (!available) throw StateError('Engine starting');
      final task = {'gid': gid, 'source': source, 'status': 'waiting'};
      return [task, task];
    };
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: settings,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(attempts, 1);
    expect(engine.taskLimit, 2);
    expect(engine.httpLimitKiB, 512);
    expect(engine.httpVerification, HttpVerification.strict);
    expect(history.load(), isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(attempts, 1);

    available = true;
    for (var tick = 0; tick < 6; tick++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(history.load().single['gid'], gid);
    expect(history.load().single['source'], source);
    expect(find.text('recovered.zip'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    expect(attempts, 2);
  });
  testWidgets('download home opens a new task dialog', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: FakeDownloadEngine(),
          historyStore: TaskHistoryStore.memory(),
          settingsStore: testSettings(),
        ),
      ),
    );
    expect(find.text('下载任务'), findsWidgets);
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    expect(find.text('粘贴下载链接，每行一个。'), findsOneWidget);
    expect(newTaskFields, findsNWidgets(2));
  });

  testWidgets('routes a signed M3U8 link to the HLS quality dialog', (
    tester,
  ) async {
    final engine = FakeDownloadEngine();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    await tester.enterText(
      newTaskFields.first,
      'https://example.com/master.M3U8?signature=example',
    );
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    expect(find.text('HLS 视频下载'), findsOneWidget);
    expect(engine.submittedHttpUrls, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  }, skip: !Platform.isWindows);

  testWidgets('opens a pasted Xunlei share with its extraction code directly', (
    tester,
  ) async {
    final engine = FakeDownloadEngine();
    final history = TaskHistoryStore.memory();
    final calls = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding
        .instance
        .defaultBinaryMessenger;
    const channel = MethodChannel('clear_download/explorer');
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    await tester.enterText(
      newTaskFields.first,
      '链接：https://pan.xunlei.com/s/example_1\n提取码：a1b2',
    );
    await tester.pump();
    await tester.tap(find.text('预览迅雷分享'));
    await tester.pumpAndSettle();
    expect(find.text('打开分享页'), findsNothing);
    expect(calls.single.method, 'openXunleiShare');
    expect(calls.single.arguments, {'id': 'example_1', 'passcode': 'a1b2'});
    expect(engine.submittedHttpUrls, isEmpty);
    expect(history.load(), isEmpty);
  });

  testWidgets('submitting multiple HTTP links skips duplicates', (
    tester,
  ) async {
    final engine = FakeDownloadEngine();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    const url = 'https://example.com/README.rst';
    const repoUrl = 'https://github.com/example/project';
    const secondUrl = '$repoUrl/blob/main/second.zip';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData'
          ? {'text': '$secondUrl\n$url\n$repoUrl'}
          : null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.enterText(newTaskFields.first, url);
    await tester.tap(find.text('粘贴'));
    await tester.pumpAndSettle();
    final connections = find.byType(DropdownButton<int>);
    tester.widget<DropdownButton<int>>(connections).onChanged!(9);
    await tester.pumpAndSettle();
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    expect(engine.readyCalled, isTrue);
    expect(engine.submittedConnections, 9);
    expect(engine.submittedHttpUrls, [
      url,
      '$repoUrl/raw/main/second.zip',
      '$repoUrl/archive/HEAD.zip',
    ]);
    expect(find.text('README.rst'), findsOneWidget);
    expect(find.text('second.zip'), findsOneWidget);
    final search = find.widgetWithText(TextField, '搜索任务名称或链接');
    await tester.enterText(search, 'SECOND.ZIP');
    await tester.pump();
    expect(find.text('README.rst'), findsNothing);
    expect(find.text('second.zip'), findsOneWidget);
    await tester.enterText(search, 'no-match');
    await tester.pump();
    expect(find.text('没有匹配的下载任务'), findsOneWidget);
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pump();
    expect(find.text('README.rst'), findsOneWidget);
  });

  testWidgets('sums transfer rates and applies actions to selected tasks', (
    tester,
  ) async {
    final engine = FakeDownloadEngine()..currentStatus = 'active';
    final history = TaskHistoryStore.memory()
      ..save([
        for (var index = 1; index <= 2; index++)
          {
            'source': 'https://example.com/file-$index.zip',
            'kind': 'HTTP 文件',
            'gid': 'http-test-$index',
            'state': 'active',
          },
      ]);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('总下载速度 72.6 KB/s'), findsOneWidget);
    await verifyTaskSelection(tester, 2);
    for (final label in ['开始下载', '暂停', '删除']) {
      final button = tester.widget<TextButton>(
        find.widgetWithText(TextButton, label),
      );
      expect(button.onPressed, isNull);
    }
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.text('暂停'));
    await tester.pumpAndSettle();
    expect(engine.pausedTasks, ['http-test-1', 'http-test-2']);
    expect(find.text('总下载速度 0 B/s'), findsOneWidget);
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    expect(engine.resumedTasks, ['http-test-1', 'http-test-2']);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除这 2 个任务？'), findsOneWidget);
    expect(
      tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
      isFalse,
    );
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(engine.removedTasks, ['http-test-1', 'http-test-2']);
    expect(find.text('总下载速度 0 B/s'), findsOneWidget);
  });

  testWidgets('batch deletes a downloading and a paused HLS task', (
    tester,
  ) async {
    final directory = downloadDirectory.createTempSync('hls-batch-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final started = <String>{};
    late final Completer<void> allStarted;
    final server = (await tester.runAsync(() async {
      allStarted = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final path = request.uri.path;
        if (path.endsWith('.m3u8')) {
          request.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\n'
            '${path.replaceFirst('.m3u8', '.ts')}\n#EXT-X-ENDLIST\n',
          );
          await request.response.close();
        } else {
          started.add(path);
          if (started.length == 2 && !allStarted.isCompleted) {
            allStarted.complete();
          }
          // Keep the segment requests open until the app pauses or cancels.
        }
      });
      return server;
    }))!;
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final history = TaskHistoryStore.memory()
      ..save([
        for (final index in [1, 2])
          {
            'source': '$base/episode-$index.m3u8',
            'kind': 'HLS 视频',
            'filename': 'episode-$index.mp4',
            'state': 'paused',
            'hlsPage': '$base/player',
            'downloadDirectory': directory.path,
            'connections': 1,
          },
      ]);

    Future<void> waitForHistory(bool Function() ready) async {
      final elapsed = Stopwatch()..start();
      while (!ready() && elapsed.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(ready(), isTrue);
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: FakeDownloadEngine(),
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await verifyTaskSelection(tester, 2);
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();

    final start = tester.widget<TextButton>(
      find.widgetWithText(TextButton, '开始下载'),
    );
    await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(() async {
        start.onPressed!();
        await allStarted.future.timeout(
          const Duration(seconds: 5),
          onTimeout: () => fail('Started HLS segments: $started'),
        );
      }, _RealHttpOverrides()),
    );
    await tester.pump();
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(
      tester.widget<TextButton>(find.widgetWithText(TextButton, '暂停')).onPressed,
      isNotNull,
    );

    final firstRow = find.ancestor(
      of: find.text('episode-1.mp4'),
      matching: find.byType(InkWell),
    ).first;
    final pause = tester.widget<IconButton>(
      find.descendant(
        of: firstRow,
        matching: find.byWidgetPredicate(
          (widget) => widget is IconButton && widget.tooltip == '暂停',
        ),
      ),
    );
    await tester.runAsync(() async {
      pause.onPressed!();
      await waitForHistory(
        () => history.load().any(
          (task) => task['filename'] == 'episode-1.mp4' &&
              task['state'] == 'paused',
        ),
      );
    });
    await tester.pump();
    expect(history.load().map((task) => task['state']), ['paused', 'active']);
    final delete = tester.widget<TextButton>(
      find.widgetWithText(TextButton, '删除'),
    );
    await tester.runAsync(() async {
      delete.onPressed!();
    });
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('删除这 2 个任务？'), findsOneWidget);
    final confirm = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '删除'),
    );
    await tester.runAsync(() async {
      confirm.onPressed!();
      await waitForHistory(() => history.load().isEmpty);
    });
    await tester.pump(const Duration(milliseconds: 300));
    expect(directory.listSync(), isEmpty);
    expect(find.text('episode-1.mp4'), findsNothing);
    expect(find.text('episode-2.mp4'), findsNothing);
  });

  testWidgets('recognizes Douyin share text and confirms before downloading', (
    tester,
  ) async {
    const channel = MethodChannel('clear_download/douyin');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    String? resolvedPage;
    final parsing = Completer<String>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'resolve');
      resolvedPage = (call.arguments as Map)['url'] as String;
      return parsing.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final engine = FakeDownloadEngine();
    final history = TaskHistoryStore.memory();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    const share = '打开抖音 https://www.douyin.com/jingxuan?modal_id=7706444912656534810 复制观看';
    await tester.enterText(newTaskFields.first, '分享给你一个视频\n$share');
    await tester.pump();
    await tester.tap(find.text('解析抖音视频'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('正在读取抖音作品页并等待视频地址…'), findsOneWidget);
    expect(history.downloadLinks.load(), isEmpty);
    parsing.complete(
      '{"options":[{"url":"https://v3-web.douyinvod.com/high.mp4","width":1080,"height":1920},'
      '{"url":"https://v3-web.douyinvod.com/media.mp4","width":720,"height":1280}],'
      '"title":"测试作品","author":"作者"}',
    );
    await tester.pumpAndSettle();
    expect(resolvedPage, 'https://www.douyin.com/video/7706444912656534810');
    final entry = history.downloadLinks.load().single;
    expect((entry.name, entry.address), ('测试作品', share));
    expect(find.text('测试作品'), findsOneWidget);
    expect(find.text('作者'), findsOneWidget);
    await tester.tap(find.text('1080P（1080 × 1920）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('720P（720 × 1280）').last);
    await tester.pumpAndSettle();
    expect(engine.submittedUrl, isNull);
    await tester.tap(find.text('下载视频'));
    await tester.pumpAndSettle();
    expect(engine.submittedUrl, 'https://v3-web.douyinvod.com/media.mp4');
    expect(engine.submittedDouyinTitle, '测试作品');
    expect(history.downloadLinks.load(), [entry]);
  }, skip: !Platform.isWindows);

  testWidgets('Douyin login refreshes results in the same dialog', (
    tester,
  ) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const resolver = MethodChannel('clear_download/douyin');
    const login = MethodChannel('clear_download/quark_login');
    final nextResult = Completer<String>();
    var count = 0;
    messenger.setMockMethodCallHandler(resolver, (call) async {
      if (call.method == 'cancel') return null;
      if (++count == 2) return nextResult.future;
      return '{"url":"https://v3-web.douyinvod.com/video.mp4","title":"游客作品"}';
    });
    var signedIn = false;
    messenger.setMockMethodCallHandler(login, (call) async {
      if (call.method == 'openDouyin') signedIn = true;
      return signedIn;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(resolver, null);
      messenger.setMockMethodCallHandler(login, null);
    });
    final link = DouyinLink.parse(
      'https://www.douyin.com/video/7706810711220997412',
    )!;
    rootBundle.evict('assets/douyin_video.js');
    messenger.setMockMessageHandler('flutter/assets', (_) async => ByteData(0));
    addTearDown(() {
      messenger.setMockMessageHandler('flutter/assets', null);
      rootBundle.evict('assets/douyin_video.js');
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Scaffold(body: DouyinVideoDialog(link: link)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('游客作品'), findsOneWidget);
    await tester.tap(find.text('登录抖音'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('下载视频'), findsNothing);
    expect(find.text('游客作品'), findsNothing);
    nextResult.complete(
      '{"url":"https://v3-web.douyinvod.com/new.mp4","title":"登录后作品"}',
    );
    await tester.pumpAndSettle();
    expect(find.text('已登录'), findsOneWidget);
    expect(find.text('登录后作品'), findsOneWidget);
    expect(find.text('下载视频'), findsOneWidget);
  }, skip: !Platform.isWindows);

  testWidgets('submits an ED2K file link and shows its decoded name', (
    tester,
  ) async {
    final engine = FakeDownloadEngine();
    final settings = testSettings()
      ..save(
        DownloadSettings(
          directory: downloadDirectory.path,
          connections: 8,
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: settings,
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    const link =
        'ed2k://|file|example%20file.zip|1024|0123456789abcdef0123456789abcdef|/';
    await tester.enterText(newTaskFields.first, link);
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    expect(engine.submittedAmule, link);
    expect(find.text('example file.zip'), findsOneWidget);
  }, skip: !Platform.isWindows);

  testWidgets('new ED2K tasks use aMule by default', (tester) async {
    final engine = FakeDownloadEngine();
    final history = TaskHistoryStore.memory();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    const link =
        'ed2k://|file|amule.bin|1024|0123456789abcdef0123456789abcdef|/';
    await tester.enterText(newTaskFields.first, link);
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    expect(engine.submittedAmule, link);
    expect(history.load().single['ed2kBackend'], 'amule');
  }, skip: !Platform.isWindows);

  testWidgets('restarts a legacy ED2K task with aMule only after confirmation', (
    tester,
  ) async {
    const source =
        'ed2k://|file|switch.bin|1024|0123456789abcdef0123456789abcdef|/';
    final engine = FakeDownloadEngine()..currentStatus = 'active';
    final history = TaskHistoryStore.memory()
      ..save([
        {
          'source': source,
          'kind': 'ED2K',
          'gid': 'ed2k-existing',
          'filename': 'switch.bin',
          'state': 'active',
          'downloadDirectory': downloadDirectory.path,
        },
      ]);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.text('switch.bin'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('重试').last);
    await tester.pumpAndSettle();
    expect(engine.submittedAmule, isNull);
    expect(engine.removedTasks, isEmpty);
    await tester.tap(find.text('重新下载'));
    await tester.pumpAndSettle();
    expect(engine.pausedTasks, isEmpty);
    expect(engine.submittedAmule, source);
    expect(engine.removedTasks, isEmpty);
    expect(history.load().single['gid'], 'amule-test');
    expect(history.load().single['ed2kBackend'], 'amule');
  });

  testWidgets('magnet preview submits only the checked files', (tester) async {
    final engine = FakeDownloadEngine();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    const magnet =
        'magnet:?xt=urn:btih:0123456789012345678901234567890123456789';
    await tester.enterText(newTaskFields.first, magnet);
    await tester.ensureVisible(find.text('立即下载'));
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    expect(engine.resolvedMagnet, magnet);
    expect(engine.submittedUrl, isNull);
    expect(find.text('2 项'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Image &&
            widget.image is AssetImage &&
            (widget.image as AssetImage).assetName ==
                'assets/file-icons/file-video.png',
      ),
      findsOneWidget,
    );
    final download = find.widgetWithText(FilledButton, '下载已选文件（0）');
    expect(tester.widget<FilledButton>(download).onPressed, isNull);
    await tester.tap(find.text('second.bin'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载已选文件（1）'));
    await tester.pumpAndSettle();
    expect(engine.submittedUrl, magnet);
    expect(engine.submittedFileIndices, [2]);
  });

  testWidgets('cancelling magnet preview leaves no queued task or history', (
    tester,
  ) async {
    final engine = FakeDownloadEngine();
    final history = TaskHistoryStore.memory();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    const magnet =
        'magnet:?xt=urn:btih:0123456789012345678901234567890123456789';
    await tester.enterText(newTaskFields.first, magnet);
    await tester.ensureVisible(find.text('立即下载'));
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    expect(find.text('选择磁力链接中的文件'), findsOneWidget);
    expect(engine.resolvedMagnet, magnet);
    expect(history.load(), isEmpty);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('正在提交'), findsNothing);
    expect(find.text('正在获取磁力资源信息'), findsNothing);
    expect(engine.submittedUrl, isNull);
    expect(history.load(), isEmpty);
  });

  testWidgets('double-click pauses and resumes a download', (tester) async {
    final engine = FakeDownloadEngine();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    await tester.enterText(newTaskFields.first, 'https://example.com/file.zip');
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    final row = find.text('file.zip');
    Future<void> doubleClick() async {
      await tester.tap(row, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(row, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
    }

    await doubleClick();
    await tester.pumpAndSettle();
    expect(engine.pauseCalled, isTrue);
    expect(find.textContaining('已暂停'), findsOneWidget);
    await doubleClick();
    await tester.pumpAndSettle();
    expect(engine.resumeCalled, isTrue);
    expect(find.textContaining('下载中  36.3 KB/s'), findsOneWidget);
  });

  testWidgets('BT checking does not advance the download progress bar', (
    tester,
  ) async {
    final engine = FakeDownloadEngine()
      ..currentStatus = 'active'
      ..checkedLength = 2045922985;
    final history = TaskHistoryStore.memory()
      ..save([
        {
          'source': 'local.torrent',
          'kind': '种子文件',
          'gid': 'bt-checking',
          'state': 'active',
          'progress': 0.25,
        },
      ]);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    final bar = find.byType(LinearProgressIndicator);
    expect(tester.widget<LinearProgressIndicator>(bar).value, 0.25);
    expect(find.textContaining('校验进度 50.0%'), findsOneWidget);
    expect(find.textContaining('正在校验本地文件'), findsOneWidget);
    expect(find.text('总下载速度 0 B/s'), findsOneWidget);

    engine.checkedLength = null;
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(
      tester.widget<LinearProgressIndicator>(bar).value,
      21692416 / 4091845970,
    );
    expect(find.textContaining('正在校验本地文件'), findsNothing);
    expect(find.textContaining('下载中  36.3 KB/s'), findsOneWidget);
    expect(find.text('总下载速度 36.3 KB/s'), findsOneWidget);
  });

  testWidgets('task actions show its folder and copy the original link', (
    tester,
  ) async {
    final engine = FakeDownloadEngine()
      ..outputPath = r'C:\Downloads\ClearDownload\file.zip';
    String? copied;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    const url = 'https://example.com/file.zip';
    await tester.enterText(newTaskFields.first, url);
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    await tester.tap(
      find.text('file.zip'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    final folderAction = find.widgetWithText(
      PopupMenuItem<String>,
      '打开所在文件夹',
    );
    expect(folderAction, findsOneWidget);
    if (Platform.isLinux || Platform.isWindows) {
      expect(tester.widget<PopupMenuItem<String>>(folderAction).enabled, isTrue);
    }
    await tester.tap(find.text('复制下载链接'));
    await tester.pump();
    expect(copied, url);
  });

  testWidgets('an existing HTTP task can set 2048 connections independently', (
    tester,
  ) async {
    final engine = FakeDownloadEngine()..currentStatus = 'active';
    final settings = testSettings();
    final defaultConnections = settings.load().connections;
    final history = TaskHistoryStore.memory()
      ..save([
        {
          'source': 'https://example.com/sample.zip',
          'kind': 'HTTP 文件',
          'gid': 'http-connection-test',
          'state': 'active',
          'connections': 8,
        },
      ]);
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: settings,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.text('sample.zip'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('调整连接数'));
    await tester.pumpAndSettle();
    final maximum = find.widgetWithText(CheckedPopupMenuItem<int>, '2048 个连接');
    await tester.ensureVisible(maximum);
    await tester.pump();
    await tester.tap(maximum.hitTestable());
    await tester.pumpAndSettle();

    expect(engine.taskConnections, {'http-connection-test': 2048});
    expect(history.load().single['connections'], 2048);
    expect(settings.load().connections, defaultConnections);
  }, skip: !Platform.isWindows);

  testWidgets('puts TV casting below playback in video task menus', (
    tester,
  ) async {
    final engine = FakeDownloadEngine()..currentStatus = 'active';
    final history = TaskHistoryStore.memory()
      ..save([
        {
          'source': 'https://example.com/sample.mp4',
          'kind': 'HTTP 文件',
          'gid': 'http-video-test',
          'state': 'active',
        },
        {
          'filename': '找不到的视频.mp4',
          'outputPath': '找不到的视频.mp4',
          'state': 'complete',
          'completedAt': 2000,
        },
        {
          'filename': 'report.zip',
          'outputPath': 'report.zip',
          'state': 'complete',
          'completedAt': 1000,
        },
      ]);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> openTaskMenu(String name) async {
      await tester.tap(
        find.text(name),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
    }

    Iterable<String?> menuActions() => tester
        .widgetList<PopupMenuItem<String>>(find.byType(PopupMenuItem<String>))
        .map((item) => item.value);

    await openTaskMenu('sample.mp4');
    expect(menuActions().take(2), ['play', 'cast']);
    await tester.tap(find.text('投屏到电视'));
    await tester.pumpAndSettle();
    expect(engine.previewRequests, ['http-video-test']);
    expect(find.widgetWithText(FloatingDialogFrame, '投屏到电视'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('已完成').first);
    await tester.pumpAndSettle();
    await openTaskMenu('找不到的视频.mp4');
    expect(menuActions().take(3), ['play', 'cast', 'folder']);
    await tester.runAsync(() => tester.tap(find.text('投屏到电视')));
    final missingVideo = find.text('找不到下载的视频');
    await pumpUntil(tester, () => missingVideo.evaluate().isNotEmpty);
    expect(missingVideo, findsOneWidget);

    await openTaskMenu('report.zip');
    expect(find.text('投屏到电视'), findsNothing);
    await tester.pump(const Duration(seconds: 7));
  }, skip: !(Platform.isWindows || Platform.isMacOS));

  testWidgets('double-click plays completed videos and reveals other files', (
    tester,
  ) async {
    final archive = File.fromUri(downloadDirectory.uri.resolve('double-click.zip'))
      ..writeAsStringSync('archive fixture');
    addTearDown(archive.deleteSync);
    final history = TaskHistoryStore.memory()
      ..save([
        {
          'filename': 'missing.mp4',
          'outputPath': 'missing.mp4',
          'state': 'complete',
        },
        {
          'filename': 'double-click.zip',
          'outputPath': archive.path,
          'state': 'complete',
        },
      ]);
    const explorer = MethodChannel('clear_download/explorer');
    final messenger = tester.binding.defaultBinaryMessenger;
    String? revealedPath;
    messenger.setMockMethodCallHandler(explorer, (call) async {
      expect(call.method, 'select');
      revealedPath = call.arguments as String;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(explorer, null));
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: FakeDownloadEngine(),
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('已完成').first);
    await tester.pumpAndSettle();

    Future<void> doubleClick(String name) async {
      final row = find.text(name);
      await tester.tap(row, kind: PointerDeviceKind.mouse);
      await tester.pump(kDoubleTapMinTime);
      await tester.runAsync(() => tester.tap(row, kind: PointerDeviceKind.mouse));
    }

    await doubleClick('missing.mp4');
    final missingVideo = find.text('找不到下载的视频');
    await pumpUntil(tester, () => missingVideo.evaluate().isNotEmpty);
    expect(missingVideo, findsOneWidget);
    expect(revealedPath, isNull);

    await doubleClick('double-click.zip');
    await pumpUntil(tester, () => revealedPath != null);
    expect(revealedPath, archive.absolute.path.replaceAll('/', r'\'));
  }, skip: !Platform.isWindows);

  testWidgets('completed task remains in history after reopening', (
    tester,
  ) async {
    final chosenDirectory = Platform.isWindows
        ? Directory('${downloadDirectory.path}\\custom-save')
        : downloadDirectory;
    if (Platform.isWindows) {
      chosenDirectory.createSync();
      addTearDown(chosenDirectory.deleteSync);
    }
    useFixtureRecycleBin(chosenDirectory);
    final output = File.fromUri(chosenDirectory.uri.resolve('saved.zip'))
      ..writeAsStringSync('completed');
    addTearDown(output.deleteSync);
    final history = TaskHistoryStore.memory();
    final engine = FakeDownloadEngine()
      ..currentStatus = 'complete'
      ..outputPath = output.path;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    await tester.enterText(
      newTaskFields.first,
      'https://example.com/saved.zip',
    );
    await tester.enterText(newTaskFields.last, chosenDirectory.path);
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(history.load().single['state'], 'complete');
    expect(history.load().single['completedAt'], isA<int>());
    expect(history.load().single['downloadDirectory'], chosenDirectory.path);
    expect(history.load().single['completedFiles'], {output.path: fixtureStamp(output)});

    Future<void> expectCompletedFile() async {
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();
      expect(find.text('saved.zip'), findsOneWidget);
      expect(find.text('custom-save'), findsNothing);
    }

    await expectCompletedFile();

    final reopenedSettings = testSettings();
    if (Platform.isWindows) {
      reopenedSettings.save(
        DownloadSettings(
          directory: '${downloadDirectory.path}\\later-default',
          connections: 8,
        ),
      );
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: FakeDownloadEngine(),
          historyStore: history,
          settingsStore: reopenedSettings,
        ),
      ),
    );
    await expectCompletedFile();
  });

  testWidgets(
    'opens completed folders on double-click and navigates back by breadcrumb',
    (tester) async {
      final history = TaskHistoryStore.memory()
        ..save([
          {
            'filename': 'report.zip',
            'outputPath': r'Projects\report.zip',
            'downloadDirectory': downloadDirectory.path,
            'state': 'complete',
            'completedAt': 3000,
          },
          {
            'filename': 'clip.zip',
            'outputPath':
                '${downloadDirectory.path}\\PROJECTS\\Media\\clip.zip',
            'downloadDirectory': '${downloadDirectory.path}\\PROJECTS\\Media',
            'cloudFolderDepth': 2,
            'state': 'complete',
            'completedAt': 2000,
          },
          {
            'filename': 'archive.zip',
            'outputPath': r'Projects Archive\archive.zip',
            'state': 'complete',
            'completedAt': 1000,
          },
        ]);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home: DownloadHome(
            downloadEngine: FakeDownloadEngine(),
            historyStore: history,
            settingsStore: testSettings(),
          ),
        ),
      );
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();

      Future<void> doubleClick(String name) async {
        final row = find.text(name);
        await tester.tap(row, kind: PointerDeviceKind.mouse);
        await tester.pump(kDoubleTapMinTime);
        await tester.tap(row, kind: PointerDeviceKind.mouse);
        await tester.pumpAndSettle();
      }

      await tester.tap(find.text('Projects'), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle(kDoubleTapTimeout);
      expect(find.text('report.zip'), findsNothing);

      await doubleClick('Projects');
      expect(find.text('report.zip'), findsOneWidget);
      expect(find.text('Projects Archive'), findsNothing);
      expect(find.text('clip.zip'), findsNothing);
      expect(find.byType(Checkbox), findsNWidgets(2));
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);

      final search = find.widgetWithText(TextField, '搜索任务名称或链接');
      await tester.enterText(search, 'archive.zip');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的下载任务'), findsOneWidget);
      await tester.tap(find.byTooltip('清除搜索'));
      await tester.pumpAndSettle();

      await doubleClick('Media');
      expect(find.text('clip.zip'), findsOneWidget);
      expect(find.text('report.zip'), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, 'Projects'));
      await tester.pumpAndSettle();
      expect(find.text('report.zip'), findsOneWidget);

      await doubleClick('Media');
      await tester.tap(find.widgetWithText(TextButton, '已完成'));
      await tester.pumpAndSettle();
      expect(find.text('Projects Archive'), findsOneWidget);
      expect(find.text('clip.zip'), findsNothing);
    },
    skip: !Platform.isWindows,
  );

  testWidgets(
    'reveals and deletes a completed folder from its desktop context menu',
    (tester) async {
      final directory = downloadDirectory.createTempSync('folder-menu-');
      addTearDown(() => directory.deleteSync(recursive: true));
      File fixture(String path) {
        final file = File.fromUri(directory.uri.resolve(path));
        file.parent.createSync(recursive: true);
        return file..writeAsStringSync('test fixture');
      }

      useFixtureRecycleBin(directory);
      final report = fixture('Projects/report.zip');
      final clip = fixture('Projects/Media/clip.mp4');
      final archive = fixture('Projects Archive/archive.zip');
      final differentCase = Platform.isLinux ? fixture('projects/keep.zip') : null;
      final standalone =
          Platform.isWindows ? fixture('Projects/standalone.zip') : null;
      final keptFiles = [
        archive,
        if (differentCase != null) differentCase,
        if (standalone != null) standalone,
      ];
      final history = TaskHistoryStore.memory()
        ..save([
          for (final file in [report, clip, ...keptFiles])
            {
              'filename': file.uri.pathSegments.last,
              'completedFiles': {file.path: fixtureStamp(file)},
              'outputPath': Platform.isLinux && file == clip
                  ? 'Projects/Media/clip.mp4'
                  : file.path,
              if (file == standalone) 'downloadDirectory': file.parent.path,
              'state': 'complete',
            },
        ]);
      const explorer = MethodChannel('clear_download/explorer');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      String? selectedPath;
      messenger.setMockMethodCallHandler(explorer, (call) async {
        expect(call.method, 'select');
        selectedPath = call.arguments as String;
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(explorer, null));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home: DownloadHome(
            downloadEngine: FakeDownloadEngine(),
            historyStore: history,
            settingsStore: DownloadSettingsStore.memory()
              ..save(DownloadSettings(directory: directory.path, connections: 8)),
          ),
        ),
      );
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();
      if (standalone != null) {
        expect(find.text('standalone.zip'), findsOneWidget);
      }

      Future<void> rightClickFolder() async {
        await tester.runAsync(() async {
          await tester.tap(
            find.text('Projects'),
            kind: PointerDeviceKind.mouse,
            buttons: kSecondaryMouseButton,
          );
        });
        await tester.pumpAndSettle();
      }

      await rightClickFolder();
      expect(find.byType(PopupMenuItem<String>), findsNWidgets(2));
      await tester.runAsync(() => tester.tap(find.text('打开文件夹所在位置')));
      final revealTimer = Stopwatch()..start();
      do {
        await tester.pumpAndSettle();
        if (selectedPath != null) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      } while (revealTimer.elapsed < const Duration(seconds: 5));
      expect(selectedPath, report.parent.absolute.path);

      final search = find.widgetWithText(TextField, '搜索任务名称或链接');
      await tester.enterText(search, 'report.zip');
      await tester.pumpAndSettle();
      expect(find.text('clip.mp4'), findsNothing);
      await rightClickFolder();
      await tester.runAsync(() => tester.tap(find.text('删除任务文件夹')));
      await tester.pumpAndSettle();
      expect(find.text('删除“Projects”中的 2 个任务？'), findsOneWidget);
      expect(
        tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        isTrue,
      );
      final confirm = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '删除'),
      );
      await tester.runAsync(() async {
        confirm.onPressed!();
        final elapsed = Stopwatch()..start();
        while (history.load().length > keptFiles.length &&
            elapsed.elapsed < const Duration(seconds: 5)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(
        history.load().map((task) => task['filename']),
        unorderedEquals(keptFiles.map((file) => file.uri.pathSegments.last)),
      );
      expect(report.existsSync(), isFalse);
      expect(clip.existsSync(), isFalse);
      expect(report.parent.existsSync(), standalone != null);
      for (final file in keptFiles) {
        expect(file.existsSync(), isTrue);
      }
    },
    skip: !(Platform.isWindows || Platform.isLinux),
  );

  testWidgets(
    'deletes selected completed folders when their tracked files leave them empty',
    (tester) async {
      final directory = downloadDirectory.createTempSync('folder-delete-');
      addTearDown(() => directory.deleteSync(recursive: true));
      File fixture(String relativePath) {
        final file = File.fromUri(directory.uri.resolve(relativePath));
        file.parent.createSync(recursive: true);
        return file..writeAsStringSync('test fixture');
      }

      useFixtureRecycleBin(directory);
      final report = fixture('Projects/report.zip');
      final clip = fixture('Projects/Media/clip.mp4');
      final archive = fixture('Projects Archive/archive.zip');
      final untracked = fixture('Projects/keep.txt');
      final export = fixture('Exports/2026/results.zip');
      final standalone =
          Platform.isWindows ? fixture('Projects/standalone.zip') : null;
      final keptFiles = [archive, if (standalone != null) standalone];
      final history = TaskHistoryStore.memory()
        ..save([
          for (final file in [report, clip, export, ...keptFiles])
            {
              'filename': file.uri.pathSegments.last,
              'completedFiles': {file.path: fixtureStamp(file)},
              'outputPath': file.path,
              if (file == standalone) 'downloadDirectory': file.parent.path,
              'state': 'complete',
            },
        ]);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home: DownloadHome(
            downloadEngine: FakeDownloadEngine(),
            historyStore: history,
            settingsStore: DownloadSettingsStore.memory()
              ..save(DownloadSettings(directory: directory.path, connections: 8)),
          ),
        ),
      );
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();

      Finder checkbox(String label) => find.byWidgetPredicate(
        (widget) => widget is Checkbox && widget.semanticLabel == label,
      );
      final folder = checkbox('选择文件夹 Projects');
      expect(find.text('2 个已完成任务'), findsOneWidget);
      expect(tester.widget<Checkbox>(folder).value, false);
      await tester.tap(folder);
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(folder).value, true);
      expect(find.text('已选 2 项'), findsOneWidget);

      await tester.tap(find.byTooltip('进入 Projects'));
      await tester.pumpAndSettle(kDoubleTapTimeout);
      final reportCheckbox = checkbox('选择 report.zip');
      expect(tester.widget<Checkbox>(reportCheckbox).value, true);
      expect(
        tester.widget<Checkbox>(checkbox('选择文件夹 Media')).value,
        true,
      );
      await tester.tap(reportCheckbox);
      await tester.pumpAndSettle(kDoubleTapTimeout);
      await tester.tap(find.widgetWithText(TextButton, '已完成'));
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(folder).value, isNull);
      await tester.tap(folder);
      await tester.tap(checkbox('选择文件夹 Exports'));
      await tester.pumpAndSettle();

      final delete = tester.widget<TextButton>(
        find.widgetWithText(TextButton, '删除'),
      );
      await tester.runAsync(() async {
        delete.onPressed!();
      });
      await tester.pumpAndSettle();
      expect(find.text('删除这 3 个任务？'), findsOneWidget);
      await tester.tap(find.text('同时删除本地文件'));
      await tester.pumpAndSettle();
      final confirm = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '删除'),
      );
      await tester.runAsync(() async {
        confirm.onPressed!();
        final elapsed = Stopwatch()..start();
        while (history.load().length > keptFiles.length &&
            elapsed.elapsed < const Duration(seconds: 5)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(
        history.load().map((task) => task['filename']),
        unorderedEquals(keptFiles.map((file) => file.uri.pathSegments.last)),
      );
      expect(report.existsSync(), isFalse);
      expect(clip.existsSync(), isFalse);
      expect(clip.parent.existsSync(), isFalse);
      expect(export.existsSync(), isFalse);
      expect(export.parent.parent.existsSync(), isFalse);
      expect(directory.existsSync(), isTrue);
      for (final file in keptFiles) {
        expect(file.existsSync(), isTrue);
      }
      expect(untracked.existsSync(), isTrue);
      expect(find.text('Projects'), findsNothing);
      expect(find.text('Projects Archive'), findsOneWidget);
    },
    skip: !(Platform.isWindows || Platform.isLinux),
  );

  testWidgets(
    'orders completed tasks by completion and batch deletes history',
    (tester) async {
      final history = TaskHistoryStore.memory()
        ..save([
          {'filename': 'new.zip', 'state': 'complete', 'completedAt': 2000},
          {'filename': 'old.zip', 'state': 'complete', 'completedAt': 1000},
        ]);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home: DownloadHome(
            downloadEngine: FakeDownloadEngine(),
            historyStore: history,
            settingsStore: testSettings(),
          ),
        ),
      );
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('new.zip')).dy,
        lessThan(tester.getTopLeft(find.text('old.zip')).dy),
      );
      await verifyTaskSelection(tester, 2);
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);
      expect(find.text('开始下载'), findsNothing);
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        isFalse,
      );
      await tester.tap(find.widgetWithText(FilledButton, '仅移除任务'));
      await tester.pumpAndSettle();
      expect(history.load(), isEmpty);
    },
  );

  testWidgets('restores the completed sort and file view after reopening', (
    tester,
  ) async {
    final profile = Directory.systemTemp.createTempSync('completed_view_page_');
    addTearDown(() => profile.deleteSync(recursive: true));
    final settingsFile = File('${profile.path}/settings.json');
    DownloadSettingsStore(settingsFile).save(
      DownloadSettings(directory: downloadDirectory.path, connections: 8),
    );
    final history = TaskHistoryStore.memory()
      ..save([
        {
          'filename': 'a.zip',
          'outputPath': r'Media\a.zip',
          'state': 'complete',
          'completedAt': 3000,
        },
        {
          'filename': 'z.zip',
          'outputPath': r'Media\z.zip',
          'state': 'complete',
          'completedAt': 2000,
        },
      ]);

    Future<void> openCompleted() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home: DownloadHome(
            downloadEngine: FakeDownloadEngine(),
            historyStore: history,
            settingsStore: DownloadSettingsStore(settingsFile),
          ),
        ),
      );
      await tester.tap(find.text('已完成').first);
      await tester.pumpAndSettle();
    }

    await openCompleted();
    expect(find.text('Media'), findsOneWidget);
    await tester.tap(find.byTooltip('排序方式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('名称降序'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('文件夹视图'));
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox.shrink());
    await openCompleted();
    expect(find.text('名称降序 ▾'), findsOneWidget);
    expect(find.text('文件列表'), findsOneWidget);
    expect(find.text('Media'), findsNothing);
    expect(
      tester.getTopLeft(find.text('z.zip')).dy,
      lessThan(tester.getTopLeft(find.text('a.zip')).dy),
    );
  }, skip: !Platform.isWindows);

  testWidgets('download settings show and clear the saved Quark session', (
    tester,
  ) async {
    final engine = _QuarkSessionEngine();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.tap(find.text('下载设置').first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '网盘登录会话'));
    await tester.pumpAndSettle();
    expect(find.text('已保存登录会话'), findsOneWidget);
    expect(find.text('测试夸克账号'), findsOneWidget);
    final quarkGuestStatus = find.descendant(
      of: find.ancestor(
        of: find.text('夸克网盘'),
        matching: find.byType(CloudSessionRow),
      ),
      matching: find.text('游客模式'),
    );

    await tester.ensureVisible(find.text('清除会话'));
    await tester.tap(find.text('清除会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(engine.nickname, '测试夸克账号');

    await tester.tap(find.text('清除会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清除'));
    await tester.pumpAndSettle();
    expect(engine.nickname, isNull);
    expect(quarkGuestStatus, findsOneWidget);
    expect(find.text('清除会话'), findsNothing);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '网盘登录会话'));
    await tester.pumpAndSettle();
    expect(quarkGuestStatus, findsOneWidget);
  }, skip: !Platform.isWindows);

  testWidgets('saved settings become the next task defaults', (tester) async {
    final settingsStore = DownloadSettingsStore.memory();
    final engine = FakeDownloadEngine();
    final directory = Directory.systemTemp.createTempSync(
      'clear_download_target_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: settingsStore,
        ),
      ),
    );
    await tester.tap(find.text('下载设置').first);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '下载目录'),
      directory.path,
    );
    await tester.enterText(
      find.widgetWithText(TextField, '全局 HTTP 限速（KiB/s）'),
      '512',
    );
    expect(engine.httpVerification, HttpVerification.smart);
    expect(find.textContaining('本机续传时复用'), findsOneWidget);
    await tester.ensureVisible(find.text('严格校验'));
    await tester.tap(find.text('严格校验'));
    await tester.pumpAndSettle();
    expect(find.textContaining('续传前逐段校验'), findsOneWidget);
    expect(engine.httpVerification, HttpVerification.smart);
    tester.widget<Slider>(find.byType(Slider)).onChanged!(12);
    expect(
      tester.widget<DropdownButton<int>>(find.byType(DropdownButton<int>))
          .items!.last.value,
      50,
    );
    tester
        .widget<DropdownButtonFormField<int>>(
          find.byType(DropdownButtonFormField<int>),
        )
        .onChanged!(50);
    await tester.pump();
    await tester.ensureVisible(find.text('保存设置'));
    await tester.tap(find.text('保存设置'));
    await tester.pumpAndSettle();
    expect(settingsStore.load().directory, directory.path);
    expect(settingsStore.load().connections, 12);
    expect(settingsStore.load().httpLimitKiB, 512);
    expect(settingsStore.load().httpVerification, HttpVerification.strict);
    expect(settingsStore.load().taskLimit, 50);
    if (Platform.isWindows) expect(engine.httpLimitKiB, 512);
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      expect(engine.taskLimit, 50);
      expect(engine.httpVerification, HttpVerification.strict);
    }

    await tester.tap(find.text('下载任务').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建下载').first);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(newTaskFields.last).controller!.text,
      directory.path,
    );
    await tester.enterText(newTaskFields.first, 'https://example.com/new.zip');
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    expect(engine.submittedDirectory, directory.path);
    expect(engine.submittedConnections, 12);
  });
}

class _QuarkSessionEngine extends FakeDownloadEngine {
  String? nickname = '测试夸克账号';

  @override
  Future<String?> quarkAccount() async => nickname;

  @override
  Future<void> clearQuarkAccount() async {
    nickname = null;
  }
}

class FakeDownloadEngine extends DownloadEngine {
  List<Map<String, dynamic>> Function()? pendingResponse;
  int? httpLimitKiB;
  int? taskLimit;
  HttpVerification? httpVerification;

  @override
  Future<void> setHttpVerification(HttpVerification mode) async {
    httpVerification = mode;
  }

  @override
  Future<void> setDownloadTaskLimit(int limit) async {
    taskLimit = limit;
  }

  @override
  Future<void> setHttpDownloadLimit(int kibPerSecond) async {
    httpLimitKiB = kibPerSecond;
  }

  bool readyCalled = false;
  final previewRequests = <String>[];
  String? submittedUrl;
  String? submittedDouyinTitle;
  String? submittedAmule;
  final submittedHttpUrls = <String>[];
  String? submittedDirectory;
  int? submittedConnections;
  final taskConnections = <String, int>{};

  @override
  Future<void> changeConnections(String gid, int count) async {
    taskConnections[gid] = count;
  }
  String? resolvedMagnet;
  List<int>? submittedFileIndices;
  bool pauseCalled = false;
  bool resumeCalled = false;
  final pausedTasks = <String>[];
  final resumedTasks = <String>[];
  final removedTasks = <String>[];
  String currentStatus = 'waiting';
  int? checkedLength;
  String? outputPath;

  @override
  Future<void> ensureReady() async {
    readyCalled = true;
  }

  @override
  Future<List<Map<String, dynamic>>> pending() async =>
      pendingResponse?.call() ?? [];

  @override
  Future<Map<String, dynamic>> resolveMagnet(String source) async {
    resolvedMagnet = source;
    return {
      'torrent': 'preview-data',
      'files': [
        {'index': 0, 'path': 'first.mkv', 'length': 1024},
        {'index': 2, 'path': 'second.bin', 'length': 2048},
      ],
    };
  }

  @override
  Future<String> addSelectedMagnet(
    String source, {
    required String directory,
    required String torrent,
    required List<int> fileIndices,
  }) async {
    submittedUrl = source;
    submittedDirectory = directory;
    submittedFileIndices = fileIndices;
    return 'bt-test-gid';
  }

  @override
  Future<String> add(
    String source, {
    String? submissionId,
    String? directory,
    String? filename,
    int connections = 8,
    String? sha256,
  }) async {
    submittedUrl = source;
    submittedDirectory = directory;
    submittedConnections = connections;
    submittedHttpUrls.add(source);
    return 'http-test-${submittedHttpUrls.length}';
  }

  @override
  Future<String> addAmuleEd2k(
    String source, {
    required String directory,
  }) async {
    submittedAmule = source;
    return 'amule-test';
  }

  @override
  Future<String> addDouyinVideo(
    String source, {
    String? submissionId,
    required String directory,
    required int connections,
    required String title,
  }) async {
    submittedDouyinTitle = title;
    return add(source, directory: directory, connections: connections);
  }

  @override
  Future<Map<String, dynamic>> status(String gid) async => {
    'status': currentStatus,
    'totalLength': '4091845970',
    'completedLength': '21692416',
    'downloadSpeed': currentStatus == 'active' ? '37176' : '0',
    if (checkedLength != null) ...{
      'checkingLocalFiles': true,
      'checkedLength': '$checkedLength',
    },
    if (outputPath != null)
      'files': [
        {'path': outputPath},
      ],
  };

  @override
  Future<Uri> previewUri(String gid) async {
    previewRequests.add(gid);
    return Uri.http('127.0.0.1:8181', '/preview/$gid');
  }

  @override
  Future<void> pause(String gid) async {
    pausedTasks.add(gid);
    pauseCalled = true;
    currentStatus = 'paused';
  }

  @override
  Future<void> resume(String gid) async {
    resumedTasks.add(gid);
    resumeCalled = true;
    currentStatus = 'active';
  }

  @override
  Future<void> remove(String gid) async => removedTasks.add(gid);

  @override
  void dispose() {}
}
