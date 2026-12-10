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

  testWidgets('Balanced HTTPS uses a separate native preference', (
    tester,
  ) async {
    const channel = MethodChannel('test/privacy-preferences');
    final messenger = tester.binding.defaultBinaryMessenger;
    var balanced = true;
    final writes = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'privacyPreferences':
          return {
            'httpsOnly': false,
            'httpsWritable': true,
            'httpsBalanced': balanced,
            'httpsBalancedWritable': true,
          };
        case 'setPrivacyPreference':
          writes.add(call.arguments);
          balanced = call.arguments['enabled'] as bool;
          return null;
        default:
          fail('Unexpected method: ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: const Scaffold(
          body: BrowserPrivacySettingsDialog(
            channel: channel,
            tabId: -5,
            cookies: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final balancedSwitch = find.widgetWithText(
      SwitchListTile,
      'HTTPS 优先（平衡模式）',
    );
    final strictSwitch = find.widgetWithText(SwitchListTile, '始终优先使用 HTTPS');
    expect(tester.widget<SwitchListTile>(balancedSwitch).value, isTrue);
    expect(tester.widget<SwitchListTile>(strictSwitch).value, isFalse);

    await tester.tap(balancedSwitch);
    await tester.pumpAndSettle();

    expect(writes, [
      {'id': -5, 'key': 'httpsBalanced', 'enabled': false},
    ]);
    expect(tester.widget<SwitchListTile>(balancedSwitch).value, isFalse);
    expect(tester.widget<SwitchListTile>(strictSwitch).value, isFalse);
  });
}
