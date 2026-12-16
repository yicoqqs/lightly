import 'dart:async';
import 'dart:io';

import 'package:clear_download/bt_file_dialog.dart';
import 'package:clear_download/douyin_video.dart';
import 'package:clear_download/douyin_video_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _torrent = {
  'torrent': 'fixture',
  'files': [
    {'index': 0, 'length': 2048, 'path': '资料.zip'},
  ],
};

Future<void> _showMagnet(
  WidgetTester tester,
  Future<Map<String, dynamic>> preview,
  List<String> titles,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(splashFactory: InkRipple.splashFactory),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<BtFileSelection>(
              context: context,
              builder: (_) => BtFileDialog(
                title: '选择文件',
                loading: '正在解析',
                preview: preview,
                onPreviewReady: titles.add,
              ),
            ),
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

void main() {
  testWidgets('reports a magnet once before any file is selected', (
    tester,
  ) async {
    final titles = <String>[];
    final pending = Completer<Map<String, dynamic>>();
    await _showMagnet(tester, pending.future, titles);
    expect(titles, isEmpty);
    pending.complete(_torrent);
    await tester.pumpAndSettle();
    expect(titles, ['磁力链接']);
    await tester.tap(find.text('资料.zip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(titles, ['磁力链接']);
  });

  testWidgets('ignores a magnet resolved during dismissal', (tester) async {
    final titles = <String>[];
    final pending = Completer<Map<String, dynamic>>();
    await _showMagnet(tester, pending.future, titles);
    await tester.tap(find.text('取消'));
    pending.complete(_torrent);
    await tester.pumpAndSettle();
    expect(titles, isEmpty);
  });

  testWidgets('ignores empty magnet results', (tester) async {
    final titles = <String>[];
    await _showMagnet(
      tester,
      Future.value({'torrent': 'fixture', 'files': []}),
      titles,
    );
    await tester.pumpAndSettle();
    expect(find.text('没有可下载的文件'), findsOneWidget);
    expect(titles, isEmpty);
  });

  testWidgets(
    'Douyin only reports a successful download preview once across retries',
    (tester) async {
      final titles = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      const resolver = MethodChannel('clear_download/douyin');
      const session = MethodChannel('clear_download/quark_login');
      var attempts = 0;
      addTearDown(() => messenger.setMockMethodCallHandler(resolver, null));
      addTearDown(() => messenger.setMockMethodCallHandler(session, null));
      messenger.setMockMethodCallHandler(session, (_) async => true);
      messenger.setMockMethodCallHandler(resolver, (call) async {
        if (call.method != 'resolve' || ++attempts == 1) return null;
        return '{"title":"预览视频","options":['
            '{"url":"https://v3-web.douyinvod.com/test.mp4","width":1920,"height":1080}]}';
      });
      Future<void> showPreview({required bool forCasting}) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(splashFactory: InkRipple.splashFactory),
            home: Scaffold(
              body: DouyinVideoDialog(
                key: ValueKey(forCasting),
                link: DouyinLink.parse(
                  'https://www.douyin.com/video/7712774295797107995',
                )!,
                forCasting: forCasting,
                onPreviewReady: titles.add,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await showPreview(forCasting: false);
      expect(titles, isEmpty);
      await tester.tap(find.text('重试解析'));
      await tester.pumpAndSettle();
      expect(titles, ['预览视频']);
      await tester.tap(find.text('重新登录'));
      await tester.pumpAndSettle();
      expect(attempts, 3);
      expect(titles, ['预览视频']);
      await showPreview(forCasting: true);
      expect(attempts, 4);
      expect(titles, ['预览视频']);
    },
    skip: !Platform.isWindows && !Platform.isMacOS,
  );
}
