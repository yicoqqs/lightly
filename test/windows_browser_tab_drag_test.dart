import 'dart:io';

import 'package:clear_download/browser_chrome.dart';
import 'package:clear_download/browser_history.dart';
import 'package:clear_download/browser_home.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _browser = MethodChannel('clear_download/browser');
const _marker = ValueKey('tab-drop-indicator');

Finder _tab(int id) => find.byWidgetPredicate(
  (widget) => widget is MenuAnchor && widget.key == ValueKey(id),
);

Future<void> _openBrowser(WidgetTester tester, {Widget? downloads}) async {
  final directory = Directory.systemTemp.createTempSync('lightly-tabs-');
  addTearDown(() => directory.deleteSync(recursive: true));
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: Scaffold(
        body: BrowserHome(
          downloads: downloads,
          bookmarksFile: File('${directory.path}/bookmarks.json'),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _nativeEvent(
  WidgetTester tester,
  String name,
  Object? data,
) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _browser.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall(name, data)),
    (_) {},
  );
  await tester.pumpAndSettle();
}

Future<TestGesture> _drag(WidgetTester tester, int id, Offset target) async {
  final origin = tester.getCenter(_tab(id));
  final drag = await tester.startGesture(origin, kind: PointerDeviceKind.mouse);
  await drag.moveTo(Offset((origin.dx + target.dx) / 2, origin.dy));
  await drag.moveTo(target);
  await tester.pump();
  return drag;
}

