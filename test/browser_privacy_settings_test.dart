import 'package:clear_download/browser_privacy_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'Cookie settings and exceptions use the native preference channel',
    (tester) async {
      const channel = MethodChannel('test/privacy-preferences');
      final messenger = tester.binding.defaultBinaryMessenger;
      var blocked = false;
      final exceptions = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'privacyPreferences':
            return {
              'blockThirdParty': blocked,
              'cookieWritable': true,
              'cookieExceptions': exceptions,
              'exceptionsWritable': true,
            };
          case 'setPrivacyPreference':
            expect(call.arguments['key'], 'blockThirdParty');
            blocked = call.arguments['enabled'] as bool;
          case 'setCookieException':
            exceptions.add(call.arguments['site'] as String);
          case 'removeCookieException':
            exceptions.remove(call.arguments['site'] as String);
          default:
            fail('Unexpected method: ${call.method}');
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: const Scaffold(
            body: BrowserPrivacySettingsDialog(
              channel: channel,
              tabId: -5,
              cookies: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
      await tester.enterText(find.byType(TextField), 'example.test/account');
      await tester.tap(find.text('添加例外'));
      await tester.pumpAndSettle();
      expect(find.text('https://example.test'), findsOneWidget);
      await tester.tap(find.byTooltip('移除 https://example.test'));
      await tester.pumpAndSettle();
      expect(exceptions, isEmpty);
      expect(find.text('尚未添加例外'), findsOneWidget);
    },
  );
}
