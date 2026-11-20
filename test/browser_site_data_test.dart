import 'package:clear_download/browser_site_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Site input removes paths and rejects non-web and credential URLs', () {
    expect(
      siteDataOrigin('http://example.test:8080/path?query=value')?.origin,
      'http://example.test:8080',
    );
    expect(siteDataOrigin('chrome://settings'), isNull);
    expect(siteDataOrigin('https://name:pass@example.test'), isNull);
  });

  testWidgets('Permission overview filters and removes the exact rule', (
    tester,
  ) async {
    const channel = MethodChannel('test/site-data');
    final messenger = tester.binding.defaultBinaryMessenger;
    final rules = [
      {
        'permission': 'microphone',
        'pattern': 'https://mic.test:443,*',
        'decision': 'allow',
        'writable': true,
      },
      {
        'permission': 'camera',
        'pattern': 'https://camera.test:443,*',
        'decision': 'block',
        'writable': true,
      },
    ];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'sitePermissionRules') return rules;
      if (call.method == 'removeSitePermissionRule') {
        expect(call.arguments['pattern'], 'https://mic.test:443,*');
        expect(call.arguments['decision'], 'allow');
        rules.removeAt(0);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: const Scaffold(
          body: BrowserSiteDataDialog(
            channel: channel,
            tabId: -5,
            visitedUrls: [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('网站权限总览'));
    await tester.pumpAndSettle();
    expect(find.text('https://camera.test:443'), findsOneWidget);
    await tester.tap(find.text('所有状态'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('已允许').last);
    await tester.pumpAndSettle();
    expect(find.text('https://camera.test:443'), findsNothing);
    await tester.tap(find.text('撤销规则'));
    await tester.pumpAndSettle();
    expect(find.text('没有符合条件的权限规则'), findsOneWidget);
    expect(rules.single['permission'], 'camera');
  });

  testWidgets('Site cleanup only clears the checked data type', (tester) async {
    const channel = MethodChannel('test/site-data');
    final messenger = tester.binding.defaultBinaryMessenger;
    final cleared = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'siteCookieHosts') return ['cleanup.test'];
      cleared.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: const Scaffold(
          body: BrowserSiteDataDialog(
            channel: channel,
            tabId: -5,
            visitedUrls: [],
            clearOnly: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('cleanup.test'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地存储和离线数据'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除数据'));
    await tester.pumpAndSettle();
    expect(cleared.single.method, 'clearSiteCookies');
    expect(cleared.single.arguments['origin'], 'https://cleanup.test');
  });

  testWidgets('Site data actions target the selected origin', (tester) async {
    const channel = MethodChannel('test/site-data');
    final messenger = tester.binding.defaultBinaryMessenger;
    final mutations = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'siteCookieHosts') {
        return ['unrelated.test', 'selected.test'];
      }
      if (call.method == 'sitePermissions') {
        return {'camera': 'block', 'microphone': 'ask'};
      }
      mutations.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserSiteDataDialog(
            channel: channel,
            tabId: -5,
            visitedUrls: const ['https://selected.test:8443/some-page'],
            onOpenAdvanced: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'selected');
    await tester.pumpAndSettle();
    expect(find.text('unrelated.test'), findsNothing);
    await tester.tap(find.text('selected.test'));
    await tester.pumpAndSettle();
    expect(find.text('阻止'), findsOneWidget);
    await tester.tap(find.text('清除网站数据'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(mutations, isEmpty);

    await tester.tap(find.text('清除网站数据'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除数据'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重置权限'));
    await tester.pumpAndSettle();
    expect(mutations.map((call) => call.method), [
      'clearSiteStorage',
      'clearSiteCookies',
      'resetSitePermissions',
    ]);
    expect(
      mutations.map((call) => call.arguments['origin']),
      everyElement('https://selected.test:8443'),
    );
  });
}
