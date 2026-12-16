import 'dart:io';

import 'package:clear_download/bilibili_video_dialog.dart';
import 'package:clear_download/browser_home.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/hls_video_dialog.dart';
import 'package:clear_download/main.dart';
import 'package:clear_download/native_dialog.dart';
import 'package:clear_download/task_history.dart';
import 'package:clear_download/video_download_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'dialog_test_view.dart';
import 'widget_test.dart' show FakeDownloadEngine;

const _browser = MethodChannel('clear_download/browser');
const _resolver = MethodChannel('clear_download/douyin');
const _page = 'https://www.douyin.com/?recommend=1';
const _douyin = 'https://www.douyin.com/video/7712774295797107995';
const _douyinMedia = 'https://v3-web.douyinvod.com/selected.mp4';
const _bilibili = 'https://www.bilibili.com/video/BV1xx411c7mD';
const _hlsVideoRequest = (
  'https://media.example.test/video.m3u8',
  '${hlsDownloadPrefix}https://example.test/video\n清晰度',
  'HLS 视频下载',
);
const _dashVideoRequest = (
  'https://media.example.test/video.mpd',
  '${dashDownloadPrefix}https://example.test/video\n清晰度',
  'DASH 视频下载',
);

Future<void> _browserEvent(
  WidgetTester tester,
  String method,
  Object? arguments,
) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
  _browser.name,
  const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
  (_) {},
);

Finder _downloadBadge() => find.descendant(
  of: find.byTooltip('打开下载标签页'),
  matching: find.byType(Badge),
);

class _BrowserEngine extends FakeDownloadEngine {
  @override
  Future<({String cookie, String nickname})?> bilibiliSession() async => null;

  @override
  Future<String> addBilibiliVideo(
    String source, {
    String? submissionId,
    required String directory,
    required int connections,
    required String title,
    String? audio,
    List<String> audioBackups = const [],
  }) => add(source, directory: directory, connections: connections);
}

Future<
  ({
    _BrowserEngine engine,
    TaskHistoryStore history,
    TextEditingController address,
    Directory directory,
    Future<void> Function(String url, String name, {int tabId}) request,
  })
>
_openBrowser(
  WidgetTester tester, {
  String page = _page,
  String? background,
  List<MethodCall>? nativeDialogs,
  List<MethodCall>? browserCalls,
  TestFlutterView? dialogView,
}) async {
  final messenger = tester.binding.defaultBinaryMessenger;
  final directory = Directory.systemTemp.createTempSync(
    'lightly-web-download-',
  );
  final settings = DownloadSettingsStore.memory()
    ..save(DownloadSettings(directory: directory.path, connections: 8));
  final history = TaskHistoryStore.memory();
  final engine = _BrowserEngine();
  final downloadTaskCount = ValueNotifier<int>(0);
  final downloadsKey = GlobalKey<State<DownloadHome>>();
  final pending = <Map<String, Object>>[];
  addTearDown(() => directory.deleteSync(recursive: true));
  addTearDown(downloadTaskCount.dispose);
  addTearDown(() => messenger.setMockMethodCallHandler(_browser, null));
  if (nativeDialogs != null) {
    mockDialogWindow(tester, nativeDialogs, view: dialogView);
  }
  messenger.setMockMethodCallHandler(_browser, (call) async {
    browserCalls?.add(call);
    if (call.method == 'captureBookmarkBackground') return background;
    if (call.method == 'takeDownloads') {
      final items = pending.toList();
      pending.clear();
      return items;
    }
    return null;
  });
  await tester.pumpWidget(
    MaterialApp(
      builder: nativeDialogs == null
          ? null
          : (_, child) => WindowsDialogHost(child: child!),
      home: BrowserHome(
        bookmarksFile: File('${directory.path}/bookmarks.json'),
        downloadTaskCount: downloadTaskCount,
        downloads: DownloadHome(
          key: downloadsKey,
          downloadEngine: engine,
          historyStore: history,
          settingsStore: settings,
          downloadTaskCount: downloadTaskCount,
        ),
        onBrowserDownload: (url, name, flow) async {
          final dynamic downloads = downloadsKey.currentState!;
          await downloads.downloadFromBrowser(url, name, flow);
        },
      ),
    ),
  );
  await tester.pumpAndSettle();
  final field = find.byType(TextField).first;
  final address = tester.widget<TextField>(field).controller!;
  await tester.enterText(field, page);
  await tester.testTextInput.receiveAction(TextInputAction.go);
  await tester.pumpAndSettle();
  await messenger.handlePlatformMessage(
    _browser.name,
    const StandardMethodCodec().encodeMethodCall(
      MethodCall('state', {
        'id': 0,
        'url': page,
        'title': '视频播放页',
        'loading': false,
      }),
    ),
    (_) {},
  );
  await tester.pumpAndSettle();

  Future<void> request(String url, String name, {int tabId = 0}) async {
    pending.add({'id': tabId, 'url': url, 'name': name});
    await _browserEvent(tester, 'downloadsPending', null);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    if (background != null) {
      await tester.runAsync(() async {
        final pageImage = find.byKey(
          const ValueKey('dialog-page-background-0'),
        );
        for (var i = 0; i < 40 && pageImage.evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          await tester.pump();
        }
      });
    }
    await tester.pump(const Duration(milliseconds: 350));
    if (tabId == 0) expect(address.text, page);
    expect(find.byType(DownloadHome), findsNothing);
    expect(history.load(), isEmpty);
  }

  return (
    engine: engine,
    history: history,
    address: address,
    directory: directory,
    request: request,
  );
}

