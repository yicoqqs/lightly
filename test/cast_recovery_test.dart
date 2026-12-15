import 'dart:convert';
import 'dart:io';

import 'package:clear_download/browser_home.dart';
import 'package:clear_download/cast_preferences.dart';
import 'package:clear_download/cast_recovery.dart';
import 'package:clear_download/cast_server.dart';
import 'package:clear_download/cast_window_dialogs.dart';
import 'package:clear_download/dlna_cast.dart';
import 'package:clear_download/video_playback_records.dart';
import 'package:clear_download/video_playlist.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;
  File file(String name) => File.fromUri(directory.uri.resolve(name));
  late CastRecoveryStore store;
  late VideoPlaybackRecord record;
  late CastRecovery last;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('lightly-restore-cast-');
    store = CastRecoveryStore(file('cast-resume.json'));
    record = (
      id: 'id-1',
      path: file('movie.mp4').path,
      title: 'movie.mp4',
      playedAt: DateTime.now(),
      downloadId: null,
      positionMs: 0,
      castSettings: null,
    );
    last = CastRecovery(
      owner: 'window-1',
      device: '客厅电视',
      title: record.title,
      recordId: record.id,
      recordTime: record.playedAt.microsecondsSinceEpoch,
      positionMs: 632000,
      speed: CastPlaybackSpeed.fast,
      volume: 56,
      mode: VideoPlaylistMode.repeat,
      resolution: CastTranscodeResolution.compatible,
    );
  });
  tearDown(() async {
    await store.flush();
    directory.deleteSync(recursive: true);
  });

  test(
    'restore local media settings only against the same playback record',
    () async {
      await store.save(last, first: true);
      final data = (await CastRecoveryStore(file('cast-resume.json')).read())!;
      final restored = data.resumeRecord([record])!;
      expect(restored.positionMs, 632000);
      expect(restored.castSettings, (
        speed: CastPlaybackSpeed.fast,
        volume: 56,
      ));
      expect(data.mode, VideoPlaylistMode.repeat);
      expect(data.resolution, CastTranscodeResolution.compatible);
      expect(data.resumeRecord([]), isNull);
      expect(
        data.resumeRecord([
          (
            id: record.id,
            title: record.title,
            path: record.path,
            playedAt: record.playedAt.add(const Duration(seconds: 2)),
            downloadId: null,
            positionMs: null,
            castSettings: null,
          ),
        ]),
        isNull,
      );
    },
  );

  test('an old window cannot erase or revive another cast', () async {
    final other = CastRecoveryStore(file('cast-resume.json'));
    await store.save(last, first: true);
    await other.save(
      const CastRecovery(
        owner: 'new',
        device: '电视',
        title: '新视频',
        positionMs: 1200,
        page: 'https://www.douyin.com/video/12345678901?unneeded=123',
      ),
      first: true,
    );
    await store.save(last, first: false);
    await store.forget(last.owner);
    expect((await store.read())!.owner, 'new');
    expect(
      (await store.read())!.page,
      'https://www.douyin.com/video/12345678901',
    );
    await other.forget('new');
    await store.save(last, first: false);
    expect(await store.read(), isNull);
  });

  test('only retain canonical video links or a direct URL digest', () async {
    const video = 'https://example.com/video.mp4?temporary=abc';
    final fingerprint = await CastManager.mediaFingerprint(video);
    final data = CastRecovery(
      owner: 'o',
      device: '电视',
      title: video,
      udn: 'id',
      positionMs: 0,
      fingerprint: fingerprint,
      page: video,
    );
    final serialized = jsonEncode(data.toJson());
    expect(serialized, isNot(contains('example.com')));
    expect(serialized, isNot(contains('temporary')));
    expect(CastRecovery.decode(serialized)?.fingerprint, fingerprint);
    expect(
      CastRecovery.publicPage(
        'https://www.bilibili.com/video/BV1ABcDeFgHi?p=3&extra=1',
      ),
      'https://www.bilibili.com/video/BV1ABcDeFgHi?p=3',
    );
    expect(
      CastRecovery.publicPage('https://www.douyin.com/?recommend=1'),
      isNull,
    );
    expect(CastRecovery.decode('{"owner":true}'), isNull);
    expect(CastRecovery.decode('{"owner":"test","position":-1}'), isNull);
    expect(CastRecovery.decode('{"owner":'), isNull);
    await CastRecoveryStore(null).save(data, first: true);
    expect(file('cast-resume.json').existsSync(), isFalse);
  });

  Future<void> waitFor(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 120 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
    await tester.pumpAndSettle();
  }

  for (final startup in [true, false]) {
    testWidgets(
      'cold start recovery needs confirmation, startup hint $startup',
      (tester) async {
        final prefs = CastPreferences.memory();
        await prefs.setEnabled(CastOption.checkOnStartup, startup);
        final history = VideoPlaybackRecords(
          file: file('video-playback-records.json'),
        );
        history.record(record);
        history.dispose();
        await tester.runAsync(() => store.save(last, first: true));
        const browser = MethodChannel('clear_download/browser');
        final messenger = tester.binding.defaultBinaryMessenger;
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(browser, (call) async {
          calls.add(call);
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(browser, null));
        await tester.binding.setSurfaceSize(const Size(1080, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            home: BrowserHome(
              downloads: const SizedBox.shrink(),
              bookmarksFile: file('bookmarks.json'),
              castPreferences: prefs,
            ),
          ),
        );
        await waitFor(
          tester,
          () =>
              find.byTooltip('继续上次投屏').evaluate().isNotEmpty ||
              find.byType(CastHubDialog).evaluate().isNotEmpty,
        );
        expect(
          find.byType(CastHubDialog),
          startup ? findsOneWidget : findsNothing,
        );
        if (startup) {
          expect(find.text('上次投屏未结束'), findsOneWidget);
          expect(find.textContaining('10:32'), findsOneWidget);
          await tester.tap(find.text('稍后'));
          await tester.pumpAndSettle();
        }
        expect(file('cast-resume.json').existsSync(), isTrue);
        await tester.tap(find.byTooltip('继续上次投屏'));
        await tester.pumpAndSettle();
        expect(find.text('继续投屏'), findsOneWidget);
        expect(find.textContaining('1.5×'), findsOneWidget);
        expect(find.textContaining('音量 56%'), findsOneWidget);
        await tester.tap(find.text('忽略这次投屏'));
        await waitFor(tester, () => !file('cast-resume.json').existsSync());
        expect(find.byTooltip('投屏管理'), findsOneWidget);
        expect(CastManager.instance.session, isNull);
        expect(calls.where((c) => c.method == 'castWindowState'), isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
        prefs.dispose();
      },
      skip: !Platform.isWindows,
    );
  }
}
