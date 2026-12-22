import 'dart:io';

import 'package:clear_download/browser_home.dart';
import 'package:clear_download/quick_transfer.dart';
import 'package:clear_download/quick_transfer_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('clear_download/browser');
const _first = r'D:\Downloads\部分下载.clear-part';
const _second = r'D:\Downloads\Model.CLEAR-PART';

Future<List<String>> _open(
  WidgetTester tester, {
  String? initial,
  bool prompt = false,
}) async {
  final profile = Directory.systemTemp.createTempSync('lightly-part-events-');
  addTearDown(() => profile.deleteSync(recursive: true));
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, (_) async => null);
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  final downloads = GlobalKey();
  final opened = <String>[];
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: BrowserHome(
        initialPartial: initial,
        downloads: Center(key: downloads, child: const Text('任务内容')),
        bookmarksFile: File('${profile.path}/bookmarks.json'),
        onOpenPartial: (path) {
          expectSync(downloads.currentContext?.mounted, isTrue);
          opened.add(path);
          if (prompt) {
            showDialog<void>(
              context: downloads.currentContext!,
              useRootNavigator: false,
              builder: (context) => AlertDialog(
                title: const Text('继续未完成的下载'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                ],
              ),
            );
          }
        },
      ),
    ),
  );
  await tester.pumpAndSettle();
  return opened;
}

Future<void> _event(WidgetTester tester, String method, Object? args) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
    (_) {},
  );
  await tester.pumpAndSettle();
}

Future<QuickTransferPanel> _panel(WidgetTester tester) async {
  await tester.tap(find.byTooltip('文件快传'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
  return tester.widget<QuickTransferPanel>(find.byType(QuickTransferPanel));
}

void main() {
  testWidgets('打开及拖入续传文件复用同一下载页并保留去重后的顺序', (tester) async {
    final opened = await _open(tester, initial: _first);
    expect(opened, [_first]);
    await _event(tester, 'openDroppedPartials', {
      'paths': [_second, null, 'x.mp4', _second, _first],
    });
    await _event(tester, 'openPartial', _second);
    expect(opened, [_first, _second, _first, _second]);
    expect(find.text('任务内容'), findsOneWidget);
  });

  testWidgets('无效文件与快传添加事件不会切换到下载页', (tester) async {
    final opened = await _open(tester);
    await _event(tester, 'openDroppedPartials', {
      'paths': [false, 'x.clear-part.tmp', 'example.pdf'],
    });
    await _event(tester, 'quickTransferDrop', [_first]);
    expect(opened, isEmpty);
    expect(find.text('任务内容'), findsNothing);
  });

  testWidgets('前台收到单个续传文件会弹出确认，多个文件保留手动选择', (tester) async {
    final opened = await _open(tester);
    final panel = await _panel(tester);
    final transfer = panel.controller;
    transfer.stage = QuickTransferStage.received;
    transfer.receivedPartials = [_first, _second];
    transfer.onPartialsReceived!(transfer.receivedPartials);
    await tester.pump();
    expect(opened, isEmpty);
    panel.onOpenPartial!(_second);
    await tester.pump();
    expect(opened, [_second]);
    transfer.receivedPartials = [_first];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    transfer.onPartialsReceived!(transfer.receivedPartials);
    await tester.pump();
    expect(opened, [_second]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    transfer.onPartialsReceived!(transfer.receivedPartials);
    await tester.pump();
    await tester.pump();
    expect(opened, [_second, _first]);
    transfer.setVisible(false);
    transfer.onPartialsReceived!(transfer.receivedPartials);
    await tester.pumpAndSettle();
    expect(opened, [_second, _first]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('取消快传自动提示后仍可从接收完成页继续', (tester) async {
    final opened = await _open(tester, prompt: true);
    final transfer = (await _panel(tester)).controller;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    transfer.stage = QuickTransferStage.received;
    transfer.receivedPartials = [_first];
    transfer.onPartialsReceived!(transfer.receivedPartials);
    await tester.pumpAndSettle();
    expect(opened, [_first]);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('接收完成'), findsOneWidget);
    final item = find.textContaining('部分下载.clear-part');
    await tester.ensureVisible(item);
    await tester.tap(item);
    await tester.pumpAndSettle();
    expect(opened, [_first, _first]);
    expect(find.text('继续未完成的下载'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
