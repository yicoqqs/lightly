import 'dart:convert';
import 'dart:io';

import 'package:clear_download/browser_home.dart';
import 'package:clear_download/dlna_cast.dart' show CastPlaybackSpeed;
import 'package:clear_download/native_dialog.dart';
import 'package:clear_download/video_playback_records.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'dialog_test_view.dart';

void main() {
  final dispatcher = DialogTestBinding().platformDispatcher;
  late Directory directory;
  late File historyFile;
  setUp(() {
    directory = Directory.systemTemp.createTempSync('lightly-playback-');
    historyFile = File.fromUri(directory.uri.resolve('video-playback-records.json'));
  });
  tearDown(() => directory.deleteSync(recursive: true));

  final first = (
    id: 'first',
    title: '第一段.mp4',
    playedAt: DateTime(2026, 12, 7, 10, 11, 12),
    path: null,
    downloadId: null,
    positionMs: null,
    castSettings: null,
  );
  final second = (
    id: 'second',
    title: '第二段.mp4',
    playedAt: DateTime(2026, 12, 7, 10, 12, 13),
    path: null,
    downloadId: null,
    positionMs: null,
    castSettings: null,
  );

  test(
    'corrupt playback file preserves bytes, accepts new progress and recovers a clean backup',
    () async {
      historyFile.writeAsBytesSync([91, 123, 255]);
      final owner = VideoPlaybackRecords(file: historyFile, backgroundCheckpoints: true);
      addTearDown(owner.dispose);
      owner.record(first);
      owner.savePlayback(first, 18000);
      await owner.flush();
      expect(owner.recoveryNotice, isNotNull);
      final original = directory.listSync().whereType<File>().singleWhere(
        (file) => file.path.startsWith('${historyFile.path}.damaged-'),
      );
      expect(original.readAsBytesSync(), [91, 123, 255]);
      historyFile.writeAsStringSync('[{');
      final reopened = VideoPlaybackRecords(file: historyFile)..refresh();
      addTearDown(reopened.dispose);
      expect(reopened.records.single.positionMs, 18000);
      reopened.record(second);
      reopened.clear();
      historyFile.writeAsStringSync('[{');
      reopened.refresh();
      expect(reopened.records, isEmpty);
    },
  );

  test('scoped clearing and undo never replace a more recent playback', () {
    final a = VideoPlaybackRecords(file: historyFile)..record(first);
    final b = VideoPlaybackRecords(file: historyFile);
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    final newest = b.recordPlayback('one.mp4', first.title, id: first.id, positionMs: 20000)!;
    expect(a.removeRecords([first]), isEmpty);
    expect(a.records.single, newest);
    final removed = a.removeRecords([newest]);
    final replay = b.recordPlayback('one.mp4', first.title, id: first.id, positionMs: 50000);
    a.restoreRecords(removed);
    expect(a.records.single, replay);
  });

  test('background checkpoints flush the latest values without reviving removed records', () async {
    final owner = VideoPlaybackRecords(file: historyFile, backgroundCheckpoints: true);
    final other = VideoPlaybackRecords(file: historyFile);
    addTearDown(owner.dispose);
    addTearDown(other.dispose);
    owner.record(first);
    owner.savePlayback(first, 5000, castSettings: (speed: CastPlaybackSpeed.normal, volume: 77));
    owner.savePlayback(first, 10000);
    await owner.flush();
    other.refresh();
    expect(other.records.single.positionMs, 10000);
    expect(other.records.single.castSettings?.volume, 77);
    owner.savePlayback(first, 12000);
    other.remove(first);
    await owner.flush();
    other.refresh();
    expect(other.records, isEmpty);
  });

  test('a failed write keeps settings when a newer position arrives', () async {
    final owner = VideoPlaybackRecords(file: historyFile, backgroundCheckpoints: true);
    addTearDown(owner.dispose);
    owner.record(first);
    final blocked = Directory('${historyFile.path}.tmp')..createSync();
    final settings = (speed: CastPlaybackSpeed.values.last, volume: 0);
    owner.savePlayback(first, 10000, castSettings: settings);
    await Future<void>.value();
    owner.savePlayback(first, 11000);
    await expectLater(owner.flush(), throwsA(isA<FileSystemException>()));
    blocked.deleteSync();
    await owner.flush();
    owner.refresh();
    expect(owner.records.single.positionMs, 11000);
    expect(owner.records.single.castSettings, settings);
  });

  test('an immediate replay inherits settings from a queued checkpoint', () async {
    final owner = VideoPlaybackRecords(file: historyFile, backgroundCheckpoints: true);
    addTearDown(owner.dispose);
    owner.record(first);
    final settings = (speed: CastPlaybackSpeed.values.last, volume: 0);
    owner.savePlayback(first, 10000, castSettings: settings);
    owner.record(second);
    expect(owner.records.last.positionMs, 10000);
    owner.recordPlayback('same.mp4', 'same', id: first.id, positionMs: 0);
    await owner.flush();
    owner.refresh();
    expect(owner.records.first.castSettings, settings);
    expect(owner.records.first.positionMs, 0);
  });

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
      positionMs: null,
      castSettings: null,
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
    historyFile.writeAsStringSync(
      jsonEncode([
        for (final id in [path, 'task:0123456789abcdef'])
          {'id': id, 'title': 'Sample', 'playedAt': first.playedAt.toIso8601String()},
      ]),
    );
    final history = VideoPlaybackRecords(file: historyFile)..refresh();
    expect(history.records.first.path, path);
    expect(history.records.last.downloadId, '0123456789abcdef');
    expect(history.records.map((record) => record.positionMs), [null, null]);
    expect(history.records.map((record) => record.castSettings), [null, null]);
  });

  test('source duration follows playback, survives edits and excludes stale writes', () async {
    final path = File.fromUri(directory.uri.resolve('movie.mp4')).path;
    final history = VideoPlaybackRecords(file: historyFile, backgroundCheckpoints: true);
    addTearDown(history.dispose);
    final entry = history.recordPlayback(path, '电影', durationMs: 900000)!;
    history.savePlayback(entry, 5000, durationMs: 960000);
    history.savePlayback(entry, 6000, durationMs: 0);
    await history.flush();
    history.refresh();
    expect(history.durationMs(entry), 960000);
    expect(history.records.single.positionMs, 6000);
    final removed = history.removeRecords([entry]);
    history.restoreRecords(removed);
    history.refresh();
    expect(history.durationMs(entry), 960000);
    final replay = history.recordPlayback(path, '电影', positionMs: 6000)!;
    history.savePlayback(entry, 20000, durationMs: 80000);
    await history.flush();
    history.refresh();
    expect(history.durationMs(replay), 960000);
    expect(history.records.single.positionMs, 6000);
  });

  testWidgets('relocating a moved file retains the source progress and updates identity', (
    tester,
  ) async {
    final file = File.fromUri(directory.uri.resolve('movie.mp4'))..writeAsStringSync('movie');
    final moved = File.fromUri(directory.uri.resolve('restored.mp4'));
    const identity = MethodChannel('clear_download/completed_files');
    const windows = MethodChannel('clear_download/browser');
    const linux = MethodChannel('clear_download/linux_files');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(identity, (call) async {
      expect(call.method, 'identity');
      return 'original-video';
    });
    messenger.setMockMethodCallHandler(windows, (call) async {
      expect(call.method, 'pickPlaybackFile');
      return [moved.path];
    });
    messenger.setMockMethodCallHandler(linux, (call) async {
      expect(call.method, 'pickPlaybackFile');
      return moved.path;
    });
    addTearDown(() {
      for (final channel in [identity, windows, linux]) {
        messenger.setMockMethodCallHandler(channel, null);
      }
    });
    final history = VideoPlaybackRecords(file: historyFile);
    addTearDown(history.dispose);
    final recording = VideoPlaybackRecording(history, file.path, downloadId: 'old');
    recording.start(file.path, 'movie.mp4', positionMs: 30000, durationMs: 120000);
    await tester.pump();
    final entry = history.records.single;
    const settings = (speed: CastPlaybackSpeed.fast, volume: 56);
    recording.savePlayback(file.path, 45000, settings, durationMs: 180000);
    final stamp = history.fileIdentity(entry);
    expect(stamp, isNotNull);
    expect(history.identityForPath(file.path), stamp);
    file.renameSync(moved.path);
    if (Platform.isLinux) {
      moved.writeAsStringSync('updated metadata', mode: FileMode.append);
    }
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    showAppDialog<void>(
      context: tester.element(find.byType(Scaffold)),
      builder: (_) => VideoPlaybackRecordsDialog(history: history),
    );
    Future<void> untilVisible(String label) async {
      for (var i = 0; i < 80; i++) {
        await tester.pumpAndSettle();
        if (find.text(label).evaluate().isNotEmpty) return;
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      }
      expect(find.text(label), findsOneWidget);
    }

    await untilVisible('文件已失效');
    expect(find.text('剩余 2:15'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, .25);
    await tester.tap(find.text('重新定位'));
    if (!Platform.isWindows) {
      // A changed Linux file requires explicit confirmation to retain progress.
      await untilVisible('保留进度和设置');
      await tester.tap(find.text('保留进度和设置'));
    }
    await untilVisible('restored.mp4');
    expect(find.text('文件已失效'), findsNothing);
    history.refresh();
    final current = history.records.single;
    expect(current.path, moved.path);
    expect(current.downloadId, isNull);
    expect(current.positionMs, 45000);
    expect(current.castSettings, settings);
    expect(history.durationMs(current), 180000);
    expect(history.identityForPath(file.path), isNull);
    expect(history.identityForPath(moved.path), isNotNull);
    history.acceptFileIdentity(current, 'replacement-video');
    recording.savePlayback(file.path, 59000, settings);
    history.savePlayback(current, 61000, castSettings: settings);
    history.refresh();
    final reset = history.records.single;
    expect(history.fileIdentity(reset), 'replacement-video');
    expect(history.durationMs(reset), isNull);
    expect(reset.positionMs, 0);
    expect(reset.castSettings, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !(Platform.isWindows || Platform.isLinux));

  test('relocating never overwrites another record or a newer playback', () {
    final history = VideoPlaybackRecords(file: historyFile);
    final other = VideoPlaybackRecords(file: historyFile);
    addTearDown(history.dispose);
    addTearDown(other.dispose);
    final original = File.fromUri(directory.uri.resolve('A.mp4'));
    final destination = File.fromUri(directory.uri.resolve('B.mp4'));
    final old = history.recordPlayback(original.path, 'A.mp4')!;
    other.recordPlayback(destination.path, 'B.mp4');
    expect(history.relocate(old, destination, identity: 'B', keepProgress: true), isFalse);
    expect(history.records, hasLength(2));
    other.recordPlayback(original.path, 'A.mp4', positionMs: 53000);
    final newPath = File.fromUri(directory.uri.resolve('C.mp4'));
    expect(history.relocate(old, newPath, identity: 'C', keepProgress: true), isFalse);
    expect(history.records.first.positionMs, 53000);
  });

  test('progress persists without moving the entry or reviving older sessions', () {
    final path = File.fromUri(directory.uri.resolve('续播.mp4')).path;
    final history = VideoPlaybackRecords(file: historyFile);
    final recording = VideoPlaybackRecording(history, path);
    recording.start(path, '续播.mp4', positionMs: 632000);
    history.record(second);
    const castSettings = (speed: CastPlaybackSpeed.fast, volume: 0);
    recording.savePlayback(path, 644000, castSettings);

    final reopened = VideoPlaybackRecords(file: historyFile)..refresh();
    expect(reopened.records.map((entry) => entry.title), [second.title, '续播.mp4']);
    expect(reopened.records.last.positionMs, 644000);
    expect(reopened.records.last.castSettings, castSettings);

    final replay = VideoPlaybackRecording(reopened, path);
    replay.start(path, '续播.mp4', positionMs: 644000);
    replay.savePosition(path, 650000);
    recording.savePlayback(path, 645000, (speed: CastPlaybackSpeed.normal, volume: 50));
    history.refresh();
    expect(history.records.first.positionMs, 650000);
    expect(history.records.first.castSettings, castSettings);
    replay.savePosition(path, 0);
    expect(reopened.records.first.positionMs, 0);
    reopened.remove(reopened.records.first);
    replay.savePosition(path, 1000);
    history.refresh();
    expect(history.records, [second]);
  });

  testWidgets('cast manager and playback records keep their source webpage live', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final history = VideoPlaybackRecords(file: historyFile)..record(first);
    addTearDown(history.dispose);
    final messenger = tester.binding.defaultBinaryMessenger;
    const browser = MethodChannel('clear_download/browser');
    final browserCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(browser, (call) async {
      browserCalls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(browser, null));
    final nativeDialogs = <MethodCall>[];
    final view = dispatcher.addDialogView(tester);
    mockDialogWindow(tester, nativeDialogs, view: view);
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => WindowsDialogHost(child: child!),
        home: BrowserHome(
          downloads: null,
          bookmarksFile: File.fromUri(directory.uri.resolve('bookmarks.json')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('新建标签页'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'https://example.test/movie');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    browserCalls.clear();

    await tester.tap(find.byTooltip('投屏管理'));
    await tester.pumpAndSettle();
    final hub = find.text('投屏到电视');
    expect(View.of(tester.element(hub)).viewId, view.viewId);
    await tester.tap(find.text('从播放记录投屏'));
    await tester.pumpAndSettle();
    expect(hub, findsNothing);
    final records = find.text('播放记录');
    expect(View.of(tester.element(records)).viewId, view.viewId);
    expect(find.text(first.title), findsOneWidget);
    await tester.tap(find.text('清空记录'));
    await tester.pumpAndSettle();
    final cancel = find.text('取消');
    expect(View.of(tester.element(cancel)).viewId, view.viewId);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(records, findsNothing);

    await tester.tap(find.byTooltip('播放记录'));
    await tester.pumpAndSettle();
    expect(View.of(tester.element(records)).viewId, view.viewId);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(records, findsNothing);
    final creates = nativeDialogs.where((call) => call.method == 'create');
    expect(creates, hasLength(3));
    expect(creates.map((call) => call.arguments), everyElement(containsPair('tab', 1)));
    expect(nativeDialogs.where((call) => call.method == 'close'), hasLength(3));
    expectPageNotParked(browserCalls);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);

  testWidgets('unhosted playback records stay on their source tab and support delete and clear', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final history = VideoPlaybackRecords(file: historyFile)
      ..record(first)
      ..record(second);
    final messenger = tester.binding.defaultBinaryMessenger;
    const browser = MethodChannel('clear_download/browser');
    final nativeDialogs = <MethodCall>[];
    messenger.setMockMethodCallHandler(browser, (_) async => null);
    mockDialogWindow(tester, nativeDialogs);
    addTearDown(() => messenger.setMockMethodCallHandler(browser, null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => WindowsDialogHost(child: child!),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: File.fromUri(directory.uri.resolve('bookmarks.json')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final transfer = find.byTooltip('文件快传');
    final records = find.byTooltip('播放记录');
    expect(tester.getCenter(transfer).dx, lessThan(tester.getCenter(records).dx));
    await tester.tap(records);
    await tester.pumpAndSettle();
    expect(find.byType(FloatingDialogFrame), findsOneWidget);
    expect(transfer.hitTestable(), findsOneWidget);

    final title = find.text('播放记录');
    final search = find.widgetWithText(TextField, '搜索视频名称或目录');
    final originalPosition = tester.getCenter(title);
    await tester.drag(title, const Offset(85, 45));
    await tester.pumpAndSettle();
    final movedPosition = tester.getCenter(title);
    expect(movedPosition.dx, greaterThan(originalPosition.dx));
    expect(movedPosition.dy, greaterThan(originalPosition.dy));
    await tester.enterText(search, '第二段');
    await tester.pumpAndSettle();
    expect(find.text(first.title), findsNothing);
    await tester.tap(find.byTooltip('新建标签页'));
    await tester.pumpAndSettle();
    expect(title.hitTestable(), findsNothing);
    await tester.tap(find.byKey(const ValueKey(0)).hitTestable());
    await tester.pumpAndSettle();
    expect(title.hitTestable(), findsOneWidget);
    expect(tester.getCenter(title), movedPosition);
    expect(tester.widget<TextField>(search).controller!.text, '第二段');
    await tester.enterText(search, '');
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
    if (Platform.isWindows) {
      expect(nativeDialogs.single.method, 'create');
      expect(nativeDialogs.single.arguments, containsPair('tab', 0));
    } else {
      expect(nativeDialogs, isEmpty);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !(Platform.isWindows || Platform.isLinux));

  testWidgets('search filters video titles and offers playback and casting', (tester) async {
    final preview = (
      id: 'task:preview',
      title: 'Nature 第二段.mp4',
      playedAt: second.playedAt,
      path: null,
      downloadId: 'preview',
      positionMs: 632000,
      castSettings: null,
    );
    VideoPlaybackRecords(file: historyFile)
      ..record(first)
      ..record(preview);
    final messenger = tester.binding.defaultBinaryMessenger;
    const browser = MethodChannel('clear_download/browser');
    messenger.setMockMethodCallHandler(browser, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(browser, null));
    var downloadsMounted = false;
    VideoPlaybackRecord? played;
    VideoPlaybackRecord? cast;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BrowserHome(
            downloads: Builder(
              builder: (_) {
                downloadsMounted = true;
                return const Text('下载任务样本');
              },
            ),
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
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(downloadsMounted, isFalse);
    await tester.tap(find.byTooltip('播放记录'));
    await tester.pumpAndSettle();
    final field = find.widgetWithText(TextField, '搜索视频名称或目录');
    await tester.enterText(field, 'unmatched');
    await tester.pumpAndSettle();
    expect(find.text('未找到匹配的视频'), findsOneWidget);
    await tester.enterText(field, 'NATURE 第二段');
    await tester.pumpAndSettle();
    expect(find.textContaining('播放到 10:32'), findsOneWidget);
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
