import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:clear_download/cast_dialog.dart';
import 'package:clear_download/cast_server.dart' show CastTranscodeResolution;
import 'package:clear_download/cast_video_format.dart';
import 'package:clear_download/dlna_cast.dart';
import 'package:clear_download/video_playlist.dart';
import 'package:flutter/material.dart';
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
  bool get active => true;
  @override
  bool get switching => false;
  @override
  String? get playlistError => null;
  @override
  String get title => playlist?.items[playlist!.currentIndex].name ?? '测试网页视频';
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
  Duration? lastSeek;
  Completer<CastPositionInfo>? nextPosition;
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
  Future<String> transportState() async => 'PLAYING';
  @override
  Future<CastPositionInfo> positionInfo() async {
    final deferred = nextPosition;
    nextPosition = null;
    if (deferred != null) return deferred.future;
    return (
      position: lastSeek ??
          (usesSoftwareSpeed ? const Duration(seconds: 26) : Duration.zero),
      duration: const Duration(minutes: 1),
      televisionPosition: const Duration(seconds: 3),
      televisionDuration: const Duration(seconds: 20),
      estimated: false,
    );
  }

  @override
  Future<Duration?> seek(Duration position) async {
    lastSeek = position;
    return position;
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
      expect(find.text('分辨率 1920 × 1080'), findsOneWidget);
      expect(find.text('帧率 29.97 fps'), findsOneWidget);
      expect(find.text('码率 4.5 Mbps'), findsOneWidget);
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
      expect(find.text('倍速 2× · 实时转码'), findsOneWidget);
      expect(find.text('原片进度 0:26'), findsOneWidget);
      expect(find.text('电视计时 0:03 / 0:20'), findsOneWidget);
      await tester.tapAt(tester.getCenter(find.byType(Slider)));
      await tester.pumpAndSettle();
      expect(session.lastSeek!.inMilliseconds, closeTo(30000, 100));
      await tester.drag(find.byType(Slider), const Offset(48, 0));
      await tester.pumpAndSettle();
      final scrubbed = session.lastSeek!;
      expect(scrubbed.inSeconds, inInclusiveRange(34, 49));
      await tester.tap(find.byTooltip('快进 10 秒'));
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
      await tester.tap(find.text('播放列表 · 1/2'));
      await tester.pumpAndSettle();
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
      expect(find.text('播放列表 · 2/2'), findsOneWidget);
      await tester.tap(find.byTooltip('下一集'));
      await tester.pumpAndSettle();
      expect(find.text('播放列表 · 1/2'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      session.changes.dispose();
    },
  );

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
    expect(find.text('Windows 转发原始视频'), findsOneWidget);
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
