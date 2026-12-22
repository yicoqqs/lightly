import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _getLastError = _kernel32
    .lookupFunction<Uint32 Function(), int Function()>('GetLastError');

String quickTransferWindowsPath(String path) {
  path = path.replaceAll('/', r'\');
  if (path.startsWith(r'\\?\')) return path;
  if (path.startsWith(r'\\')) return r'\\?\UNC\' + path.substring(2);
  return r'\\?\' + path;
}

final _createFile = _kernel32
    .lookupFunction<
      IntPtr Function(
        Pointer<Utf16>,
        Uint32,
        Uint32,
        Pointer<Void>,
        Uint32,
        Uint32,
        IntPtr,
      ),
      int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
    >('CreateFileW');
final _deviceIoControl = _kernel32
    .lookupFunction<
      Int32 Function(
        IntPtr,
        Uint32,
        Pointer<Void>,
        Uint32,
        Pointer<Void>,
        Uint32,
        Pointer<Uint32>,
        Pointer<Void>,
      ),
      int Function(
        int,
        int,
        Pointer<Void>,
        int,
        Pointer<Void>,
        int,
        Pointer<Uint32>,
        Pointer<Void>,
      )
    >('DeviceIoControl');
final _closeHandle = _kernel32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

// NTFS normally materializes skipped ranges unless the file is marked sparse.
// CREATE_NEW protects an existing file even in case of a staging collision.
void createSparseTransferFile(File file) => using((arena) {
  const createNew = 1;
  const genericWrite = 0x40000000;
  const setSparse = 0x000900C4;
  final path = quickTransferWindowsPath(
    file.absolute.path,
  ).toNativeUtf16(allocator: arena);
  final lastError = _getLastError;
  final handle = _createFile(path, genericWrite, 0, nullptr, createNew, 0, 0);
  if (handle == -1) {
    throw FileSystemException(
      '无法创建续传临时文件',
      file.path,
      OSError('', lastError()),
    );
  }
  try {
    // Fall back to normal allocation on exFAT and other non-sparse volumes.
    _deviceIoControl(
      handle,
      setSparse,
      nullptr,
      0,
      nullptr,
      0,
      arena<Uint32>(),
      nullptr,
    );
  } finally {
    _closeHandle(handle);
  }
});
