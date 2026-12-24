import 'dart:convert';
import 'dart:io';

import 'package:clear_download/download_link_history.dart';
import 'package:clear_download/task_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const DownloadLinkEntry original = (
    address: 'https://example.test/a.zip?lang=zh',
    name: '文件.zip',
    completedAt: 10,
    inBrowser: false,
  );
  const newer = (
    address: 'https://example.test/a.zip?lang=zh',
    name: '新文件.zip',
    completedAt: 30,
    inBrowser: false,
  );
  const share = (
    address: '分享内容\nhttps://example.test/s/demo',
    name: '',
    completedAt: 20,
    inBrowser: false,
  );

  File taskFile() {
    final root = Directory.systemTemp.createTempSync('lightly-link-history-');
    addTearDown(() => root.deleteSync(recursive: true));
    return File.fromUri(root.uri.resolve('profile/tasks.json'));
  }

  test('memory stores are independent and only notify on a commit', () {
    final links = TaskHistoryStore.memory().downloadLinks;
    final other = TaskHistoryStore.memory().downloadLinks;
    var changes = 0;
    links.addListener(() => changes++);
    links.remember(const [
      MapEntry('one', original),
      MapEntry('two', share),
      MapEntry('three', newer),
    ]);
    expect(links.load(), [newer, share]);
    links.load().clear();
    links.remember(const [MapEntry('two', newer)]);
    links.remove('missing');
    expect(links.load(), [newer, share]);
    expect(changes, 1);
    links.remove(newer.address);
    expect(links.load(), [share]);
    links.clear();
    links.clear();
    expect(changes, 3);
    expect(other.load(), isEmpty);
    other.remember(const [MapEntry('two', share)]);
    expect(other.load(), [share]);
    expect(links.load(), isEmpty);
  });

  test('two windows merge writes, order by completion and retain removals', () {
    final file = taskFile();
    final first = TaskHistoryStore(file).downloadLinks;
    final second = TaskHistoryStore(file).downloadLinks;
    expect(second.load(), isEmpty);
    first.remember(const [MapEntry('new', newer)]);
    second.remember(const [MapEntry('mid', share), MapEntry('late', original)]);
    expect(first.load(), [newer, share]);
    first.remove(original.address);
    second.remember(const [MapEntry('late', original), MapEntry('new', newer)]);
    expect(second.load(), [share]);
    second.clear();
    final reopened = TaskHistoryStore(file).downloadLinks;
    reopened.remember(const [
      MapEntry('new', newer),
      MapEntry('late', original),
      MapEntry('mid', share),
    ]);
    expect(reopened.load(), isEmpty);
    reopened.remember(const [MapEntry('resubmitted', newer)]);
    expect(first.load(), [newer]);
  });

  test(
    'legacy rows use regular downloads and browser rows retain their mode',
    () {
      const browser = (
        address: 'http://127.0.0.1:5010/api/download',
        name: '报告.zip',
        completedAt: 40,
        inBrowser: true,
      );
      final file = taskFile();
      final links = TaskHistoryStore(file).downloadLinks;
      links.remember(const [MapEntry('direct', original)]);
      expect(links.file!.readAsStringSync(), isNot(contains('inBrowser')));
      expect(TaskHistoryStore(file).downloadLinks.load(), [original]);

      links.remember(const [MapEntry('browser', browser)]);
      final reopened = TaskHistoryStore(file).downloadLinks;
      expect(reopened.load(), [browser, original]);
      final rows =
          jsonDecode(reopened.file!.readAsStringSync())['entries'] as List;
      final byAddress = {
        for (final row in rows.cast<Map>()) row['address']: row,
      };
      expect(byAddress[browser.address], containsPair('inBrowser', true));
      expect(byAddress[original.address]!.containsKey('inBrowser'), isFalse);
    },
  );

  test('task deletion and clearing addresses are independent', () async {
    final file = taskFile();
    final store = TaskHistoryStore(file);
    store.downloadLinks.remember(const [MapEntry('input', original)]);
    expect(store.hasSnapshot, isFalse);
    await store.save(const []);
    expect(TaskHistoryStore(file).downloadLinks.load(), [original]);
    final row = {'recordId': 'one', 'state': 'complete', 'source': 'local'};
    await store.save([row]);
    store.downloadLinks.clear();
    expect(TaskHistoryStore(file).load(), [row]);
    expect(
      store.downloadLinks.file!.readAsStringSync(),
      isNot(contains(original.address)),
    );
  });

  test('failed writes preserve the old snapshot and allow a retry', () {
    final links = TaskHistoryStore(taskFile()).downloadLinks;
    links.remember(const [MapEntry('one', original)]);
    final blocked = Directory('${links.file!.path}.tmp')..createSync();
    const pending = [MapEntry('two', newer)];
    expect(() => links.remember(pending), throwsA(isA<FileSystemException>()));
    expect(links.load(), [original]);
    blocked.deleteSync();
    links.remember(pending);
    expect(links.load(), [newer]);
  });

  test('an unreadable record file is not replaced by subsequent updates', () {
    final links = TaskHistoryStore(taskFile()).downloadLinks;
    links.remember(const [MapEntry('one', original)]);
    final destination = links.file!;
    destination.writeAsStringSync('{"entries":[]}');
    expect(links.load, throwsFormatException);
    expect(
      () => links.remember(const [MapEntry('two', newer)]),
      throwsFormatException,
    );
    expect(destination.readAsStringSync(), '{"entries":[]}');
  });
}
