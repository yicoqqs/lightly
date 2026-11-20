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
  const shell = MethodChannel('clear_download/explorer');
  for (final file in [output, partial]) {
    if (file == null || !await file.exists()) continue;
    try {
      if (await shell.invokeMethod<bool>('select', file.absolute.path) ==
          true) {
        return;
      }
    } on MissingPluginException {
      break;
    }
  }
  final folder = folderForTask(
    downloadDirectory: downloadDirectory,
    outputPath: outputPath,
  );
  if (!await folder.exists()) {
    throw FileSystemException('目录尚未创建', folder.path);
  }
  await Process.start('explorer.exe', [
    folder.absolute.path,
  ], mode: ProcessStartMode.detached);
}
