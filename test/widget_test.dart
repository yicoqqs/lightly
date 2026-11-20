import 'dart:async';
import 'dart:io';

import 'package:clear_download/main.dart';
import 'package:clear_download/douyin_video.dart';
import 'package:clear_download/douyin_video_dialog.dart';
import 'package:clear_download/download_engine.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/task_history.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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

  testWidgets('retries pending recovery and persists each task once', (
    tester,
  ) async {
    const source = 'https://example.com/recovered.zip';
    const gid = 'http-recovered';
    final engine = FakeDownloadEngine();
    final history = TaskHistoryStore.memory();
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
          settingsStore: testSettings(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(attempts, 1);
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
    await tester.tap(find.text('批量操作'));
    await tester.pumpAndSettle();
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
      '分享给你一个视频\n打开抖音 https://www.douyin.com/jingxuan?modal_id=7706444912656534810 复制观看',
    );
    await tester.pump();
    await tester.tap(find.text('解析抖音视频'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('正在读取抖音作品页并等待视频地址…'), findsOneWidget);
    parsing.complete(
      '{"options":[{"url":"https://v3-web.douyinvod.com/high.mp4","width":1080,"height":1920},'
      '{"url":"https://v3-web.douyinvod.com/media.mp4","width":720,"height":1280}],'
      '"title":"测试作品","author":"作者"}',
    );
    await tester.pumpAndSettle();
    expect(resolvedPage, 'https://www.douyin.com/video/7706444912656534810');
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
    expect(find.text('打开所在文件夹'), findsOneWidget);
    await tester.tap(find.text('复制下载链接'));
    await tester.pump();
    expect(copied, url);
  });

  testWidgets('completed task remains in history after reopening', (
    tester,
  ) async {
    final history = TaskHistoryStore.memory();
    final engine = FakeDownloadEngine()..currentStatus = 'complete';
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
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(history.load().single['state'], 'complete');
    expect(history.load().single['completedAt'], isA<int>());

    await tester.pumpWidget(const SizedBox.shrink());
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
    expect(find.text('saved.zip'), findsOneWidget);
  });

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
      await tester.tap(find.text('批量操作'));
      await tester.pumpAndSettle();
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
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      expect(history.load(), isEmpty);
    },
  );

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
    tester.widget<Slider>(find.byType(Slider)).onChanged!(12);
    tester
        .widget<DropdownButtonFormField<int>>(
          find.byType(DropdownButtonFormField<int>),
        )
        .onChanged!(2);
    await tester.pump();
    await tester.ensureVisible(find.text('保存设置'));
    await tester.tap(find.text('保存设置'));
    await tester.pumpAndSettle();
    expect(settingsStore.load().directory, directory.path);
    expect(settingsStore.load().connections, 12);
    expect(settingsStore.load().httpLimitKiB, 512);
    expect(settingsStore.load().taskLimit, 2);
    if (Platform.isWindows) expect(engine.httpLimitKiB, 512);
    if (Platform.isWindows) expect(engine.taskLimit, 2);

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

class FakeDownloadEngine extends DownloadEngine {
  List<Map<String, dynamic>> Function()? pendingResponse;
  int? httpLimitKiB;
  int? taskLimit;

  @override
  Future<void> setDownloadTaskLimit(int limit) async {
    taskLimit = limit;
  }

  @override
  Future<void> setHttpDownloadLimit(int kibPerSecond) async {
    httpLimitKiB = kibPerSecond;
  }

  bool readyCalled = false;
  String? submittedUrl;
  String? submittedDouyinTitle;
  String? submittedAmule;
  final submittedHttpUrls = <String>[];
  String? submittedDirectory;
  int? submittedConnections;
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
