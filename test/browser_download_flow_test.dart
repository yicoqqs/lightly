import 'dart:io';

import 'package:clear_download/bilibili_video_dialog.dart';
import 'package:clear_download/browser_home.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/hls_video_dialog.dart';
import 'package:clear_download/main.dart';
import 'package:clear_download/task_history.dart';
import 'package:clear_download/video_download_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'widget_test.dart' show FakeDownloadEngine;

const _browser = MethodChannel('clear_download/browser');
const _resolver = MethodChannel('clear_download/douyin');
const _page = 'https://www.douyin.com/?recommend=1';
const _douyin = 'https://www.douyin.com/video/7712774295797107995';
const _douyinMedia = 'https://v3-web.douyinvod.com/selected.mp4';
const _bilibili = 'https://www.bilibili.com/video/BV1xx411c7mD';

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
    Future<void> Function(String url, String name) request,
  })
>
_openBrowser(
  WidgetTester tester, {
  String page = _page,
  String? background,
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
  messenger.setMockMethodCallHandler(_browser, (call) async {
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

  Future<void> request(String url, String name) async {
    pending.add({'id': 0, 'url': url, 'name': name});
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
    expect(address.text, page);
    expect(find.byType(DownloadHome), findsNothing);
    expect(history.load(), isEmpty);
  }

  return (engine: engine, history: history, address: address, request: request);
}

void main() {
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
    final browser = await _openBrowser(tester);
    await browser.request(_douyin, '');
    expect(find.text('抖音视频解析'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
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
    expect(find.descendant(of: _downloadBadge(), matching: find.text('1')), findsOneWidget);
    expect(browser.engine.submittedUrl, _douyinMedia);
  }, skip: !Platform.isWindows);

  for (final (url, name, title) in [
    (_bilibili, '', 'B 站视频解析'),
    (
      'https://www.youtube.com/watch?v=aqz-KE-bpKQ',
      youtubeDownloadAction,
      'YouTube 视频下载',
    ),
    (
      'https://media.example.test/video.m3u8',
      '${hlsDownloadPrefix}https://example.test/video\n清晰度',
      'HLS 视频下载',
    ),
    (
      'https://media.example.test/video.mpd',
      '${dashDownloadPrefix}https://example.test/video\n清晰度',
      'DASH 视频下载',
    ),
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
      testWidgets('$title queues the download without leaving the web tab', (tester) async {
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

  testWidgets('Bilibili keeps its page visible behind download confirmation', (
    tester,
  ) async {
    const snapshot =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMwntkBAAJXAVWh+1pDAAAAAElFTkSuQmCC';
    final browser = await _openBrowser(
      tester,
      page: _bilibili,
      background: snapshot,
    );
    await browser.request(_bilibili, '');
    final pageImage = find.byKey(const ValueKey('dialog-page-background-0'));
    expect(find.text('B 站视频解析'), findsOneWidget);
    expect(pageImage, findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(pageImage, findsNothing);
    expect(browser.address.text, _bilibili);
  }, skip: !Platform.isWindows);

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
    expect(find.descendant(of: _downloadBadge(), matching: find.text('1')), findsOneWidget);
    expect(browser.engine.submittedHttpUrls, [media.toString()]);
  }, skip: !Platform.isWindows);

  testWidgets('Direct web download updates the badge and keeps the web tab', (
    tester,
  ) async {
    final browser = await _openBrowser(tester);
    const url = 'https://example.test/clip.mp4';
    await browser.request(url, 'clip.mp4');
    expect(find.text('添加下载链接'), findsOneWidget);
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
    expect(find.descendant(of: _downloadBadge(), matching: find.text('1')), findsOneWidget);
    expect(browser.engine.submittedHttpUrls, [url]);

    browser.engine.currentStatus = 'complete';
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(_downloadBadge(), findsNothing);
    expect(browser.address.text, _page);

    await tester.tap(find.byTooltip('打开下载标签页'));
    await tester.pumpAndSettle();
    expect(find.byType(DownloadHome), findsOneWidget);
  }, skip: !Platform.isWindows);
}
