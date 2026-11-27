import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clear_download/browser_sync.dart';
import 'package:clear_download/browser_sync_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _CloudRestoreSync extends BrowserSync {
  _CloudRestoreSync(super.directory) {
    loaded = true;
    token = 'fixture-key';
    gistId = 'fixture-gist';
    password = 'fixture-password';
    status = '设备同步文件发生冲突，请检查是否复制了整份用户数据目录';
  }

  int restores = 0;

  @override
  Future<void> restoreFromCloud() async {
    restores++;
  }
}

class _ConflictSync extends BrowserSync {
  _ConflictSync(super.directory) {
    loaded = true;
    automatic = false;
    conflicts = ['home', 'history'];
  }
  Map<String, String>? selected;
  int revision = 1;
  @override
  int get conflictRevision => revision;
  @override
  List<SyncConflictItem> get conflictItems => const [
    SyncConflictItem(
      key: 'home',
      title: '设置 · 主页网址',
      subtitle: '浏览器设置',
      options: [
        SyncConflictOption(
          id: 'local',
          label: '保留本机主页',
          summary: 'https://local.test',
        ),
        SyncConflictOption(
          id: 'remote',
          label: '保留云端主页',
          summary: 'https://remote.test',
        ),
      ],
    ),
    SyncConflictItem(
      key: 'history',
      title: '设置 · 保存浏览历史',
      subtitle: '浏览器设置',
      options: [
        SyncConflictOption(id: 'local', label: '保留本机开关', summary: '开启'),
        SyncConflictOption(id: 'remote', label: '保留云端开关', summary: '关闭'),
      ],
    ),
  ];
  @override
  Future<void> synchronize({
    bool? preferLocal,
    bool automaticRun = false,
    Map<String, String>? resolutions,
  }) async {
    selected = resolutions;
  }
}

void main() {
  testWidgets('cloud restore requires explicit confirmation', (tester) async {
    final directory = Directory.systemTemp.createTempSync('sync-restore-page-');
    final sync = _CloudRestoreSync(directory);
    addTearDown(() {
      sync.dispose();
      directory.deleteSync(recursive: true);
    });
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: Scaffold(body: BrowserSyncPage(sync: sync)),
    ));
    final restore = find.text('以云端为准');
    await tester.ensureVisible(restore);
    await tester.tap(restore);
    await tester.pumpAndSettle();
    expect(find.textContaining('本机独有的同步内容'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(sync.restores, 0);
    await tester.tap(restore);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认从云端恢复'));
    await tester.pumpAndSettle();
    expect(sync.restores, 1);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'Disconnect confirms deletion and keeps rendering progress while clearing in the background',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('disconnect-page-');
      final clearing = Completer<void>();
      var clearStarted = false;
      final sync =
          BrowserSync(
              directory,
              clearLocalPasswords: () async {
                clearStarted = true;
                await clearing.future;
              },
            )
            ..loaded = true
            ..token = 'fixture-key'
            ..password = 'fixture-password'
            ..gistId = 'fixture-id'
            ..automatic = false;
      final bookmark = File('${directory.path}/bookmarks.json')
        ..writeAsStringSync('{"https://example.com":"keep"}');
      addTearDown(() {
        sync.dispose();
        directory.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(body: BrowserSyncPage(sync: sync)),
        ),
      );
      await tester.ensureVisible(find.text('断开同步'));
      await tester.runAsync(() async {
        await tester.tap(find.text('断开同步'));
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('本机所有书签'), findsOneWidget);
      expect(find.textContaining('云端数据和已下载的文件不会删除'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(clearStarted, isFalse);
      expect(sync.configured, isTrue);
      await tester.runAsync(() async {
        await tester.tap(find.text('断开同步'));
      });
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('断开并清除'));
        for (var i = 0; i < 200 && !clearStarted; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      await tester.pump();
      expect(clearStarted, isTrue);
      expect(sync.busy, isTrue);
      expect(find.text('正在清除…'), findsWidgets);
      await tester.runAsync(() async {
        clearing.complete();
        for (var i = 0; i < 200 && sync.busy; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      await tester.pumpAndSettle();
      expect(sync.configured, isFalse);
      expect(sync.nextSync, isNull);
      expect(
        tester
            .widgetList<TextFormField>(find.byType(TextFormField))
            .every((field) => field.controller!.text.isEmpty),
        isTrue,
      );
      expect(
        (jsonDecode(bookmark.readAsStringSync()) as Map)['bookmarks'],
        isEmpty,
      );
      expect(find.text('断开同步'), findsOneWidget);
      expect(find.text('已断开同步，本机同步数据和登录会话已清除，设置已恢复默认'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Conflict cards require every item and submit mixed selections after confirmation',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'sync-conflict-ui-',
      );
      final sync = _ConflictSync(directory);
      addTearDown(() {
        sync.dispose();
        directory.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(body: BrowserSyncPage(sync: sync)),
        ),
      );
      final apply = find.widgetWithText(FilledButton, '应用选择并同步');
      expect(tester.widget<FilledButton>(apply).onPressed, isNull);
      await tester.ensureVisible(find.text('保留本机主页'));
      await tester.tap(find.text('保留本机主页'));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(apply).onPressed, isNull);
      await tester.ensureVisible(find.text('保留云端开关'));
      await tester.tap(find.text('保留云端开关'));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(apply).onPressed, isNotNull);
      // A changed review clears old selections rather than reusing them.
      sync.revision++;
      sync.notifyListeners();
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(apply).onPressed, isNull);
      await tester.ensureVisible(find.text('保留本机主页'));
      await tester.tap(find.text('保留本机主页'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('保留云端开关'));
      await tester.tap(find.text('保留云端开关'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(apply);
      await tester.tap(apply);
      await tester.pumpAndSettle();
      expect(sync.selected, isNull);
      await tester.tap(find.text('确认同步'));
      await tester.pumpAndSettle();
      expect(sync.selected, {'home': 'local', 'history': 'remote'});
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Sync defaults to automatic and validates credentials before save',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('sync-page-');
      final sync = BrowserSync(directory)..loaded = true;
      addTearDown(() {
        sync.dispose();
        directory.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(body: BrowserSyncPage(sync: sync)),
        ),
      );
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
      final fields = tester
          .widgetList<EditableText>(find.byType(EditableText))
          .toList();
      expect(fields.first.obscureText, isTrue);
      expect(fields.last.obscureText, isTrue);
      await tester.ensureVisible(find.text('保存配置'));
      await tester.tap(find.text('保存配置'));
      await tester.pumpAndSettle();
      expect(find.text('请输入访问 Key'), findsOneWidget);
      expect(find.text('请输入代码片段 ID'), findsOneWidget);
      expect(find.text('同步密码至少 8 位'), findsOneWidget);
      expect(directory.listSync(), isEmpty);
      await tester.ensureVisible(find.byType(DropdownButtonFormField<String>));
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Gitee 代码片段').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
