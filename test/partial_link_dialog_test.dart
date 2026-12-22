import 'package:clear_download/partial_link_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _directory = r'D:\Downloads\安装包';
const _signed =
    'https://cdn.example.test/private/nova.apk?Signature=hidden%2bvalue%3D&v=1&v=2';
const _local = 'https://local.example.test/app.apk?id=12&platform=android';

Future<List<T?>> _open<T>(
  WidgetTester tester,
  Future<T?> Function(BuildContext) show,
) async {
  // An empty list means the dialog is still open. A cancellation returns null.
  final results = <T?>[];
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              results.add(await show(context));
            },
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await _tap(tester, '打开');
  return results;
}

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

Future<List<String?>> _resume(
  WidgetTester tester, {
  String? source,
  String? recovered,
  bool cached = false,
}) => _open<String>(
  tester,
  (context) => showPartialResumeDialog(
    context,
    manifest: {
      'name': 'nova.apk',
      'completed': 109,
      'total': 421,
      'source': source,
    },
    directory: _directory,
    cached: cached,
    recovered: recovered,
  ),
);

void main() {
  testWidgets('优先使用文件中的链接，只显示来源，原样保留查询和签名', (tester) async {
    final result = await _resume(tester, source: _signed, recovered: _local);
    expect(find.textContaining('cdn.example.test'), findsOneWidget);
    expect(find.textContaining('local.example.test'), findsNothing);
    expect(find.textContaining('hidden'), findsNothing);
    expect(find.textContaining('/private/'), findsNothing);
    expect(find.byType(EditableText), findsNothing);
    expect(find.text('更换链接'), findsOneWidget);
    expect(result, isEmpty);
    await _tap(tester, '继续下载');
    expect(result, [_signed]);
  });

  testWidgets('缓存中的旧文件可直接使用本机找回的链接，并提示实际保存目录', (tester) async {
    final result = await _resume(tester, recovered: _local, cached: true);
    expect(find.textContaining('临时缓存'), findsOneWidget);
    expect(find.textContaining(_directory), findsOneWidget);
    expect(find.textContaining('local.example.test'), findsOneWidget);
    expect(find.textContaining('本机'), findsOneWidget);
    expect(find.byType(EditableText), findsNothing);
    await _tap(tester, '继续下载');
    expect(result, [_local]);
  });

  testWidgets('更换链接从空白输入框开始，原签名不会出现在编辑框中', (tester) async {
    final result = await _resume(tester, source: _signed);
    await _tap(tester, '更换链接');
    final field = find.byType(EditableText);
    expect(tester.widget<EditableText>(field).controller.text, isEmpty);
    expect(find.textContaining('hidden'), findsNothing);
    await tester.enterText(field, '  $_local  ');
    await _tap(tester, '继续下载');
    expect(result, [_local]);
  });

  testWidgets('改回原链接时丢弃未提交的替换地址', (tester) async {
    final result = await _resume(tester, source: _signed);
    await _tap(tester, '更换链接');
    await tester.enterText(find.byType(EditableText), _local);
    await _tap(tester, '使用原链接');
    expect(find.byType(EditableText), findsNothing);
    await _tap(tester, '继续下载');
    expect(result, [_signed]);
  });

  testWidgets('缺少链接时提示原设备操作，并拒绝空地址、文件路径和带凭据的地址', (tester) async {
    final result = await _resume(tester);
    expect(find.textContaining('原设备'), findsOneWidget);
    expect(find.text('下载直链'), findsOneWidget);
    final field = find.byType(EditableText);
    for (final invalid in [
      '',
      'file:///tmp/nova.apk',
      'https://name:password@example.test/nova.apk',
    ]) {
      await tester.enterText(field, invalid);
      await _tap(tester, '继续下载');
      expect(result, isEmpty);
      expect(find.textContaining('请提供有效'), findsOneWidget);
    }
    await tester.enterText(field, _local);
    await _tap(tester, '继续下载');
    expect(result, [_local]);
  });

  testWidgets('文件自带的不安全地址不进入输入框，取消不会提交下载', (tester) async {
    final result = await _resume(
      tester,
      source: 'https://user:hidden@example.test/nova.apk',
    );
    expect(find.textContaining('hidden'), findsNothing);
    expect(find.text('下载直链'), findsOneWidget);
    final field = tester.widget<EditableText>(find.byType(EditableText));
    expect(field.controller.text, isEmpty);
    await _tap(tester, '取消');
    expect(result, [null]);
  });

  for (final (label, value) in [
    ('携带链接', true),
    ('仅传进度', false),
    ('取消', null),
  ]) {
    testWidgets('发送端选择「$label」', (tester) async {
      final result = await _open<bool>(
        tester,
        (context) => showPartialExportDialog(context, 'cdn.example.test'),
      );
      expect(find.textContaining('cdn.example.test'), findsOneWidget);
      expect(find.textContaining('明文'), findsOneWidget);
      expect(result, isEmpty);
      await _tap(tester, label);
      expect(result, [value]);
    });
  }
}
