import 'package:clear_download/cloud_session_page.dart';
import 'package:clear_download/download_engine.dart';
import 'package:clear_download/quark_login_platform.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class SessionEngine extends DownloadEngine {
  @override
  Future<String?> quarkAccount() async => '测试账号';

  @override
  Future<dynamic> call(String method, [List<Object?> params = const []]) async {
    expect(method, 'getUcAccount');
    return null;
  }
}

void main() {
  testWidgets('shows cloud providers together with their session controls', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: CloudSessionPage(
          quark: QuarkLoginPlatform(SessionEngine()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('夸克网盘'), findsOneWidget);
    expect(find.text('UC 网盘'), findsOneWidget);
    final ucLogin = find.widgetWithText(FilledButton, '登录 UC');
    expect(tester.widget<FilledButton>(ucLogin).onPressed, isNotNull);
    await tester.scrollUntilVisible(find.text('蓝奏云'), 100);
    expect(find.text('免登录'), findsOneWidget);

    final clear = find.widgetWithText(OutlinedButton, '清除会话');
    await tester.ensureVisible(clear);
    await tester.tap(clear);
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    expect(find.text('清除夸克登录会话？'), findsOneWidget);
    expect(
      find.descendant(of: dialog, matching: find.text('登录 UC')),
      findsNothing,
    );
  });

  testWidgets('keeps session actions reachable on a narrow screen', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(380, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        home: CloudSessionPage(
          quark: QuarkLoginPlatform(SessionEngine()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final action = find.widgetWithText(FilledButton, '登录 UC');
    await tester.scrollUntilVisible(action, 100);
    expect(action.hitTestable(), findsOneWidget);
    expect(
      tester.getTopLeft(action).dy,
      greaterThan(tester.getBottomLeft(find.text('UC 网盘')).dy),
    );
    expect(tester.takeException(), isNull);
  });
}
