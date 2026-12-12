import 'package:clear_download/browser_password_csv.dart';
import 'package:clear_download/browser_passwords.dart';
import 'package:clear_download/browser_settings.dart';
import 'package:clear_download/native_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
    await tester.tap(find.text('密码管理'));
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
    await tester.enterText(find.byType(TextField), 'no match');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的密码'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'demo-user');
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
