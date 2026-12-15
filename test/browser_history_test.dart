import 'dart:io';

import 'package:clear_download/browser_history.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestHistory extends BrowserHistory {
  @override
  final visits = List<BrowserVisit>.generate(
    40,
    (index) => (
      url: 'https://example.com/$index',
      title: '访问记录 $index',
      time: DateTime(2025, 11, 14),
    ),
  );
}

void main() {
  test('bad rows are isolated and clearing the repaired file also resets its backup', () async {
    final directory = Directory.systemTemp.createTempSync('lightly-history-');
    addTearDown(() => directory.deleteSync(recursive: true));
    const broken = '[{"url":"incomplete"},{"title":"good","url":"https://example.test","time":"2026-01-01"}]';
    final file = File.fromUri(directory.uri.resolve('history.json'))..writeAsStringSync(broken);
    final history = BrowserHistory(file: file);
    addTearDown(history.dispose);
    await history.record((title: 'new', url: 'https://new.test', time: DateTime(2026, 12)));
    expect(history.visits.map((visit) => visit.title), ['new', 'good']);
    expect(history.recoveryNotice, contains('跳过 1 条'));
    expect(directory.listSync().whereType<File>().singleWhere(
      (entry) => entry.path.startsWith('${file.path}.damaged-'),
    ).readAsStringSync(), broken);
    await history.clear();
    file.writeAsStringSync('[');
    history.refresh();
    expect(history.visits, isEmpty);
    await history.record((title: 'after', url: 'https://retry.test', time: DateTime(2026, 12)));
    expect(history.visits.single.title, 'after');
  });
  test('queued writes stay ordered and a clear cannot revive older entries', () async {
    final directory = Directory.systemTemp.createTempSync('lightly_queue_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File.fromUri(directory.uri.resolve('history.json'));
    final history = BrowserHistory(file: file);
    final other = BrowserHistory(file: file);
    addTearDown(history.dispose);
    addTearDown(other.dispose);
    final first = (url: 'https://example.com', title: 'a', time: DateTime(2026));
    final last = (url: 'https://example.org', title: 'b', time: DateTime(2026, 2));
    final writes = [
      history.record(first),
      history.updateTitle(first, 'new'),
      history.clear(),
      history.record(last),
    ];
    await history.flush();
    await Future.wait(writes);
    await other.refreshIfChanged();
    expect(other.visits, [last]);
    await history.updateTitle(last, 'changed');
    await other.refreshIfChanged();
    expect(other.visits.single.title, 'changed');
    final removal = history.remove(last);
    await history.flush();
    expect((await removal)?.title, 'changed');
    await other.refreshIfChanged();
    expect(other.visits, isEmpty);
  });

  test(
    'Windows sharing a history file preserve visits and deletions',
    () async {
      final directory = Directory.systemTemp.createTempSync('clear_history_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/history.json');
      final first = BrowserHistory(file: file);
      final second = BrowserHistory(file: file);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      final a = (
        url: 'https://example.com/a',
        title: 'A',
        time: DateTime(2025),
      );
      final b = (
        url: 'https://example.com/b',
        title: 'B',
        time: DateTime(2026),
      );
      expect(second.visits, isEmpty);
      await first.record(a);
      await second.record(b);
      first.refresh();
      expect(first.visits, [b, a]);

      await second.updateTitle(a, 'Updated');
      final removed = await first.remove(a);
      expect(first.visits, [b]);
      expect(removed?.title, 'Updated');
      await second.restore(removed!);
      await second.restore(removed);
      first.refresh();
      expect(first.visits.map((visit) => visit.title), ['B', 'Updated']);
      await first.clear();
      await second.updateTitle(b, 'Late title');
      expect(second.visits, isEmpty);
      await second.record(a);
      first.refresh();
      expect(first.visits, [a]);
    },
  );

  Future<List<String>> mountHistory(
    WidgetTester tester, {
    FocusNode? searchFocus,
  }) async {
    final history = _TestHistory();
    final search = TextEditingController();
    final focus = searchFocus ?? FocusNode();
    final opened = <String>[];
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      focus.dispose();
      search.dispose();
      history.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHistoryPage(
            history: history,
            onOpen: opened.add,
            searchFocus: focus,
            searchController: search,
          ),
        ),
      ),
    );
    return opened;
  }

  testWidgets('Date filter combines with keyword search', (tester) async {
    await mountHistory(tester);
    await tester.enterText(find.byType(TextField), 'example.com/0');
    await tester.pumpAndSettle();
    expect(find.text('访问记录 0'), findsOneWidget);
    await tester.tap(find.byTooltip('筛选日期'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('今天').last);
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的记录'), findsOneWidget);
    await tester.tap(find.byTooltip('筛选日期'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部时间').last);
    await tester.pumpAndSettle();
    expect(find.text('访问记录 0'), findsOneWidget);
  });

  for (final startScrolled in [false, true]) {
    testWidgets(
      'Down then Enter opens first visit (scrolled: $startScrolled)',
      (tester) async {
        final focus = FocusNode();
        final opened = await mountHistory(tester, searchFocus: focus);
        await tester.enterText(find.byType(TextField), '2025年11月14日');
        await tester.pumpAndSettle();
        expect(
          find.textContaining('· 40 条', findRichText: true),
          findsOneWidget,
        );
        final list = find.byType(CustomScrollView);
        if (startScrolled) {
          await tester.drag(list, const Offset(0, -1400));
          await tester.pumpAndSettle();
          expect(find.text('访问记录 0'), findsNothing);
          expect(
            find.textContaining('· 40 条', findRichText: true).hitTestable(),
            findsOneWidget,
          );
        }
        focus.requestFocus();
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(focus.hasFocus, isFalse);
        expect(find.text('访问记录 0'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(opened, ['https://example.com/0']);
      },
    );
  }

  testWidgets('Middle-click opens the clicked visit', (tester) async {
    final opened = await mountHistory(tester);
    await tester.tap(
      find.text('访问记录 1'),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    expect(opened, ['https://example.com/1']);
  });

  testWidgets('Changing and clearing search reset the scroll offset', (
    tester,
  ) async {
    await mountHistory(tester);
    final list = find.byType(CustomScrollView);
    final search = find.byType(TextField);
    final controller = tester.widget<CustomScrollView>(list).controller!;
    for (final query in ['example.com', '']) {
      await tester.drag(list, const Offset(0, -1400));
      await tester.pumpAndSettle();
      expect(controller.offset, greaterThan(0));
      await tester.enterText(search, query);
      await tester.pumpAndSettle();
      expect(controller.offset, 0);
      expect(find.text('访问记录 0'), findsOneWidget);
    }
  });
}
