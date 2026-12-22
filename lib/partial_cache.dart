import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'quick_transfer_files.dart' show checkQuickTransferSpace;
import 'quick_transfer_protocol.dart';
import 'quick_transfer_sparse.dart' show createSparseTransferFile;

final _windowsDrive = RegExp(r'^[a-zA-Z]:[\\/]');
const _fixedTail = 52; // SHA-256, JSON length and LIGHTLY-PART-001.

// Normalize dot segments and Windows case before testing directory boundaries.
String _normalized(String path) {
  final windows = _windowsDrive.hasMatch(path);
  if (!windows && !path.startsWith('/')) return '';
  final value = Uri.file(
    path,
    windows: windows,
  ).normalizePath().toFilePath(windows: windows);
  return windows ? value.replaceAll(r'\', '/').toLowerCase() : value;
}

bool isPartialCachePath(String path, {String? tempPath}) {
  final file = _normalized(path);
  final temp = _normalized(
    tempPath ?? Directory.systemTemp.path,
  ).replaceFirst(RegExp(r'/+$'), '');
  if (temp.isNotEmpty && file.startsWith('$temp/')) return true;
  if (!_windowsDrive.hasMatch(file)) return false;
  return file.contains('/microsoft/windows/inetcache/') ||
      file.contains('/temporary internet files/content.ie5/') ||
      (tempPath == null && file.contains('/appdata/local/temp/')) ||
      file.startsWith('/windows/temp/', 2);
}

const _changed = FormatException('续传文件已变化，请重新打开');

// JSON in the file need not have the same object order as the RPC response.
bool _sameJson(Object? a, Object? b) {
  if (a is List && b is List) {
    return a.length == b.length &&
        a.asMap().keys.every((i) => _sameJson(a[i], b[i]));
  }
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((key) => b.containsKey(key) && _sameJson(a[key], b[key]));
  }
  return a == b;
}

/// Stage a browser cache attachment after the user accepts the download.
/// Normal downloads are already in their intended directory.
Future<File> stageCachedPartial(
  File source,
  String directory,
  Map<String, dynamic> manifest, {
  String? tempPath,
  void Function(int copied, int total)? onProgress,
}) async {
  if (!isPartialCachePath(source.path, tempPath: tempPath)) return source;
  final destination = Directory(directory);
  if (!destination.isAbsolute) throw const FormatException('请选择有效的下载目录');
  if (await FileSystemEntity.type(source.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw _changed;
  }

  // Reuse the transfer parser's digest, length and range checks before
  // allowing any seeks. The trailing metadata is bounded to 4 MiB.
  final before = await source.stat();
  final entry = await QuickTransferPartial.entryFor(source, [
    source.uri.pathSegments.last,
  ]);
  final part = entry.partial;
  if (part == null || part.fileBytes != before.size) throw _changed;
  final length = part.fileBytes - part.trailerBytes;
  final input = await source.open();
  File? staged;
  try {
    try {
      await input.setPosition(length);
      final trailer = await input.read(part.trailerBytes);
      if (trailer.length != part.trailerBytes) throw _changed;
      // The file may have been replaced between entryFor and opening it.
      // Bind these exact ranges to the validated metadata before seeking.
      final metadata = Uint8List.sublistView(
        trailer,
        0,
        trailer.length - _fixedTail,
      );
      if (transferHex(Sha256().toSync().hashSync(metadata).bytes) != part.tag) {
        throw _changed;
      }
      final current = jsonDecode(utf8.decode(metadata));
      if (!_sameJson(current, manifest)) throw _changed;
      await destination.create(recursive: true);
      await checkQuickTransferSpace(destination, [entry]);

      final random = Random.secure();
      final id = transferHex(List.generate(16, (_) => random.nextInt(256)));
      final target = File.fromUri(
        destination.uri.resolve('resume-$id.clear-part'),
      );
      if (Platform.isWindows) {
        createSparseTransferFile(target);
      } else {
        await target.create(exclusive: true);
      }
      staged = target;
      // Avoid truncating the new sparse file on Windows.
      final output = await target.open(
        mode: Platform.isWindows
            ? FileMode.writeOnlyAppend
            : FileMode.writeOnly,
      );
      try {
        final buffer = Uint8List(1024 * 1024);
        final total = current['completed'] as int;
        var copied = 0;
        for (final range in current['ranges'] as List) {
          final start = range[0] as int;
          var left = range[1] as int;
          await input.setPosition(start);
          await output.setPosition(start);
          while (left > 0) {
            final size = await input.readInto(
              buffer,
              0,
              min(left, buffer.length),
            );
            if (size == 0) throw _changed;
            await output.writeFrom(buffer, 0, size);
            left -= size;
            copied += size;
            onProgress?.call(copied, total);
          }
        }
        await input.setPosition(length);
        final after = await source.stat();
        if (copied != total ||
            after.modified != before.modified ||
            after.size != before.size ||
            !transferBytesEqual(trailer, await input.read(part.trailerBytes))) {
          throw _changed;
        }
        await output.setPosition(length);
        await output.writeFrom(trailer);
        await output.flush();
      } finally {
        await output.close();
      }
      return target;
    } finally {
      await input.close();
    }
  } catch (_) {
    if (staged != null && await staged.exists()) await staged.delete();
    rethrow;
  }
}
