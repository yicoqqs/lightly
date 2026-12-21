import 'package:clear_download/browser_chrome.dart';
import 'package:clear_download/editing_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('地址栏优先处理编辑快捷键并显示中文菜单', (tester) async {
    final controller = TextEditingController(text: '中文搜索');
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    var clipboard = '';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData')
          clipboard = call.arguments['text'];
        if (call.method == 'Clipboard.getData') return {'text': clipboard};
        if (call.method == 'Clipboard.hasStrings')
          return {'value': clipboard.isNotEmpty};
        return null;
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [EditingLocalizationsDelegate()],
        home: Scaffold(
          body: CallbackShortcuts(
            bindings: {
              for (final key in [
                LogicalKeyboardKey.keyA,
                LogicalKeyboardKey.keyC,
                LogicalKeyboardKey.keyX,
                LogicalKeyboardKey.keyV,
              ])
                SingleActivator(key, control: true): () => fail('外层截获快捷键'),
            },
            child: BrowserAddressField(
              controller: controller,
              focusNode: focus,
              onSubmitted: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();
    Future<void> ctrl(LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    await ctrl(LogicalKeyboardKey.keyA);
    expect(controller.selection.textInside(controller.text), '中文搜索');
    await ctrl(LogicalKeyboardKey.keyC);
    expect(clipboard, '中文搜索');
    clipboard = '';
    await ctrl(LogicalKeyboardKey.keyX);
    expect(clipboard, '中文搜索');
    expect(controller.text, isEmpty);
    await ctrl(LogicalKeyboardKey.keyV);
    expect(controller.text, '中文搜索');
    await ctrl(LogicalKeyboardKey.keyA);
    tester.state<EditableTextState>(find.byType(EditableText)).showToolbar();
    await tester.pumpAndSettle();
    expect(find.text('剪切'), findsOneWidget);
    expect(find.text('复制'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
