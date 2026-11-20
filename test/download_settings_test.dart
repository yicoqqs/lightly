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
      ),
    );
    final reopened = DownloadSettingsStore(file).load();
    expect(reopened.directory, directory.path);
    expect(reopened.connections, 32);
  });

  test('download directory must be absolute', () {
    expect(isValidDownloadDirectory('relative/folder'), isFalse);
    expect(isValidDownloadDirectory(Directory.systemTemp.path), isTrue);
  });
}
