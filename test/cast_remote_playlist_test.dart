import 'dart:io';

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
  CastTranscodeResolution transcodeResolution =
      CastTranscodeResolution.compatible;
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
  Future<({Duration? position, Duration? duration})> positionInfo() async =>
      (position: Duration.zero, duration: const Duration(minutes: 1));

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
      expect(find.text('兼容 720p'), findsOneWidget);
      await tester.tap(find.text('兼容 720p'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(
          CheckedPopupMenuItem<CastTranscodeResolution>,
          '原分辨率',
        ),
      );
      await tester.pumpAndSettle();
      expect(session.transcodeResolution, CastTranscodeResolution.source);
      expect(find.text('原分辨率'), findsOneWidget);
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
      expect(find.text('倍速 2× · 电脑转码'), findsOneWidget);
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