void main() {
  final dispatcher = DialogTestBinding().platformDispatcher;
  testWidgets('Douyin confirms the selected quality on the web tab', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final resolved = <String>[];
    addTearDown(() => messenger.setMockMethodCallHandler(_resolver, null));
    messenger.setMockMethodCallHandler(_resolver, (call) async {
      expect(call.method, 'resolve');
      resolved.add((call.arguments as Map)['url'] as String);
      return '{"title":"推荐作品","options":['
          '{"url":"https://v3-web.douyinvod.com/other.mp4","width":1080,"height":1920},'
          '{"url":"$_douyinMedia","width":720,"height":1280}]}';
    });
    final nativeDialogs = <MethodCall>[];
    final browser = await _openBrowser(tester, nativeDialogs: nativeDialogs);
    await browser.request(_douyin, '');
    final title = find.text('抖音视频解析');
    expect(title, findsOneWidget);
    expect(find.byType(FloatingDialogFrame), findsOneWidget);
    final before = tester.getTopLeft(title);
    await tester.drag(title, const Offset(80, 40));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(title).dx, greaterThan(before.dx));
    expect(tester.getTopLeft(title).dy, greaterThan(before.dy));
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(title, findsNothing);
    expect(nativeDialogs.single.method, 'create');
    expect(nativeDialogs.single.arguments, containsPair('tab', 0));
    expect(find.byType(DownloadHome), findsNothing);
    expect(browser.address.text, _page);
    expect(browser.history.load(), isEmpty);

    await browser.request(_douyin, '');
    await tester.tap(find.text('1080P（1080 × 1920）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('720P（720 × 1280）').last);
    await tester.pumpAndSettle();
    expect(browser.engine.submittedUrl, isNull);
    await tester.tap(find.text('下载视频'));
    await tester.pumpAndSettle();
    expect(resolved, [_douyin, _douyin]);
    expect(find.byType(DownloadHome), findsNothing);
    expect(browser.address.text, _page);
    expect(
      find.descendant(of: _downloadBadge(), matching: find.text('1')),
      findsOneWidget,
    );
    expect(browser.engine.submittedUrl, _douyinMedia);
  }, skip: !Platform.isWindows);

  for (final (url, name, title) in [
    (_bilibili, '', 'B 站视频解析'),
    (
      'https://www.youtube.com/watch?v=aqz-KE-bpKQ',
      youtubeDownloadAction,
      'YouTube 视频下载',
    ),
    _hlsVideoRequest,
    _dashVideoRequest,
  ]) {
    testWidgets('$title stays on the web tab when canceled', (tester) async {
      final browser = await _openBrowser(tester);
      await browser.request(url, name);
      expect(find.text(title), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text(title), findsNothing);
      expect(find.byType(DownloadHome), findsNothing);
      expect(browser.address.text, _page);
      expect(browser.history.load(), isEmpty);
    }, skip: !Platform.isWindows);
    if (name.isNotEmpty) {
      testWidgets('$title queues the download without leaving the web tab', (
        tester,
      ) async {
        final browser = await _openBrowser(tester);
        await browser.request(url, name);
        const filename = '已选择的清晰度.mp4';
        final source = Uri.parse(url);
        if (name == youtubeDownloadAction) {
          Navigator.of(
            tester.element(find.byType(YoutubeVideoDialog)),
          ).pop<YoutubeSelection>((
            url: source,
            filename: filename,
            height: 720,
          ));
        } else {
          Navigator.of(
            tester.element(find.byType(HlsVideoDialog)),
          ).pop<HlsSelection>((
            playlist: source,
            page: Uri.parse('https://example.test/video'),
            filename: filename,
          ));
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump();
        expect(find.byType(DownloadHome), findsNothing);
        expect(browser.address.text, _page);
        expect(browser.history.load().single['source'], url);
        expect(browser.history.load().single['filename'], filename);
      }, skip: !Platform.isWindows);
    }
  }

  testWidgets('Bilibili uses the tab dialog and falls back when unavailable', (
    tester,
  ) async {
    const snapshot =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMwntkBAAJXAVWh+1pDAAAAAElFTkSuQmCC';
    final nativeDialogs = <MethodCall>[];
    final browser = await _openBrowser(
      tester,
      page: _bilibili,
      background: snapshot,
      nativeDialogs: nativeDialogs,
    );
    await browser.request(_bilibili, '');
    final pageImage = find.byKey(const ValueKey('dialog-page-background-0'));
    final title = find.text('B 站视频解析').hitTestable();
    expect(title, findsOneWidget);
    expect(find.byType(FloatingDialogFrame), findsOneWidget);
    expect(pageImage, findsOneWidget);
    expect(nativeDialogs.single.method, 'create');
    expect(nativeDialogs.single.arguments, containsPair('tab', 0));

    await tester.tap(find.byTooltip('新建标签页'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(title, findsNothing);
    await tester.tap(find.text('视频播放页'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(title, findsOneWidget);
    await tester.tap(find.byTooltip('关闭').hitTestable());
    await tester.pumpAndSettle();
    expect(title, findsNothing);
    expect(pageImage, findsNothing);
    expect(browser.address.text, _bilibili);
  }, skip: !Platform.isWindows);

  for (final (url, name, title) in [
    (_bilibili, '', 'B 站视频解析'),
    (
      'https://www.youtube.com/watch?v=aqz-KE-bpKQ',
      youtubeDownloadAction,
      'YouTube 视频下载',
    ),
    _hlsVideoRequest,
    _dashVideoRequest,
  ]) {
    testWidgets('$title leaves the native page visible when hosted', (
      tester,
    ) async {
      final view = dispatcher.addDialogView(tester);
      final nativeDialogs = <MethodCall>[];
      final browserCalls = <MethodCall>[];
      final browser = await _openBrowser(
        tester,
        page: name.isEmpty ? url : 'https://example.test/video',
        nativeDialogs: nativeDialogs,
        browserCalls: browserCalls,
        dialogView: view,
      );
      browserCalls.clear();
      await browser.request(url, name);
      final heading = find.text(title);
      expect(heading, findsOneWidget);
      expect(View.of(tester.element(heading)).viewId, view.viewId);
      expect(find.byType(FloatingDialogFrame), findsOneWidget);
      expect(nativeDialogs.first.arguments, containsPair('tab', 0));
      expect(
        nativeDialogs.first.arguments,
        containsPair(
          'dismissOnPageInput',
          name.isEmpty || name == youtubeDownloadAction,
        ),
      );
      expect(nativeDialogs.map((call) => call.method), contains('layout'));
      expectPageNotParked(browserCalls);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(heading, findsNothing);
      expect(nativeDialogs.last.method, 'close');
    }, skip: !Platform.isWindows);
  }

  testWidgets('Confirmed Bilibili selection updates the download badge', (
    tester,
  ) async {
    final browser = await _openBrowser(tester);
    final media = Uri.parse('https://cdn.bilivideo.com/example.m4s');
    await browser.request(_bilibili, '');
    final selection = find.byType(BilibiliVideoDialog);
    expect(selection, findsOneWidget);
    Navigator.of(tester.element(selection)).pop<VideoSelection>((
      url: media,
      audioUrl: null,
      audioBackups: const <Uri>[],
      title: '选中的 B 站作品',
    ));
    await tester.pumpAndSettle();
    expect(find.byType(DownloadHome), findsNothing);
    expect(browser.address.text, _page);
    expect(
      find.descendant(of: _downloadBadge(), matching: find.text('1')),
      findsOneWidget,
    );
    expect(browser.engine.submittedHttpUrls, [media.toString()]);
  }, skip: !Platform.isWindows);

  testWidgets('A late attachment waits for the open web dialog', (
    tester,
  ) async {
    final view = dispatcher.addDialogView(tester);
    final dialogs = <MethodCall>[];
    final calls = <MethodCall>[];
    final browser = await _openBrowser(
      tester,
      nativeDialogs: dialogs,
      browserCalls: calls,
      dialogView: view,
    );
    calls.clear();
    await tester.tap(find.byTooltip('播放记录'));
    await tester.pumpAndSettle();
    expect(find.text('播放记录'), findsOneWidget);
    await browser.request('https://example.test/get?id=1', 'attachment.bin');
    expect(find.text('添加下载链接'), findsNothing);
    expect(dialogs.where((c) => c.method == 'create'), hasLength(1));
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('attachment.bin'), findsOneWidget);
    expect(dialogs.where((c) => c.method == 'create'), hasLength(2));
    expectPageNotParked(calls);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
  }, skip: !Platform.isWindows);

  testWidgets('Direct web download updates the badge and keeps the web tab', (
    tester,
  ) async {
    final view = dispatcher.addDialogView(tester);
    final nativeDialogs = <MethodCall>[];
    final browserCalls = <MethodCall>[];
    final browser = await _openBrowser(
      tester,
      nativeDialogs: nativeDialogs,
      browserCalls: browserCalls,
      dialogView: view,
    );
    browserCalls.clear();
    const url = 'https://example.test/clip.mp4';
    await browser.request(url, 'clip.mp4');
    final title = find.text('添加下载链接');
    expect(View.of(tester.element(title)).viewId, view.viewId);
    expect(nativeDialogs.first.arguments, containsPair('tab', 0));
    expectPageNotParked(browserCalls);
    expect(find.text(url), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(DownloadHome), findsNothing);
    expect(browser.address.text, _page);
    expect(browser.engine.submittedHttpUrls, isEmpty);

    await browser.request(url, 'clip.mp4');
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    expect(find.byType(DownloadHome), findsNothing);
    expect(browser.address.text, _page);
    expect(
      find.descendant(of: _downloadBadge(), matching: find.text('1')),
      findsOneWidget,
    );
    expect(browser.engine.submittedHttpUrls, [url]);
    expectPageNotParked(browserCalls);
    expect(nativeDialogs.where((call) => call.method == 'close'), hasLength(2));

    browser.engine.currentStatus = 'complete';
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(_downloadBadge(), findsNothing);
    expect(browser.address.text, _page);

    await tester.tap(find.byTooltip('打开下载标签页'));
    await tester.pumpAndSettle();
    expect(find.byType(DownloadHome), findsOneWidget);
  }, skip: !Platform.isWindows);

  testWidgets('Fallback keeps the link and directory on their own tab', (
    tester,
  ) async {
    final nativeDialogs = <MethodCall>[];
    final browser = await _openBrowser(tester, nativeDialogs: nativeDialogs);
    const url = 'https://example.test/setup.EXE?version=1';
    await _browserEvent(tester, 'openWebLink', {'id': 0, 'url': url});
    await tester.pumpAndSettle();
    expect(find.text('添加下载链接'), findsOneWidget);
    expect(find.byKey(const ValueKey(1)), findsNothing);
    expect(browser.address.text, _page);
    expect(nativeDialogs.single.method, 'create');
    expect(nativeDialogs.single.arguments, containsPair('tab', 0));

    final directoryField = find.byWidgetPredicate(
      (widget) =>
          widget is TextField && widget.decoration?.hintText == '本次下载目录',
    );
    await tester.enterText(directoryField, 'relative-folder');
    await tester.tap(find.text('立即下载'));
    await tester.pumpAndSettle();
    expect(find.text('请输入完整的下载目录路径'), findsOneWidget);
    final directory = Directory(
      '${browser.directory.path}${Platform.pathSeparator}manual',
    )..createSync();
    await tester.enterText(directoryField, directory.path);
    await tester.pumpAndSettle();
    expect(find.text('请输入完整的下载目录路径'), findsNothing);

    await tester.tap(find.byTooltip('新建标签页'));
    await tester.pumpAndSettle();
    expect(find.text('添加下载链接').hitTestable(), findsNothing);
    const otherUrl = 'https://example.test/another.zip';
    await browser.request(otherUrl, 'another.zip', tabId: 1);
    await tester.pumpAndSettle();
    expect(find.text(otherUrl).hitTestable(), findsOneWidget);
    expect(find.text(url).hitTestable(), findsNothing);

    await tester.tap(find.text('视频播放页'));
    await tester.pumpAndSettle();
    expect(find.text(url).hitTestable(), findsOneWidget);
    expect(find.text(otherUrl).hitTestable(), findsNothing);
    expect(find.text(directory.path).hitTestable(), findsOneWidget);
    await tester.tap(find.text('立即下载').hitTestable());
    await tester.pumpAndSettle();
    expect(browser.engine.submittedHttpUrls, [url]);
    expect(browser.engine.submittedDirectory, directory.path);
    expect(browser.address.text, _page);

    await tester.tap(find.byKey(const ValueKey(1)));
    await tester.pumpAndSettle();
    expect(find.text(otherUrl).hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('关闭').hitTestable());
    await tester.pumpAndSettle();
  }, skip: !Platform.isWindows);

  testWidgets('An attachment response opens on the source tab', (tester) async {
    final browser = await _openBrowser(tester);
    const url = 'https://example.test/get?id=1';
    await _browserEvent(tester, 'openWebLink', {'id': 0, 'url': url});
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey(1)), findsNothing);
    await browser.request(url, 'attachment.bin', tabId: 1);
    expect(find.text('attachment.bin'), findsOneWidget);
    expect(find.byKey(const ValueKey(1)), findsNothing);
    expect(browser.address.text, _page);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();

    const pageUrl = 'https://example.test/article';
    await _browserEvent(tester, 'openWebLink', {'id': 0, 'url': pageUrl});
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey(2)), findsNothing);
    await _browserEvent(tester, 'tabDocumentChanged', {
      'id': 2,
      'url': pageUrl,
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey(2)), findsOneWidget);
    expect(browser.address.text, pageUrl);
  }, skip: !Platform.isWindows);

  testWidgets('download history floats within the Downloads tab', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final nativeDialogs = <MethodCall>[];
    await _openBrowser(tester, nativeDialogs: nativeDialogs);
    final downloads = find.byTooltip('打开下载标签页');
    await tester.tap(downloads);
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载记录'));
    await tester.pumpAndSettle();

    final dialog = find.byType(Dialog);
    final title = find.descendant(of: dialog, matching: find.text('下载记录'));
    final search = find.descendant(of: dialog, matching: find.byType(TextField));
    await tester.enterText(search, 'archive');
    final original = tester.getTopLeft(title);
    await tester.drag(title, const Offset(60, 30));
    await tester.pumpAndSettle();
    final moved = tester.getTopLeft(title);
    expect(moved.dx, greaterThan(original.dx));
    expect(nativeDialogs, isEmpty);

    await tester.tap(find.text('视频播放页'));
    await tester.pumpAndSettle();
    expect(title.hitTestable(), findsNothing);
    await tester.tap(downloads);
    await tester.pumpAndSettle();
    expect(find.text('archive').hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(title), moved);
    await tester.tap(find.byTooltip('关闭').hitTestable());
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
  }, skip: !Platform.isWindows);

  testWidgets('New download floats and stays inside the Downloads tab', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final nativeDialogs = <MethodCall>[];
    await _openBrowser(tester, nativeDialogs: nativeDialogs);
    final downloadsButton = find.byTooltip('打开下载标签页');
    await tester.tap(downloadsButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建下载'));
    await tester.pumpAndSettle();

    final dialog = find.byType(Dialog);
    final heading = find.descendant(of: dialog, matching: find.text('添加下载链接'));
    final panel = find.descendant(
      of: dialog,
      matching: find.byWidgetPredicate(
        (widget) => widget is Material && widget.type == MaterialType.card,
      ),
    );
    expect(tester.widget<Dialog>(dialog).elevation, greaterThan(0));
    expect(nativeDialogs, isEmpty);
    final urlInput = find
        .descendant(of: dialog, matching: find.byType(TextField))
        .first;
    const url = 'https://example.test/file.zip';
    await tester.enterText(urlInput, url);
    final initialPosition = tester.getTopLeft(panel);
    await tester.drag(heading, const Offset(120, 65));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(panel).dx, greaterThan(initialPosition.dx));
    expect(tester.getTopLeft(panel).dy, greaterThan(initialPosition.dy));

    await tester.drag(heading, const Offset(1500, 1200));
    await tester.pumpAndSettle();
    final moved = tester.getRect(panel);
    final tab = tester.getRect(find.byKey(const ValueKey('tab-content--1')));
    expect(moved.right, lessThan(tab.right));
    expect(moved.bottom, lessThan(tab.bottom));

    await tester.tap(find.text('视频播放页'));
    await tester.pumpAndSettle();
    expect(heading.hitTestable(), findsNothing);
    await tester.tap(downloadsButton);
    await tester.pumpAndSettle();
    expect(heading.hitTestable(), findsOneWidget);
    expect(find.text(url).hitTestable(), findsOneWidget);
    expect(tester.getRect(panel), moved);
    await tester.tap(find.byTooltip('关闭').hitTestable());
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(find.byType(DownloadHome), findsOneWidget);
  }, skip: !Platform.isWindows);
}
