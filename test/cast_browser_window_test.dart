import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clear_download/browser_home.dart';
import 'package:clear_download/cast_dialog.dart';
import 'package:clear_download/cast_preferences.dart';
import 'package:clear_download/cast_window_dialogs.dart';
import 'package:clear_download/dlna_cast.dart';
import 'package:clear_download/native_dialog.dart';
import 'package:clear_download/video_playback_records.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'dialog_test_view.dart';

const _browser = MethodChannel('clear_download/browser');

class _LoopbackHttp extends HttpOverrides {}

class _Window {
  late final WidgetTester tester;
  late final CastSession session;
  final directory = Directory.systemTemp.createTempSync('cast-window-');
  final preferences = CastPreferences.memory();
  final native = <MethodCall>[];
  final actions = <String>[];
  bool trayAvailable = true;
  String transport = 'STOPPED';
  String media = '';

  File file(String name) => File.fromUri(directory.uri.resolve(name));
  Iterable<MethodCall> calls(String method) =>
      native.where((call) => call.method == method);
  Map get lastState => calls('castWindowState').last.arguments as Map;
  Iterable<String> get mutations =>
      actions.where((name) => !name.startsWith('Get'));
  Finder get toolbar => find.byTooltip(RegExp('投屏遥控 · 测试电视'));
  Finder get remote => find.byType(CastRemotePage);

  Future<void> _respond(HttpRequest request) async {
    final action = request.headers
        .value('SOAPACTION')!
        .split('#')
        .last
        .replaceAll('"', '');
    String body;
    try {
      body = await utf8.decoder.bind(request).join();
    } on HttpException {
      // Stopping a cast also closes any in-flight remote status polls.
      if (action.startsWith('Get') && transport == 'STOPPED') return;
      rethrow;
    }
    actions.add(action);
    if (action == 'SetAVTransportURI') {
      media = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
    }
    if (action == 'Play') transport = 'PLAYING';
    if (action == 'Pause') transport = 'PAUSED_PLAYBACK';
    if (action == 'Stop') transport = 'STOPPED';
    request.response.write(
      '<response><CurrentTransportState>$transport</CurrentTransportState>'
      '<TrackURI>$media</TrackURI><TrackDuration>00:20:00</TrackDuration>'
      '<RelTime>00:10:32</RelTime></response>',
    );
    await request.response.close();
  }

  Future<void> start() async {
    addTearDown(() {
      preferences.dispose();
      directory.deleteSync(recursive: true);
    });
    final movie = file('movie.mp4')..writeAsStringSync('fixture');
    final history = VideoPlaybackRecords(
      file: file('video-playback-records.json'),
    );
    history.recordPlayback(movie.path, 'movie.mp4', positionMs: 632000);
    history.dispose();

    // Establish a real session against a loopback renderer before the window
    // is mounted. No SSDP discovery, native tray or user profile is involved.
    final tv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => tv.close(force: true));
    addTearDown(() async {
      if (CastManager.instance.session != null) {
        await CastManager.instance.stop();
      }
    });
    session = await HttpOverrides.runWithHttpOverrides(() async {
      tv.listen(_respond);
      final endpoint = Uri.http('127.0.0.1:${tv.port}', '/control');
      return CastManager.instance.start(
        device: CastDevice(
          name: '测试电视',
          manufacturer: '',
          model: '',
          location: endpoint,
          controlUrl: endpoint,
          serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
        ),
        media: movie.path,
        page: '',
        title: 'movie.mp4',
      );
    }, _LoopbackHttp());
    // FFprobe uses real process I/O and a timeout. Resolve it before the
    // widget test installs its fake clock, even for this invalid fixture.
    await session.videoFormat;
  }

  Future<CastSession> open(WidgetTester driver) async {
    tester = driver;
    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_browser, (call) async {
      native.add(call);
      if (call.method == 'castHide') return trayAvailable;
      if (call.method.startsWith('cast')) return true;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_browser, null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => WindowsDialogHost(child: child!),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: file('bookmarks.json'),
            castPreferences: preferences,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return session;
  }

  Future<void> until(bool Function() ready) async {
    for (var i = 0; i < 120; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      if (ready()) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
    }
    fail(
      'Timed out waiting for browser commands. DLNA actions $actions, host calls $native',
    );
  }

  void command(String value) {
    const codec = StandardMethodCodec();
    unawaited(
      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        _browser.name,
        codec.encodeMethodCall(MethodCall('castWindowCommand', value)),
        (reply) => codec.decodeEnvelope(reply!),
      ),
    );
  }

  // The singleton's lifecycle queue outlives each widget's fake clock.
  // Start and stop in real time so its next operation can still make progress.
  Future<void> stop() async {
    await tester.runAsync(() async => command('stop'));
  }
}

