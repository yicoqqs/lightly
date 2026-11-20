import 'dart:io';

import 'package:clear_download/browser_profile_reset.dart';
import 'package:clear_download/browser_settings.dart';
import 'package:clear_download/browser_sync.dart';
import 'package:clear_download/download_engine.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/main.dart';
import 'package:clear_download/task_history.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _IdleEngine extends DownloadEngine {
  int resets = 0;
  @override
  Future<void> ensureReady() async {}
  @override
  Future<void> setDownloadTaskLimit(int value) async {}
  @override
  Future<void> setHttpDownloadLimit(int value) async {}
  @override
  Future<List<Map<String, dynamic>>> pending() async => [];
  @override
  Future<void> resetConfiguredLimits() async {
    resets++;
  }

  @override
  void dispose() {}
}

void main() {
  testWidgets(
    'A local clear discards an unsaved homepage draft without changing settings section',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('reset-settings-');
      final sync = BrowserSync(directory)..loaded = true;
      addTearDown(() {
        sync.dispose();
        directory.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrowserSettingsPage(
              preferences: const BrowserPreferences(
                homeUrl: 'https://old.test',
              ),
              onSave: (_) => true,
              onOpenHistory: () {},
              sync: sync,
            ),
          ),
        ),
      );
      final input = find.byType(TextField).first;
      await tester.enterText(input, 'https://unsaved.test');
      sync.notifyLocalDataReset();
      await tester.pump();
      expect(tester.widget<TextField>(input).controller!.text, isEmpty);
      expect(find.text('主页'), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Download settings and drafts refresh immediately after a profile reset',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('reset-downloads-');
      final store = DownloadSettingsStore(
        File('${directory.path}/settings.json'),
      );
      store.save(
        const DownloadSettings(
          directory: 'D:/old-downloads',
          connections: 20,
          taskLimit: 8,
        ),
      );
      final engine = _IdleEngine();
      addTearDown(() => directory.deleteSync(recursive: true));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: DownloadHome(
            downloadEngine: engine,
            settingsStore: store,
            historyStore: TaskHistoryStore.memory(),
          ),
        ),
      );
      await tester.pumpAndSettle();
    await tester.tap(find.text('下载设置').first);
      await tester.pumpAndSettle();
      expect(find.text('D:/old-downloads'), findsOneWidget);
      store.save(DownloadSettings.defaults());
      browserProfileResets.value = (
        directory: directory.path,
        revision: 'fixture-reset',
      );
      await tester.pumpAndSettle();
      expect(find.text('D:/old-downloads'), findsNothing);
      expect(find.text(DownloadSettings.defaults().directory), findsOneWidget);
      expect(engine.resets, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
