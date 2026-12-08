import 'dart:io';

import 'package:clear_download/download_settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('download settings survive disk reload', () {
    final directory = Directory.systemTemp.createTempSync(
      'clear_download_settings_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File(
      '${directory.path}${Platform.pathSeparator}settings.json',
    );
    final store = DownloadSettingsStore(file);
    store.save(DownloadSettings(directory: directory.path, connections: 4));
    store.save(
      DownloadSettings(
        directory: directory.path,
        connections: 32,
        taskLimit: 50,
      ),
    );
    final reopened = DownloadSettingsStore(file).load();
    expect(reopened.directory, directory.path);
    expect(reopened.connections, 32);
    expect(reopened.taskLimit, 50);
  });

  test('completed view writes merge with the latest local preference', () {
    final directory = Directory.systemTemp.createTempSync('completed_view_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/settings.json');
    final first = DownloadSettingsStore(file);
    final second = DownloadSettingsStore(file);
    expect(
      first.loadCompletedView(),
      (sort: CompletedSort.completionTime, byFolder: true),
    );
    first.saveCompletedView(sort: CompletedSort.nameAscending);
    second.saveCompletedView(byFolder: false);
    first.save(DownloadSettings(directory: directory.path, connections: 4));

    expect(
      DownloadSettingsStore(file).loadCompletedView(),
      (sort: CompletedSort.nameAscending, byFolder: false),
    );
    File('${directory.path}/completed-view.json').writeAsStringSync(
      '{"sort":"unknown","byFolder":"unknown"}',
    );
    expect(
      second.loadCompletedView(),
      (sort: CompletedSort.completionTime, byFolder: true),
    );
  });

  test('download directory must be absolute', () {
    expect(isValidDownloadDirectory('relative/folder'), isFalse);
    expect(isValidDownloadDirectory(Directory.systemTemp.path), isTrue);
  });
}
