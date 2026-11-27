import 'dart:io';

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

Future<void> _openBrowser(WidgetTester tester) async {
  final directory = Directory.systemTemp.createTempSync('lightly-tabs-');
  addTearDown(() => directory.deleteSync(recursive: true));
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
}
