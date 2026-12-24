import 'dart:io';

import 'package:clear_download/download_settings.dart';
import 'package:clear_download/main.dart';
import 'package:clear_download/task_history.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'completed_files_fixture.dart';
import 'widget_test.dart' show FakeDownloadEngine;

class _HistoryEngine extends FakeDownloadEngine {
  String? failedGid;
  final cloudPreviews = <List<Object?>>[];

  @override
  Future<dynamic> call(String method, [List<Object?> params = const []]) async {
    if (method != 'previewCloudShare') throw UnsupportedError(method);
    cloudPreviews.add(params);
    return {
      'title': '测试资料',
      'entries': [
        {'id': '1', 'name': 'sample.zip', 'size': 10, 'dir': false},
      ],
    };
  }

  @override
  Future<Map<String, dynamic>> status(String gid) async {
    if (gid == failedGid) {
      return {'status': 'error', 'errorMessage': 'test failure'};
    }
    return super.status(gid);
  }
}

void main() {
  late Directory directory;
  late TaskHistoryStore history;
  late DownloadSettingsStore settings;
  late _HistoryEngine engine;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('download-link-history-');
    addTearDown(() => directory.deleteSync(recursive: true));
    useFixtureRecycleBin(directory);
    engine = _HistoryEngine();
    history = TaskHistoryStore.memory();
    settings = DownloadSettingsStore.memory()
      ..save(DownloadSettings(directory: directory.path, connections: 8));
  });

  Finder inDialog(Finder matching) =>
      find.descendant(of: find.byType(Dialog), matching: matching);

  Future<void> openHome(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          settingsStore: settings,
          historyStore: history,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> enterLinks(WidgetTester tester, String links) async {
    await tap(tester, find.text('新建下载').first);
    await tester.enterText(inDialog(find.byType(TextField)).first, links);
    await tester.pump();
  }

  Future<void> openHistory(WidgetTester tester) async {
    await tap(tester, find.text('下载记录').first);
    expect(inDialog(find.text('下载记录')), findsOneWidget);
  }

  Future<void> complete(WidgetTester tester, File file) async {
    engine
      ..currentStatus = 'complete'
      ..outputPath = file.path;
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'only successful inputs appear live and can be copied or deleted',
    (tester) async {
      const legacy = 'https://example.com/legacy.zip';
      const cancelled = 'https://example.com/cancelled.zip';
      const success = 'https://example.com/archive.zip?file=123';
      const failed = 'https://example.com/failed.zip';
      final output = File.fromUri(directory.uri.resolve('archive.zip'))
        ..writeAsStringSync('saved');
      final oldFile = File.fromUri(directory.uri.resolve('legacy.zip'))
        ..writeAsStringSync('legacy');
      await history.save([
        (DownloadTask(legacy, 'HTTP 文件')
              ..state = 'complete'
              ..filename = 'legacy.zip'
              ..outputPath = oldFile.path
              ..completedAt = 1)
            .toRecord(),
      ]);
      final copied = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      await openHome(tester);
      await enterLinks(tester, cancelled);
      await tap(tester, inDialog(find.byTooltip('关闭')).first);
      engine.failedGid = 'http-test-2';
      await enterLinks(tester, '$success\n$failed');
      await tap(tester, find.text('立即下载'));
      expect(engine.submittedHttpUrls, [success, failed]);
      await openHistory(tester);
      expect(find.text('暂无下载记录'), findsOneWidget);
      await complete(tester, output);
      expect(
        history.load().singleWhere((r) => r['source'] == failed)['state'],
        'error',
      );
      expect(history.downloadLinks.load().single.address, success);
      final row = inDialog(find.text(success));
      expect(row, findsOneWidget);
      expect(inDialog(find.text('archive.zip')), findsOneWidget);
      await tap(tester, inDialog(find.byTooltip('复制下载链接')));
      await tester.longPress(row);
      await tester.pumpAndSettle();
      expect(copied, [success, success]);
      expect(engine.submittedHttpUrls, [success, failed]);

      await tap(tester, inDialog(find.byTooltip('删除下载链接记录')));
      expect(find.text('暂无下载记录'), findsOneWidget);
      expect(history.load(), hasLength(3));
      expect(engine.removedTasks, isEmpty);
      expect(output.readAsStringSync(), 'saved');
      await tester.pumpWidget(const SizedBox.shrink());
      await openHome(tester);
      await openHistory(tester);
      expect(find.text('暂无下载记录'), findsOneWidget);
    },
  );

  testWidgets('replay uses current defaults and cannot undo clearing history', (
    tester,
  ) async {
    const source = 'https://example.com/example.zip';
    final custom = directory.createTempSync('custom-');
    final first = File.fromUri(custom.uri.resolve('example.zip'))
      ..writeAsStringSync('first');
    await openHome(tester);
    await enterLinks(tester, source);
    await tester.enterText(inDialog(find.byType(TextField)).last, custom.path);
    tester
        .widget<DropdownButton<int>>(inDialog(find.byType(DropdownButton<int>)))
        .onChanged!(9);
    await tester.pump();
    await tap(tester, find.text('立即下载'));
    expect(engine.submittedDirectory, custom.path);
    expect(engine.submittedConnections, 9);
    // The original user input must survive while the task is still pending.
    expect(history.downloadLinks.load(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await openHome(tester);
    await complete(tester, first);
    await openHistory(tester);
    engine
      ..currentStatus = 'waiting'
      ..outputPath = null;
    await tap(tester, inDialog(find.text(source)));
    expect(find.text('添加下载链接'), findsNothing);
    expect(engine.submittedHttpUrls, [source, source]);
    expect(engine.submittedDirectory, directory.path);
    expect(engine.submittedConnections, 8);
    await openHistory(tester);
    await tap(tester, inDialog(find.text('清空')));
    await tap(tester, find.text('取消').last);
    expect(inDialog(find.text(source)), findsOneWidget);
    await tap(tester, inDialog(find.text('清空')));
    await tap(tester, find.text('清空').last);
    expect(find.text('暂无下载记录'), findsOneWidget);
    final replayed = File.fromUri(directory.uri.resolve('example.zip'))
      ..writeAsStringSync('second');
    await complete(tester, replayed);
    expect(history.load().where((r) => r['state'] == 'complete'), hasLength(2));
    expect(history.downloadLinks.load(), isEmpty);
    expect(engine.removedTasks, isEmpty);
    expect(first.readAsStringSync(), 'first');
    expect(replayed.readAsStringSync(), 'second');
    await tester.pumpWidget(const SizedBox.shrink());
    await openHome(tester);
    await openHistory(tester);
    expect(find.text('暂无下载记录'), findsOneWidget);
  });

  testWidgets(
    'history sorts by completion and searches file names and original addresses',
    (tester) async {
      const first = 'https://example.com/first';
      const second = 'https://example.com/second';
      history.downloadLinks.remember(const [
        MapEntry('old', (
          address: first,
          name: '第1集.mp4',
          completedAt: 1,
          inBrowser: false,
        )),
        MapEntry('new', (
          address: second,
          name: '第2集.mp4',
          completedAt: 2,
          inBrowser: true,
        )),
      ]);
      await openHome(tester);
      await openHistory(tester);
      expect(inDialog(find.byTooltip('重新下载')), findsOneWidget);
      expect(inDialog(find.byTooltip('在浏览器中打开')), findsOneWidget);
      final earlier = inDialog(find.text(first));
      final later = inDialog(find.text(second));
      expect(
        tester.getTopLeft(later).dy,
        lessThan(tester.getTopLeft(earlier).dy),
      );
      final search = inDialog(find.byType(TextField));
      await tester.enterText(search, '第1集');
      await tester.pump();
      expect(earlier, findsOneWidget);
      expect(later, findsNothing);
      await tester.enterText(search, 'SECOND');
      await tester.pump();
      expect(earlier, findsNothing);
      expect(later, findsOneWidget);
      await tester.enterText(search, 'missing');
      await tester.pump();
      expect(find.text('没有匹配的下载记录'), findsOneWidget);
      await tap(tester, inDialog(find.byTooltip('清除搜索')));
      expect(earlier, findsOneWidget);
      expect(later, findsOneWidget);
      expect(engine.submittedHttpUrls, isEmpty);
    },
  );

  testWidgets(
    'a multiline share reopens the original preview and keeps the passcode',
    (tester) async {
      const link = 'https://drive.uc.cn/s/xy12';
      const paste = '分享文件\n链接：$link\n提取码：a4Bx';
      await openHome(tester);
      await enterLinks(tester, paste);
      await tap(tester, find.text('预览分享'));
      expect(find.text('sample.zip'), findsOneWidget);
      await tap(tester, find.text('取消'));
      final saved = history.downloadLinks.load().single;
      expect((saved.address, saved.name), (paste, '测试资料'));
      await openHistory(tester);
      await tap(tester, inDialog(find.byTooltip('重新下载')));
      expect(find.text('sample.zip'), findsOneWidget);
      expect(engine.cloudPreviews, [
        [link, 'a4Bx', '0'],
        [link, 'a4Bx', '0'],
      ]);
      await tap(tester, find.text('取消'));
      expect(history.downloadLinks.load(), [saved]);
      expect(history.load(), isEmpty);
    },
  );

  testWidgets(
    'compact toolbar opens history and leaves room for a long address',
    (tester) async {
      const address = 'https://example.test/very-long-filename.zip?download=1';
      history.downloadLinks.remember(const [
        MapEntry('small', (
          address: address,
          name: '',
          completedAt: 1,
          inBrowser: false,
        )),
      ]);
      await openHome(tester);
      await tester.binding.setSurfaceSize(const Size(440, 480));
      await tester.pumpAndSettle();
      await tap(tester, find.byTooltip('下载记录'));
      expect(inDialog(find.text(address)), findsOneWidget);
      await tap(tester, inDialog(find.byTooltip('删除下载链接记录')));
      expect(find.text('暂无下载记录'), findsOneWidget);
      await tap(tester, inDialog(find.byTooltip('关闭')));
      expect(find.byType(Dialog), findsNothing);
    },
  );

  testWidgets(
    'a successful magnet preview is remembered even after cancelling',
    (tester) async {
      const magnet =
          'magnet:?xt=urn:btih:0123456789012345678901234567890123456789';
      await openHome(tester);
      await enterLinks(tester, magnet);
      await tap(tester, find.text('立即下载'));
      expect(find.text('选择磁力链接中的文件'), findsOneWidget);
      expect(history.downloadLinks.load().single.address, magnet);
      await tap(tester, find.text('取消'));
      expect(engine.submittedUrl, isNull);
      expect(history.load(), isEmpty);
      final remembered = history.downloadLinks.load().single;

      engine.resolvedMagnet = null;
      await openHistory(tester);
      await tap(tester, inDialog(find.text(magnet)));
      expect(engine.resolvedMagnet, magnet);
      expect(find.text('选择磁力链接中的文件'), findsOneWidget);
      await tap(tester, find.text('second.bin'));
      await tap(tester, find.text('下载已选文件（1）'));
      expect(engine.submittedUrl, magnet);
      expect(engine.submittedFileIndices, [2]);
      expect(history.downloadLinks.load(), [remembered]);
    },
  );
}