void main() {
  final dispatcher = DialogTestBinding().platformDispatcher;
  late _Window window;
  setUp(() async {
    window = _Window();
    await window.start().timeout(const Duration(seconds: 8));
  });

  testWidgets(
    'cast hint stays beside the button above the native page at narrow widths',
    (tester) async {
      await window.preferences.setEnabled(CastOption.autoOpenRemote, false);
      await tester.runAsync(window.session.positionInfo);
      await window.open(tester);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      final device = find.textContaining('测试电视');
      for (final width in [1200.0, 500.0]) {
        await tester.binding.setSurfaceSize(Size(width, 800));
        await tester.pumpAndSettle();
        final button = tester.getRect(window.toolbar);
        final beforeHover = window.native.length;
        await mouse.moveTo(button.center);
        await tester.pumpAndSettle();
        expect(device, findsOneWidget);
        expect(find.text('movie.mp4'), findsOneWidget);
        expect(find.textContaining('20:00 · 倍速 1×'), findsOneWidget);
        final hint = tester.getRect(
          find
              .ancestor(of: device, matching: find.byType(FadeTransition))
              .first,
        );
        expect(hint.left, greaterThanOrEqualTo(0));
        expect(hint.right, lessThan(button.left));
        // The native web view starts at 42 + 46 when bookmarks are hidden.
        expect(hint.top, greaterThanOrEqualTo(42));
        expect(hint.bottom, lessThanOrEqualTo(88));
        await mouse.moveTo(const Offset(2, 2));
        await tester.pumpAndSettle();
        expect(device, findsNothing);
        expectPageNotParked(window.native.skip(beforeHover));
      }
      await mouse.removePointer();
      await window.stop();
      await window.until(() => window.lastState['active'] == false);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !Platform.isWindows,
  );

  testWidgets('remote tab, window close and tray resume keep the same cast', (
    tester,
  ) async {
    final dialogs = <MethodCall>[];
    mockDialogWindow(tester, dialogs);
    final session = await window.open(tester);
    expect(window.remote, findsOneWidget);
    expect(window.lastState, containsPair('active', true));
    expect(window.lastState, containsPair('preventSleep', true));
    expect(window.lastState, containsPair('device', '测试电视'));
    expect(window.lastState, containsPair('title', 'movie.mp4'));
    final closeTab = find.descendant(
      of: find.widgetWithText(MenuAnchor, '投屏遥控'),
      matching: find.byTooltip('关闭标签页'),
    );
    await tester.tap(closeTab);
    await tester.pumpAndSettle();
    expect(window.remote, findsNothing);
    expect(CastManager.instance.session, same(session));
    await tester.tap(window.toolbar);
    await tester.pumpAndSettle();
    expect(window.remote, findsOneWidget);
    await tester.tap(closeTab);
    await tester.pumpAndSettle();

    window.command('close');
    await tester.pumpAndSettle();
    expect(find.byType(CastCloseDialog), findsOneWidget);
    expect(dialogs.single.method, 'create');
    expect(dialogs.single.arguments, containsPair('tab', 0));
    window.command('close');
    await tester.pumpAndSettle();
    expect(find.byType(CastCloseDialog), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(window.calls('castHide'), isEmpty);
    expect(window.calls('castExit'), isEmpty);
    window.command('close');
    await tester.pumpAndSettle();
    await tester.tap(find.text('记住我的选择'));
    await tester.pump();
    await tester.tap(find.text('后台继续投屏'));
    await tester.pumpAndSettle();
    expect(window.preferences.closeBehavior, CastCloseBehavior.background);
    expect(window.calls('castHide'), hasLength(1));
    expect(window.remote, findsNothing);
    expect(CastManager.instance.session, same(session));
    expect(window.mutations, ['SetAVTransportURI', 'Play']);
    await window.until(() => window.file('cast-resume.json').existsSync());

    window.command('toggle');
    await window.until(() => window.lastState['playing'] == false);
    window.command('remote');
    await tester.pumpAndSettle();
    window.command('remote');
    await tester.pumpAndSettle();
    expect(window.remote, findsOneWidget);
    expect(tester.widget<CastRemotePage>(window.remote).session, same(session));
    expect(window.transport, 'PAUSED_PLAYBACK');
    expect(window.mutations, ['SetAVTransportURI', 'Play', 'Pause']);
    await window.stop();
    await window.until(() => window.lastState['active'] == false);
    await window.until(() => !window.file('cast-resume.json').existsSync());
    await tester.pumpAndSettle();
    expect(window.mutations, ['SetAVTransportURI', 'Play', 'Pause', 'Stop']);
    expect(CastManager.instance.session, isNull);
    expect(window.remote, findsNothing);
    expect(window.calls('castExit'), isEmpty);
    expect(find.byTooltip('投屏管理'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);

  testWidgets(
    'external reopen keeps the browser alive and existing dialogs accessible',
    (tester) async {
      final dialogs = <MethodCall>[];
      final view = dispatcher.addDialogView(tester);
      mockDialogWindow(tester, dialogs, view: view);
      await window.preferences.setEnabled(CastOption.autoOpenRemote, false);
      await window.open(tester);
      final beforeDialog = window.native.length;
      await tester.tap(find.byTooltip('播放记录'));
      await tester.pumpAndSettle();
      final records = find.byType(VideoPlaybackRecordsDialog);
      expect(View.of(tester.element(records)).viewId, view.viewId);
      window.command('close');
      await tester.pumpAndSettle();
      final prompt = find.byType(CastCloseDialog);
      expect(View.of(tester.element(prompt)).viewId, view.viewId);
      expect(dialogs.where((call) => call.method == 'create'), hasLength(1));
      expectPageNotParked(window.native.skip(beforeDialog));
      await tester.tap(find.text('取消').last);
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      expect(records, findsOneWidget);
      await window.preferences.setCloseBehavior(CastCloseBehavior.background);
      window.command('close');
      await tester.pumpAndSettle();
      expect(window.calls('castHide'), hasLength(1));
      window.command('shown');
      await tester.pumpAndSettle();
      expect(window.remote, findsNothing);
      expect(records, findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(records, findsNothing);
      expect(dialogs.last.method, 'close');
      await window.stop();
      await window.until(() => window.lastState['active'] == false);
      await window.until(() => !window.file('cast-resume.json').existsSync());
      expect(window.calls('castExit'), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !Platform.isWindows,
  );

  testWidgets(
    'tray failure leaves the window usable and hidden stop exits once',
    (tester) async {
      window.trayAvailable = false;
      await window.preferences.setEnabled(CastOption.autoOpenRemote, false);
      await window.preferences.setCloseBehavior(CastCloseBehavior.background);
      final session = await window.open(tester);
      expect(window.remote, findsNothing);
      window.command('close');
      await tester.pumpAndSettle();
      expect(find.textContaining('无法创建系统托盘图标'), findsOneWidget);
      expect(window.calls('castExit'), isEmpty);
      expect(window.calls('castHide'), hasLength(1));
      expect(CastManager.instance.session, same(session));
      await tester.tap(window.toolbar);
      await tester.pumpAndSettle();
      expect(tester.widget<CastRemotePage>(window.remote).isSelected, isTrue);
      await window.preferences.setEnabled(CastOption.preventSleep, false);
      await tester.pump();
      expect(window.lastState['preventSleep'], isFalse);
      window.trayAvailable = true;
      window.command('close');
      await tester.pumpAndSettle();
      expect(window.calls('castHide'), hasLength(2));
      expect(tester.widget<CastRemotePage>(window.remote).isSelected, isFalse);
      await window.stop();
      await window.until(() => window.calls('castExit').isNotEmpty);
      expect(window.calls('castExit'), hasLength(1));
      expect(window.mutations, ['SetAVTransportURI', 'Play', 'Stop']);
      expect(CastManager.instance.session, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !Platform.isWindows,
  );
}
