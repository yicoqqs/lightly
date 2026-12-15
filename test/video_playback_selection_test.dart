import 'dart:io';

import 'package:clear_download/native_dialog.dart';
import 'package:clear_download/video_playback_records.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('nested identical names, scoped clear, cancel and undo', (
    tester,
  ) async {
    final history = VideoPlaybackRecords();
    addTearDown(history.dispose);
    for (final name in ['海岸', '山路', '假日']) {
      final path = File.fromUri(
        Directory.systemTemp.uri.resolve('$name/第一季/01.mp4'),
      ).path;
      history.recordPlayback(path, '01.mp4');
    }
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    showAppDialog<void>(
      context: tester.element(find.byType(Scaffold)),
      builder: (_) => VideoPlaybackRecordsDialog(history: history),
    );
    await tester.pumpAndSettle();
    expect(find.text('海岸 / 第一季'), findsOneWidget);
    expect(find.text('山路 / 第一季'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '搜索视频名称或目录'), '海岸');
    await tester.pumpAndSettle();
    expect(find.text('匹配 1 条，共 3 条'), findsOneWidget);
    expect(find.text('海岸 / 第一季'), findsOneWidget);
    await tester.tap(find.text('清空全部 3 条'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前未显示的 2 条'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除匹配的 1 条'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清除'));
    await tester.pumpAndSettle();
    expect(history.records.length, 2);
    expect(history.records.any((item) => item.path!.contains('海岸')), isFalse);
    await tester.tap(find.text('撤销删除'));
    await tester.pumpAndSettle();
    expect(history.records, hasLength(3));
    expect(find.text('海岸 / 第一季'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('same-name videos show folders and cast the selected record', (
    tester,
  ) async {
    final history = VideoPlaybackRecords();
    addTearDown(history.dispose);
    const name = '01.mp4';
    String video(String directory) =>
        File.fromUri(Directory.systemTemp.uri.resolve('$directory/$name')).path;
    final first = history.recordPlayback(
      video('第一季'),
      name,
      positionMs: 632000,
    );
    final second = history.recordPlayback(
      video('第二季'),
      name,
      positionMs: 77000,
    );
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final result = showAppDialog<VideoPlaybackSelection>(
      context: tester.element(find.byType(Scaffold)),
      builder: (_) => VideoPlaybackRecordsDialog(history: history),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('第一季'), findsOneWidget);
    expect(find.textContaining('第二季'), findsOneWidget);
    expect(find.byTooltip(first!.path!), findsOneWidget);
    expect(find.byTooltip(second!.path!), findsOneWidget);
    final firstRow = find.ancestor(
      of: find.textContaining('第一季'),
      matching: find.byType(ListTile),
    );
    expect(
      find.descendant(of: firstRow, matching: find.textContaining('播放到 10:32')),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(of: firstRow, matching: find.byIcon(Icons.cast)),
    );
    await tester.pumpAndSettle();
    expect(await result, (record: first, castDirectly: true));
  });
}
