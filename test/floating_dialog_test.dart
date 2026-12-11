import 'package:clear_download/floating_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _open(
  WidgetTester tester,
  Widget dialog, {
  bool floating = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) =>
                  floating ? FloatingDialogPresentation(child: dialog) : dialog,
            ),
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('floating alert moves by its header and closes from the corner', (
    tester,
  ) async {
    await _open(
      tester,
      const WindowAlertDialog(
        title: Text('删除浏览数据'),
        content: SizedBox(width: 280, height: 100),
      ),
    );
    final title = find.text('删除浏览数据');
    final before = tester.getCenter(title);
    await tester.drag(title, const Offset(100, 65));
    await tester.pumpAndSettle();
    expect(tester.getCenter(title).dx, greaterThan(before.dx + 50));
    expect(tester.getCenter(title).dy, greaterThan(before.dy + 30));

    await tester.drag(title, const Offset(-1500, -1200));
    await tester.pumpAndSettle();
    final panel = tester.getRect(
      find.byWidgetPredicate(
        (widget) => widget is Material && widget.type == MaterialType.card,
      ),
    );
    expect(panel.left, closeTo(16, 1));
    expect(panel.top, closeTo(16, 1));
    expect(find.byTooltip('关闭'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(title, findsNothing);
  });

  testWidgets('closing respects a dialog with an operation in progress', (
    tester,
  ) async {
    var connecting = true;
    await _open(
      tester,
      StatefulBuilder(
        builder: (context, update) => PopScope(
          canPop: !connecting,
          child: WindowAlertDialog(
            title: const Text('切换投屏设备'),
            actions: [
              TextButton(
                onPressed: () => update(() => connecting = false),
                child: const Text('连接结束'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('切换投屏设备'), findsOneWidget);
    await tester.tap(find.text('连接结束'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('切换投屏设备'), findsNothing);
  });

  testWidgets(
    'an alert without floating presentation keeps its standard layout',
    (tester) async {
      await _open(
        tester,
        const WindowAlertDialog(title: Text('删除浏览数据')),
        floating: false,
      );
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byType(FloatingDialogFrame), findsNothing);
      expect(find.byTooltip('关闭'), findsNothing);
    },
  );
}
