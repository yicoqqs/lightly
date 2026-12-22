import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clear_download/bookmark_html.dart';
import 'package:clear_download/browser_home.dart';
import 'package:clear_download/browser_list_search.dart';
import 'package:clear_download/floating_dialog.dart';
import 'package:clear_download/native_dialog.dart' show WindowsDialogHost;
import 'package:flutter/gestures.dart';
import 'package:clear_download/editing_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'dialog_test_view.dart';

Map<String, Object> _navigationArgs(int id, String url, {String? source}) => {
  'id': id,
  'url': url,
  if (Platform.isMacOS) 'private': false,
  if (source != null) 'source': source,
};

void main() {
  final dispatcher = DialogTestBinding().platformDispatcher;
  const channel = MethodChannel('clear_download/browser');
  const url = 'https://example.com/bookmark';

  testWidgets('Toolbar exposes both management pages at minimum width', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(500, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final directory = Directory.systemTemp.createTempSync('clear_bookmarks_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: File('${directory.path}/bookmarks.json'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final tabSearch = find.byTooltip('搜索所有标签页 (Ctrl+Shift+A)');
    expect(tabSearch, findsOneWidget);
    if (Platform.isMacOS) {
      final tab = tester.getRect(find.text('新标签页'));
      final newTab = tester.getRect(find.byTooltip('新建标签页'));
      expect(tab.left, greaterThanOrEqualTo(80));
      expect(tab.right, lessThan(newTab.left));
      expect(tester.getCenter(tabSearch).dy, closeTo(newTab.center.dy, 1));
      expect(newTab.center.dy, lessThan(21));
    }
    for (final label in ['最小化', '最大化', '关闭窗口']) {
      expect(
        find.byTooltip(label),
        Platform.isMacOS ? findsNothing : findsOneWidget,
      );
    }
    expect(find.byIcon(Icons.star_border), findsOneWidget);
    final menu = find.byTooltip('浏览器菜单');
    final actions = [
      if (Platform.isWindows) find.byTooltip('投屏管理'),
      find.byTooltip('打开下载标签页'),
      find.byTooltip('文件快传'),
      if (Platform.isWindows || Platform.isLinux) find.byTooltip('播放记录'),
      menu,
      tabSearch,
    ];
    final search = tester.getRect(tabSearch);
    expect(search.bottom, lessThanOrEqualTo(42));
    var previous = tester.getRect(find.byTooltip('新建标签页'));
    for (final action in actions) {
      expect(action.hitTestable(), findsOneWidget);
      final rect = tester.getRect(action);
      expect(rect.left, greaterThanOrEqualTo(previous.right));
      expect(rect.center.dy, closeTo(search.center.dy, 1));
      previous = rect;
    }
    expect(tester.getRect(find.byTooltip('打开网页后即可收藏')).top, greaterThan(42));
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.text('浏览历史'), findsOneWidget);
    expect(find.text('关于轻').hitTestable(), findsOneWidget);
    final historyLabel = find.text('浏览历史');
    final panel = find.ancestor(
      of: historyLabel,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Material && widget.shadowColor == const Color(0x40000000),
      ),
    );
    expect(tester.getSize(panel).width, 300);
    expect(tester.getRect(panel).top, greaterThan(tester.getRect(menu).bottom));
    expect(tester.getRect(panel).right, closeTo(tester.getRect(menu).right, 8));
    await tester.tap(find.text('书签管理'));
    await tester.pumpAndSettle();
    expect(find.text('还没有书签'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  File createBookmarksFile() {
    final directory = Directory.systemTemp.createTempSync('clear_bookmarks_');
    addTearDown(() => directory.deleteSync(recursive: true));
    return File('${directory.path}/bookmarks.json');
  }

  testWidgets('Windows title bar tools stay fixed on internal tabs', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final count = ValueNotifier(3);
    addTearDown(count.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: const Center(child: Text('下载任务样本')),
            downloadTaskCount: count,
            bookmarksFile: createBookmarksFile(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final downloads = find.byTooltip('打开下载标签页');
    final records = find.byTooltip('播放记录');
    final menu = find.byTooltip('浏览器菜单');
    final tools = [
      find.byTooltip('投屏管理'),
      downloads,
      find.byTooltip('文件快传'),
      records,
      menu,
      find.byTooltip('搜索所有标签页 (Ctrl+Shift+A)'),
    ];
    final positions = tools.map(tester.getRect).toList();
    void checkTools(String page) {
      expect(find.text(page), findsOneWidget);
      for (final (index, tool) in tools.indexed) {
        expect(tool.hitTestable(), findsOneWidget, reason: page);
        expect(tester.getRect(tool), positions[index], reason: page);
      }
    }

    await tester.tap(downloads);
    await tester.pumpAndSettle();
    checkTools('下载任务样本');
    count.value = 6;
    await tester.pump();
    expect(find.descendant(of: downloads, matching: find.text('6')), findsOneWidget);
    await tester.tap(records);
    await tester.pumpAndSettle();
    expect(find.text('暂无播放记录'), findsOneWidget);

    for (final (item, page) in const [
      ('书签管理', '还没有书签'),
      ('设置', '主页网址'),
      ('浏览历史', '还没有浏览记录'),
    ]) {
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(MenuItemButton, item));
      await tester.pumpAndSettle();
      checkTools(page);
      expect(find.text('暂无播放记录'), findsNothing);
    }

    // The records dialog belongs to Downloads, even though its button is global.
    await tester.tap(downloads);
    await tester.pumpAndSettle();
    expect(find.text('暂无播放记录'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();
    checkTools('下载任务样本');
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);

  testWidgets('Linux bookmark bar restores and updates the native page bounds', (
    tester,
  ) async {
    final bookmarks = createBookmarksFile()
      ..writeAsStringSync(jsonEncode({url: '工具栏书签'}));
    final preference = File('${bookmarks.parent.path}/bookmarks-bar.json')
      ..writeAsStringSync('true');
    final pageTops = <int>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'showBookmarksBar':
        case 'hideBookmarksBar':
          throw MissingPluginException(call.method);
        case 'setPageBounds':
          pageTops.add(call.arguments['top'] as int);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(downloads: null, bookmarksFile: bookmarks),
        ),
      ),
    );
    final bookmark = find.text('工具栏书签');
    await tester.runAsync(() async {
      for (var i = 0; i < 50 && bookmark.evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
    expect(bookmark, findsOneWidget);
    expect(pageTops.last, 120);

    Future<void> toggleBookmarksBar() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    await toggleBookmarksBar();
    expect(bookmark, findsNothing);
    expect(pageTops.last, 88);
    expect(preference.readAsStringSync(), 'false');

    await toggleBookmarksBar();
    expect(bookmark, findsOneWidget);
    expect(pageTops.last, 120);
    expect(preference.readAsStringSync(), 'true');
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isLinux);

  testWidgets('Closing Downloads returns to the originating Windows tab', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final selections = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'select') selections.add(call.arguments['id'] as int);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: Scaffold(body: BrowserHome(
        downloads: const Center(child: Text('下载任务样本')),
        bookmarksFile: createBookmarksFile(),
      )),
    ));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'https://example.com/');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('state', {
        'id': 0,
        'url': 'https://example.com/',
        'title': '原来的网页',
        'loading': false,
      })),
      (_) {},
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('新建标签页'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('原来的网页').first);
    await tester.pumpAndSettle();
    expect(selections.last, 0);
    await tester.tap(find.byTooltip('打开下载标签页'));
    await tester.pumpAndSettle();
    expect(find.text('下载任务样本').hitTestable(), findsOneWidget);
    expect(selections.last, -1);
    final activeDownloadTab = find.ancestor(
      of: find.text('下载').first,
      matching: find.byWidgetPredicate((widget) => widget.key == const ValueKey(-1)),
    );
    expect(activeDownloadTab, findsOneWidget);
    await tester.tap(find.descendant(of: activeDownloadTab, matching: find.byIcon(Icons.close)));
    await tester.pumpAndSettle();
    expect(selections.last, 0);
    expect(find.text('下载任务样本').hitTestable(), findsNothing);
    final address = tester.widget<TextField>(find.byType(TextField).first);
    expect(address.controller?.text, 'https://example.com/');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Password prompt falls back to a snapshot on its own tab', (
    tester,
  ) async {
    const credentials = MethodChannel('clear_download/browser_passwords');
    const image =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMwntkBAAJXAVWh+1pDAAAAAElFTkSuQmCC';
    final messenger = tester.binding.defaultBinaryMessenger;
    final selections = <int>[];
    final browserCalls = <MethodCall>[];
    final nativeCalls = <MethodCall>[];
    mockDialogWindow(tester, nativeCalls);
    var captures = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      browserCalls.add(call);
      if (call.method == 'select') selections.add(call.arguments['id'] as int);
      if (call.method == 'captureBookmarkBackground') {
        return ++captures == 1 ? null : image;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(credentials, (_) async => <Object?>[]);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    addTearDown(() => messenger.setMockMethodCallHandler(credentials, null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => WindowsDialogHost(child: child!),
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: createBookmarksFile(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> dispatch(
      String method,
      Map<String, Object> data, {
      bool settle = true,
    }) async {
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, data)),
        (_) {},
      );
      if (settle) await tester.pumpAndSettle();
    }

    await tester.enterText(find.byType(TextField).first, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    await dispatch('state', {
      'id': 0,
      'url': url,
      'title': 'Example',
      'loading': false,
    });
    await tester.tap(find.byTooltip('新建标签页'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Example'));
    await tester.pumpAndSettle();
    browserCalls.clear();
    await dispatch(
      'loginCaptured',
      {
        'id': 0,
        'site': 'https://example.com',
        'username': 'demo',
        'password': 'test-only',
      },
      settle: false,
    );
    final pageImage = find.byKey(const ValueKey('dialog-page-background-0'));
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 40 && pageImage.evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
    final prompt = find.text('保存此站点的密码？');
    expect(prompt.hitTestable(), findsOneWidget);
    if (Platform.isWindows) {
      expect(nativeCalls.single.method, 'create');
      expect(nativeCalls.single.arguments, containsPair('tab', 0));
    }
    expect(captures, 2);
    expect(pageImage, findsOneWidget);
    final capture = browserCalls.lastIndexWhere(
      (call) => call.method == 'captureBookmarkBackground',
    );
    final park = browserCalls.indexWhere(
      (call) => call.method == 'select' && call.arguments['id'] == -2,
    );
    expect(park, greaterThan(capture));
    expect(browserCalls[capture].arguments, {'id': 0});
    expect(browserCalls[park].arguments['source'], 'tab_dialog');
    expect(
      find.ancestor(
        of: prompt,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is MouseRegion && widget.cursor == SystemMouseCursors.basic,
        ),
      ),
      findsWidgets,
    );
    expect(
      ModalRoute.of(tester.element(prompt))?.barrierColor,
      const Color(0x3D000000),
    );
    expect(selections.last, -2);

    await tester.tap(find.text('新标签页').first);
    await tester.pumpAndSettle();
    expect(prompt.hitTestable(), findsNothing);
    expect(pageImage.hitTestable(), findsNothing);
    expect(selections.last, 1);

    await tester.tap(find.text('Example'));
    await tester.pumpAndSettle();
    expect(prompt.hitTestable(), findsOneWidget);
    expect(pageImage, findsOneWidget);
    expect(selections.last, -2);
    await tester.tap(find.text('不保存'));
    await tester.pumpAndSettle();
    expect(prompt, findsNothing);
    expect(pageImage, findsNothing);
    expect(selections.last, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Settings opens one dedicated tab and preserves the webpage', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final navigations = <MethodCall>[];
    var defaultBrowserRequests = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'navigate') navigations.add(call);
      if (call.method == 'openDefaultBrowserSettings') {
        defaultBrowserRequests++;
        expect(call.arguments, isNull);
        if (defaultBrowserRequests == 1) {
          throw PlatformException(code: 'browser_registration_failed');
        }
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: createBookmarksFile(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('浏览器菜单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置').last);
    await tester.pumpAndSettle();
    expect(find.text('主页网址'), findsOneWidget);
    final originalTab = find.text('新标签页').first;
    final settingsTab = find.text('设置').first;
    expect(originalTab.hitTestable(), findsOneWidget);
    expect(settingsTab.hitTestable(), findsOneWidget);
    expect(
      tester.getTopLeft(originalTab).dx,
      lessThan(tester.getTopLeft(settingsTab).dx),
    );
    expect(navigations, hasLength(1));
    expect(find.text('新标签页').first, findsOneWidget);
    expect(find.text('设置'), findsNWidgets(2));
    final setDefault = find.widgetWithText(FilledButton, '设为默认浏览器');
    expect(setDefault, Platform.isWindows ? findsOneWidget : findsNothing);
    if (Platform.isWindows) {
      await tester.tap(setDefault);
      await tester.pumpAndSettle();
      expect(defaultBrowserRequests, 1);
      final error = find.text('Windows 未能注册「轻」为可选浏览器。');
      expect(error, findsOneWidget);
      await tester.tap(setDefault);
      await tester.pumpAndSettle();
      expect(defaultBrowserRequests, 2);
      expect(error, findsNothing);
    }
  });

  testWidgets('Address bar opens site information for the current origin', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 750);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    final nativeCalls = <MethodCall>[];
    final view = Platform.isWindows ? dispatcher.addDialogView(tester) : null;
    mockDialogWindow(tester, nativeCalls, view: view);
    var cookieException = 'https://example.com:443';
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'removeCookieException') {
        expect(call.arguments['site'], cookieException);
        cookieException = '';
      }
      return switch (call.method) {
        'privacyPreferences' => {
          'cookieExceptions': [if (cookieException.isNotEmpty) cookieException],
          'exceptionsWritable': true,
        },
        'openCurrentSitePanel' => 'encrypted',
        'defaultAudioInput' => {'status': 'present', 'name': '测试麦克风'},
        'sitePermissions' => {'camera': 'block'},
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => WindowsDialogHost(child: child!),
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: createBookmarksFile(),
          ),
        ),
      ),
    );
    expect(find.byTooltip('当前网站信息'), findsNothing);
    await tester.enterText(find.byType(TextField).first, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('state', {
          'id': 0,
          'url': url,
          'title': 'Example',
          'loading': false,
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('当前网站信息'));
    await tester.pumpAndSettle();
    expect(find.text('当前网站'), findsOneWidget);
    if (view != null) {
      expect(View.of(tester.element(find.text('当前网站'))).viewId, view.viewId);
      expect(nativeCalls.first.arguments, containsPair('tab', 0));
      expectPageNotParked(calls);
    }
    expect(find.text('连接已加密'), findsOneWidget);
    expect(find.text('阻止'), findsOneWidget);
    expect(find.text('Windows 默认输入：测试麦克风'), findsOneWidget);
    await tester.ensureVisible(find.text('移除例外'));
    await tester.tap(find.text('移除例外'));
    await tester.pumpAndSettle();
    expect(find.text('添加允许例外'), findsOneWidget);
    await tester.ensureVisible(find.text('重置权限'));
    expect(find.text('检测麦克风'), findsNothing);
    expect(find.text('打开 Windows 声音设置'), findsNothing);
    expect(find.text('重置权限'), findsOneWidget);
    expect(find.text('清除网站数据'), findsOneWidget);
    expect(calls.where((call) => call.method == 'siteCookieHosts'), isEmpty);
    expect(
      calls.singleWhere((call) => call.method == 'openCurrentSitePanel')
          .arguments['origin'],
      'https://example.com',
    );

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(calls.where((call) => call.method == 'closeCurrentSitePanel'), hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Clear browsing data uses the local dialog and selected actions', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: createBookmarksFile(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('浏览器菜单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('隐私与安全'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('删除浏览数据'));
    await tester.pumpAndSettle();
    expect(find.text('历史记录时间范围'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(calls.where((call) => call.method == 'clearBrowsingData'), isEmpty);

    await tester.tap(find.text('删除浏览数据'));
    await tester.pumpAndSettle();
    final dialog = find.byType(FloatingDialogFrame);
    Finder option(String label) =>
        find.descendant(of: dialog, matching: find.text(label));
    await tester.tap(option('浏览历史'));
    await tester.pumpAndSettle();
    await tester.tap(option('Cookie'));
    await tester.pumpAndSettle();
    await tester.tap(option('网页缓存'));
    await tester.pumpAndSettle();
    await tester.tap(option('删除数据'));
    await tester.pumpAndSettle();

    expect(
      calls.where((call) => call.method == 'clearBrowsingData')
          .map((call) => call.arguments['type']),
      ['cookies', 'cache'],
    );
    expect(calls.where((call) => call.method == 'openPrivacySettings'), isEmpty);
    expect(find.text('已删除所选浏览数据'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Main-frame load failure ends progress and retry restarts it', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final navigations = <MethodCall>[];
    final reloads = <MethodCall>[];
    final certificateDecisions = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'navigate') navigations.add(call);
      if (call.method == 'reload') reloads.add(call);
      if (call.method == 'continueCertificateRequest') {
        certificateDecisions.add(call);
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: createBookmarksFile(),
          ),
        ),
      ),
    );
    final address = find.byType(TextField).first;
    await tester.enterText(address, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump();
    final progress = find.byType(LinearProgressIndicator);
    expect(progress, findsOneWidget);

    Future<void> report({
      required bool failed,
      required String address,
      int? errorCode,
      int? certificateRequest,
      bool httpsUpgradeFailed = false,
    }) async {
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('state', {
            'id': 0,
            'url': address,
            'title': '',
            'loading': true,
            'failed': failed,
            'errorCode': errorCode,
            'certificateRequest': certificateRequest,
            'httpsUpgradeFailed': httpsUpgradeFailed,
            'progress': 0.1,
          }),
        ),
        (_) {},
      );
      await tester.pump();
    }

    await report(failed: true, address: url, errorCode: -201);
    expect(progress, findsNothing);
    expect(find.text('证书日期无效'), findsOneWidget);
    expect(find.text('打开安全设置'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump();
    expect(navigations, hasLength(1));
    expect(reloads.single.arguments['id'], 0);
    expect(find.text('证书日期无效'), findsOneWidget);
    await report(failed: true, address: url, errorCode: -105);
    expect(progress, findsNothing);
    expect(find.text('找不到网站'), findsOneWidget);
    await report(failed: true, address: url, errorCode: -118);
    expect(find.text('连接超时'), findsOneWidget);
    await report(failed: true, address: url, errorCode: 502);
    expect(find.text('网站网关错误（HTTP 502）'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('打开安全设置'), findsNothing);
    await report(failed: false, address: 'chrome-error://chromewebdata/');
    expect(progress, findsOneWidget);
    expect(tester.widget<TextField>(address).controller?.text, url);
    await report(
      failed: true,
      address: 'http://example.com/',
      errorCode: -20,
      httpsUpgradeFailed: true,
    );
    expect(find.text('无法建立 HTTPS 连接'), findsOneWidget);
    final continueButton = find.text('继续访问');
    await report(failed: true, address: url, errorCode: -206);
    expect(continueButton, findsNothing);
    for (final (address, request) in const [
      ('https://localhost:47990/', 42),
      ('https://192.168.3.10/ui/#/login', 43),
      ('https://www.example.com/', 44),
    ]) {
      final decisions = certificateDecisions.length;
      await report(
        failed: true,
        address: address,
        errorCode: -202,
        certificateRequest: request,
      );
      expect(find.text('证书不受信任'), findsOneWidget);
      expect(find.text(Uri.parse(address).authority), findsWidgets);
      expect(continueButton, findsOneWidget);
      expect(certificateDecisions, hasLength(decisions));
      await tester.tap(continueButton);
      await tester.pump();
      expect(certificateDecisions.last.arguments, {'id': 0, 'request': request});
    }
  });

  testWidgets('HTTPS authentication uses a draggable dialog and returns credentials', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final nativeCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    mockDialogWindow(tester, nativeCalls);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => WindowsDialogHost(child: child!),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: createBookmarksFile(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    const codec = StandardMethodCodec();
    const origin = 'https://localhost:47990';
    for (final action in ['登录', '取消', '关闭']) {
      final reply = Completer<Object?>();
      final delivery = messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(
          const MethodCall('httpAuthentication', {'id': 0, 'origin': origin}),
        ),
        (envelope) => reply.complete(
          envelope == null ? null : codec.decodeEnvelope(envelope),
        ),
      );
      await tester.pumpAndSettle();
      final title = find.text('网站需要登录');
      expect(find.byType(FloatingDialogFrame), findsOneWidget);
      expect(title, findsOneWidget);
      expect(find.text(origin), findsOneWidget);
      expect(reply.isCompleted, isFalse);
      if (action == '登录') {
        final password = find.widgetWithText(TextField, '密码');
        expect(tester.widget<TextField>(password).obscureText, isTrue);
        await tester.enterText(find.widgetWithText(TextField, '用户名'), 'fixture');
        await tester.enterText(password, 'fixture-password');
        await tester.tap(find.byTooltip('新建标签页'));
        await tester.pumpAndSettle();
        expect(title.hitTestable(), findsNothing);
        expect(reply.isCompleted, isFalse);
        await tester.tap(find.byKey(const ValueKey(0)).hitTestable());
        await tester.pumpAndSettle();
        expect(title.hitTestable(), findsOneWidget);
      }
      if (action == '关闭') {
        final before = tester.getCenter(title);
        await tester.drag(title, const Offset(80, 48));
        await tester.pumpAndSettle();
        expect(tester.getCenter(title).dx, greaterThan(before.dx + 40));
        expect(tester.getCenter(title).dy, greaterThan(before.dy + 20));
        await tester.tap(find.byTooltip('关闭'));
      } else {
        await tester.tap(find.text(action));
      }
      await tester.pumpAndSettle();
      await delivery;
      expect(
        await reply.future,
        action == '登录' ? ['fixture', 'fixture-password'] : null,
      );
    }
    if (Platform.isWindows) {
      expect(nativeCalls.map((call) => call.method), ['create', 'create', 'create']);
      expect(nativeCalls.map((call) => call.arguments), everyElement(containsPair('tab', 0)));
    } else {
      expect(nativeCalls, isEmpty);
    }
  });

  testWidgets('a closed native page can be reopened without closing Lightly', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: createBookmarksFile(),
          ),
        ),
      ),
    );
    final address = find.byType(TextField).first;
    await tester.enterText(address, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump();
    expect(calls.where((call) => call.method == 'navigate'), hasLength(1));
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('tabClosed', 0)),
      (_) {},
    );
    await tester.pump();
    expect(find.text('网页已关闭'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.widget<TextField>(address).controller?.text, url);
    await tester.tap(find.text('重新打开'));
    await tester.pump();
    await tester.pump();
    expect(calls.where((call) => call.method == 'exit'), isEmpty);
    final attempts = calls.where((call) => call.method == 'navigate');
    expect(attempts, hasLength(2));
    expect(attempts.last.arguments['url'], url);
    expect(find.text('网页已关闭'), findsNothing);
  });

  testWidgets(
    'Password manager URL and browser command open built-in settings',
    (tester) async {
      const passwords = MethodChannel('clear_download/browser_passwords');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      messenger.setMockMethodCallHandler(passwords, (_) async => []);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(passwords, null);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(
            body: BrowserHome(
              downloads: null,
              bookmarksFile: createBookmarksFile(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final menu = find.byTooltip('浏览器菜单');
      await tester.tap(menu);
      await tester.pumpAndSettle();
      expect(find.text('密码管理'), findsNothing);
      expect(find.text('填充已保存的账号'), findsNothing);
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField).first,
        'chrome://password-manager/passwords',
      );
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      expect(find.text('添加密码'), findsOneWidget);
      expect(calls.where((call) => call.method == 'navigate'), isEmpty);

      await tester.tap(find.widgetWithText(TextButton, '主页与活动'));
      await tester.pumpAndSettle();
      expect(find.text('添加密码'), findsNothing);
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('openPasswords'),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(find.text('添加密码'), findsOneWidget);
      await tester.tap(find.text('导入旧密码'));
      await tester.pumpAndSettle();
      expect(find.text('选择 CSV'), findsOneWidget);
      expect(find.text('打开旧密码库'), findsNothing);
      expect(calls.where((call) => call.method == 'openLegacyPasswords'), isEmpty);
    },
  );

  Future<List<Map<Object?, Object?>>> openBookmarks(
    WidgetTester tester,
    Map<String, Object>? bookmarks, {
    bool toolbar = false,
    bool hostDialogs = false,
    File? bookmarksFile,
    List<MethodCall>? browserCalls,
    Map<String, Object>? tabState,
    String? bookmarkBackground,
    Future<File?> Function(bool export)? chooseBookmarkHtmlFile,
  }) async {
    final file = bookmarksFile ?? createBookmarksFile();
    if (bookmarks != null) file.writeAsStringSync(jsonEncode(bookmarks));
    if (toolbar) {
      File('${file.parent.path}/bookmarks-bar.json').writeAsStringSync('true');
    }

    final messenger = tester.binding.defaultBinaryMessenger;
    final navigation = <Map<Object?, Object?>>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      browserCalls?.add(call);
      if (call.method == 'navigate') {
        navigation.add(call.arguments as Map<Object?, Object?>);
      }
      if (call.method == 'tabState') return tabState;
      if (call.method == 'captureBookmarkBackground') return bookmarkBackground;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [EditingLocalizationsDelegate()],
        builder: hostDialogs ? (_, child) => WindowsDialogHost(child: child!) : null,
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: file,
            chooseBookmarkHtmlFile: chooseBookmarkHtmlFile,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    if (toolbar) {
      await tester.runAsync(() async {
        await tester.pump();
        for (
          var i = 0;
          i < 20 &&
              find.byTooltip('管理书签').evaluate().isEmpty &&
              find.byTooltip('更多书签').evaluate().isEmpty;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          await tester.pump();
        }
      });
      return navigation;
    }
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyO);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    return navigation;
  }

  for (final (openHome, clickBookmark) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    testWidgets(
      'Startup honors page preference and bookmarks ($openHome, $clickBookmark)',
      (tester) async {
        const homeUrl = 'https://example.org/';
        final bookmarks = createBookmarksFile();
        File(
          '${bookmarks.parent.path}/browser-settings.json',
        ).writeAsStringSync(
          jsonEncode({'homeUrl': homeUrl, 'openHomeInNewTabs': openHome}),
        );
        final navigation = await openBookmarks(
          tester,
          {url: '启动测试书签'},
          toolbar: true,
          bookmarksFile: bookmarks,
        );
        expect(navigation, isEmpty);
        if (clickBookmark) {
          await tester.tap(find.text('启动测试书签'));
          await tester.pumpAndSettle();
        }
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('startupBrowserReady'),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
        expect(navigation.map((call) => call['url']), [
          if (clickBookmark) url else if (openHome) homeUrl,
        ]);
      },
    );
  }

  testWidgets('The bookmark address shows before the native browser replies', (
    tester,
  ) async {
    await openBookmarks(tester, {url: '首次打开书签'}, toolbar: true);
    final reply = Completer<void>();
    var navigationRequested = false;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'navigate') {
        navigationRequested = true;
        await reply.future;
      }
      return null;
    });
    await tester.tap(find.text('首次打开书签'));
    await tester.pump();
    await tester.pump();
    expect(navigationRequested, isTrue);
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller?.text,
      url,
    );
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    reply.complete();
    await tester.pump();
  });

  testWidgets('HTML import and export preserve a real folder named 收藏夹', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('clear_html_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final input = File('${directory.path}/in.html');
    final output = File('${directory.path}/out.html');
    const rootUrl = 'https://example.com/root';
    const folderUrl = 'https://example.com/folder';
    const childUrl = 'https://example.com/child';
    input.writeAsStringSync(
      exportBookmarkHtml(
        [
          (id: 'root', url: rootUrl, title: '默认书签', folder: null),
          (id: 'folder', url: folderUrl, title: '文件夹书签', folder: '收藏夹'),
          (id: 'child', url: childUrl, title: '子目录书签', folder: '收藏夹 ／ 子目录'),
        ],
        ['收藏夹', '收藏夹 ／ 子目录'],
      ),
    );

    await openBookmarks(tester, {
      'bookmarks': {rootUrl: '默认书签'},
      'folders': ['收藏夹'],
      'locations': {rootUrl: '收藏夹'},
    }, chooseBookmarkHtmlFile: (export) async => export ? output : input);

    Future<void> transfer(String label, String message) async {
      await tester.tap(find.byTooltip('导入或导出书签'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text(label));
        for (var i = 0; i < 60; i++) {
          await tester.pump();
          if (find.text(message).evaluate().isNotEmpty) return;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    }

    await transfer('导入书签 HTML…', '已导入 2 条书签，跳过 1 条已有书签');
    expect(find.byTooltip('默认收藏夹'), findsNothing);
    expect(find.widgetWithText(ListTile, '默认书签'), findsOneWidget);
    expect(find.byTooltip('收藏夹'), findsOneWidget);
    await tester.tap(find.byTooltip('收藏夹'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '默认书签'), findsNothing);
    expect(find.widgetWithText(ListTile, '文件夹书签'), findsOneWidget);
    await transfer('导出书签 HTML…', '已导出 3 条书签');
    final exported = parseBookmarkHtml(output.readAsStringSync());
    expect(exported.folders, {'收藏夹', '收藏夹 ／ 子目录'});
    expect(
      {for (final entry in exported.entries) entry.url: entry.folder},
      {rootUrl: null, folderUrl: '收藏夹', childUrl: '收藏夹 ／ 子目录'},
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Narrow bookmark bar moves hidden items into overflow', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(500, 700);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await openBookmarks(tester, {
      for (var i = 0; i < 6; i++) 'https://example.com/$i': '工具栏 Book $i',
    }, toolbar: true);
    expect(find.text('工具栏 Book 0'), findsOneWidget);
    expect(find.text('工具栏 Book 5'), findsNothing);
    await tester.tap(find.byTooltip('更多书签'));
    await tester.pumpAndSettle();
    final overflowButton = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '更多书签',
    );
    expect(
      tester
          .widget<IconButton>(overflowButton)
          .style
          ?.backgroundColor
          ?.resolve({}),
      const Color(0xffd4c6ef),
    );
    expect(find.widgetWithText(MenuItemButton, '管理书签'), findsOneWidget);
    expect(find.text('工具栏 Book 5'), findsOneWidget);
    await tester.tapAt(const Offset(10, 450));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(1800, 700);
    await tester.pumpAndSettle();
    expect(find.byTooltip('更多书签'), findsNothing);
    expect(find.text('工具栏 Book 5'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Dragging a visible bookmark between overflow items saves order',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(500, 700);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await openBookmarks(tester, {
        for (var i = 0; i < 6; i++) 'https://example.com/$i': '工具栏 Book $i',
      }, toolbar: true);

      final source = find.text('工具栏 Book 0');
      final overflow = find.byTooltip('更多书签');
      final before = find.widgetWithText(MenuItemButton, '工具栏 Book 4');
      final after = find.widgetWithText(MenuItemButton, '工具栏 Book 5');
      final drag = await tester.startGesture(
        tester.getCenter(source),
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(24, 0));
      await tester.pump();
      await drag.moveTo(tester.getCenter(overflow));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpAndSettle();
      await drag.moveTo(tester.getRect(after).topCenter + const Offset(0, 4));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();

      final moved = find.widgetWithText(MenuItemButton, '工具栏 Book 0');
      if (before.evaluate().isNotEmpty) {
        await tester.tapAt(const Offset(10, 450));
        await tester.pumpAndSettle();
      }
      expect(source, findsNothing);
      await tester.tap(overflow);
      await tester.pumpAndSettle();
      expect(
        tester.getCenter(moved).dy,
        greaterThan(tester.getCenter(before).dy),
      );
      expect(tester.getCenter(moved).dy, lessThan(tester.getCenter(after).dy));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('Dragging an overflow bookmark back to the bar saves order', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(630, 700);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final file = createBookmarksFile();
    await openBookmarks(
      tester,
      {for (var i = 0; i < 6; i++) 'https://example.com/$i': '工具栏 Book $i'},
      toolbar: true,
      bookmarksFile: file,
    );

    final before = find.widgetWithText(TextButton, '工具栏 Book 0');
    final after = find.widgetWithText(TextButton, '工具栏 Book 1');
    final moved = find.widgetWithText(TextButton, '工具栏 Book 5');
    final source = find.widgetWithText(MenuItemButton, '工具栏 Book 5');
    expect(moved, findsNothing);
    await tester.tap(find.byTooltip('更多书签'));
    await tester.pumpAndSettle();
    final drag = await tester.startGesture(
      tester.getCenter(source),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(24, 0));
    await tester.pump();
    await drag.moveTo(tester.getRect(after).centerLeft + const Offset(4, 0));
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();

    void expectBarOrder() {
      expect(
        tester.getCenter(moved).dx,
        greaterThan(tester.getCenter(before).dx),
      );
      expect(tester.getCenter(moved).dx, lessThan(tester.getCenter(after).dx));
    }

    expectBarOrder();
    await tester.pumpWidget(const SizedBox.shrink());
    await openBookmarks(tester, null, toolbar: true, bookmarksFile: file);
    expectBarOrder();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final includeDirect in [false, true]) {
    testWidgets(
      'Both folder actions only open direct bookmarks (direct: $includeDirect)',
      (tester) async {
        const first = 'https://example.com/first';
        const second = 'https://example.com/second';
        const direct = 'https://example.com/direct';
        const otherDirect = 'https://example.com/other-direct';
        final expected = [
          if (includeDirect) ...[direct, otherDirect],
        ];
        final navigation = await openBookmarks(tester, {
          'bookmarks': {
            if (includeDirect) direct: '父目录书签',
            if (includeDirect) otherDirect: '父目录另一条书签',
            first: '子目录书签',
            second: '孙目录书签',
            url: '其他书签',
          },
          'folders': ['父目录', '父目录 ／ 子目录', '父目录 ／ 子目录 ／ 孙目录'],
          'locations': {
            if (includeDirect) direct: '父目录',
            if (includeDirect) otherDirect: '父目录',
            first: '父目录 ／ 子目录',
            second: '父目录 ／ 子目录 ／ 孙目录',
          },
        }, toolbar: true);
        final folder = find.widgetWithText(TextButton, '父目录');

        await tester.tap(folder);
        await tester.pumpAndSettle();
        final openAll = find.widgetWithText(MenuItemButton, '全部打开');
        if (includeDirect) {
          await tester.tap(openAll);
        } else {
          expect(openAll, findsNothing);
          await tester.tapAt(const Offset(10, 450));
        }
        await tester.pumpAndSettle();
        expect(navigation.map((call) => call['url']), expected);
        if (expected.length > 1) {
          expect(navigation.map((call) => call['source']), everyElement('bookmark_batch'));
        }
        expect(
          navigation.map((call) => call['id']).toSet(),
          hasLength(expected.length),
        );
        navigation.clear();

        await tester.tap(
          folder,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        final contextOpenAll = find.widgetWithText(
          PopupMenuItem<String>,
          '打开所有书签',
        );
        expect(
          tester.widget<PopupMenuItem<String>>(contextOpenAll).enabled,
          includeDirect,
        );
        if (includeDirect) await tester.tap(contextOpenAll);
        await tester.pumpAndSettle();
        expect(navigation.map((call) => call['url']), expected);
        expect(
          navigation.map((call) => call['id']).toSet(),
          hasLength(expected.length),
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('Bookmark context menus clip the page only around the popup', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    await openBookmarks(
      tester,
      {
        'bookmarks': {url: '工具栏书签'},
        'folders': ['工具栏文件夹'],
        'locations': <String, String>{},
      },
      toolbar: true,
      browserCalls: calls,
    );
    await tester.tap(find.widgetWithText(TextButton, '工具栏书签'));
    await tester.pumpAndSettle();

    for (final (label, action) in [('工具栏书签', '复制网址'), ('工具栏文件夹', '打开所有书签')]) {
      calls.clear();
      await tester.tap(
        find.widgetWithText(TextButton, label),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pump();
      expect(find.text(action), findsOneWidget);
      expect(calls.where((call) => call.method == 'select'), isEmpty);
      await tester.pump(const Duration(milliseconds: 350));
      final updates = calls.where(
        (call) => call.method == 'setBookmarkMenuRegions',
      );
      final regions = updates.single.arguments as Map;
      expect(regions['rectangles'], hasLength(1));

      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('dismissBookmarkMenus'),
        ),
        null,
      );
      await tester.pumpAndSettle();
      expect(find.text(action), findsNothing);
      final cleared =
          calls
                  .lastWhere((call) => call.method == 'setBookmarkMenuRegions')
                  .arguments
              as Map;
      expect(cleared['rectangles'], isEmpty);
      expect(calls.where((call) => call.method == 'select'), isEmpty);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Bookmark bar supports reordering and dropping into folders', (
    tester,
  ) async {
    await openBookmarks(tester, {
      'bookmarks': {
        'https://example.com/one': '工具甲',
        'https://example.com/two': '工具乙',
      },
      'folders': ['目标文件夹', '目标文件夹 ／ 子文件夹'],
      'locations': <String, String>{},
    }, toolbar: true);
    final first = find.text('工具甲');
    final second = find.text('工具乙');
    await tester.tap(
      first,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('复制网址'), findsOneWidget);
    expect(find.text('新建文件夹…'), findsNothing);
    expect(
      tester.getCenter(find.text('删除书签')).dy,
      greaterThan(tester.getCenter(find.text('编辑书签…')).dy),
    );
    await tester.tapAt(const Offset(790, 540));
    await tester.pumpAndSettle();
    final summary = find.byTooltip('工具甲\nhttps://example.com/one');
    expect(summary, findsOneWidget);
    Future<void> drag(Finder source, Offset destination) async {
      final gesture = await tester.startGesture(
        tester.getCenter(source),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(24, 0));
      await tester.pump();
      expect(
        find.byWidgetPredicate(
          (widget) => widget is TooltipVisibility && !widget.visible,
        ),
        findsWidgets,
      );
      await gesture.moveTo(destination);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await drag(second, tester.getTopLeft(first) + const Offset(2, 5));
    expect(tester.getCenter(second).dx, lessThan(tester.getCenter(first).dx));
    final folder = find.widgetWithText(TextButton, '目标文件夹');
    final gesture = await tester.startGesture(
      tester.getCenter(second),
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveBy(const Offset(-24, 0));
    await tester.pump();
    await gesture.moveTo(tester.getCenter(folder));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    final nested = find.widgetWithText(SubmenuButton, '子文件夹');
    expect(nested, findsOneWidget);
    await gesture.moveTo(tester.getCenter(nested));
    await tester.pump(const Duration(milliseconds: 600));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(second, findsNothing);
    await tester.tap(folder);
    await tester.pumpAndSettle();
    await tester.tap(nested);
    await tester.pumpAndSettle();
    expect(second, findsOneWidget);
    expect(find.byTooltip('工具乙\nhttps://example.com/two'), findsOneWidget);
    const highlight = Color(0xffd4c6ef);
    expect(
      tester.widget<TextButton>(folder).style?.backgroundColor?.resolve({}),
      highlight,
    );
    expect(
      tester.widget<SubmenuButton>(nested).style?.backgroundColor?.resolve({}),
      highlight,
    );
    await drag(second, tester.getTopLeft(first) + const Offset(2, 5));
    expect(tester.getCenter(second).dx, lessThan(tester.getCenter(first).dx));
    expect(tester.getCenter(second).dy, tester.getCenter(first).dy);
    await tester.tap(folder);
    await tester.pumpAndSettle();
    await drag(nested, tester.getTopLeft(first) + const Offset(2, 5));
    expect(find.widgetWithText(TextButton, '子文件夹'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Dragging within a bookmark menu saves the new order', (
    tester,
  ) async {
    await openBookmarks(tester, {
      'bookmarks': {
        'https://example.com/a': '顺序甲',
        'https://example.com/b': '顺序乙',
      },
      'folders': ['排序目录'],
      'locations': {
        'https://example.com/a': '排序目录',
        'https://example.com/b': '排序目录',
      },
    }, toolbar: true);
    final folder = find.widgetWithText(TextButton, '排序目录');
    await tester.tap(folder);
    await tester.pumpAndSettle();
    final first = find.widgetWithText(MenuItemButton, '顺序甲');
    final second = find.widgetWithText(MenuItemButton, '顺序乙');
    final drag = await tester.startGesture(
      tester.getCenter(second),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(24, 0));
    await tester.pump();
    await drag.moveTo(tester.getRect(first).topCenter + const Offset(0, 4));
    await tester.pump();
    expect(find.text('调整顺序：排序目录'), findsOneWidget);
    await drag.up();
    await tester.pumpAndSettle();
    await tester.tap(folder);
    await tester.pumpAndSettle();
    expect(tester.getCenter(second).dy, lessThan(tester.getCenter(first).dy));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Hover switches folders only while a bookmark menu is open', (
    tester,
  ) async {
    await openBookmarks(tester, {
      'bookmarks': {
        'https://example.com/a': '菜单甲',
        'https://example.com/b': '菜单乙',
      },
      'folders': ['目录甲', '目录乙'],
      'locations': {
        'https://example.com/a': '目录甲',
        'https://example.com/b': '目录乙',
      },
    }, toolbar: true);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    final second = tester.getCenter(find.widgetWithText(TextButton, '目录乙'));
    await mouse.addPointer(location: second);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('菜单乙'), findsNothing);
    await mouse.moveTo(
      tester.getCenter(find.widgetWithText(TextButton, '目录甲')),
    );
    await tester.tap(find.widgetWithText(TextButton, '目录甲'));
    await tester.pumpAndSettle();
    expect(find.text('菜单甲'), findsOneWidget);
    Rect menuBounds(String label) => tester.getRect(
      find
          .ancestor(of: find.text(label), matching: find.byType(Material))
          .first,
    );
    final firstMenuTop = menuBounds('菜单甲').top;
    expect(
      firstMenuTop,
      greaterThanOrEqualTo(
        tester.getRect(find.widgetWithText(TextButton, '目录甲')).bottom,
      ),
    );
    await mouse.moveTo(second + const Offset(1, 0));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('菜单甲'), findsNothing);
    expect(find.text('菜单乙'), findsOneWidget);
    expect(menuBounds('菜单乙').top, firstMenuTop);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Hovering menu arrows scrolls in both directions', (
    tester,
  ) async {
    const folder = '长书签目录';
    final urls = [for (var i = 0; i < 40; i++) 'https://example.com/$i'];
    await openBookmarks(tester, {
      'bookmarks': {for (final url in urls) url: url},
      'folders': [folder],
      'locations': {for (final url in urls) url: folder},
    }, toolbar: true);
    await tester.tap(find.widgetWithText(TextButton, folder));
    await tester.pumpAndSettle();
    final down = find.byKey(const ValueKey('bookmark-menu-scroll-down'));
    final up = find.byKey(const ValueKey('bookmark-menu-scroll-up'));
    final openAll = find.widgetWithText(MenuItemButton, '全部打开');
    expect(tester.getRect(down).bottom, tester.getRect(openAll).top);
    final scrollViewport = find
        .ancestor(
          of: find.text(urls.first),
          matching: find.byType(SingleChildScrollView),
        )
        .first;
    expect(tester.getRect(scrollViewport).bottom, tester.getRect(down).top);
    final position = Scrollable.of(
      tester.element(find.text(urls.first)),
    ).position;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(0, 0));
    await mouse.moveTo(tester.getCenter(down));
    await tester.pump(const Duration(milliseconds: 320));
    final scrolled = position.pixels;
    expect(scrolled, greaterThan(0));
    await mouse.moveTo(tester.getCenter(up));
    await tester.pump(const Duration(milliseconds: 160));
    expect(position.pixels, lessThan(scrolled));
    await mouse.moveTo(const Offset(0, 0));
    final stopped = position.pixels;
    await tester.pump(const Duration(milliseconds: 320));
    expect(position.pixels, stopped);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Browser menu keeps the page active and lets the window close', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    await openBookmarks(
      tester,
      {url: '测试网页'},
      toolbar: true,
      browserCalls: calls,
    );
    await tester.tap(find.widgetWithText(TextButton, '测试网页'));
    await tester.pumpAndSettle();
    calls.clear();

    await tester.tap(find.byTooltip('浏览器菜单'));
    await tester.pumpAndSettle();
    expect(find.text('浏览历史'), findsOneWidget);
    expect(calls.where((call) => call.method == 'select'), isEmpty);
    final regionCall = calls.lastWhere(
      (call) => call.method == 'setBookmarkMenuRegions',
    );
    final regions = regionCall.arguments as Map;
    expect(regions['id'], 0);
    expect(regions['rectangles'], hasLength(1));
    final surface = find.ancestor(
      of: find.text('浏览历史'),
      matching: find.byWidgetPredicate(
        (widget) => widget is Material && widget.elevation == 2,
      ),
    );
    final bounds = tester.getRect(surface).inflate(2);
    expect((regions['rectangles'] as List).single, [
      bounds.left.round(),
      bounds.top.round(),
      bounds.right.round(),
      bounds.bottom.round(),
    ]);

    if (!Platform.isMacOS) {
      await tester.tap(find.byTooltip('关闭窗口'));
      await tester.pumpAndSettle();
      expect(calls.where((call) => call.method == 'exit'), hasLength(1));
      expect(find.text('浏览历史'), findsNothing);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('DPI changes refresh menu cutouts and the one-pixel splitter', (
    tester,
  ) async {
    const size = Size(1920, 1080);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final calls = <MethodCall>[];
    await openBookmarks(
      tester,
      {url: '测试网页'},
      toolbar: true,
      browserCalls: calls,
    );
    await tester.tap(find.widgetWithText(TextButton, '测试网页'));
    await tester.pumpAndSettle();
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('devtoolsSplitter', {
          'id': 0,
          'left': 400.0,
          'top': 120.0,
          'width': 6.0,
          'height': 400.0,
          'horizontal': false,
          'active': false,
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    final line = find.byWidgetPredicate(
      (widget) =>
          widget is ColoredBox && widget.color == const Color(0xffc11f31),
    );
    expect(tester.getSize(line).width, 1);
    await tester.tap(find.byTooltip('浏览器菜单'));
    await tester.pumpAndSettle();
    final regions = calls.where((call) => call.method == 'setBookmarkMenuRegions');
    final initial = regions.last.arguments as Map;
    expect(initial['rectangles'], hasLength(1));
    for (final scale in [2.0, 1.0]) {
      calls.clear();
      tester.view.physicalSize = size * scale;
      tester.view.devicePixelRatio = scale;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));
      expect(find.text('浏览历史'), findsOneWidget);
      expect(regions.single.arguments, initial);
      expect(tester.getSize(line).width, 1 / scale);
    }

    // Windows can apply the resolution first, then change only the DPI
    // while the maximized window stays at 3840 x 2160 physical pixels.
    await tester.tap(find.byTooltip('浏览器菜单'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = size * 2;
    await tester.pumpAndSettle();
    expect(tester.getSize(line).width, 1);
    final menu = find.byTooltip('浏览器菜单');
    final bookmark = find.widgetWithText(TextButton, '测试网页');
    final menuRight = tester.getTopRight(menu).dx;
    final textHeight = tester.getSize(bookmark).height;
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    expect(tester.getSize(line).width, 0.5);
    expect(menuRight - tester.getTopRight(menu).dx, size.width);
    expect(tester.getSize(bookmark).height, textHeight);
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.text('浏览历史').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);

  testWidgets('Tab context menu clones a page and closes tabs on either side', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    final navigation = await openBookmarks(
      tester,
      {url: '测试网页'},
      toolbar: true,
      browserCalls: calls,
    );
    await tester.tap(find.widgetWithText(TextButton, '测试网页'));
    await tester.pumpAndSettle();

    Future<void> openTabMenu(Finder tab) async {
      await tester.tap(tab, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
    }

    final tabs = find.text('新标签页');
    await openTabMenu(tabs.first);
    await tester.tap(find.text('克隆标签页'));
    await tester.pumpAndSettle();
    expect(tabs, findsNWidgets(2));
    expect(navigation.last, _navigationArgs(1, url));

    await tester.tap(find.byTooltip('新建标签页'));
    await tester.pumpAndSettle();
    await openTabMenu(tabs.at(1));
    await tester.tap(find.text('批量关闭标签页'));
    await tester.pumpAndSettle();
    expect(find.text('关闭左侧标签页'), findsOneWidget);
    expect(find.text('关闭右侧标签页'), findsOneWidget);
    final cutouts =
        calls
                .lastWhere((call) => call.method == 'setBookmarkMenuRegions')
                .arguments
            as Map;
    expect(cutouts['rectangles'], hasLength(2));
    expect(
      (cutouts['rectangles'] as List).map((region) => (region as List).last),
      everyElement(20),
    );

    await tester.tap(find.text('关闭其他标签页'));
    await tester.pumpAndSettle();
    expect(tabs, findsOneWidget);
    expect(
      calls
          .where((call) => call.method == 'close')
          .map((call) => (call.arguments as Map)['id']),
      [0, 2],
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Tab menu pins, mutes and restores a closed page', (tester) async {
    final calls = <MethodCall>[];
    final navigation = await openBookmarks(
      tester,
      {url: '测试网页'},
      toolbar: true,
      browserCalls: calls,
      tabState: {'id': 0, 'url': url, 'title': '测试网页'},
    );
    await tester.tap(find.widgetWithText(TextButton, '测试网页'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    Future<void> openTabMenu(Finder tab) async {
      await tester.tap(tab, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
    }

    final first = find.byKey(const ValueKey(0));
    await openTabMenu(first);
    await tester.tap(find.text('将标签页静音'));
    await tester.pumpAndSettle();
    expect(calls.where((call) => call.method == 'toggleTabMute'), hasLength(1));

    await openTabMenu(first);
    await tester.tap(find.text('固定标签页'));
    await tester.pumpAndSettle();
    expect(tester.getSize(first).width, lessThan(60));
    expect(
      find.descendant(of: first, matching: find.byTooltip('关闭标签页')),
      findsNothing,
    );

    await tester.tap(find.byTooltip('新建标签页'));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(first).dx,
      lessThan(tester.getTopLeft(find.byKey(const ValueKey(1))).dx),
    );
    final firstBounds = tester.getRect(first);
    final secondTab = find.byKey(const ValueKey(1));
    final secondBounds = tester.getRect(secondTab);
    await tester.tapAt(Offset(firstBounds.center.dx, firstBounds.top + 2));
    await tester.pumpAndSettle();
    expect(calls.lastWhere((call) => call.method == 'select').arguments['id'], 0);
    await tester.tapAt(Offset(secondBounds.center.dx, secondBounds.bottom - 2));
    await tester.pumpAndSettle();
    expect(calls.lastWhere((call) => call.method == 'select').arguments['id'], 1);
    await openTabMenu(first);
    await tester.tap(find.text('取消固定标签页'));
    await tester.pumpAndSettle();
    await tester.tap(first);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: first, matching: find.byTooltip('关闭标签页')));
    await tester.pumpAndSettle();

    await openTabMenu(find.byKey(const ValueKey(1)));
    await tester.tap(find.text('恢复刚关闭的标签页'));
    await tester.pumpAndSettle();
    expect(navigation.last, _navigationArgs(2, url));

    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey(2)),
        matching: find.byTooltip('关闭标签页'),
      ),
    );
    await tester.pumpAndSettle();
    final messenger = tester.binding.defaultBinaryMessenger;
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('shortcut', 84)),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(navigation.last, _navigationArgs(3, url));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('View source opens a separate browser tab', (tester) async {
    final calls = <MethodCall>[];
    await openBookmarks(
      tester,
      {url: '测试网页'},
      toolbar: true,
      browserCalls: calls,
      tabState: {'id': 0, 'url': url, 'title': '测试网页'},
    );
    await tester.tap(find.widgetWithText(TextButton, '测试网页'));
    await tester.pumpAndSettle();
    calls.clear();

    final sourceUrl = 'view-source:$url';
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('viewSource', sourceUrl),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();

    expect(
      calls.where((call) => call.method == 'navigate').single.arguments,
      _navigationArgs(1, sourceUrl),
    );
    expect(calls.where((call) => call.method == 'close'), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Web links open foreground and background tabs', (tester) async {
    final calls = <MethodCall>[];
    await openBookmarks(tester, null, toolbar: true, browserCalls: calls);
    const target = 'https://example.com/new-link';
    for (final background in [false, true]) {
      calls.clear();
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('openWebLink', {'url': target, 'background': background}),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(
        calls.where((call) => call.method == 'navigate').single.arguments,
        _navigationArgs(
          background ? 2 : 1,
          target,
          source: background ? 'link_background' : null,
        ),
      );
      expect(
        calls.where((call) => call.method == 'select'),
        background ? isEmpty : isNotEmpty,
      );
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Windows opens startup and subsequent system links in order', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final navigations = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'navigate') navigations.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: createBookmarksFile(),
            initialUrl: url,
          ),
        ),
      ),
    );
    const second = 'http://example.com/second?a=1&b=2';
    const third = 'https://example.com/third#section';
    for (final target in [second, 'file:///C:/example.html', third]) {
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('openExternalUrl', target),
        ),
        (_) {},
      );
    }
    await tester.pumpAndSettle();
    expect(navigations, [
      _navigationArgs(0, url),
      _navigationArgs(1, second),
      _navigationArgs(2, third),
    ]);
  }, skip: !Platform.isWindows);

  testWidgets('Browser tools target the active webpage', (tester) async {
    final calls = <MethodCall>[];
    await openBookmarks(
      tester,
      {url: '测试网页'},
      toolbar: true,
      browserCalls: calls,
      tabState: {'id': 0, 'url': url, 'title': '测试网页'},
    );
    await tester.tap(find.widgetWithText(TextButton, '测试网页'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    calls.clear();
    const actions = {
      '打开开发者工具': 'devtoolsToggle',
      '手机预览 · 竖屏': 'mobilePortrait',
      '手机预览 · 横屏': 'mobileLandscape',
      '恢复桌面预览': 'mobileDesktop',
    };
    for (final action in actions.entries) {
      await tester.tap(find.byTooltip('浏览器菜单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开发者工具'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(action.key));
      await tester.pumpAndSettle();
      expect(
        calls.where((call) => call.method == action.value).single.arguments,
        {'id': 0},
      );
    }
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('devtoolsState', {'id': 0}),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('DevTools 停靠位置'), findsNothing);
    Future<void> splitter(bool active) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('devtoolsSplitter', {
            'id': 0,
            'left': 400.0,
            'top': 120.0,
            'width': 6.0,
            'height': 400.0,
            'horizontal': false,
            'active': active,
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    final redSplit = find.byWidgetPredicate(
      (widget) =>
          widget is ColoredBox && widget.color == const Color(0xffc11f31),
    );
    await splitter(false);
    expect(redSplit, findsOneWidget);
    expect(tester.getSize(redSplit).width, 1 / tester.view.devicePixelRatio);
    if (Platform.isLinux) {
      final origin = tester.getCenter(redSplit);
      final gesture = await tester.startGesture(origin);
      await gesture.moveBy(const Offset(30, 0));
      await gesture.moveBy(const Offset(60, 0));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(
        calls.lastWhere((call) => call.method == 'devtoolsResize').arguments,
        {'id': 0, 'position': (origin.dx + 90).round()},
      );
    }
    await splitter(true);
    expect(redSplit, findsNWidgets(2));
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('mobilePreviewState', {
          'id': 0,
          'enabled': true,
          'width': 390,
          'height': 844,
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    final previewWidth = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.controller?.text == '390',
    );
    await tester.enterText(previewWidth, '400');
    await tester.tap(find.text('应用'));
    expect(calls.last.method, 'mobileResize');
    expect(calls.last.arguments, {
      'id': 0,
      'width': 400,
      'height': 844,
      'dpr': 300,
    });
    await tester.tap(find.byTooltip('切换横竖屏'));
    expect(calls.last.method, 'mobileRotate');
    Future<void> choose(
      String trigger,
      String option,
      String method,
      Map<String, int> arguments,
    ) async {
      await tester.tap(find.text(trigger));
      await tester.pumpAndSettle();
      await tester.tap(find.text(option));
      await tester.pumpAndSettle();
      expect(
        calls.lastWhere((call) => call.method == method).arguments,
        arguments,
      );
    }

    await choose('自适应', 'iPhone SE', 'mobileResize', {
      'id': 0,
      'width': 375,
      'height': 667,
      'dpr': 200,
    });
    await choose('适合窗口大小', '75%', 'mobileZoom', {'id': 0, 'zoom': 75});
    await choose('已停用节流模式', '离线', 'mobileNetwork', {
      'id': 0,
      'download': 0,
      'upload': 0,
      'latency': 0,
      'offline': 1,
    });
    await choose('Save-Data · 默认', 'Save-Data · 已开启', 'mobileSaveData', {
      'id': 0,
      'mode': 1,
    });
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('mobilePreviewBounds', {
          'id': 0,
          'left': 300.0,
          'width': 400.0,
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    final more = find.byTooltip('更多设备预览选项');
    expect(tester.getRect(more).right, closeTo(700, 8));
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text('缩放'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('100%'));
    await tester.pumpAndSettle();
    expect(calls.lastWhere((call) => call.method == 'mobileZoom').arguments, {
      'id': 0,
      'zoom': 100,
    });
    await tester.tap(find.byTooltip('浏览器菜单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开发者工具'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭开发者工具'));
    await tester.pumpAndSettle();
    expect(
      calls.where((call) => call.method == 'devtoolsClose').single.arguments,
      {'id': 0},
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('An open bookmark folder lets the window close in one click', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    await openBookmarks(
      tester,
      {
        'bookmarks': {url: '目录书签'},
        'folders': ['测试目录'],
        'locations': {url: '测试目录'},
      },
      toolbar: true,
      browserCalls: calls,
    );
    await tester.tap(find.widgetWithText(TextButton, '测试目录'));
    await tester.pumpAndSettle();
    expect(find.text('目录书签'), findsOneWidget);
    if (!Platform.isMacOS) {
      await tester.tap(find.byTooltip('关闭窗口'));
      await tester.pumpAndSettle();
      expect(find.text('目录书签'), findsNothing);
      expect(calls.where((call) => call.method == 'exit'), hasLength(1));
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Manually saving a bookmark preserves its favicon on reload', (
    tester,
  ) async {
    const icon =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=';
    final file = createBookmarksFile();
    await openBookmarks(
      tester,
      {},
      toolbar: true,
      bookmarksFile: file,
      tabState: {'id': 0, 'url': url, 'title': '手动书签', 'favicon': icon},
    );
    final address = find.byType(TextField).first;
    await tester.enterText(address, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('收藏此页 (Ctrl+D)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    final saved = jsonDecode(file.readAsStringSync()) as Map;
    expect(saved['icons'], {'https://example.com': icon});

    await tester.pumpWidget(const SizedBox.shrink());
    await openBookmarks(tester, null, toolbar: true, bookmarksFile: file);
    final bookmark = find.widgetWithText(TextButton, '手动书签');
    expect(
      find.descendant(of: bookmark, matching: find.byType(Image)),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Bookmark dialog selects a nested folder from the tree', (
    tester,
  ) async {
    final file = createBookmarksFile();
    const nested = '工作${bookmarkFolderSeparator}资料';
    final longTitle = List.filled(40, '测试网页').join();
    await openBookmarks(
      tester,
      {
        'bookmarks': <String, String>{},
        'folders': ['工作', nested],
        'locations': <String, String>{},
      },
      bookmarksFile: file,
      toolbar: true,
      tabState: {'id': 0, 'url': url, 'title': longTitle},
    );
    final address = find.byType(TextField).first;
    await tester.enterText(address, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('收藏此页 (Ctrl+D)'));
    await tester.pumpAndSettle();
    final dialog = find.byType(FloatingDialogFrame);
    final surface = find.descendant(of: dialog, matching: find.byType(Material));
    expect(tester.getSize(surface.first).width, 500);
    final name = find.descendant(
      of: find.widgetWithText(TextFormField, '名称'),
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(name).controller.text, longTitle);
    final leaf = find.descendant(of: dialog, matching: find.text('资料'));
    final createFolder = find.descendant(
      of: dialog,
      matching: find.text('新建文件夹'),
    );
    final doneY = tester.getCenter(find.text('完成')).dy;
    expect(tester.getCenter(createFolder).dy, closeTo(doneY, 1));
    expect(tester.getCenter(find.text('移除')).dy, closeTo(doneY, 1));
    expect(leaf, findsNothing);
    await tester.tap(find.byTooltip('展开「工作」'));
    await tester.pumpAndSettle();
    await tester.tap(leaf);
    await tester.pumpAndSettle();
    final selected = tester
        .element(leaf)
        .findAncestorWidgetOfExactType<Material>();
    expect(
      selected?.color,
      Theme.of(tester.element(leaf)).colorScheme.primaryContainer,
    );
    final root = find.descendant(of: dialog, matching: find.text('书签顶层'));
    expect(
      tester.element(root).findAncestorWidgetOfExactType<Material>()?.color,
      Colors.transparent,
    );
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    final saved = jsonDecode(file.readAsStringSync()) as Map;
    expect((saved['locations'] as Map).values, [nested]);

    await tester.tap(find.byTooltip('编辑书签 (Ctrl+D)'));
    await tester.pumpAndSettle();
    expect(leaf, findsOneWidget);
    expect(find.byTooltip('折叠「工作」'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Bookmark URL edits keep the folder, order and other bookmarks', (
    tester,
  ) async {
    const replacement = 'https://example.com/other';
    const folder = '工作';
    const initial = {
      'bookmarks': {url: '原书签', replacement: '另一书签'},
      'folders': [folder],
      'locations': {url: folder, replacement: folder},
      'order': {folder: ['url:$url', 'url:$replacement']},
    };
    final file = createBookmarksFile();
    await openBookmarks(
      tester,
      initial,
      toolbar: true,
      bookmarksFile: file,
      tabState: {'id': 0, 'url': url, 'title': '当前页面'},
    );
    await tester.enterText(find.byType(TextField).first, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    final edit = find.byTooltip('编辑书签 (Ctrl+D)');
    final field = find.descendant(
      of: find.widgetWithText(TextFormField, '网址'),
      matching: find.byType(EditableText),
    );
    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(field).controller.text, url);
    final before = file.readAsStringSync();

    await tester.enterText(field, '无效网址');
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.text('请输入有效的 HTTP 或 HTTPS 网址'), findsOneWidget);

    await tester.enterText(field, replacement);
    await tester.tap(find.byTooltip('关闭书签弹窗'));
    await tester.pumpAndSettle();
    expect(find.byType(FloatingDialogFrame), findsNothing);
    expect(file.readAsStringSync(), before);

    await tester.tap(edit);
    await tester.pumpAndSettle();
    await tester.enterText(field, ' $replacement ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.byType(FloatingDialogFrame), findsNothing);

    final saved = jsonDecode(file.readAsStringSync()) as Map;
    final bookmarks = (saved['bookmarks'] as Map).cast<String, String>();
    final editedKey = bookmarks.keys.singleWhere((key) => key != replacement);
    expect(editedKey.split('\u0000').first, replacement);
    expect(bookmarks, {editedKey: '原书签', replacement: '另一书签'});
    expect(saved['locations'], {editedKey: folder, replacement: folder});
    expect(saved['order'], {folder: ['url:$editedKey', 'url:$replacement']});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('About shows and copies the current build over the live web tab', (
    tester,
  ) async {
    final nativeCalls = <MethodCall>[];
    final browserCalls = <MethodCall>[];
    final view = dispatcher.addDialogView(tester);
    mockDialogWindow(tester, nativeCalls, view: view);
    final navigation = await openBookmarks(
      tester,
      {},
      toolbar: true,
      hostDialogs: true,
      browserCalls: browserCalls,
      tabState: {'id': 0, 'url': url, 'title': '测试网页'},
    );
    final address = find.byType(TextField).first;
    await tester.enterText(address, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    navigation.clear();
    browserCalls.clear();

    final messenger = tester.binding.defaultBinaryMessenger;
    final copied = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.byTooltip('浏览器菜单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('关于轻'));
    await tester.pumpAndSettle();

    final dialog = find.byType(FloatingDialogFrame);
    final heading = find.descendant(of: dialog, matching: find.text('关于轻'));
    expect(View.of(tester.element(heading)).viewId, view.viewId);
    expect(nativeCalls.first.arguments, containsPair('tab', 0));
    expect(nativeCalls.map((call) => call.method), contains('layout'));
    expect(appBuildName, isNotEmpty);
    expect(appBuildNumber, isNotEmpty);
    expect(find.text('版本 $appBuildName'), findsOneWidget);
    expect(find.text('构建号 $appBuildNumber'), findsOneWidget);
    final origin = tester.getTopLeft(heading);
    await tester.drag(heading, const Offset(60, 30));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(heading).dx, greaterThan(origin.dx));
    await tester.tap(find.byTooltip('复制版本号'));
    await tester.pumpAndSettle();
    expect(copied, ['$appBuildName+$appBuildNumber']);
    expect(find.byTooltip('版本号已复制'), findsOneWidget);

    await tester.tap(
      find.descendant(of: dialog, matching: find.byTooltip('关闭')),
    );
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(nativeCalls.last.method, 'close');
    expectPageNotParked(browserCalls);
    expect(navigation, isEmpty);
    expect(tester.widget<TextField>(address).controller!.text, url);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);

  testWidgets('Bookmark manager edits stay in the Flutter tab on Windows', (
    tester,
  ) async {
    final nativeCalls = <MethodCall>[];
    final browserCalls = <MethodCall>[];
    mockDialogWindow(tester, nativeCalls, view: dispatcher.addDialogView(tester));
    await openBookmarks(
      tester,
      {url: '网页书签'},
      browserCalls: browserCalls,
      hostDialogs: true,
    );
    await tester.tap(
      find.text('网页书签'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    browserCalls.clear();
    await tester.tap(find.text('编辑书签…'));
    await tester.pumpAndSettle();
    final title = find.text('编辑书签');
    expect(View.of(tester.element(title)).viewId, tester.view.viewId);
    expect(nativeCalls, isEmpty);
    expectPageNotParked(browserCalls);
    await tester.tap(find.byTooltip('关闭书签弹窗'));
    await tester.pumpAndSettle();
    expect(title, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);

  testWidgets('Bookmark and nested folder dialogs share a live web tab window', (
    tester,
  ) async {
    final nativeCalls = <MethodCall>[];
    final browserCalls = <MethodCall>[];
    final view = dispatcher.addDialogView(tester);
    mockDialogWindow(tester, nativeCalls, view: view);
    await openBookmarks(
      tester,
      {},
      toolbar: true,
      hostDialogs: true,
      browserCalls: browserCalls,
      tabState: {'id': 0, 'url': url, 'title': '测试网页'},
    );
    await tester.enterText(find.byType(TextField).first, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    browserCalls.clear();
    await tester.tap(find.byTooltip('收藏此页 (Ctrl+D)'));
    await tester.pumpAndSettle();
    final title = find.text('已添加书签');
    expect(View.of(tester.element(title)).viewId, view.viewId);
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = call.arguments['text'] as String;
        }
        if (call.method == 'Clipboard.hasStrings') {
          return {'value': clipboard != null};
        }
        return null;
      },
    );
    for (final label in ['名称', '网址']) {
      final field = find.widgetWithText(TextField, label);
      await tester.tap(field);
      await tester.pumpAndSettle();
      final controller = tester.widget<TextField>(field).controller!;
      final original = controller.text;
      expect(original, isNotEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(controller.selection.textInside(original), original);
      final editable = tester.state<EditableTextState>(
        find.descendant(of: field, matching: find.byType(EditableText)),
      );
      editable.showToolbar();
      await tester.pumpAndSettle();
      expect(find.text('复制'), findsOneWidget);
      expect(find.text('剪切'), findsOneWidget);
      editable.hideToolbar();
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(clipboard, original);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();
      expect(controller.text, isEmpty);
      await tester.enterText(field, original);
      await tester.pumpAndSettle();
    }
    expect(nativeCalls.first.arguments, containsPair('tab', 0));
    expect(nativeCalls.map((call) => call.method), contains('layout'));

    await tester.tap(find.text('新建文件夹'));
    await tester.pumpAndSettle();
    final folder = find.widgetWithText(TextField, '文件夹名称');
    expect(View.of(tester.element(folder)).viewId, view.viewId);
    expect(nativeCalls.where((call) => call.method == 'create'), hasLength(1));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(folder, findsNothing);
    expect(title, findsOneWidget);
    expect(nativeCalls.where((call) => call.method == 'close'), isEmpty);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(title, findsNothing);
    expect(nativeCalls.last.method, 'close');
    expectPageNotParked(browserCalls);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);

  testWidgets('Bookmark dialog falls back to a snapshot when unhosted', (
    tester,
  ) async {
    const image =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMwntkBAAJXAVWh+1pDAAAAAElFTkSuQmCC';
    final browserCalls = <MethodCall>[];
    await openBookmarks(
      tester,
      {},
      toolbar: true,
      browserCalls: browserCalls,
      tabState: {'id': 0, 'url': url, 'title': '测试网页'},
      bookmarkBackground: image,
    );
    await tester.enterText(find.byType(TextField).first, url);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    browserCalls.clear();

    final pageImage = find.byKey(const ValueKey('dialog-page-background-0'));
    await tester.tap(find.byTooltip('收藏此页 (Ctrl+D)'));
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 40 && pageImage.evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
    final capture = browserCalls.indexWhere(
      (call) => call.method == 'captureBookmarkBackground',
    );
    final park = browserCalls.indexWhere(
      (call) => call.method == 'select' && call.arguments['id'] == -2,
    );
    expect(capture, isNonNegative);
    expect(browserCalls[capture].arguments, {'id': 0});
    expect(pageImage, findsOneWidget);
    expect(park, greaterThan(capture));

    await tester.tap(find.text('新建文件夹'));
    await tester.pumpAndSettle();
    expect(pageImage, findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(pageImage, findsOneWidget);

    browserCalls.clear();
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(FloatingDialogFrame), findsNothing);
    expect(pageImage, findsNothing);
    expect(
      browserCalls.any(
        (call) => call.method == 'select' && call.arguments['id'] == 0,
      ),
      isTrue,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !(Platform.isWindows || Platform.isLinux));

  testWidgets('Dragging over overflow reveals hidden bookmark folders', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(500, 700);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const url = 'https://example.com/drag';
    await openBookmarks(tester, {
      'bookmarks': {url: '拖动这个书签'},
      'folders': [for (var i = 0; i < 32; i++) '占位文件夹 $i', '隐藏目标'],
      'locations': <String, String>{},
      'order': {
        '': ['url:$url'],
      },
    }, toolbar: true);
    final source = find.text('拖动这个书签');
    final overflow = find.byTooltip('更多书签');
    final drag = await tester.startGesture(
      tester.getCenter(source),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(24, 0));
    await tester.pump();
    await drag.moveTo(tester.getCenter(overflow));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    final folder = find.widgetWithText(SubmenuButton, '隐藏目标');
    expect(folder, findsOneWidget);
    final menuScroll = Scrollable.of(tester.element(folder));
    final menuBounds = tester.getRect(find.byWidget(menuScroll.widget));
    final topFade = find.byKey(const ValueKey('bookmark-menu-scroll-up'));
    final bottomFade = find.byKey(const ValueKey('bookmark-menu-scroll-down'));
    expect(topFade, findsNothing);
    expect(bottomFade, findsOneWidget);
    final manager = find.widgetWithText(MenuItemButton, '管理书签');
    final managerPosition = tester.getCenter(manager);
    await drag.moveTo(menuBounds.bottomCenter - const Offset(0, 2));
    await tester.pump(const Duration(seconds: 2));
    expect(menuScroll.position.pixels, greaterThan(0));
    expect(tester.getCenter(manager), managerPosition);
    await tester.pump();
    expect(topFade, findsOneWidget);
    expect(bottomFade, findsNothing);
    await drag.moveTo(tester.getCenter(folder));
    await tester.pump();
    expect(find.text('移到：隐藏目标'), findsOneWidget);
    await drag.up();
    await tester.pumpAndSettle();
    expect(source, findsNothing);
    await tester.tap(overflow);
    await tester.pumpAndSettle();
    await tester.ensureVisible(folder);
    await tester.pumpAndSettle();
    await tester.tap(folder);
    await tester.pumpAndSettle();
    expect(source, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final useMouse in [false, true]) {
    testWidgets('Bookmark reuses an empty tab (middle-click: $useMouse)', (
      tester,
    ) async {
      final navigation = await openBookmarks(tester, {url: '测试书签'});

      final result = find.text('测试书签');
      expect(result, findsOneWidget);
      if (useMouse) {
        await tester.tap(
          result,
          kind: PointerDeviceKind.mouse,
          buttons: kMiddleMouseButton,
        );
      } else {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(
          tester.widget<ListTile>(find.byType(ListTile)).focusNode?.hasFocus,
          isTrue,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      }
      await tester.pumpAndSettle();
      expect(navigation, [_navigationArgs(0, url)]);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Shift selects a range and right-click deletes that range', (
    tester,
  ) async {
    await openBookmarks(tester, {
      for (var i = 0; i < 4; i++) 'https://example.com/$i': '选取 $i',
    });
    await tester.tap(find.text('选取 0'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(find.text('选取 2'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.text('已选中 3 个项目'), findsOneWidget);
    await tester.tap(
      find.text('选取 1'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('已选中 3 个项目'), findsOneWidget);
    await tester.tap(find.text('删除所选项目'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('选取 1'), findsNothing);
    expect(find.text('选取 2'), findsNothing);
    expect(find.text('选取 3'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Drag moves a bookmark and a folder into a tree folder', (
    tester,
  ) async {
    await openBookmarks(tester, {
      'bookmarks': {
        'https://example.com/root': '拖动书签',
        'https://example.com/keep': '留在原处',
        'https://example.com/second': '第二条书签',
        'https://example.com/child': '目录中的书签',
        'https://example.com/child-first': '手动排在前面',
      },
      'folders': ['目标', '目标 ／ 子目录', '来源'],
      'locations': {
        'https://example.com/child': '来源',
        'https://example.com/child-first': '来源',
      },
      'order': {
        '来源': [
          'url:https://example.com/child-first',
          'url:https://example.com/child',
        ],
      },
    });
    final target = find.byTooltip('目标').first;
    await tester.tap(find.text('拖动书签'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.text('留在原处'));
      await tester.pump(const Duration(milliseconds: 350));
    }
    await tester.tap(find.text('第二条书签'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(find.text('已选中 2 个项目'), findsOneWidget);
    await tester.tap(
      find.text('第二条书签'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('删除所选项目'), findsOneWidget);
    await tester.tapAt(const Offset(790, 20));
    await tester.pumpAndSettle();
    expect(find.text('删除所选项目'), findsNothing);
    expect(
      tester.widget<ListTile>(find.widgetWithText(ListTile, '留在原处')).selected,
      isFalse,
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('拖动书签')),
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveBy(const Offset(-24, 0));
    await tester.pump();
    await gesture.moveTo(tester.getCenter(target));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('移到：目标'), findsOneWidget);
    expect(find.byTooltip('折叠 目标'), findsOneWidget);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '拖动书签'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '第二条书签'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '留在原处'), findsNothing);
    await tester.dragFrom(
      tester.getCenter(find.byTooltip('来源')),
      tester.getCenter(target) - tester.getCenter(find.byTooltip('来源')),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    final moved = find.widgetWithText(ListTile, '来源');
    expect(moved, findsOneWidget);
    await tester.tap(moved);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(moved);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '目录中的书签'), findsOneWidget);
    double rowTop(String name) =>
        tester.getTopLeft(find.widgetWithText(ListTile, name)).dy;
    expect(rowTop('手动排在前面'), lessThan(rowTop('目录中的书签')));
    await tester.tap(find.byTooltip('文件夹操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '已重命名');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(rowTop('手动排在前面'), lessThan(rowTop('目录中的书签')));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Dragging to a row edge reorders bookmarks in the folder', (
    tester,
  ) async {
    await openBookmarks(tester, {
      'https://example.com/one': '排序第一条',
      'https://example.com/two': '排序第二条',
    });
    final first = find.widgetWithText(ListTile, '排序第一条');
    final second = find.widgetWithText(ListTile, '排序第二条');
    final gesture = await tester.startGesture(
      tester.getCenter(second),
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveBy(const Offset(24, 0));
    await gesture.moveTo(tester.getTopLeft(first) + const Offset(45, 3));
    await tester.pump();
    expect(find.text('调整顺序：书签顶层'), findsOneWidget);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(second).dy, lessThan(tester.getTopLeft(first).dy));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'List shortcuts cut, paste and delete without taking search Ctrl+A',
    (tester) async {
      const locations = {
        'https://example.com/one': '来源',
        'https://example.com/two': '来源',
      };
      await openBookmarks(tester, {
        'bookmarks': {
          'https://example.com/one': '快捷书签甲',
          'https://example.com/two': '快捷书签乙',
        },
        'folders': ['来源', '目标'],
        'locations': locations,
      });
      Future<void> ctrl(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
      }

      await tester.enterText(find.byType(TextField).last, '快捷');
      await ctrl(LogicalKeyboardKey.keyA);
      final search = tester.widget<TextField>(find.byType(TextField).last);
      expect(
        search.controller!.selection,
        const TextSelection(baseOffset: 0, extentOffset: 2),
      );
      expect(find.text('已选中 2 个项目'), findsNothing);
      await tester.tap(find.byTooltip('清除搜索'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('来源'));
      await tester.pumpAndSettle();
      await ctrl(LogicalKeyboardKey.keyA);
      expect(find.text('已选中 2 个项目'), findsOneWidget);
      await ctrl(LogicalKeyboardKey.keyX);
      final cutHint = find.text('已剪切 2 个项目，选择目标文件夹后按 Ctrl+V');
      expect(cutHint, findsOneWidget);
      expect(
        find.ancestor(
          of: find.widgetWithText(ListTile, '快捷书签甲'),
          matching: find.byWidgetPredicate(
            (widget) => widget is Opacity && widget.opacity == .55,
          ),
        ),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(cutHint, findsNothing);
      await ctrl(LogicalKeyboardKey.keyX);
      await tester.tap(find.text('取消剪切'));
      await tester.pumpAndSettle();
      expect(cutHint, findsNothing);
      await tester.tap(find.byTooltip('目标'));
      await tester.pumpAndSettle();
      await ctrl(LogicalKeyboardKey.keyV);
      expect(find.widgetWithText(ListTile, '快捷书签甲'), findsNothing);
      await tester.tap(find.byTooltip('来源'));
      await tester.pumpAndSettle();
      await ctrl(LogicalKeyboardKey.keyA);
      await ctrl(LogicalKeyboardKey.keyX);
      await tester.tap(find.byTooltip('目标'));
      await tester.pumpAndSettle();
      await ctrl(LogicalKeyboardKey.keyV);
      expect(cutHint, findsNothing);
      expect(find.widgetWithText(ListTile, '快捷书签甲'), findsOneWidget);
      expect(find.widgetWithText(ListTile, '快捷书签乙'), findsOneWidget);

      await ctrl(LogicalKeyboardKey.keyA);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(find.text('删除所选的 2 个项目？'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ListTile, '快捷书签甲'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('Pasting a stale cut cannot move a re-created bookmark', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('clear_cut_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/bookmarks.json');
    final folders = ['来源', '重新收藏', '粘贴目标'];
    await openBookmarks(tester, {
      'bookmarks': {url: '旧书签'},
      'folders': folders,
      'locations': {url: '来源'},
    }, bookmarksFile: file);

    Future<void> ctrl(LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    await tester.tap(find.byTooltip('来源'));
    await tester.pumpAndSettle();
    await ctrl(LogicalKeyboardKey.keyA);
    await ctrl(LogicalKeyboardKey.keyX);
    expect(find.text('取消剪切'), findsOneWidget);

    // Simulate another window deleting the old entry from the shared file.
    file.writeAsStringSync(
      jsonEncode({'bookmarks': {}, 'folders': folders, 'locations': {}}),
    );
    await tester.tap(
      find.byTooltip('重新收藏'),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建书签…'));
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byType(FloatingDialogFrame),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.at(0), '新书签');
    await tester.enterText(fields.at(1), url);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('粘贴目标'));
    await tester.pumpAndSettle();
    await ctrl(LogicalKeyboardKey.keyV);
    expect(find.widgetWithText(ListTile, '新书签'), findsNothing);
    final saved = jsonDecode(file.readAsStringSync()) as Map;
    expect((saved['locations'] as Map).values, ['重新收藏']);
    expect((saved['bookmarks'] as Map).values, ['新书签']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Search reveals and scrolls to the bookmark in its own folder', (
    tester,
  ) async {
    final bookmarks = {
      for (var i = 0; i < 50; i++) 'https://example.com/$i': '测试书签 $i',
    };
    await openBookmarks(tester, {
      'bookmarks': bookmarks,
      'folders': ['工作', '工作 ／ 项目'],
      'locations': {for (final url in bookmarks.keys) url: '工作 ／ 项目'},
    });
    final search = find.byType(TextField).last;
    await tester.enterText(search, '测试书签 49');
    await tester.pumpAndSettle();
    expect(find.text('工作 / 项目'), findsOneWidget);
    await tester.tap(
      find.widgetWithText(ListTile, '测试书签 49'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('在文件夹中显示'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(search).controller!.text, isEmpty);
    expect(find.byTooltip('折叠 工作'), findsOneWidget);
    final row = find.widgetWithText(ListTile, '测试书签 49').first;
    expect(row.hitTestable(), findsOneWidget);
    expect(tester.widget<ListTile>(row).selected, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Copying a folder preserves nested bookmarks and independent URLs',
    (tester) async {
      final navigation = await openBookmarks(tester, {
        'bookmarks': {'https://example.com/nested': '子书签'},
        'folders': ['工作', '工作 ／ 子目录'],
        'locations': {'https://example.com/nested': '工作 ／ 子目录'},
      });
      Future<void> rightClick(Finder finder) async {
        await tester.tap(
          finder,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
      }

      await rightClick(find.widgetWithText(ListTile, '工作'));
      await tester.tap(find.text('复制项目'));
      await tester.pumpAndSettle();
      await rightClick(find.byTooltip('全部书签').first);
      await tester.tap(find.text('粘贴'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ListTile, '工作 (2)'), findsOneWidget);
      final search = find.byType(TextField).last;
      await tester.enterText(search, '子书签');
      await tester.pumpAndSettle();
      final copies = find.widgetWithText(ListTile, '子书签');
      expect(copies, findsNWidgets(2));
      expect(find.text('工作 / 子目录'), findsOneWidget);
      expect(find.text('工作 (2) / 子目录'), findsOneWidget);
      await tester.tap(
        copies.last,
        kind: PointerDeviceKind.mouse,
        buttons: kMiddleMouseButton,
      );
      await tester.pumpAndSettle();
      expect(navigation.single['url'], 'https://example.com/nested');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('Ctrl+C copies selected folders and bookmarks for Ctrl+V', (
    tester,
  ) async {
    await openBookmarks(tester, {
      'bookmarks': {
        'https://example.com/direct': '直接书签',
        'https://example.com/nested': '子目录书签',
      },
      'folders': ['来源', '来源 ／ 子目录', '目标'],
      'locations': {
        'https://example.com/direct': '来源',
        'https://example.com/nested': '来源 ／ 子目录',
      },
    });
    Future<void> ctrl(LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    await tester.tap(find.byTooltip('来源'));
    await tester.pumpAndSettle();
    await ctrl(LogicalKeyboardKey.keyA);
    await tester.tap(
      find.widgetWithText(ListTile, '直接书签'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('复制项目'), findsOneWidget);
    expect(find.text('复制所选网址'), findsOneWidget);
    await tester.tapAt(const Offset(790, 20));
    await tester.pumpAndSettle();
    await ctrl(LogicalKeyboardKey.keyC);
    expect(find.text('已复制 2 个项目，选择目标文件夹后按 Ctrl+V'), findsOneWidget);
    await tester.tap(find.byTooltip('目标'));
    await tester.pumpAndSettle();
    await ctrl(LogicalKeyboardKey.keyV);
    expect(find.widgetWithText(ListTile, '直接书签'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '子目录'), findsOneWidget);
    await tester.tap(find.byTooltip('来源'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '直接书签'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '子目录'), findsOneWidget);
    await ctrl(LogicalKeyboardKey.keyC);
    expect(find.text('已复制 1 个项目，选择目标文件夹后按 Ctrl+V'), findsOneWidget);
    await tester.tap(find.byTooltip('目标'));
    await tester.pumpAndSettle();
    await ctrl(LogicalKeyboardKey.keyV);
    expect(find.widgetWithText(ListTile, '来源'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Changing folder or search resets bookmark scrolling', (
    tester,
  ) async {
    final bookmarks = {
      for (var index = 0; index < 40; index++)
        'https://example.com/$index': '书签 $index',
    };
    await openBookmarks(tester, {
      'bookmarks': bookmarks,
      'folders': ['工作', '工作 ／ 项目'],
      'locations': {for (final url in bookmarks.keys) url: '工作 ／ 项目'},
    });
    await tester.tap(find.byTooltip('展开 工作'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.text('项目'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('打开所有书签'), findsOneWidget);
    expect(find.text('删除文件夹'), findsOneWidget);
    await tester.tapAt(const Offset(790, 20));
    await tester.pumpAndSettle();
    expect(find.text('打开所有书签'), findsNothing);
    await tester.pumpAndSettle();
    final list = find.descendant(
      of: find.byType(Scrollbar),
      matching: find.byType(ListView),
    );
    final controller = tester.widget<ListView>(list).controller!;
    final start = tester.getCenter(find.text('书签 0'));
    final drag = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(24, 0));
    await drag.moveTo(tester.getRect(list).bottomCenter - const Offset(0, 3));
    await tester.pump(const Duration(milliseconds: 160));
    expect(controller.offset, greaterThan(0));
    await drag.up();
    await tester.pumpAndSettle();
    final stoppedAt = controller.offset;
    await tester.pump(const Duration(milliseconds: 160));
    expect(controller.offset, stoppedAt);

    Future<void> scrollDown() async {
      await tester.drag(list, const Offset(0, -1400));
      await tester.pumpAndSettle();
      expect(controller.offset, greaterThan(0));
    }

    await scrollDown();
    await tester.tap(find.text('工作').first);
    await tester.pumpAndSettle();
    final folderRow = find.widgetWithText(ListTile, '项目');
    await tester.tap(folderRow);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(folderRow);
    await tester.pumpAndSettle();
    expect(controller.offset, 0);
    expect(find.text('书签 0'), findsOneWidget);

    await scrollDown();
    await tester.enterText(
      find.descendant(
        of: find.byType(BrowserListSearch),
        matching: find.byType(TextField),
      ),
      'example.com',
    );
    await tester.pumpAndSettle();
    expect(controller.offset, 0);

    await scrollDown();
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();
    expect(controller.offset, 0);
    expect(find.text('书签 0'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '工作'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '项目'), findsOneWidget);
    expect(find.text('书签 0'), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, '全部书签'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '工作'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
