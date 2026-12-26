import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:clear_download/cast_dialog.dart';
import 'package:clear_download/cast_server.dart'
    show CastTranscode, CastTranscodeResolution;
import 'package:clear_download/cast_video_format.dart';
import 'package:clear_download/dlna_cast.dart';
import 'package:clear_download/floating_dialog.dart';
import 'package:clear_download/video_playlist.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _RemoteSession extends Fake implements CastSession {
  @override
  CastHdr? sourceHdr;
  @override
  CastHdrMode hdrMode = CastHdrMode.auto;
  @override
  Future<void> setHdrMode(CastHdrMode mode) async {
    hdrMode = mode;
    changes.notifyListeners();
  }

  _RemoteSession(
    this.playlist, {
    this.webMode,
    this.hasVolume = false,
    this.isDownloadPreview = false,
  });

  @override
  final bool isDownloadPreview;
  @override
  bool previewBuffering = false;
  @override
  bool previewInterrupted = false;
  @override
  final VideoPlaylist? playlist;
  final changes = ChangeNotifier();

  @override
  late final device = CastDevice(
    name: '测试电视',
    model: '',
    manufacturer: '',
    location: Uri.http('localhost', '/description'),
    controlUrl: Uri.http('localhost', '/control'),
    serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
    renderingControlUrl: hasVolume ? Uri.http('localhost', '/volume') : null,
  );
  final bool hasVolume;
  int transportReads = 0;
  int positionReads = 0;
  int volumeReads = 0;
  Completer<void>? pendingVolume;
  Completer<void>? pendingResume;
  int? sentVolume;

  @override
  Future<void> setVolume(int level) async {
    sentVolume = level;
    await pendingVolume?.future;
  }

  @override
  Future<int?> getVolume() async {
    volumeReads++;
    return 56;
  }

  @override
  bool active = true;
  @override
  bool get switching => false;
  @override
  String? pendingEpisodeTitle;
  @override
  bool reachedEnd = false;
  @override
  String? get playlistError => null;
  @override
  String? get restoreWarning => null;
  @override
  bool get restoringSettings => false;
  @override
  String get title => playlist?.items[playlist!.currentIndex].name ?? '测试网页视频';
  @override
  Duration? cachedSourcePosition;
  @override
  String get mediaUrl => 'http://localhost/${playlist?.currentIndex ?? 0}';
  @override
  String get media => isDownloadPreview
      ? 'http://127.0.0.1:8000/preview/http-ab-12/${'a' * 64}'
      : playlist?.items[playlist!.currentIndex].path ?? 'https://example.test/video.mp4';
  @override
  WebCastMode? webMode;
  @override
  bool get canDirectCast => webMode != null;
  @override
  bool get canSetPlaybackSpeed =>
      webMode == null && (isDownloadPreview || playlist != null);
  @override
  CastPlaybackSpeed playbackSpeed = CastPlaybackSpeed.normal;
  @override
  bool usesSoftwareSpeed = false;
  @override
  bool get transcodesAudioOnly => false;
  @override
  bool get transcodesVideo => usesSoftwareSpeed;
  @override
  double? transcodeSpeed;
  @override
  CastTranscode? get streamTranscode => transcodesVideo
      ? CastTranscode(
          start: Duration.zero,
          rate: playbackSpeed.rate,
          resolution: transcodeResolution,
          sourceFrameRate: 30000 / 1001,
        )
      : null;
  Duration? lastSeek;
  Completer<CastPositionInfo>? nextPosition;
  Completer<String>? nextTransport;
  Completer<Duration?>? nextSeek;
  final seeks = <Duration>[];
  bool paused = false;
  bool online = true;
  bool positionAvailable = true;
  String? transportOverride;
  bool estimatedPosition = false;
  @override
  CastTranscodeResolution transcodeResolution =
      CastTranscodeResolution.source;
  int formatReads = 0;
  Future<CastVideoFormat?> _videoFormat = Future.value((
    width: 1920,
    height: 1080,
    fps: 29.97,
    bitrate: 4500000.0,
    totalBitrate: false,
    duration: const Duration(minutes: 1),
  ));

  final retryFormat = Completer<CastVideoFormat?>();
  @override
  Future<CastVideoFormat?> get videoFormat {
    formatReads++;
    return _videoFormat;
  }

  @override
  void retryVideoFormat() {
    _videoFormat = retryFormat.future;
  }

  @override
  Future<void> setWebMode(WebCastMode mode) async {
    webMode = mode;
    changes.notifyListeners();
  }

  @override
  Future<void> setPlaybackSpeed(CastPlaybackSpeed speed) async {
    usesSoftwareSpeed = speed == CastPlaybackSpeed.doubleSpeed;
    playbackSpeed = speed;
    changes.notifyListeners();
  }

  @override
  Future<void> setTranscodeResolution(
    CastTranscodeResolution resolution,
  ) async {
    transcodeResolution = resolution;
    changes.notifyListeners();
  }

  @override
  void addListener(VoidCallback listener) => changes.addListener(listener);
  @override
  void removeListener(VoidCallback listener) =>
      changes.removeListener(listener);
  @override
  Future<void> refreshPlaylist() async {}
  @override
  Future<String> transportState() async {
    transportReads++;
    final pending = nextTransport;
    nextTransport = null;
    if (pending != null) return pending.future;
    if (!online) throw StateError('offline');
    return transportOverride ?? (paused ? 'PAUSED_PLAYBACK' : 'PLAYING');
  }
  @override
  Future<void> pause() async {
    paused = true;
  }

  @override
  Future<void> resume() async {
    await pendingResume?.future;
    paused = false;
  }

  @override
  Future<CastPositionInfo> positionInfo() async {
    positionReads++;
    final deferred = nextPosition;
    nextPosition = null;
    if (deferred != null) return deferred.future;
    if (!positionAvailable) throw StateError('position unavailable');
    return (
      position: lastSeek ??
          (usesSoftwareSpeed ? const Duration(seconds: 26) : Duration.zero),
      duration: const Duration(minutes: 1),
      televisionPosition: const Duration(seconds: 3),
      televisionDuration: const Duration(seconds: 20),
      estimated: estimatedPosition,
    );
  }

  @override
  Future<Duration?> seek(Duration position) async {
    seeks.add(position);
    final deferred = nextSeek;
    nextSeek = null;
    final result = deferred == null ? position : await deferred.future;
    lastSeek = result ?? lastSeek;
    if (result != null) previewInterrupted = false;
    return result;
  }

  @override
  void setPlaylistMode(VideoPlaylistMode mode) {
    playlist!.setMode(mode);
    changes.notifyListeners();
  }

  @override
  Future<void> playPlaylistItem(int index) async {
    playlist!.currentIndex = index;
    changes.notifyListeners();
  }
}

