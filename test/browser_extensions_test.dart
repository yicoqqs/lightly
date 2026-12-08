import 'dart:io';

import 'package:clear_download/browser_chrome.dart';
import 'package:clear_download/browser_home.dart';
import 'package:clear_download/browser_navigation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'only the extensions manager is recognized as an internal extension page',
    () {
      expect(
        browserExtensionsPage('chrome://extensions').toString(),
        browserExtensionsUrl,
      );
      expect(
        browserExtensionsPage('chrome://extensions/?id=abc')?.host,
        'extensions',
      );
      for (final url in [
        'chrome://extensions@other/',
        'chrome://extensions.example/',
        'chrome://settings/',
        'chrome-extension://abcdefghijklmnopabcdefghijklmnop/',
      ]) {
        expect(browserExtensionsPage(url), isNull, reason: url);
      }
    },
  );

  testWidgets(
    'extensions manager opens from the address bar without a browser menu item',
    (tester) async {
      const channel = MethodChannel('clear_download/browser');
      final messenger = tester.binding.defaultBinaryMessenger;
      final routes = <Map>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'navigate') routes.add(call.arguments as Map);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final directory = Directory.systemTemp.createTempSync(
        'lightly-extensions-',
      );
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

      await tester.tap(find.byTooltip('浏览器菜单'));
      await tester.pumpAndSettle();
      expect(find.text('安装腾讯 Hy 翻译'), findsNothing);
      expect(find.text('管理扩展程序'), findsNothing);
      expect(find.text('书签管理'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.descendant(
          of: find.byType(BrowserAddressField),
          matching: find.byType(TextField),
        ),
        browserExtensionsUrl,
      );
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      expect(routes.single['url'], browserExtensionsUrl);
    },
    skip: !(Platform.isWindows || Platform.isLinux),
  );
}
