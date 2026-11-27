import 'dart:io';

import 'package:flutter/services.dart';

Future<Directory> createDownloadSubdirectory(
  Directory root,
  List<String> folders,
) async {
  final resolvedRoot = await root.resolveSymbolicLinks();
  final separator = Platform.pathSeparator;
  String normalize(String path) =>
      Platform.isWindows ? path.toLowerCase() : path;
  final rootPrefix = normalize(
    resolvedRoot.endsWith(separator) ? resolvedRoot : '$resolvedRoot$separator',
  );
  var current = resolvedRoot;
  for (final folder in folders) {
    var name = folder
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .replaceFirst(RegExp(r'[ .]+$'), '');
    if (name.isEmpty) name = '_';
    if (RegExp(
      r'^(?:CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³]) *(?:\.|$)',
      caseSensitive: false,
    ).hasMatch(name)) {
      name = '_$name';
    }
    final child = Directory(
      '${current.endsWith(separator) ? current : '$current$separator'}$name',
    );
    await child.create();
    current = await child.resolveSymbolicLinks();
    if (!normalize(current).startsWith(rootPrefix)) {
      throw FileSystemException('目录指向下载位置之外', child.path);
    }
  }
  return Directory(current);
}

/// Resolves an engine file path to the folder shown in Explorer.
Directory folderForTask({
  required String downloadDirectory,
  String? outputPath,
}) {
  final destination = Directory(downloadDirectory);
  final resolved = _taskOutputFile(destination, outputPath);
  if (resolved == null) return destination;
  final outputAsFolder = Directory(resolved.path);
  if (outputAsFolder.existsSync()) return outputAsFolder;

  final parent = resolved.parent;
  return parent.existsSync() ? parent : destination;
}

File? _taskOutputFile(Directory destination, String? outputPath) {
  if (outputPath == null || outputPath.isEmpty) return null;
  final file = File(outputPath);
  return file.isAbsolute
      ? file
      : File('${destination.path}${Platform.pathSeparator}$outputPath');
}

Future<void> removeEmptyDownloadFolders(
  String selectedPath,
  Iterable<Directory> fileParents,
) async {
  final root = Directory(selectedPath.replaceAll('/', Platform.pathSeparator));
  if (!root.isAbsolute ||
      selectedPath.split('/').any((part) => part == '.' || part == '..') ||
      !await root.exists()) {
    return;
  }

  String key(Directory directory) {
    final uri = directory.absolute.uri.normalizePath().toString();
    return Platform.isWindows ? uri.toLowerCase() : uri;
  }

  final rootKey = key(root);
  final parentKey = key(root.parent);
  if (parentKey == rootKey) return;
  final resolvedParentKey = key(
    Directory(await root.parent.resolveSymbolicLinks()),
  );
  for (final parent in [...fileParents, root]) {
    var directory = Directory.fromUri(parent.absolute.uri.normalizePath());
    while (true) {
      final directoryKey = key(directory);
      if (!directoryKey.startsWith(rootKey)) break;
      try {
        if (await directory.exists()) {
          final resolved = Directory(await directory.resolveSymbolicLinks());
          // Allow aliases above the selected folder, but skip redirects within it.
          final expectedKey =
              '$resolvedParentKey${directoryKey.substring(parentKey.length)}';
          if (key(resolved) != expectedKey ||
              !await directory.list(followLinks: false).isEmpty) {
            break;
          }
          // A file may appear after the emptiness check, so delete non-recursively.
          await directory.delete(recursive: false);
        }
      } on FileSystemException {
        if (await directory.exists()) {
          if (await directory.list(followLinks: false).isEmpty) rethrow;
          break;
        }
      }
      if (directoryKey == rootKey) break;
      directory = directory.parent;
    }
  }
}

const _explorer = MethodChannel('clear_download/explorer');

Future<bool> _selectInExplorer(FileSystemEntity entry) async =>
    await _explorer.invokeMethod<bool>('select', entry.absolute.path) == true;

Future<void> revealDownloadFolderInExplorer(String path) async {
  final folder = Directory(path.replaceAll('/', Platform.pathSeparator));
  if (!folder.isAbsolute) {
    throw FileSystemException('下载目录路径无效', folder.path);
  }
  if (await folder.exists()) {
    try {
      if (await _selectInExplorer(folder)) return;
    } on MissingPluginException {
      // Fall back to opening the containing directory.
    }
  }
  await openDownloadDirectory(folder.parent);
}

Future<void> revealTaskInExplorer({
  required String downloadDirectory,
  String? outputPath,
  String? gid,
}) async {
  final destination = Directory(downloadDirectory);
  final output = _taskOutputFile(destination, outputPath);
  final partial = gid != null && RegExp(r'^http-[a-zA-Z0-9-]+$').hasMatch(gid)
      ? File('${destination.path}${Platform.pathSeparator}$gid.clear-part')
      : null;
  for (final file in [output, partial]) {
    if (file == null || !await file.exists()) continue;
    try {
      if (await _selectInExplorer(file)) return;
    } on MissingPluginException {
      break;
    }
  }
  await openDownloadDirectory(
    folderForTask(downloadDirectory: downloadDirectory, outputPath: outputPath),
  );
}

Future<void> openDownloadDirectory(Directory folder) async {
  if (!await folder.exists()) {
    throw FileSystemException('目录尚未创建', folder.path);
  }
  if (Platform.isWindows) {
    final path = folder.absolute.path.replaceAll('/', r'\');
    try {
      if (await _explorer.invokeMethod<bool>('openDirectory', path) == true) {
        return;
      }
    } on MissingPluginException {
      // The legacy runner opens the normalized path in Explorer directly.
    } on PlatformException {
      throw FileSystemException('无法打开目录', path);
    }
    await Process.start('explorer.exe', [
      path,
    ], mode: ProcessStartMode.detached);
    return;
  }
  final opener = Platform.isMacOS ? '/usr/bin/open' : 'xdg-open';
  await Process.start(opener, [
    folder.absolute.path,
  ], mode: ProcessStartMode.detached);
}
