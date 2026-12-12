import 'dart:convert';
import 'dart:io';

import 'package:clear_download/browser_home.dart';
import 'package:clear_download/video_playback_records.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;
  late File historyFile;
  setUp(() {
    directory = Directory.systemTemp.createTempSync('lightly-playback-');
    historyFile = File.fromUri(directory.uri.resolve('video-playback-records.json'));
  });
  tearDown(() => directory.deleteSync(recursive: true));

  final first = (id: 'first', title: '第一段.mp4', playedAt: DateTime(2026, 12, 7, 10, 11, 12), path: null, downloadId: null);
  final second = (id: 'second', title: '第二段.mp4', playedAt: DateTime(2026, 12, 7, 10, 12, 13), path: null, downloadId: null);

  test('keeps the latest playback per video across windows and restarts', () {
    final firstWindow = VideoPlaybackRecords(file: historyFile);
    final secondWindow = VideoPlaybackRecords(file: historyFile);
    firstWindow.record(first);
    secondWindow.record(second);
    final replay = (
      id: first.id,
      title: first.title,
      playedAt: second.playedAt.add(const Duration(seconds: 1)),
      path: null,
      downloadId: null,
    );
    firstWindow.record(replay);
    secondWindow.remove(first);
    expect(secondWindow.records, [replay, second]);
    secondWindow.remove(replay);
    final reopened = VideoPlaybackRecords(file: historyFile)..refresh();
    expect(reopened.records, [second]);
  });

  test('reads the file path and download ID from earlier records', () {
    final path = File.fromUri(directory.uri.resolve('Sample.mp4')).path;
    historyFile.writeAsStringSync(jsonEncode([
      for (final id in [path, 'task:0123456789abcdef'])
        {'id': id, 'title': 'Sample', 'playedAt': first.playedAt.toIso8601String()},
    ]));
    final history = VideoPlaybackRecords(file: historyFile)..refresh();
    expect(history.records.first.path, path);
    expect(history.records.last.downloadId, '0123456789abcdef');
  });

  testWidgets('toolbar opens playback records with timestamps, delete and clear', (
    tester,
  ) async {
    final history = VideoPlaybackRecords(file: historyFile)
      ..record(first)
      ..record(second);
    final messenger = tester.binding.defaultBinaryMessenger;
    const browser = MethodChannel('clear_download/browser');
    messenger.setMockMethodCallHandler(browser, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(browser, null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: BrowserHome(
        downloads: null,
        bookmarksFile: File.fromUri(directory.uri.resolve('bookmarks.json')),
      )),
    ));
    await tester.pumpAndSettle();

    final transfer = find.byTooltip('文件快传');
    final records = find.byTooltip('播放记录');
    expect(tester.getCenter(transfer).dx, lessThan(tester.getCenter(records).dx));
    await tester.tap(records);
    await tester.pumpAndSettle();
    expect(find.text('2026-12-07 10:12:13'), findsOneWidget);
    await tester.tap(find.byTooltip('删除播放记录').first);
    await tester.pumpAndSettle();
    expect(find.text(second.title), findsNothing);
    expect(find.text(first.title), findsOneWidget);

    await tester.tap(find.text('清空记录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text(first.title), findsOneWidget);
    await tester.tap(find.text('清空记录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(find.text('暂无播放记录'), findsOneWidget);
    history.refresh();
    expect(history.records, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !(Platform.isWindows || Platform.isLinux));

  testWidgets('search filters video titles and offers playback and casting', (
    tester,
  ) async {
    final preview = (
      id: 'task:preview',
      title: 'Nature 第二段.mp4',
      playedAt: second.playedAt,
      path: null,
      downloadId: 'preview',
    );
    VideoPlaybackRecords(file: historyFile)..record(first)..record(preview);
    final messenger = tester.binding.defaultBinaryMessenger;
    const browser = MethodChannel('clear_download/browser');
    messenger.setMockMethodCallHandler(browser, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(browser, null));
    var downloadsMounted = false;
    VideoPlaybackRecord? played;
    VideoPlaybackRecord? cast;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: BrowserHome(
        downloads: Builder(builder: (_) {
          downloadsMounted = true;
          return const Text('下载任务样本');
        }),
        bookmarksFile: File.fromUri(directory.uri.resolve('bookmarks.json')),
        onPlayRecordedDownload: (record, _, {showCastPicker}) async {
          expect(downloadsMounted, isTrue);
          if (showCastPicker == null) {
            played = record;
          } else {
            cast = record;
          }
          return true;
        },
      )),
    ));
    await tester.pumpAndSettle();
    expect(downloadsMounted, isFalse);
    await tester.tap(find.byTooltip('播放记录'));
    await tester.pumpAndSettle();
    final field = find.widgetWithText(TextField, '搜索视频名称');
    await tester.enterText(field, 'unmatched');
    await tester.pumpAndSettle();
    expect(find.text('未找到匹配的视频'), findsOneWidget);
    await tester.enterText(field, 'NATURE 第二段');
    await tester.pumpAndSettle();
    expect(find.text(first.title), findsNothing);
    final playButton = find.byTooltip('播放视频');
    final castButton = find.byTooltip('投屏到电视');
    expect(tester.getCenter(playButton).dx, lessThan(tester.getCenter(castButton).dx));
    expect(tester.getCenter(playButton).dy, tester.getCenter(castButton).dy);
    await tester.tap(castButton);
    await tester.pumpAndSettle();
    expect(cast, preview);
    expect(played, isNull);
    await tester.tap(find.byTooltip('播放记录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(preview.title));
    await tester.pumpAndSettle();
    expect(played, preview);
    expect(find.text('下载任务样本'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !(Platform.isWindows || Platform.isLinux));
}
