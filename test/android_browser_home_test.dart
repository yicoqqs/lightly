import 'dart:io';

import 'package:clear_download/android_browser_home.dart';
import 'package:clear_download/android_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  String? sharedLink;

  setUp(() {
    sharedLink = null;
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      switch (call.method) {
        case 'readBrowserData':
          return {'tabs': '["https://example.com/","", ""]'};
        case 'takeIncomingLink':
          final link = sharedLink;
          sharedLink = null;
          return link;
        case 'takeDownloadsRequest':
          return false;
        default:
          return null;
      }
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(androidDownloads, null));

  testWidgets('browser settings exposes the shared sync form on Android', (
    tester,
  ) async {
    final profile = Directory.systemTemp.createTempSync('android_sync_ui_');
    addTearDown(() => profile.deleteSync(recursive: true));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: AndroidBrowserHome(
          profileDirectory: profile,
          downloads: const SizedBox.shrink(),
          onDownload: (_, _) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('浏览器菜单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同步'));
    await tester.pumpAndSettle();
    expect(find.text('GitHub Gist'), findsOneWidget);
    expect(find.text('代码片段 ID'), findsOneWidget);
    expect(find.text('同步密码'), findsOneWidget);
  });

  testWidgets(
    'starts on a new tab and preserves downloads across tab switches',
    (tester) async {
      var taskCount = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home: AndroidBrowserHome(
            downloads: StatefulBuilder(
              builder: (_, update) => Column(
                children: [
                  Text('任务 $taskCount'),
                  TextButton(
                    onPressed: () => update(() => taskCount++),
                    child: const Text('添加任务'),
                  ),
                ],
              ),
            ),
            onDownload: (_, _) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('搜索或输入网址').hitTestable(), findsOneWidget);
      expect(find.text('任务 0').hitTestable(), findsNothing);
      await tester.tap(find.byTooltip('打开下载标签页'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加任务'));
      await tester.pumpAndSettle();
      expect(find.text('任务 1').hitTestable(), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('搜索或输入网址').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('标签页').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('https://example.com/').hitTestable(), findsOneWidget);
      expect(find.widgetWithText(ListTile, '下载').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('关闭下载标签页'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ListTile, '下载'), findsNothing);
      await tester.tap(find.byTooltip('新建标签页'));
      await tester.pumpAndSettle();
      expect(find.text('搜索或输入网址').hitTestable(), findsOneWidget);

      await tester.tap(find.byTooltip('打开下载标签页').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('任务 1').hitTestable(), findsOneWidget);

      await tester.tap(find.byTooltip('标签页').hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('关闭下载标签页'));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('搜索或输入网址').hitTestable(), findsOneWidget);
    },
  );

  testWidgets('shared links switch to downloads before opening the task', (
    tester,
  ) async {
    final links = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: AndroidBrowserHome(
          downloads: const Center(child: Text('下载管理')),
          onDownload: (url, _) async => links.add(url),
        ),
      ),
    );
    await tester.pumpAndSettle();
    sharedLink = 'https://example.com/file.zip';
    await messenger.handlePlatformMessage(
      androidDownloads.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('linksAvailable'),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(links, ['https://example.com/file.zip']);
    expect(find.text('下载管理').hitTestable(), findsOneWidget);
  });
}
