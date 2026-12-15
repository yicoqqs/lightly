import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'bookmark_store.dart';

typedef ProfileResetNotice = ({String directory, String revision});
final browserProfileResets = ValueNotifier<ProfileResetNotice?>(null);

bool sameProfileDirectory(String a, String b) {
  String normalize(String value) {
    var path = Directory(value).absolute.path.replaceAll('\\', '/');
    while (path.endsWith('/') && path.length > 3) {
      path = path.substring(0, path.length - 1);
    }
    return Platform.isWindows ? path.toLowerCase() : path;
  }

  return normalize(a) == normalize(b);
}

/// Called only in a worker isolate. Leaves downloaded files and CEF sessions
/// alone; resets user-authored browser data and settings atomically per file.
String resetLocalBrowserFiles(
  String directory, {
  required Map<String, dynamic> downloadSettings,
}) {
  final root = Directory(directory);
  final defaults = <String, Object?>{
    'bookmarks.json': {
      'bookmarks': <String, String>{},
      'defaultFolderId': '\u0000',
      'folders': ['\u0000'],
      'locations': <String, String>{},
      'icons': <String, String>{},
      'order': <String, Object>{},
      'sortByName': false,
      'openInNewTab': true,
    },
    'browser-history.json': <Object>[],
    'browser-history.json.bak': <Object>[],
    'browser-settings.json': {
      'homeUrl': null,
      'openHomeInNewTabs': false,
      'recordHistory': true,
    },
    'bookmarks-bar.json': false,
    'cast-settings.json': <String, Object?>{},
    'cast-resume.json': <String, Object?>{},
    'settings.json': downloadSettings,
  };
  for (final entry in defaults.entries) {
    final file = File('${root.path}/${entry.key}');
    withProfileFileWriteLock(file, () {
      final temp = File('${file.path}.$pid.tmp');
      temp.writeAsStringSync(jsonEncode(entry.value), flush: true);
      temp.renameSync(file.path);
    });
  }
  const names = [
    'sync-baseline.json',
    'sync-state-v2.json',
    'sync-outbox-v2.json',
    'sync-pending.json',
    'sync-device.json',
    'sync-config.json',
  ];
  for (final entity in root.listSync(followLinks: false)) {
    final name = entity.path.replaceAll('\\', '/').split('/').last;
    if (name == 'sync-config.json') {
      continue; // Disabled marker stays until all phases succeed.
    }
    final owned = names.any(
      (base) =>
          name == base ||
          name == '$base.lock' ||
          name == '$base.tmp' ||
          RegExp('^${RegExp.escape(base)}\\.[0-9]+\\.tmp\$').hasMatch(name),
    );
    final dataTemp = defaults.keys.any(
      (base) =>
          name == '$base.tmp' ||
          RegExp('^${RegExp.escape(base)}\\.[0-9]+\\.tmp\$').hasMatch(name),
    );
    if ((owned || dataTemp) && (entity is File || entity is Link)) {
      entity.deleteSync();
    }
  }
  final revision = '${DateTime.now().microsecondsSinceEpoch}-$pid';
  final marker = File('${root.path}/browser-data-reset');
  final markerTemp = File('${marker.path}.$pid.tmp');
  markerTemp.writeAsStringSync(revision, flush: true);
  markerTemp.renameSync(marker.path);
  return revision;
}

void writeDisabledSyncMarker(String directory) {
  final file = File('$directory/sync-config.json');
  withProfileFileWriteLock(file, () {
    final temp = File('${file.path}.$pid.tmp');
    temp.writeAsStringSync(
      jsonEncode({
        'disconnected': true,
        'automatic': false,
        'clearUserData': true,
      }),
      flush: true,
    );
    temp.renameSync(file.path);
  });
}

void finishLocalBrowserReset(String directory) {
  final config = File('$directory/sync-config.json');
  withProfileFileWriteLock(config, () {
    if (config.existsSync()) config.deleteSync();
  });
  final configLock = File('${config.path}.lock');
  if (configLock.existsSync()) configLock.deleteSync();
}
