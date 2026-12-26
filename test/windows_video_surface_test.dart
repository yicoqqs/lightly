import 'package:clear_download/windows_video_player.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _VideoTab implements WindowsVideoTab {
  late Rect bounds;
  late Rect popupBounds;
  late int dockHeight;
  int pauseToggles = 0;
  int fullscreenToggles = 0;
  double? seekTarget;

  @override
  void seekTo(double seconds) => seekTarget = seconds;

  @override
  VideoPlaybackInfo videoInfo = (
    width: 0,
    height: 0,
    bitrate: 0,
    fps: 0,
    output: (width: 0, height: 0, fps: null),
  );

  @override
  void togglePause() => pauseToggles++;

  @override
  void toggleFullscreen() => fullscreenToggles++;

  @override
  void hide() => place(Rect.zero);

  String timeline =
      '{"position":1,"duration":20,"paused":true,"ranges":[],"volume":100}';

  @override
  String timelineSnapshot() => timeline;

  @override
  void place(
    Rect bounds, {
    int clipBottom = 0,
    Rect popup = Rect.zero,
    bool? fullscreen,
  }) {
    this.bounds = bounds;
    popupBounds = popup;
    dockHeight = clipBottom;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('tab dialogs hide and restore native video without pausing', (
    tester,
  ) async {
    final tab = _VideoTab();
    await tester.pumpWidget(
      MaterialApp(home: WindowsVideoSurface(tab: tab, visible: true)),
    );
    final bounds = tab.bounds;
    expect(bounds.isEmpty, isFalse);
    final context = tester.element(find.byType(WindowsVideoSurface));
    final closed = showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(title: Text('播放记录')),
    );
    await tester.pumpAndSettle();
    expect(tab.bounds, Rect.zero);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    await closed;
    expect(tab.bounds, bounds);
    expect(tab.pauseToggles, 0);
  });

  testWidgets('video information refreshes in the playback surface popup', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    final tab = _VideoTab();
    var closed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: WindowsVideoSurface(
            tab: tab,
            visible: true,
            popup: VideoPlaybackInfoPanel(tab: tab, onClose: () => closed = true),
          ),
        ),
      ),
    );
    expect(find.text('视频源'), findsOneWidget);
    expect(find.text('播放输出'), findsOneWidget);
    expect(find.text('暂不可用'), findsNWidgets(6));

    tab.videoInfo = (
      width: 3840,
      height: 2160,
      bitrate: 49200000,
      fps: 60,
      output: (width: 1264, height: 2247, fps: 59.35),
    );
    await tester.pump(const Duration(milliseconds: 750));
    expect(find.text('3840 × 2160'), findsOneWidget);
    expect(find.text('≈ 60 fps'), findsOneWidget);
    expect(find.text('≈ 49.2 Mbps'), findsOneWidget);
    expect(find.text('1264 × 2247'), findsOneWidget);
    expect(find.text('≈ 59.35 fps'), findsOneWidget);
    expect(find.text('原码流 · ≈ 49.2 Mbps'), findsOneWidget);
    tab.videoInfo = (
      width: 3840,
      height: 2160,
      bitrate: 49200000,
      fps: 60,
      output: (width: 1280, height: 720, fps: 0),
    );
    await tester.pump(const Duration(milliseconds: 750));
    expect(find.text('1280 × 720'), findsOneWidget);
    expect(find.text('0 fps'), findsOneWidget);
    expect(tab.popupBounds.right, tab.bounds.width - 8);
    expect(tab.popupBounds.bottom, tab.bounds.height);
    await tester.tap(find.byTooltip('关闭视频信息'));
    expect(closed, isTrue);
  });

  testWidgets('single and double clicks on the video surface are exclusive', (
    tester,
  ) async {
    final tab = _VideoTab();
    await tester.pumpWidget(
      MaterialApp(home: WindowsVideoSurface(tab: tab, visible: true)),
    );
    final surface = find.byType(WindowsVideoSurface);
    Future<void> click() => tester.tap(surface, kind: PointerDeviceKind.mouse);

    await click();
    await tester.pump(kDoubleTapTimeout);
    expect(tab.pauseToggles, 1);
    expect(tab.fullscreenToggles, 0);

    await click();
    await tester.pump(kDoubleTapMinTime);
    await click();
    await tester.pump(kDoubleTapTimeout);
    expect(tab.pauseToggles, 1);
    expect(tab.fullscreenToggles, 1);
  });

  testWidgets('preview seeking outside the cache need not fetch missing bytes', (
    tester,
  ) async {
    final tab = _VideoTab()
      ..timeline = '{"position":12,"duration":6461,"paused":false,'
          '"download":true,"seekRevision":1,"ranges":[[10,60]]}';
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: WindowsVideoTimeline(
            tab: tab,
            actions: const SizedBox.shrink(),
            onRetry: null,
            canStartOver: false,
          ),
        ),
      ),
    );
    final slider = tester.widget<Slider>(find.byType(Slider).first);
    slider.onChanged!(3604);
    slider.onChangeEnd!(3604);
    await tester.pump();
    expect(tab.seekTarget, 3604);
    expect(find.text('正在定位视频…'), findsOneWidget);
    expect(find.text('1:00:04 / 1:47:41'), findsOneWidget);

    for (final phase in ['fetching', 'seeking', 'playing']) {
      tab.timeline = '{"phase":"$phase","position":3604,"duration":6461,'
          '"paused":false,"download":true,"seekRevision":2,"seekTarget":3604,'
          '"ranges":[[10,60]]}';
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('正在获取视频数据…'), findsNothing);
      expect(find.text('正在定位视频…'), phase == 'playing' ? findsNothing : findsOneWidget);
    }

    tab.timeline = '{"phase":"seeking","position":12,"duration":6461,'
        '"paused":false,"download":false,"ranges":[]}';
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('正在跳转…'), findsOneWidget);
  });

  testWidgets('an early preview end keeps the timeline usable for seeking back', (
    tester,
  ) async {
    final tab = _VideoTab()
      ..timeline = '{"phase":"preview-limit","position":9.72,"duration":16,'
          '"paused":true,"download":true,"ended":false,"ranges":[]}';
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: WindowsVideoTimeline(
            tab: tab,
            actions: const SizedBox.shrink(),
            onRetry: null,
            canStartOver: false,
          ),
        ),
      ),
    );
    expect(find.text('已播完当前下载部分，请续传'), findsOneWidget);
    expect(find.text('00:09 / 00:16'), findsOneWidget);
    expect(tester.widget<Slider>(find.byType(Slider).first).onChanged, isNotNull);
    tab.timeline = '{"phase":"playing","position":2.12,"duration":16,'
        '"paused":false,"download":true,"ended":false,"ranges":[]}';
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('已播完当前下载部分，请续传'), findsNothing);
    expect(find.text('00:02 / 00:16'), findsOneWidget);
  });

  testWidgets('episode controls sit beside play and respect list boundaries', (
    tester,
  ) async {
    var nextPressed = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Material(
          child: WindowsVideoTimeline(
            tab: _VideoTab(),
            actions: const SizedBox.shrink(),
            onRetry: null,
            canStartOver: false,
            showEpisodeControls: true,
            onNext: () => nextPressed = true,
          ),
        ),
      ),
    );

    final previous = find.byTooltip('上一集');
    final play = find.byTooltip('播放（空格）');
    final next = find.byTooltip('下一集');
    expect(
      tester
          .widget<IconButton>(
            find.ancestor(
              of: find.byIcon(Icons.skip_previous_rounded),
              matching: find.byType(IconButton),
            ),
          )
          .onPressed,
      isNull,
    );
    expect(tester.getCenter(previous).dx, lessThan(tester.getCenter(play).dx));
    expect(tester.getCenter(play).dx, lessThan(tester.getCenter(next).dx));
    await tester.tap(next);
    expect(nextPressed, isTrue);
  });

  testWidgets('fullscreen drawers update the native cutouts as they slide', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    final tab = _VideoTab();

    Future<void> showDrawers(bool open, {bool? dockOpen}) => tester.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 600,
            height: 400,
            child: WindowsVideoSurface(
              tab: tab,
              visible: true,
              fullscreen: true,
              overlay: const SizedBox(height: 60),
              overlayVisible: dockOpen ?? open,
              playlist: open ? const SizedBox(width: 240) : null,
              popupRight: 10,
            ),
          ),
        ),
      ),
    );

    await showDrawers(false);
    final originalBounds = tab.bounds;
    expect(tab.dockHeight, 0);
    expect(tab.popupBounds, Rect.zero);

    await showDrawers(true);
    await tester.pump(const Duration(milliseconds: 110));
    expect(tab.dockHeight, allOf(greaterThan(0), lessThan(60)));
    expect(tab.popupBounds.left, allOf(greaterThan(360), lessThan(600)));
    expect(tab.popupBounds.top, 0);
    expect(tab.popupBounds.right, 600);
    await tester.pumpAndSettle();
    expect(tab.dockHeight, 60);
    expect(tab.popupBounds, const Rect.fromLTWH(360, 0, 240, 340));

    await showDrawers(false);
    await tester.pump(const Duration(milliseconds: 110));
    expect(tab.dockHeight, allOf(greaterThan(0), lessThan(60)));
    expect(tab.popupBounds.left, allOf(greaterThan(360), lessThan(600)));
    final closingPopup = tab.popupBounds;

    await showDrawers(true);
    expect(tab.popupBounds, closingPopup);
    await tester.pumpAndSettle();
    expect(tab.popupBounds, const Rect.fromLTWH(360, 0, 240, 340));

    await showDrawers(true, dockOpen: false);
    await tester.pumpAndSettle();
    expect(tab.dockHeight, 0);
    expect(tab.popupBounds, const Rect.fromLTWH(360, 0, 240, 400));

    await showDrawers(false);
    await tester.pumpAndSettle();
    expect(tab.dockHeight, 0);
    expect(tab.popupBounds, Rect.zero);
    expect(tab.bounds, originalBounds);
  });

  testWidgets('playlist right-click opens the chosen folder without playing', (
    tester,
  ) async {
    int? played;
    int? revealed;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Align(
          alignment: Alignment.topRight,
          child: SizedBox(
            width: 320,
            height: 150,
            child: Material(
              child: ListView(
                children: [
                  for (var episode = 1; episode <= 4; episode++)
                    VideoMenuOption(
                      label: 'Episode $episode.mp4',
                      onTap: () => played = episode,
                      onOpenFolder: () => revealed = episode,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    final last = find.widgetWithText(ListTile, 'Episode 4.mp4');
    final viewport = tester.getRect(find.byType(ListView));
    await tester.tapAt(
      tester.getBottomRight(last) - const Offset(2, 8),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();

    final action = find.widgetWithText(PopupMenuItem<bool>, '打开所在文件夹');
    final menuBounds = tester.getRect(action);
    expect(menuBounds.left, greaterThanOrEqualTo(viewport.left));
    expect(menuBounds.right, lessThanOrEqualTo(viewport.right));
    expect(menuBounds.bottom, lessThanOrEqualTo(viewport.bottom));
    expect(played, isNull);
    expect(revealed, isNull);

    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(revealed, 4);
    expect(played, isNull);
    await tester.tap(last);
    expect(played, 4);
  });

  for (final fullscreen in [false, true]) {
    testWidgets(
      'Video menu preserves player bounds (fullscreen: $fullscreen)',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetDevicePixelRatio);
        final tab = _VideoTab();

        Future<void> showPlayer({required bool menuOpen}) => tester.pumpWidget(
          MaterialApp(
            home: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 600,
                height: 400,
                child: WindowsVideoSurface(
                  tab: tab,
                  visible: true,
                  fullscreen: fullscreen,
                  overlay: fullscreen ? const SizedBox(height: 60) : null,
                  popup: menuOpen
                      ? const SizedBox(width: 240, height: 170)
                      : null,
                  popupRight: 10,
                ),
              ),
            ),
          ),
        );

        await showPlayer(menuOpen: false);
        final originalBounds = tab.bounds;
        await showPlayer(menuOpen: true);
        expect(tab.bounds, originalBounds);
        expect(tab.dockHeight, fullscreen ? 60 : 0);
        expect(
          tab.popupBounds,
          Rect.fromLTWH(350, fullscreen ? 170 : 230, 240, 170),
        );
        await showPlayer(menuOpen: false);
        expect(tab.bounds, originalBounds);
        expect(tab.popupBounds, Rect.zero);
      },
    );
  }
}
