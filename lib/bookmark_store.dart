import 'dart:io';

T withProfileFileWriteLock<T>(File? file, T Function() update) {
  if (file == null) return update();
  file.parent.createSync(recursive: true);
  // Keep a separate lock file so replacing the data file never changes
  // which file other windows and processes are locking.
  final lock = File('${file.path}.lock').openSync(mode: FileMode.append);
  try {
    lock.lockSync(FileLock.blockingExclusive, 0, 1);
    return update();
  } finally {
    lock.closeSync();
  }
}
