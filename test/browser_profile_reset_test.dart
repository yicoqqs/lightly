import 'dart:io';

import 'package:clear_download/browser_profile_reset.dart';
import 'package:clear_download/browser_settings.dart';
import 'package:clear_download/browser_sync.dart';
import 'package:clear_download/cast_preferences.dart';
import 'package:clear_download/download_engine.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/main.dart';
import 'package:clear_download/task_history.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _IdleEngine extends DownloadEngine {
  int resets = 0;
  HttpVerification? httpVerification;
  @override
  Future<void> setHttpVerification(HttpVerification mode) async {
    httpVerification = mode;
  }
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
    'Clearing local data discards unfinished casts and resets visible cast settings',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('reset-cast-');
      final sync = BrowserSync(directory)..loaded = true;
      final resume = File('${directory.path}/cast-resume.json');
      final prefs = CastPreferences(
        File('${directory.path}/cast-settings.json'),
      );
      addTearDown(() {
        sync.dispose();
        prefs.dispose();
        directory.deleteSync(recursive: true);
      });
      resume.writeAsStringSync('{"title":"example.mp4"}');
      await prefs.setEnabled(CastOption.autoOpenRemote, false);
      await prefs.setCloseBehavior(CastCloseBehavior.background);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrowserSettingsPage(
              preferences: const BrowserPreferences(),
              onSave: (_) => true,
              onOpenHistory: () {},
              sync: sync,
              castPreferences: prefs,
            ),
          ),
        ),
      );
      await tester.tap(find.text('投屏'));
      await tester.pumpAndSettle();
      expect(find.text('后台继续投屏'), findsOneWidget);
      resetLocalBrowserFiles(directory.path, downloadSettings: {});
      sync.notifyLocalDataReset();
      await tester.pumpAndSettle();
      expect(resume.readAsStringSync(), '{}');
      expect(prefs.autoOpenRemote, isTrue);
      expect(prefs.closeBehavior, CastCloseBehavior.ask);
      expect(find.text('每次询问'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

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
      final input = find.widgetWithText(TextField, '主页网址');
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
          httpVerification: HttpVerification.strict,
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
      expect(engine.httpVerification, HttpVerification.strict);
      expect(find.textContaining('续传前逐段校验'), findsOneWidget);
      store.save(DownloadSettings.defaults());
      browserProfileResets.value = (
        directory: directory.path,
        revision: 'fixture-reset',
      );
      await tester.pumpAndSettle();
      expect(find.text('D:/old-downloads'), findsNothing);
      expect(find.text(DownloadSettings.defaults().directory), findsOneWidget);
      expect(engine.resets, 1);
      expect(find.textContaining('本机续传时复用'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
