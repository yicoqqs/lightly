import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'cast_preparation.dart' show availableCastSpace;
import 'quick_transfer_protocol.dart';
import 'quick_transfer_sparse.dart' show quickTransferWindowsPath;

/// Publishes completed top-level items together with their actual saved names.
List<String> publishQuickTransferFiles(
  Directory staging,
  Directory destination,
  List<QuickTransferEntry> entries,
) {
  final topLevel = entries.where((entry) => entry.path.length == 1).toList();
  String nameKey(String name) => Platform.isWindows ? name.toLowerCase() : name;
  final originalNames = topLevel
      .map((entry) => nameKey(entry.path.single))
      .toSet();
  final moved = <({String source, String target, String name})>[];
  try {
    for (final entry in topLevel) {
      final original = entry.path.single;
      final source = File.fromUri(
        staging.uri.resolveUri(Uri(pathSegments: [original])),
      ).path;
      var number = 1;
      while (true) {
        final name = number == 1
            ? original
            : _numberedName(original, entry.directory, number);
        if (number > 1 && originalNames.contains(nameKey(name))) {
          number++;
          continue;
        }
        final target = File.fromUri(
          destination.uri.resolveUri(Uri(pathSegments: [name])),
        ).path;
        if (_moveWithoutReplacing(source, target)) {
          moved.add((source: source, target: target, name: name));
          break;
        }
        number++;
      }
    }
  } on FileSystemException {
    for (final item in moved.reversed) {
      try {
        _moveWithoutReplacing(item.target, item.source);
      } on FileSystemException {
        // Leave the published item in place if the rollback cannot move it.
      }
    }
    rethrow;
  }
  return [for (final item in moved) item.name];
}

String _numberedName(String name, bool directory, int number) {
  int length(String component) =>
      Platform.isWindows ? component.length : utf8.encode(component).length;
  final suffix = ' ($number)';
  final dot = directory ? -1 : name.lastIndexOf('.');
  var extension = dot > 0 ? name.substring(dot) : '';
  if (length(extension) + length(suffix) >= 255) extension = '';
  final stem = name.substring(0, name.length - extension.length);
  var remaining = 255 - length(suffix) - length(extension);
  final buffer = StringBuffer();
  for (final rune in stem.runes) {
    final character = String.fromCharCode(rune);
    remaining -= length(character);
    if (remaining < 0) break;
    buffer.write(character);
  }
  return '$buffer$suffix$extension';
}

final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _moveFile = _kernel32
    .lookupFunction<
      Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
      int Function(Pointer<Utf16>, Pointer<Utf16>)
    >('MoveFileW');
final _getLastError = _kernel32
    .lookupFunction<Uint32 Function(), int Function()>('GetLastError');

final _libc = DynamicLibrary.open('libc.so.6');
final _renameAt = _libc
    .lookupFunction<
      Int32 Function(Int32, Pointer<Utf8>, Int32, Pointer<Utf8>, Uint32),
      int Function(int, Pointer<Utf8>, int, Pointer<Utf8>, int)
    >('renameat2');
final _errno = _libc
    .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
      '__errno_location',
    );

final _darwin = DynamicLibrary.process();
final _renameExclusive = _darwin
    .lookupFunction<
      Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Uint32),
      int Function(Pointer<Utf8>, Pointer<Utf8>, int)
    >('renamex_np');
final _darwinErrno = _darwin
    .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
      '__error',
    );

bool _moveWithoutReplacing(String source, String target) => using((arena) {
  final int code;
  if (Platform.isWindows) {
    final error = _getLastError;
    final from = quickTransferWindowsPath(
      source,
    ).toNativeUtf16(allocator: arena);
    final to = quickTransferWindowsPath(target).toNativeUtf16(allocator: arena);
    if (_moveFile(from, to) != 0) return true;
    code = error();
    if (code == 80 || code == 183) return false;
    // The Dart runtime can clear the thread's last error between FFI calls.
    // Only retry an occupied name. MoveFileW still enforces no replacement.
    if (FileSystemEntity.typeSync(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return false;
    }
  } else if (Platform.isMacOS) {
    const exclusive = 4; // RENAME_EXCL
    final errno = _darwinErrno();
    final from = source.toNativeUtf8(allocator: arena);
    final to = target.toNativeUtf8(allocator: arena);
    if (_renameExclusive(from, to, exclusive) == 0) return true;
    code = errno.value;
    if (code == 17) return false; // EEXIST
  } else {
    const currentDirectory = -100; // AT_FDCWD
    const noReplace = 1; // RENAME_NOREPLACE
    final errno = _errno();
    final from = source.toNativeUtf8(allocator: arena);
    final to = target.toNativeUtf8(allocator: arena);
    if (_renameAt(currentDirectory, from, currentDirectory, to, noReplace) ==
        0) {
      return true;
    }
    code = errno.value;
    if (code == 17) return false; // EEXIST
  }
  throw FileSystemException('无法保存快传文件', target, OSError('', code));
});

/// Maps nested entries to their post-publication names, including collisions.
List<String> quickTransferPublishedPaths(
  Directory root,
  List<QuickTransferEntry> entries,
  List<String> published,
  List<QuickTransferEntry> selected,
) {
  if (selected.isEmpty) return const [];
  String key(String s) => Platform.isWindows ? s.toLowerCase() : s;
  final top = entries.where((entry) => entry.path.length == 1);
  final names = {
    for (final (index, entry) in top.indexed)
      key(entry.path.single): published[index],
  };
  return List.unmodifiable([
    for (final entry in selected)
      File.fromUri(
        root.absolute.uri.resolveUri(
          Uri(
            pathSegments: [
              names[key(entry.path.first)]!,
              ...entry.path.skip(1),
            ],
          ),
        ),
      ).path,
  ]);
}

// Check logical lengths, not compressed lengths. On filesystems without
// sparse support a seek followed by a tiny write can allocate the entire gap.
Future<void> checkQuickTransferSpace(
  Directory root,
  List<QuickTransferEntry> entries,
) async {
  int? free;
  if (Platform.isWindows) {
    free = availableCastSpace(root.absolute);
  } else if (Platform.isLinux || Platform.isMacOS) {
    final result = await Process.run(
      '/bin/df',
      ['-Pk', root.absolute.path],
      environment: {'LC_ALL': 'C'},
    );
    if (result.exitCode == 0) {
      final available = RegExp(
        r'\s(\d+)\s+\d+%\s+',
      ).firstMatch(result.stdout as String);
      if (available != null) free = int.parse(available[1]!) * 1024;
    }
  }
  if (free == null) throw const FormatException('无法检查续传文件的接收空间，请更换保存目录');
  // Keep a small margin for allocation granularity, directory entries, etc.
  var available = free - 16 * 1024 * 1024;
  for (final entry in entries) {
    if (entry.directory) continue;
    final size = entry.partial?.fileBytes ?? entry.bytes;
    if (size == null || size > available) {
      throw const FormatException('接收目录空间不足，请为还原后的续传文件预留空间');
    }
    available -= size;
  }
}