void main() {
  for (final detached in [false, true]) {
    testWidgets('History reuses a blank tab in its window (detached: $detached)', (
      tester,
    ) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final navigations = <(int, String)>[];
      final assignedTabs = <int>[];
      messenger.setMockMethodCallHandler(_browser, (call) async {
        if (call.method == 'navigate') {
          final args = call.arguments as Map;
          navigations.add((args['id'] as int, args['url'] as String));
        }
        if (call.method == 'tabDragDrop') return {'viewId': 71, 'window': 751};
        if (call.method == 'assignDetachedTab') {
          assignedTabs.add(call.arguments['id'] as int);
          return true;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_browser, null));
      await _openBrowser(tester);
      await _nativeEvent(tester, 'shortcut', 72);
      final openVisit = tester.widget<BrowserHistoryPage>(
        find.byType(BrowserHistoryPage),
      ).onOpen;
      var blank = 0;
      final historyShortcut = detached ? {'viewId': 71, 'key': 72} : 72;
      if (detached) {
        final drag = await _drag(tester, -3, const Offset(360, 180));
        await drag.up();
        await tester.pumpAndSettle();
        expect(_tab(-3), findsNothing);
        await _nativeEvent(tester, 'shortcut', {
          'viewId': 71,
          'key': 84,
          'newTab': true,
        });
        blank = assignedTabs.single;
        await _nativeEvent(tester, 'shortcut', historyShortcut);
      }

      const first = 'https://example.test/first';
      const second = 'https://example.test/second';
      openVisit(first);
      await tester.pumpAndSettle();
      await _nativeEvent(tester, 'shortcut', historyShortcut);
      openVisit(second);
      await tester.pumpAndSettle();
      expect(navigations, [(blank, first), (blank + 1, second)]);
      expect(assignedTabs, detached ? [blank, blank + 1] : isEmpty);
    }, skip: !Platform.isWindows);
  }

  testWidgets('detached window controls stay at the right edge', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const captions = ['最小化', '最大化或还原', '关闭窗口'];
    const searchAction = ValueKey('detached-tab-search');
    var dragStarts = 0;

    for (final (width, tabs) in [
      (984.0, 1),
      (500.0, 1),
      (500.0, 12),
      (1366.0, 12),
    ]) {
      tester.view.physicalSize = Size(width, 600);
      await tester.pumpWidget(
        MaterialApp(
          home: Align(
            alignment: Alignment.topCenter,
            child: DetachedBrowserTitleBar(
              tabStrip: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(width: tabs * 160.0, height: 32),
              ),
              onNewTab: () {},
              onDrag: () => dragStarts++,
              onToggleMaximized: () {},
              actions: [
                BrowserActionButton(
                    key: searchAction,
                  command: BrowserCommand.tabSearch,
                  compact: true,
                  onPressed: () {},
                ),
                for (final label in captions)
                  SizedBox(
                    width: 46,
                    child: IconButton(
                      tooltip: label,
                      onPressed: () {},
                      icon: const Icon(Icons.close),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
      for (final (index, caption) in captions.indexed) {
        expect(
          tester.getRect(find.byTooltip(caption)).right,
          width - (2 - index) * 46,
        );
      }
      final search = tester.getRect(find.byKey(searchAction));
      expect(search.right, width - 3 * 46);
      final drag = await tester.startGesture(
        Offset(search.left - 16, search.center.dy),
      );
      await drag.moveBy(const Offset(0, 24));
      await drag.up();
    }
    await tester.pump(kDoubleTapTimeout);
    expect(dragStarts, 4);
  });

  testWidgets('a narrow title bar keeps the active tab and tools usable', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(500, 700);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_browser, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(_browser, null));
    await _openBrowser(tester);
    final search = find.byTooltip(BrowserCommand.tabSearch.label);
    final searchRect = tester.getRect(search);
    for (var i = 1; i <= 3; i++) {
      await tester.tap(find.byTooltip('新建标签页'));
      await tester.pumpAndSettle();
      await _nativeEvent(tester, 'tabAudio', {'id': i, 'playing': true});
      expect(tester.getRect(search), searchRect);
      final tab = tester.getRect(_tab(i));
      expect(tab.left, greaterThanOrEqualTo(tester.getRect(find.byTooltip('向左滚动标签')).right));
      expect(tab.right, lessThanOrEqualTo(tester.getRect(find.byTooltip('向右滚动标签')).left));
      expect(find.byTooltip('关闭标签页').hitTestable(), findsOneWidget);
    }
    await tester.tap(search);
    await tester.pumpAndSettle();
    expect(find.text('搜索所有标签页'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows);

  testWidgets('reorders browser tabs by mouse without selecting them', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final selections = <int>[];
    messenger.setMockMethodCallHandler(_browser, (call) async {
      if (call.method == 'select') selections.add(call.arguments['id'] as int);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_browser, null));
    await _openBrowser(tester);
    for (var index = 0; index < 2; index++) {
      await tester.tap(find.byTooltip('新建标签页'));
      await tester.pumpAndSettle();
    }
    final last = tester.getRect(_tab(2));
    final drag = await _drag(tester, 0, Offset(last.right - 8, last.center.dy));
    expect(find.byKey(_marker), findsOneWidget);
    await drag.up();
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(_tab(0)).dx,
      greaterThan(tester.getCenter(_tab(2)).dx),
    );
    expect(selections, [1, 2]);
    expect(find.byKey(_marker), findsNothing);
  });

  testWidgets(
    'removes the source tab only after a different window accepts it',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final drops = <Map>[];
      final closed = <int>[];
      var accepted = false;
      messenger.setMockMethodCallHandler(_browser, (call) async {
        if (call.method == 'tabDragDrop') {
          drops.add(call.arguments as Map);
          return accepted;
        }
        if (call.method == 'close') closed.add(call.arguments['id'] as int);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_browser, null));
      await _openBrowser(tester);
      final target = Offset(tester.getCenter(_tab(0)).dx + 40, 160);
      var drag = await _drag(tester, 0, target);
      await drag.up();
      await tester.pumpAndSettle();
      expect(_tab(0), findsOneWidget);

      accepted = true;
      drag = await _drag(tester, 0, target);
      await drag.up();
      await tester.pumpAndSettle();
      expect(drops.map((drop) => drop['id']), [0, 0]);
      expect(_tab(0), findsNothing);
      expect(_tab(1), findsOneWidget);
      expect(closed, isEmpty);
    },
  );

  testWidgets('accepts a live tab at the highlighted slot without navigating', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(_browser, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_browser, null));
    await _openBrowser(tester);
    final x = tester.getRect(_tab(0)).left + 5;
    await _nativeEvent(tester, 'tabDragHover', {'x': x, 'pinned': false});
    expect(find.byKey(_marker), findsOneWidget);
    const moved = 2147483647;
    const url = 'https://example.test/moved';
    await _nativeEvent(tester, 'tabReceived', {
      'id': moved,
      'x': x,
      'title': '已移动的页面',
      'url': url,
      'requestedPage': true,
      'back': true,
    });
    expect(find.byKey(_marker), findsNothing);
    expect(
      tester.getCenter(_tab(moved)).dx,
      lessThan(tester.getCenter(_tab(0)).dx),
    );
    expect(find.text('已移动的页面'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      url,
    );
    expect(
      calls.lastWhere((call) => call.method == 'select').arguments['id'],
      moved,
    );
    expect(calls.where((call) => call.method == 'navigate'), isEmpty);
  });

  testWidgets('moves a downloads tab to its own window and reuses it', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(_browser, (call) async {
      calls.add(call);
      if (call.method == 'tabDragDrop') return {'viewId': 71, 'window': 751};
      if (call.method == 'closeDetachedWindow' ||
          call.method == 'assignDetachedTab') {
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_browser, null));
    await _openBrowser(tester, downloads: const Text('现有下载任务'));
    await _nativeEvent(tester, 'showDownloads', null);
    final target = Offset(tester.getCenter(_tab(-1)).dx + 40, 180);
    final drag = await _drag(tester, -1, target);
    expect(
      calls.any(
        (call) =>
            call.method == 'tabDragStart' && call.arguments['title'] == '下载',
      ),
      isTrue,
    );
    expect(calls.any((call) => call.method == 'tabDragUpdate'), isTrue);
    await drag.up();
    await tester.pumpAndSettle();

    expect(calls.any((call) => call.method == 'tabDragCancel'), isTrue);
    expect(
      calls.lastWhere((call) => call.method == 'tabDragDrop').arguments['id'],
      -1,
    );
    final detachedSelection = calls.lastWhere(
      (call) => call.method == 'selectDetachedTab',
    );
    expect(detachedSelection.arguments['top'], 42);
    expect(_tab(-1), findsNothing);
    expect(_tab(0), findsOneWidget);
    await _nativeEvent(tester, 'showDownloads', null);
    expect(
      calls
          .lastWhere((call) => call.method == 'focusDetachedTab')
          .arguments['id'],
      -1,
    );
    await _nativeEvent(tester, 'shortcut', {
      'viewId': 71,
      'key': 84,
      'newTab': true,
    });
    final assigned = calls.lastWhere(
      (call) => call.method == 'assignDetachedTab',
    );
    expect(assigned.arguments['viewId'], 71);
    final newId = assigned.arguments['id'] as int;
    expect(_tab(newId), findsNothing);
    final webSelection = calls.lastWhere(
      (call) => call.method == 'selectDetachedTab',
    );
    expect(webSelection.arguments['id'], newId);
    expect(webSelection.arguments['top'], 88);
    await _nativeEvent(tester, 'shortcut', {'viewId': 71, 'key': 74});
    final downloadsSelection = calls.lastWhere(
      (call) => call.method == 'selectDetachedTab',
    );
    expect(downloadsSelection.arguments['id'], -1);
    expect(downloadsSelection.arguments['top'], 42);
    final close = messenger.handlePlatformMessage(
      _browser.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('detachedWindowCloseRequested', 71),
      ),
      (_) {},
    );
    await tester.idle();
    expect(
      calls.where((call) => call.method == 'closeDetachedWindow'),
      isEmpty,
    );
    await tester.pumpAndSettle();
    await close;
    expect(
      calls.any(
        (call) => call.method == 'close' && call.arguments['id'] == newId,
      ),
      isTrue,
    );
    expect(
      calls
          .lastWhere((call) => call.method == 'closeDetachedWindow')
          .arguments['viewId'],
      71,
    );
    await _nativeEvent(tester, 'showDownloads', null);
    expect(_tab(-1), findsOneWidget);
    expect(find.text('现有下载任务'), findsOneWidget);
  }, skip: !Platform.isWindows);
}
