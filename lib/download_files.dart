import 'dart:io';

import 'package:flutter/services.dart';

const _channel = MethodChannel('clear_download/completed_files');

File resolveDownloadFile(String path, String directory) {
  final file = File(path);
  return file.isAbsolute
      ? file
      : File('$directory${Platform.pathSeparator}$path').absolute;
}

Future<String?> downloadFileIdentity(File file) async {
  try {
    if (Platform.isWindows) {
      final value = await _channel.invokeMethod<String>('identity', [
        file.path,
      ]);
      return value == null || value.isEmpty ? null : value;
    }
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file) return null;
    return 'stat-${stat.size}-${stat.modified.microsecondsSinceEpoch}-${stat.changed.microsecondsSinceEpoch}';
  } on FileSystemException {
    return null;
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

/// Capture only outputs reported by the engine at completion. Never infer
/// ownership of an older task from whatever happens to exist at its path now.
Future<Map<String, String>> identifyDownloads(
  Iterable<String> paths,
  String directory,
) async {
  final stamps = <String, String>{};
  for (final path in paths.toSet()) {
    if (path.isEmpty) continue;
    final file = resolveDownloadFile(path, directory);
    final identity = await downloadFileIdentity(file);
    if (identity != null) stamps[file.path] = identity;
  }
  return stamps;
}

Future<bool> removeVerifiedDownload(File file, String expected) async {
  if (!file.isAbsolute ||
      expected.isEmpty ||
      await downloadFileIdentity(file) != expected) {
    return false;
  }
  if (!Platform.isWindows) {
    await file.delete();
    return true;
  }
  // The native side rechecks the stamp immediately before the shell operation.
  // Never fall back to File.delete when the recycle bin is unavailable.
  try {
    return await _channel.invokeMethod<bool>('recycle', [
          file.path,
          expected,
        ]) ??
        false;
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}
