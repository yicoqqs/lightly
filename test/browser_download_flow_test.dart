import 'dart:io';

import 'package:clear_download/browser_home.dart';
import 'package:clear_download/video_download_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Douyin download stays on the web tab until confirmed', (
    tester,
  ) async {
    const browser = MethodChannel('clear_download/browser');
    const resolver = MethodChannel('clear_download/douyin');
    const page = 'https://www.douyin.com/?recommend=1';
    const work = 'https://www.douyin.com/video/7712774295797107995';
    const media = 'https://v3-web.douyinvod.com/selected.mp4';
    const downloadsPage = '测试下载页';
    final messenger = tester.binding.defaultBinaryMessenger;
    final directory = Directory.systemTemp.createTempSync(
      'lightly-download-flow-',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    addTearDown(() => messenger.setMockMethodCallHandler(browser, null));
    addTearDown(() => messenger.setMockMethodCallHandler(resolver, null));

    final pending = <Map<String, Object>>[];
    final captures = <int>[];
    final resolvedWorks = <String>[];
    final submitted = <VideoSelection>[];
    messenger.setMockMethodCallHandler(browser, (call) async {
      if (call.method == 'takeDownloads') {
        final items = pending.toList();
        pending.clear();
        return items;
      }
      if (call.method == 'captureBookmarkBackground') {
        captures.add((call.arguments as Map)['id'] as int);
      }
      return null;
    });
    messenger.setMockMethodCallHandler(resolver, (call) async {
      expect(call.method, 'resolve');
      resolvedWorks.add((call.arguments as Map)['url'] as String);
      return '{"title":"推荐作品","options":['
          '{"url":"https://v3-web.douyinvod.com/other.mp4","width":1080,"height":1920},'
          '{"url":"$media","width":720,"height":1280}]}';
    });
    await tester.pumpWidget(
      MaterialApp(
        home: BrowserHome(
          bookmarksFile: File('${directory.path}/bookmarks.json'),
          downloads: const Text(downloadsPage),
          onDouyinDownload: (video) async {
            expect(find.text(downloadsPage), findsOneWidget);
            submitted.add(video);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final address = tester.widget<TextField>(find.byType(TextField).first);
    await tester.enterText(find.byType(TextField).first, page);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    await messenger.handlePlatformMessage(
      browser.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('state', {
          'id': 0,
          'url': page,
          'title': '抖音推荐',
          'loading': false,
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();

    Future<void> openDownloadDialog() async {
      pending.add({'id': 0, 'url': work, 'name': ''});
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('抖音视频解析'), findsOneWidget);
      expect(find.text('推荐作品'), findsOneWidget);
      expect(address.controller?.text, page);
      expect(find.text(downloadsPage), findsNothing);
      expect(submitted, isEmpty);
    }

    await openDownloadDialog();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('抖音视频解析'), findsNothing);
    expect(find.text(downloadsPage), findsNothing);
    expect(address.controller?.text, page);
    expect(submitted, isEmpty);

    await openDownloadDialog();
    await tester.tap(find.text('1080P（1080 × 1920）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('720P（720 × 1280）').last);
    await tester.pumpAndSettle();
    expect(submitted, isEmpty);
    await tester.tap(find.text('下载视频'));
    await tester.pumpAndSettle();
    expect(submitted.single.url, Uri.parse(media));
    expect(submitted.single.title, '推荐作品');
    expect(resolvedWorks, [work, work]);
    expect(captures, isNotEmpty);
    expect(captures, everyElement(0));
  }, skip: !Platform.isWindows);
}
