import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'quick_transfer_protocol.dart';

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

String _windowsLongPath(String path) {
  if (path.startsWith(r'\\?\')) return path;
  if (path.startsWith(r'\\')) return r'\\?\UNC\' + path.substring(2);
  return r'\\?\' + path;
}

bool _moveWithoutReplacing(String source, String target) => using((arena) {
  final int code;
  if (Platform.isWindows) {
    final error = _getLastError;
    final from = _windowsLongPath(source).toNativeUtf16(allocator: arena);
    final to = _windowsLongPath(target).toNativeUtf16(allocator: arena);
    if (_moveFile(from, to) != 0) return true;
    code = error();
    if (code == 80 || code == 183) return false;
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
