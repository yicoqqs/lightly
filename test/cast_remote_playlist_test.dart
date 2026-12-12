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
  _RemoteSession(this.playlist, {this.webMode});

  @override
  final VideoPlaylist? playlist;
  final changes = ChangeNotifier();

  @override
  final device = CastDevice(
    name: '测试电视',
    model: '',
    manufacturer: '',
    location: Uri.http('localhost', '/description'),
    controlUrl: Uri.http('localhost', '/control'),
    serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
  );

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
  String get title => playlist?.items[playlist!.currentIndex].name ?? '测试网页视频';
  @override
  Duration? cachedSourcePosition;
  @override
  String get mediaUrl => 'http://localhost/${playlist?.currentIndex ?? 0}';
  @override
  String get media => playlist?.items[playlist!.currentIndex].path ?? 'https://example.test/video.mp4';
  @override
  WebCastMode? webMode;
  @override
  bool get canDirectCast => webMode != null;
  @override
  bool get canSetPlaybackSpeed => playlist != null && webMode == null;
  @override
  CastPlaybackSpeed playbackSpeed = CastPlaybackSpeed.normal;
  @override
  bool usesSoftwareSpeed = false;
  @override
  bool get transcodesAudioOnly => false;
  @override
  bool get transcodesVideo => usesSoftwareSpeed;
  @override
  CastTranscode? get streamTranscode => transcodesVideo
      ? CastTranscode(
          start: Duration.zero,
          rate: playbackSpeed.rate,
          resolution: transcodeResolution,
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
  @override
  final Future<CastVideoFormat?> videoFormat = Future.value((
    width: 1920,
    height: 1080,
    fps: 29.97,
    bitrate: 4500000.0,
    totalBitrate: false,
    duration: const Duration(minutes: 1),
  ));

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
    paused = false;
  }

  @override
  Future<CastPositionInfo> positionInfo() async {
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

void main() {
  testWidgets(
    'cast playlist selects episodes and applies the remote playback mode',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final directory = Directory.systemTemp.createTempSync('cast-remote-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final first = File.fromUri(directory.uri.resolve('第1集.mp4'))
        ..createSync();
      File.fromUri(directory.uri.resolve('第2集.mp4')).createSync();
      final playlist = await tester.runAsync(
        () => VideoPlaylist.load(first.path),
      );
      final session = _RemoteSession(playlist!);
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
          CheckedPopupMenuItem<CastTranscodeResolution>,
          '兼容模式（最高 720p）',
        ),
      );
      await tester.pumpAndSettle();
      expect(session.transcodeResolution, CastTranscodeResolution.compatible);
      expect(find.text('兼容 720p'), findsOneWidget);
      await tester.tap(find.text('倍速 1×'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<CastPlaybackSpeed>, '1.5×'),
      );
      await tester.pumpAndSettle();
      expect(session.playbackSpeed, CastPlaybackSpeed.fast);
      expect(find.text('倍速 1.5×'), findsOneWidget);
      await tester.tap(find.text('倍速 1.5×'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<CastPlaybackSpeed>, '2×'),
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
