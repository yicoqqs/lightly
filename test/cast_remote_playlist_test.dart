import 'dart:io';

import 'package:clear_download/cast_dialog.dart';
import 'package:clear_download/dlna_cast.dart';
import 'package:clear_download/video_playlist.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _RemoteSession extends Fake implements CastSession {
  _RemoteSession(this.playlist);

  @override
  final VideoPlaylist playlist;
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
  String get title => playlist.items[playlist.currentIndex].name;
  @override
  String get mediaUrl => 'http://localhost/${playlist.currentIndex}';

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
    playlist.setMode(mode);
    changes.notifyListeners();
  }

  @override
  Future<void> playPlaylistItem(int index) async {
    playlist.currentIndex = index;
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
}
