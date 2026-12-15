import 'dart:io';

import 'package:clear_download/browser_password_csv.dart';
import 'package:clear_download/browser_passwords.dart';
import 'package:clear_download/browser_settings.dart';
import 'package:clear_download/browser_sync.dart';
import 'package:clear_download/browser_sync_page.dart';
import 'package:clear_download/cast_preferences.dart';
import 'package:clear_download/native_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Finder get _settingsSearch => find.byWidgetPredicate(
  (widget) => widget is TextField && widget.decoration?.hintText == '搜索设置',
);

Future<void> _searchFor(WidgetTester tester, String query) async {
  await tester.enterText(_settingsSearch, query);
  await tester.pumpAndSettle();
}

void main() {
  test(
    'cast preferences merge independent windows and load durable choices',
    () async {
      final directory = Directory.systemTemp.createTempSync('cast-options-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File.fromUri(
        directory.uri.resolve('profile/cast-settings.json'),
      );
      final first = CastPreferences(file);
      final second = CastPreferences(file);
      expect(first.closeBehavior, CastCloseBehavior.ask);
      expect(CastOption.values.every(first.enabled), isTrue);
      await first.setCloseBehavior(CastCloseBehavior.background);
      await second.setEnabled(CastOption.preventSleep, false);
      expect(second.closeBehavior, CastCloseBehavior.background);
      first.reload();
      expect(first.preventSleep, isFalse);
      for (final option in CastOption.values) {
        await first.setEnabled(option, false);
      }
      final saved = CastPreferences(file);
      expect(saved.closeBehavior, CastCloseBehavior.background);
      expect(CastOption.values.any(saved.enabled), isFalse);
      file.writeAsStringSync(
        '{"closeBehavior":"unknown","restoreSpeed":"invalid"}',
      );
      saved.reload();
      expect(saved.closeBehavior, CastCloseBehavior.ask);
      expect(saved.restoreSpeed, isTrue);
      file.writeAsStringSync('{');
      await saved.setCloseBehavior(CastCloseBehavior.exit);
      expect(CastPreferences(file).closeBehavior, CastCloseBehavior.exit);
    },
  );

  testWidgets('cast section and search share the live preferences', (
    tester,
  ) async {
    final prefs = CastPreferences.memory();
    addTearDown(prefs.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BrowserSettingsPage(
            preferences: const BrowserPreferences(),
            onSave: (_) =>
                throw StateError('unexpected browser preferences write'),
            onOpenHistory: () {},
            castPreferences: prefs,
          ),
        ),
      ),
    );
    await tester.tap(find.text('投屏'));
    await tester.pumpAndSettle();
    expect(find.byType(SwitchListTile), findsNWidgets(6));
    await tester.tap(find.text('投屏成功后自动打开遥控器'));
    await tester.pumpAndSettle();
    expect(prefs.autoOpenRemote, isFalse);
    await tester.tap(find.text('每次询问'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('后台继续投屏').last);
    await tester.pumpAndSettle();
    expect(prefs.closeBehavior, CastCloseBehavior.background);
    await _searchFor(tester, 'DLNA 休眠');
    expect(find.byType(SwitchListTile), findsOneWidget);
    await tester.tap(find.text('投屏期间防止电脑自动休眠'));
    await tester.pumpAndSettle();
    expect(prefs.preventSleep, isFalse);
    await _searchFor(tester, '投屏 720p');
    await tester.tap(find.text('原分辨率'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('兼容模式（最高 720p）').last);
    await tester.pumpAndSettle();
    expect(prefs.originalResolution, isFalse);
    await tester.tap(find.byTooltip('清空搜索'));
    await prefs.setCloseBehavior(CastCloseBehavior.exit);
    await tester.pumpAndSettle();
    expect(find.text('停止投屏并退出'), findsOneWidget);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile).first).value,
      isFalse,
    );
    await tester.binding.setSurfaceSize(const Size(360, 480));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('自动恢复上次音量'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('自动恢复上次音量'));
    await tester.pumpAndSettle();
    expect(prefs.restoreVolume, isFalse);
    expect(prefs.restoreSpeed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cast settings explain a failed write and keep the last value', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('cast-settings-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final blocked = File.fromUri(directory.uri.resolve('blocked'))
      ..createSync();
    final prefs = CastPreferences(File('${blocked.path}/settings.json'));
    addTearDown(prefs.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BrowserSettingsPage(
            preferences: const BrowserPreferences(),
            onSave: (_) => true,
            onOpenHistory: () {},
            castPreferences: prefs,
          ),
        ),
      ),
    );
    await _searchFor(tester, '投屏 倍速');
    await tester.tap(find.text('自动恢复上次倍速'));
    await tester.pumpAndSettle();
    expect(prefs.restoreSpeed, isTrue);
    expect(find.textContaining('未能保存投屏设置'), findsOneWidget);
  });

  testWidgets(
    'settings search edits real preferences and preserves the home draft',
    (tester) async {
      final saved = <BrowserPreferences>[];
      var opened = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrowserSettingsPage(
              preferences: const BrowserPreferences(),
              onSave: (value) {
                saved.add(value);
                return true;
              },
              onOpenHistory: () => opened = true,
            ),
          ),
        ),
      );

      await _searchFor(tester, '新标签页');
      expect(find.text('保存主页'), findsOneWidget);
      expect(find.text('记录浏览历史'), findsNothing);
      final address = find.widgetWithText(TextField, '主页网址');
      await tester.enterText(address, 'draft.test');
      await _searchFor(tester, '历史记录');
      expect(find.text('保存主页'), findsNothing);
      await tester.tap(find.text('记录浏览历史'));
      await tester.pumpAndSettle();
      expect(saved.single.recordHistory, isFalse);
      await tester.tap(find.text('管理浏览历史'));
      expect(opened, isTrue);

      await _searchFor(tester, '首页');
      expect(tester.widget<TextField>(address).controller!.text, 'draft.test');
      await tester.tap(find.text('保存主页'));
      await tester.pumpAndSettle();
      expect(saved.last.homeUrl, 'https://draft.test');
      await tester.tap(find.byTooltip('清空搜索'));
      await tester.pumpAndSettle();
      expect(find.text('记录浏览历史'), findsOneWidget);
      expect(find.text('搜索结果'), findsNothing);
    },
  );

  testWidgets(
    'privacy search accepts mixed case and routes to the matching setting',
    (tester) async {
      final opened = <BrowserPrivacyPage>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrowserSettingsPage(
              preferences: const BrowserPreferences(),
              onSave: (_) => true,
              onOpenHistory: () {},
              onOpenPrivacyPage: opened.add,
            ),
          ),
        ),
      );
      for (final (query, label, page) in const [
        ('  平衡模式   hTtPs ', '安全', BrowserPrivacyPage.security),
        ('第三方 cookie', '第三方 Cookie', BrowserPrivacyPage.thirdPartyCookies),
        ('麦克风权限', '网站设置', BrowserPrivacyPage.siteSettings),
        ('清除缓存', '删除浏览数据', BrowserPrivacyPage.clearBrowsingData),
        ('隐私保护指南', '隐私保护指南', BrowserPrivacyPage.privacyGuide),
      ]) {
        await _searchFor(tester, query);
        expect(find.byType(ListTile), findsOneWidget);
        await tester.tap(find.widgetWithText(ListTile, label));
        expect(opened.last, page);
      }
      await _searchFor(tester, '没有这种选项');
      expect(find.text('没有匹配的设置'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的设置'), findsNothing);
      expect(find.text('保存主页'), findsOneWidget);
      expect(opened, hasLength(5));
    },
  );

  testWidgets(
    'compact search hides unavailable sections and keeps the sync draft',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 480));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final directory = Directory.systemTemp.createTempSync('settings-search-');
      final sync = BrowserSync(directory)..loaded = true;
      addTearDown(() {
        sync.dispose();
        directory.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrowserSettingsPage(
              preferences: const BrowserPreferences(),
              onSave: (_) => true,
              onOpenHistory: () {},
              sync: sync,
            ),
          ),
        ),
      );
      await _searchFor(tester, '网站权限');
      expect(find.text('没有匹配的设置'), findsOneWidget);
      await tester.tap(find.text('显示全部设置'));
      await tester.pumpAndSettle();
      await _searchFor(tester, 'Gitee');
      await tester.tap(find.text('管理同步'));
      await tester.pumpAndSettle();
      expect(find.byType(BrowserSyncPage), findsOneWidget);
      final draft = find.byType(TextFormField).first;
      await tester.enterText(draft, 'draft-test');
      await _searchFor(tester, 'draft-test');
      expect(find.text('没有匹配的设置'), findsOneWidget);
      await tester.tap(find.byTooltip('清空搜索'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextFormField>(draft).controller!.text,
        'draft-test',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Site shortcut filters exact origin and prefills a new login', (
    tester,
  ) async {
    const channel = MethodChannel('clear_download/browser_passwords');
    const dialogWindow = MethodChannel('clear_download/dialog_window');
    final messenger = tester.binding.defaultBinaryMessenger;
    final nativeCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => [
        {
          'id': 'one',
          'site': 'https://example.com:8443',
          'username': 'site-user',
        },
        {'id': 'two', 'site': 'https://example.com', 'username': 'other-user'},
      ],
    );
    messenger.setMockMethodCallHandler(dialogWindow, (call) async {
      nativeCalls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    addTearDown(() => messenger.setMockMethodCallHandler(dialogWindow, null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => WindowsDialogHost(child: child!),
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: const Scaffold(
          body: BrowserPasswordsPage(
            siteRequest: 1,
            requestedSite: 'https://example.com:8443/login?next=home',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('site-user'), findsOneWidget);
    expect(find.text('other-user'), findsNothing);
    await tester.tap(find.text('添加密码'));
    await tester.pumpAndSettle();
    expect(find.byType(FloatingDialogFrame), findsOneWidget);
    expect(nativeCalls, isEmpty);
    final site = tester.widget<TextFormField>(find.byType(TextFormField).first);
    expect(site.controller?.text, 'https://example.com:8443');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('显示所有站点'));
    await tester.pumpAndSettle();
    expect(find.text('other-user'), findsOneWidget);
  });

  test('Chromium password export handles quotes and an empty username', () {
    final rows = readBrowserPasswordCsv(
      '\ufeffname,url,username,password,note\r\n'
      '"Example, Inc.",https://example.com,,"test,""quote""","line 1\r\nline 2"',
    );
    expect(rows[1], [
      'Example, Inc.',
      'https://example.com',
      '',
      'test,"quote"',
      'line 1\r\nline 2',
    ]);
    expect(
      () => readBrowserPasswordCsv('"unterminated'),
      throwsFormatException,
    );
  });

  testWidgets('password manager adds, masks, searches and deletes a login', (
    tester,
  ) async {
    const channel = MethodChannel('clear_download/browser_passwords');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Map<Object?, Object?>? saved;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'list':
          final record = saved;
          return [
            if (record != null)
              {
                'id': record['id'],
                'site': record['site'],
                'username': record['username'],
              },
          ];
        case 'save':
          saved = call.arguments as Map<Object?, Object?>;
          return null;
        case 'read':
          return saved?['password'];
        case 'delete':
          saved = null;
          return null;
      }
      throw MissingPluginException();
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserSettingsPage(
            preferences: const BrowserPreferences(),
            onSave: (_) => true,
            onOpenHistory: () {},
          ),
        ),
      ),
    );
    await _searchFor(tester, '导入旧密码');
    await tester.tap(find.text('管理已保存的密码'));
    await tester.pumpAndSettle();
    expect(find.text('还没有保存的密码'), findsOneWidget);
    await tester.tap(find.text('添加密码'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await tester.enterText(
      fields.at(0),
      'https://example.com/login?session=demo',
    );
    await tester.enterText(fields.at(1), 'demo-user');
    await tester.enterText(fields.at(2), 'fixture-password');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(saved?['site'], 'https://example.com');
    expect(find.text('fixture-password'), findsNothing);
    final passwordSearch = find.descendant(
      of: find.byType(BrowserPasswordsPage),
      matching: find.byType(TextField),
    );
    await tester.enterText(passwordSearch, 'no match');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的密码'), findsOneWidget);
    await tester.enterText(passwordSearch, 'demo-user');
    await tester.pumpAndSettle();
    await tester.tap(find.text('https://example.com'));
    await tester.pumpAndSettle();
    final passwordField = find.descendant(
      of: fields.at(2),
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(passwordField).obscureText, isTrue);
    await tester.tap(find.byTooltip('显示密码'));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(passwordField).obscureText, isFalse);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('密码操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(saved, isNull);
  });

  testWidgets('settings cards reflow as the window narrows', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BrowserSettingsPage(
            preferences: const BrowserPreferences(),
            onSave: (_) => true,
            onOpenHistory: () {},
          ),
        ),
      ),
    );

    final home = find.text('主页').first;
    final activity = find.text('活动');
    expect(tester.getTopLeft(activity).dy, tester.getTopLeft(home).dy);
    expect(
      tester.getTopLeft(activity).dx,
      greaterThan(tester.getTopLeft(home).dx),
    );
    expect(tester.takeException(), isNull);

    tester.view.physicalSize = const Size(360, 440);
    await tester.pump();
    expect(
      tester.getTopLeft(activity).dy,
      greaterThan(tester.getTopLeft(home).dy),
    );
    expect(tester.getTopLeft(activity).dx, tester.getTopLeft(home).dx);
    await tester.ensureVisible(find.text('管理浏览历史'));
    await tester.pumpAndSettle();
    expect(find.text('管理浏览历史').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