Future<VideoPlaylist> _twoEpisodes(WidgetTester tester) async {
  final directory = Directory.systemTemp.createTempSync('cast-remote-');
  addTearDown(() => directory.deleteSync(recursive: true));
  final first = File.fromUri(directory.uri.resolve('第1集.mp4'))..createSync();
  File.fromUri(directory.uri.resolve('第2集.mp4')).createSync();
  final playlist = await tester.runAsync(() => VideoPlaylist.load(first.path));
  return playlist!;
}

void main() {
  testWidgets('HDR menu only appears for HDR content', (tester) async {
    final session = _RemoteSession(await _twoEpisodes(tester));
    addTearDown(session.changes.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: CastRemotePage(session: session, onStop: () async {}),
    )));
    await tester.pumpAndSettle();
    expect(find.byTooltip('HDR 模式'), findsNothing);
    session.sourceHdr = CastHdr.pq;
    session.changes.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('HDR 模式'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    expect(find.descendant(
      of: find.widgetWithText(PopupMenuItem<CastHdrMode>, '自动'),
      matching: find.byIcon(Icons.check_rounded),
    ), findsOneWidget);
    await tester.tap(find.widgetWithText(PopupMenuItem<CastHdrMode>, 'HDR 转 SDR'));
    await tester.pumpAndSettle();
    expect(session.hdrMode, CastHdrMode.sdr);
  });

  testWidgets('Dolby Vision exposes HDR controls alongside speed and resolution', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final session = _RemoteSession(await _twoEpisodes(tester))
      ..sourceHdr = CastHdr.dolbyVision5;
    addTearDown(session.changes.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: CastRemotePage(session: session, onStop: () async {}),
    )));
    await tester.pumpAndSettle();
    expect(find.byTooltip('调整投屏倍速'), findsOneWidget);
    expect(find.byTooltip('调整转码分辨率'), findsOneWidget);
    await tester.tap(find.text('HDR 自动'));
    await tester.pumpAndSettle();
    expect(find.text('原生 HDR'), findsOneWidget);
    await tester.tap(find.text('HDR 转 SDR'));
    await tester.pumpAndSettle();
    expect(session.hdrMode, CastHdrMode.sdr);
  });

  testWidgets('download previews expose controls when HDR is detected late', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final session = _RemoteSession(null, isDownloadPreview: true)
      .._videoFormat = Future.value(null);
    addTearDown(session.changes.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: CastRemotePage(session: session, onStop: () async {}),
    )));
    await tester.pumpAndSettle();
    expect(find.text('边下边看 · 播放中'), findsOneWidget);
    expect(find.byTooltip('调整投屏倍速'), findsOneWidget);
    expect(find.byTooltip('调整转码分辨率'), findsOneWidget);
    expect(find.byTooltip('HDR 模式'), findsNothing);
    expect(find.text('预览参数暂不可用，请稍后重试'), findsOneWidget);

    await tester.tap(find.text('重新读取'));
    await tester.pump();
    session.retryFormat.complete((
      width: 3840, height: 1608, fps: 24.0, bitrate: 26770000.0,
      totalBitrate: true, duration: const Duration(minutes: 1),
    ));
    session.sourceHdr = CastHdr.pq;
    session.changes.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('分辨率 3840 × 1608'), findsOneWidget);
    await tester.tap(find.byTooltip('HDR 模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PopupMenuItem<CastHdrMode>, 'HDR 转 SDR'));
    await tester.pumpAndSettle();
    expect(session.hdrMode, CastHdrMode.sdr);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a stalled preview retries at the source position, even after a failed seek', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(300, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final session = _RemoteSession(null, isDownloadPreview: true)
      ..previewBuffering = true
      ..positionAvailable = false;
    addTearDown(session.changes.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: CastRemotePage(session: session, onStop: () async {}),
    )));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('边下边看 · 等待下载数据…'), findsOneWidget);
    expect(find.text('电视未返回进度，正在重试'), findsNothing);
    expect(find.text('重试状态'), findsNothing);

    const source = Duration(seconds: 23);
    final seek = Completer<Duration?>();
    session
      ..previewBuffering = false
      ..previewInterrupted = true
      ..cachedSourcePosition = source
      ..positionAvailable = true // The TV has reset its own clock to zero.
      ..nextSeek = seek;
    session.changes.notifyListeners();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('边下边看 · 预览已中断'), findsOneWidget);
    expect(find.text('0:23 / 1:00'), findsOneWidget);
    await tester.tap(find.text('从当前进度重试'));
    await tester.pumpAndSettle();
    expect(session.seeks, [source]);
    expect(find.text('正在跳转到 0:23 · 等待下载数据…'), findsOneWidget);
    expect(find.text('从当前进度重试'), findsNothing);

    seek.completeError(StateError('timeout'));
    await tester.pumpAndSettle();
    expect(find.text('无法调整投屏进度，请检查下载进度后重试'), findsOneWidget);
    expect(find.text('从当前进度重试'), findsNothing);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(session.seeks, [source, source]);
    expect(find.text('边下边看 · 播放中'), findsOneWidget);

    // Space must restart a broken stream even if the TV is still buffering.
    const resumed = Duration(seconds: 30);
    session
      ..previewInterrupted = true
      ..transportOverride = 'TRANSITIONING'
      ..cachedSourcePosition = resumed;
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(session.seeks, [source, source, resumed]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Stop does not wait for a pending volume adjustment', (tester) async {
    final volume = Completer<void>();
    final session = _RemoteSession(null, hasVolume: true)..pendingVolume = volume;
    addTearDown(session.changes.dispose);
    var stops = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CastRemotePage(
          session: session,
          onStop: () async {
            stops++;
            session.active = false;
            session.changes.notifyListeners();
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final slider = find.byWidgetPredicate((w) => w is Slider && w.max == 100);
    await tester.ensureVisible(slider);
    await tester.tapAt(tester.getCenter(slider) + const Offset(35, 0));
    await tester.pump();
    expect(session.sentVolume, isNotNull);
    expect(find.text('正在调整电视音量…'), findsOneWidget);
    await tester.tap(find.text('停止投屏'));
    await tester.pump();
    expect(stops, 1);
    expect(volume.isCompleted, isFalse);
    volume.completeError(StateError('late error'));
    await tester.pumpAndSettle();
    expect(stops, 1);
    expect(find.text('投屏已结束'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Stop still waits for an outstanding Play request', (tester) async {
    final play = Completer<void>();
    final session = _RemoteSession(null)
      ..paused = true
      ..pendingResume = play;
    addTearDown(session.changes.dispose);
    var stops = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CastRemotePage(
          session: session,
          onStop: () async {
            stops++;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.tap(find.text('停止投屏'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(stops, 0);
    play.complete();
    await tester.pumpAndSettle();
    expect(session.paused, isFalse);
    expect(stops, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('remote distinguishes encoder speed from playback and missing progress', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final session = _RemoteSession(null)
      ..usesSoftwareSpeed = true
      ..playbackSpeed = CastPlaybackSpeed.doubleSpeed;
    addTearDown(session.changes.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CastRemotePage(session: session, onStop: () async {})),
    ));
    await tester.pumpAndSettle();
    Future<void> poll() async {
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
    }
    expect(find.textContaining('转码速度'), findsNothing);
    session.transcodeSpeed = 0.87;
    await poll();
    expect(find.text('转码速度 0.87×'), findsOneWidget);
    session.paused = true;
    await poll();
    expect(find.textContaining('转码速度'), findsNothing);
    session
      ..paused = false
      ..transcodeSpeed = null
      ..positionAvailable = false;
    await poll();
    await poll();
    expect(find.textContaining('转码速度'), findsNothing);
    expect(find.text('电视未返回进度，正在重试'), findsOneWidget);
    expect(find.text('电视暂未响应'), findsNothing);
    session.online = false;
    await poll();
    await poll();
    expect(find.text('电视暂未响应'), findsOneWidget);
    expect(find.textContaining('同一局域网'), findsOneWidget);
    session
      ..online = true
      ..positionAvailable = true;
    await tester.tap(find.text('重试状态'));
    await tester.pumpAndSettle();
    expect(find.text('正在投屏 · 播放中'), findsOneWidget);
    expect(find.textContaining('同一局域网'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('polls share a pending read and expire 400 ms after it completes', (
    tester,
  ) async {
    final response = Completer<String>();
    final session = _RemoteSession(null)..nextTransport = response;
    addTearDown(session.changes.dispose);
    final first = session.pollTransport();
    await tester.pump(const Duration(seconds: 1));
    final second = session.pollTransport();
    expect(session.transportReads, 1);
    response.complete('PLAYING');
    expect(await Future.wait([first, second]), ['PLAYING', 'PLAYING']);

    session.paused = true;
    await tester.pump(const Duration(milliseconds: 399));
    expect(await session.pollTransport(), 'PLAYING');
    expect(session.transportReads, 1);
    await tester.pump(const Duration(milliseconds: 2));
    expect(await session.pollTransport(), 'PAUSED_PLAYBACK');
    expect(session.transportReads, 2);
  });

  testWidgets('invalidating a poll refreshes all readings despite a late response', (
    tester,
  ) async {
    final response = Completer<CastPositionInfo>();
    final session = _RemoteSession(null, hasVolume: true)..nextPosition = response;
    addTearDown(session.changes.dispose);
    final oldPosition = session.pollPosition();
    expect(await session.pollTransport(), 'PLAYING');
    expect(await session.pollVolume(), 56);
    expect(await session.pollVolume(), 56);
    expect(session.volumeReads, 1);

    const target = Duration(seconds: 20);
    session
      ..lastSeek = target
      ..paused = true
      ..invalidatePoll();
    final current = await session.pollPosition();
    expect(current.position, target);
    expect(await session.pollTransport(), 'PAUSED_PLAYBACK');
    expect(await session.pollVolume(), 56);
    response.complete((
      position: Duration.zero,
      duration: const Duration(minutes: 1),
      televisionPosition: null,
      televisionDuration: null,
      estimated: false,
    ));
    expect((await oldPosition).position, Duration.zero);
    expect((await session.pollPosition()).position, target);
    expect(session.positionReads, 2);
    expect(session.transportReads, 2);
    expect(session.volumeReads, 2);
  });

  for (final size in const [Size(800, 600), Size(1000, 600), Size(260, 480)]) {
    testWidgets(
      'remote keeps stop visible and actionable at ${size.width} × ${size.height}',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final session = _RemoteSession(await _twoEpisodes(tester), hasVolume: true)
          ..usesSoftwareSpeed = true
          ..playbackSpeed = CastPlaybackSpeed.doubleSpeed;
        addTearDown(session.changes.dispose);
        var stops = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              appBar: AppBar(title: const Text('投屏遥控')),
              body: MediaQuery(
                data: MediaQueryData(
                  size: size,
                  textScaler: TextScaler.linear(size.width < 300 ? 1.3 : 1),
                ),
                child: CastRemotePage(
                  session: session,
                  onStop: () async {
                    stops++;
                    session.active = false;
                    session.changes.notifyListeners();
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('56%'), findsOneWidget);
        final stop = find.ancestor(
          of: find.text('停止投屏'),
          matching: find.bySubtype<FilledButton>(),
        );
        expect(stop.hitTestable(), findsOneWidget);
        final button = tester.getRect(stop);
        final remote = tester.getRect(find.byType(CastRemotePage));
        expect(button.intersect(remote), button);
        final details = find.text('投屏详情');
        if (size.width == 1000) {
          expect(tester.getRect(details).left, greaterThan(button.right));
          expect(find.text('分辨率 1920 × 1080'), findsOneWidget);
          expect(find.textContaining('播放列表 · 1/2').hitTestable(), findsOneWidget);
        } else {
          expect(find.text('分辨率 1920 × 1080'), findsNothing);
          expect(session.formatReads, 0);
          await tester.ensureVisible(details);
          await tester.pumpAndSettle();
          await tester.tap(details);
          await tester.pumpAndSettle();
          expect(find.text('分辨率 1920 × 1080'), findsOneWidget);
          expect(tester.getRect(stop), button);
        }
        await tester.tap(stop);
        await tester.pumpAndSettle();
        expect(stops, 1);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('source detail retry restores metrics without moving playback', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final session = _RemoteSession(null).._videoFormat = Future.value(null);
    addTearDown(session.changes.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CastRemotePage(session: session, onStop: () async {})),
    ));
    await tester.pumpAndSettle();
    expect(find.text('暂时无法读取视频参数'), findsOneWidget);
    expect(find.text('分辨率 暂不可用'), findsNothing);
    await tester.tap(find.text('重新读取'));
    await tester.pump();
    expect(find.text('正在读取源视频信息…'), findsOneWidget);
    expect(find.text('重新读取'), findsNothing);
    session.retryFormat.complete((
      width: 3840, height: 2160, fps: 59.94006, bitrate: 9894436.0,
      totalBitrate: true, duration: const Duration(seconds: 5417),
    ));
    await tester.pumpAndSettle();
    expect(find.text('分辨率 3840 × 2160'), findsOneWidget);
    expect(find.text('帧率 59.94 fps'), findsOneWidget);
    expect(find.text('总码率 9.89 Mbps'), findsOneWidget);
    expect(session.seeks, isEmpty);
    expect(session.paused, isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('hidden remote stops polling and ignores playback keys', (tester) async {
    final session = _RemoteSession(null);
    addTearDown(session.changes.dispose);
    final selected = ValueNotifier(false);
    addTearDown(selected.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: selected,
            builder: (_, visible, _) => Offstage(
              offstage: !visible,
              child: CastRemotePage(
                session: session,
                isSelected: visible,
                onStop: () async {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect((session.transportReads, session.positionReads), (0, 0));
    expect(session.formatReads, 0);
    selected.value = true;
    // Check the selection callback before the next periodic refresh.
    await tester.pump();
    await tester.pump();
    expect((session.transportReads, session.positionReads), (1, 1));

    selected.value = false;
    await tester.pumpAndSettle();
    session.changes.notifyListeners();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(seconds: 5));
    expect(session.paused, isFalse);
    expect(session.seeks, isEmpty);
    expect((session.transportReads, session.positionReads), (1, 1));

    selected.value = true;
    await tester.pump();
    await tester.pump();
    expect((session.transportReads, session.positionReads), (2, 2));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(session.seeks, [const Duration(seconds: 5)]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'cast playlist selects episodes and applies the remote playback mode',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final playlist = await _twoEpisodes(tester);
      final session = _RemoteSession(playlist);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(
            body: CastRemotePage(session: session, onStop: () async {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('分辨率 1920 × 1080'), findsNothing);
      expect(find.text('下一集 · 第2集.mp4'), findsOneWidget);
      expect(find.text('直连'), findsNothing);
      expect(find.text('原分辨率'), findsOneWidget);
      await tester.tap(find.text('原分辨率'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(
          PopupMenuItem<CastTranscodeResolution>,
          '兼容模式（最高 720p）',
        ),
      );
      await tester.pumpAndSettle();
      expect(session.transcodeResolution, CastTranscodeResolution.compatible);
      expect(find.text('兼容 720p'), findsOneWidget);
      await tester.tap(find.text('倍速 1×'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(PopupMenuItem<CastPlaybackSpeed>, '1.5×'),
      );
      await tester.pumpAndSettle();
      expect(session.playbackSpeed, CastPlaybackSpeed.fast);
      expect(find.text('倍速 1.5×'), findsOneWidget);
      await tester.tap(find.text('倍速 1.5×'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(PopupMenuItem<CastPlaybackSpeed>, '2×'),
      );
      await tester.pumpAndSettle();
      expect(find.text('倍速 2×'), findsOneWidget);
      expect(find.text('电脑实时转码'), findsOneWidget);
      expect(find.text('原片进度'), findsOneWidget);
      expect(find.text('0:26 / 1:00'), findsOneWidget);
      expect(find.text('电视计时 0:03 / 0:20'), findsNothing);
      final details = find.text('投屏详情');
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(find.text('源视频'), findsOneWidget);
      expect(find.text('分辨率 1920 × 1080'), findsOneWidget);
      expect(find.text('帧率 29.97 fps'), findsOneWidget);
      expect(find.text('码率 4.5 Mbps'), findsOneWidget);
      expect(find.text('推送输出'), findsOneWidget);
      expect(find.text('最高 1280 × 720，保持比例 · 30 fps'), findsOneWidget);
      expect(find.text('电视计时 0:03 / 0:20'), findsOneWidget);
      await session.setTranscodeResolution(CastTranscodeResolution.source);
      await tester.pumpAndSettle();
      expect(find.text('保留源分辨率 · 29.97 fps'), findsOneWidget);
      await tester.tap(details);
      await tester.pumpAndSettle();
      await tester.tapAt(tester.getCenter(find.byType(Slider)));
      await tester.pumpAndSettle();
      expect(session.lastSeek!.inMilliseconds, closeTo(30000, 100));
      await tester.drag(find.byType(Slider), const Offset(48, 0));
      await tester.pumpAndSettle();
      final scrubbed = session.lastSeek!;
      expect(scrubbed.inSeconds, inInclusiveRange(34, 49));
      await tester.tap(find.byTooltip('快进 10 秒（→ 快进 5 秒）'));
      await tester.pumpAndSettle();
      expect(session.lastSeek, scrubbed + const Duration(seconds: 10));
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (widget) => widget is IconButton && widget.tooltip == '上一集',
              ),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('播放列表 · 1/2 · 顺序播放'));
      await tester.pumpAndSettle();
      expect(find.byType(FloatingDialogFrame), findsOneWidget);
      expect(find.text('顺序播放'), findsOneWidget);
      expect(find.text('随机播放'), findsOneWidget);
      await tester.tap(find.text('循环播放'));
      expect(playlist.mode, VideoPlaylistMode.repeat);
      await tester.tap(find.widgetWithText(ListTile, '第2集.mp4'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, '第2集.mp4'))
            .selected,
        isTrue,
      );
      await tester.tap(find.byTooltip('关闭播放列表'));
      await tester.pumpAndSettle();
      expect(find.text('播放列表 · 2/2 · 循环播放'), findsOneWidget);
      expect(find.text('下一集 · 第1集.mp4'), findsOneWidget);
      await tester.tap(find.byTooltip('下一集'));
      await tester.pumpAndSettle();
      expect(find.text('播放列表 · 1/2 · 循环播放'), findsOneWidget);
      await tester.binding.setSurfaceSize(const Size(260, 760));
      await tester.pumpAndSettle();
      expect(find.byTooltip('下一集').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      session.changes.dispose();
    },
  );

  testWidgets('remote shortcuts control playback while the remote has focus', (
    tester,
  ) async {
    final session = _RemoteSession(null);
    final selected = ValueNotifier(true);
    addTearDown(selected.dispose);
    addTearDown(session.changes.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            const TextField(),
            Expanded(
              child: ValueListenableBuilder(
                valueListenable: selected,
                builder: (context, isSelected, child) => CastRemotePage(
                  session: session,
                  onStop: () async {},
                  isSelected: isSelected,
                ),
              ),
            ),
          ],
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(session.paused, isTrue);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(session.paused, isTrue);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(session.paused, isFalse);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(session.lastSeek, const Duration(seconds: 5));
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(session.lastSeek, const Duration(seconds: 10));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(session.lastSeek, const Duration(seconds: 5));

    await tester.tap(find.byType(Slider));
    await tester.pumpAndSettle();
    final sliderPosition = session.lastSeek!;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(session.lastSeek, sliderPosition - const Duration(seconds: 5));

    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    final lastSeek = session.lastSeek;
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(session.paused, isFalse);
    expect(session.lastSeek, lastSeek);

    selected.value = false;
    await tester.pumpAndSettle();
    selected.value = true;
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(session.paused, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('remote reports commands and retries the same seek in a narrow tab', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(300, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final session = _RemoteSession(null)
      ..usesSoftwareSpeed = true
      ..estimatedPosition = true;
    addTearDown(session.changes.dispose);
    var didStop = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CastRemotePage(
          session: session,
          onStop: () async {
            didStop = true;
            session.active = false;
            session.changes.notifyListeners();
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('≈ 0:26 / 1:00'), findsOneWidget);
    expect(find.text('转码流计时（估算） 0:03 / 0:20'), findsNothing);
    expect(find.text('空格 播放/暂停 · ← / → 跳转 5 秒'), findsOneWidget);
    final request = Completer<Duration?>();
    session.nextSeek = request;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(find.text('正在跳转到 0:31…'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    expect(session.seeks, [const Duration(seconds: 31)]);
    request.completeError(StateError('timeout'));
    await tester.pumpAndSettle();
    expect(find.text('无法调整投屏进度，请重试'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(session.seeks, List.filled(2, const Duration(seconds: 31)));
    expect(find.text('≈ 0:31 / 1:00'), findsOneWidget);

    session.transportOverride = 'TRANSITIONING';
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('正在缓冲…'), findsOneWidget);
    session.positionAvailable = false;
    for (var i = 0; i < 2; i++) {
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
    }
    expect(find.text('正在缓冲…'), findsOneWidget);
    expect(find.text('电视暂未响应'), findsNothing);

    session.online = false;
    for (var i = 0; i < 2; i++) {
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
    }
    expect(find.text('电视暂未响应'), findsOneWidget);
    final pendingTransport = Completer<String>();
    session.nextTransport = pendingTransport;
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('重试状态'));
    await tester.pumpAndSettle();
    expect(find.text('正在重新查询电视状态…'), findsOneWidget);
    session.online = true;
    session.positionAvailable = true;
    session.transportOverride = null;
    pendingTransport.complete('PLAYING');
    await tester.pumpAndSettle();
    expect(find.text('正在投屏 · 播放中'), findsOneWidget);

    final last = Completer<Duration?>();
    session.nextSeek = last;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    final stop = find.text('停止投屏');
    await tester.ensureVisible(stop);
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(find.text('正在停止投屏…'), findsOneWidget);
    expect(didStop, isFalse);
    last.complete(null);
    await tester.pumpAndSettle();
    expect(didStop, isTrue);
    expect(find.text('投屏已结束'), findsOneWidget);
    expect(find.text('无法调整投屏进度，请重试'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a requested stop survives closing the remote during a seek', (
    tester,
  ) async {
    final session = _RemoteSession(null);
    addTearDown(session.changes.dispose);
    var stopCount = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CastRemotePage(
          session: session,
          onStop: () async {
            stopCount++;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final seek = Completer<Duration?>();
    session.nextSeek = seek;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    final stop = find.text('停止投屏');
    await tester.ensureVisible(stop);
    await tester.tap(stop);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(stopCount, 0);
    seek.complete(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(stopCount, 1);
  });

  testWidgets('a delayed remote poll cannot undo a completed seek', (tester) async {
    final session = _RemoteSession(null)
      ..playbackSpeed = CastPlaybackSpeed.doubleSpeed
      ..usesSoftwareSpeed = true;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CastRemotePage(session: session, onStop: () async {})),
    ));
    await tester.pumpAndSettle();
    final slider = find.byType(Slider);
    expect(tester.widget<Slider>(slider).value, 26000);

    final stale = Completer<CastPositionInfo>();
    session.nextPosition = stale;
    await tester.pump(const Duration(seconds: 1));
    expect(session.nextPosition, isNull);
    await tester.drag(slider, const Offset(50, 0));
    await tester.pumpAndSettle();
    final selected = session.lastSeek!.inMilliseconds.toDouble();
    expect(selected, greaterThan(26000));
    expect(tester.widget<Slider>(slider).value, selected);

    stale.complete((
      position: const Duration(seconds: 26),
      duration: const Duration(minutes: 1),
      televisionPosition: const Duration(seconds: 3),
      televisionDuration: const Duration(seconds: 20),
      estimated: false,
    ));
    await tester.pump();
    expect(tester.widget<Slider>(slider).value, selected);
    await tester.pumpWidget(const SizedBox.shrink());
    session.changes.dispose();
  });

  testWidgets('hover previews the source time without seeking', (tester) async {
    final session = _RemoteSession(null)
      ..playbackSpeed = CastPlaybackSpeed.doubleSpeed
      ..usesSoftwareSpeed = true;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CastRemotePage(session: session, onStop: () async {})),
    ));
    await tester.pumpAndSettle();
    final slider = find.byType(Slider);
    final bounds = tester.getRect(slider);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: bounds.center);
    await tester.pumpAndSettle();
    expect(find.text('0:30'), findsOneWidget);

    final trackWidth = bounds.width - 48;
    await mouse.moveTo(bounds.center - Offset(trackWidth / 4, 0));
    await tester.pumpAndSettle();
    expect(find.text('0:15'), findsOneWidget);
    expect(find.text('0:30'), findsNothing);
    expect(tester.widget<Slider>(slider).value, 26000);
    expect(session.lastSeek, isNull);

    await mouse.moveTo(bounds.bottomCenter + const Offset(0, 15));
    await tester.pumpAndSettle();
    expect(find.text('0:15'), findsNothing);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
    session.changes.dispose();
  });

  testWidgets('web cast offers original and direct playback', (tester) async {
    final session = _RemoteSession(null, webMode: WebCastMode.original);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CastRemotePage(session: session, onStop: () async {})),
    ));
    await tester.pumpAndSettle();
    expect(find.text('电脑转发原始视频'), findsOneWidget);
    expect(find.byTooltip('调整投屏倍速'), findsNothing);
    expect(find.byTooltip('调整转码分辨率'), findsNothing);
    await tester.tap(find.text('直连'));
    await tester.pumpAndSettle();
    expect(session.webMode, WebCastMode.direct);
    expect(find.text('电视直接读取视频源'), findsOneWidget);
    await tester.tap(find.text('原画'));
    await tester.pumpAndSettle();
    expect(session.webMode, WebCastMode.original);
    await tester.pumpWidget(const SizedBox.shrink());
    session.changes.dispose();
  });
}
