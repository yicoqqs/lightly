import 'dart:io';

import 'package:clear_download/browser_chrome.dart';
import 'package:clear_download/browser_home.dart';
import 'package:clear_download/browser_navigation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('clear_download/browser');
const _report =
    'file:///D:/ai%E9%A1%B9%E7%9B%AE/llm/reports/2026-12-22-project-progress-d6l.html';
const _path = r'D:\ai项目\llm\reports\2026-12-22-project-progress-d6l.html';
const _localRoute = {'id': 0, 'url': _report, 'source': 'local_html'};

Future<List<MethodCall>> _browser(WidgetTester tester) async {
  final calls = <MethodCall>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, (call) async {
    calls.add(call);
    if (call.method == 'tabState') {
      return {
        'id': 0,
        'url': _report,
        'title': '本地进度报告',
        'loading': false,
        'back': true,
        'forward': true,
      };
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  final profile = Directory.systemTemp.createTempSync('lightly-local-html-');
  addTearDown(() => profile.deleteSync(recursive: true));
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: Scaffold(
        body: BrowserHome(
          downloads: const SizedBox.shrink(),
          bookmarksFile: File('${profile.path}/bookmarks.json'),
          onBrowserDownload: (url, name, flow) async {
            fail('本地路径不应触发附件下载');
          },
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return calls;
}

Iterable<Object?> _routes(List<MethodCall> calls) => calls
    .where((call) => call.method == 'navigate')
    .map((call) => call.arguments);

Future<void> _submit(WidgetTester tester, String value) async {
  await tester.enterText(
    find.descendant(
      of: find.byType(BrowserAddressField),
      matching: find.byType(TextField),
    ),
    value,
  );
  await tester.testTextInput.receiveAction(TextInputAction.go);
  await tester.pump();
}

Future<void> _event(WidgetTester tester, String method, Object args) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
    (_) {},
  );
  await tester.pump();
}

void main() {
  test('网页、域名和普通搜索保持原有行为', () {
    const page = 'https://example.test/reports/weekly.html?x=1#summary';
    expect(resolveBrowserInput(page).toString(), page);
    expect(resolveBrowserInput('example.test')?.host, 'example.test');
    final search = resolveBrowserInput('中文 html 报告');
    expect(search?.host, 'www.bing.com');
    expect(search?.queryParameters['q'], '中文 html 报告');
    expect(browserWebAddress(_report), isNull);
  });

  group('Windows 本地 HTML', () {
    test('已编码的地址、中文绝对路径和带引号的路径只编码一次', () {
      for (final input in [_report, _path, '  "$_path"  ']) {
        expect(resolveBrowserInput(input)?.toString(), _report, reason: input);
      }
      const path = r'D:\ai项目\周报 100% #1.HTM';
      final uri = resolveBrowserInput(path);
      expect(uri?.toFilePath(windows: true), path);
      expect(uri?.hasFragment, isFalse);
      const section = '$_report?view=full#summary';
      expect(resolveBrowserInput(section)?.toString(), section);
      const literal = 'file:///D:/ai项目/周报%20%23%201.htm?mode=a%2Bb#section';
      final encoded = resolveBrowserInput(literal);
      expect(encoded?.pathSegments.last, '周报 # 1.htm');
      expect(encoded?.queryParameters['mode'], 'a+b');
      expect(encoded?.fragment, 'section');
    });

    test('无效、本机非 HTML 和远程文件路径均不得转交搜索', () {
      for (final input in [
        r'D:\ai项目\private.zip',
        r'\\server\share\report.html',
        r'\\?\D:\ai项目\report.html',
        r'\\.\D:\ai项目\report.html',
        'file://server/share/report.html',
        'file:relative.html',
        'file:///D:/reports/invalid%00.html',
        'file:///D:/reports/bad%2G.html',
        'file:///D:/reports/private%5Csecret.html',
        'file:///D:/reports/document.txt:stream.html',
        'file:///D:/reports/app.exe#report.html',
        'view-source:$_report',
      ]) {
        expect(resolveBrowserInput(input), isNull, reason: input);
      }
    });

    testWidgets('地址栏打开本地报告，轮询同步标题、前进、后退和刷新', (tester) async {
      final calls = await _browser(tester);
      await _submit(tester, _report);
      expect(_routes(calls), [_localRoute]);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('本地进度报告'), findsOneWidget);
      for (final label in ['后退', '前进', '刷新']) {
        await tester.tap(find.byTooltip(label));
        await tester.pump();
      }
      expect(
        calls
            .map((call) => call.method)
            .where(const {'back', 'forward', 'reload'}.contains),
        ['back', 'forward', 'reload'],
      );
      expect(_routes(calls), [_localRoute]);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('外部网页入口忽略本地链接，空白标签允许原生文件拖入', (tester) async {
      final calls = await _browser(tester);
      await _event(tester, 'openExternalUrl', _report);
      await _event(tester, 'openWebLink', {'id': 0, 'url': _report});
      expect(_routes(calls), isEmpty);
      await _event(tester, 'openDroppedHtml', {'id': 0, 'path': _path});
      expect(_routes(calls), [_localRoute]);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('保留原有的 PDF 拖放入口', (tester) async {
      final calls = await _browser(tester);
      await _event(tester, 'openDroppedPdf', {
        'id': 0,
        'path': r'D:\reports\local file.pdf',
      });
      expect(_routes(calls), [
        {'id': 0, 'url': 'file:///D:/reports/local%20file.pdf'},
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('非法路径不导航也不搜索，之后仍可正常打开本机报告', (tester) async {
      final calls = await _browser(tester);
      await _submit(tester, 'file://server/share/private.html');
      expect(_routes(calls), isEmpty);
      await _submit(tester, _path);
      expect(_routes(calls), [_localRoute]);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }, skip: !Platform.isWindows);
}
