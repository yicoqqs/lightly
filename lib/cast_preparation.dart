import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

class CastPreparationException implements Exception {
  const CastPreparationException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Owned by one picker selection. Cancelling a queued start must never stop
/// another picker’s session.
class CastPreparation {
  CastPreparation(this._onUpdate);

  final void Function(String) _onUpdate;
  bool _cancelled = false;
  bool _committed = false;
  bool accepted = false;
  Process? _process;
  final _cancelledSignal = Completer<void>();

  Future<void> waitForClient(Future<void> connected) => waitFor(connected);

  /// Interrupt waiting for an independent operation without cancelling the
  /// current session's own work.
  Future<void> waitFor(Future<void> operation) async {
    await Future.any([operation, _cancelledSignal.future]);
    check();
  }

  bool get canCancel => !_cancelled && !_committed;

  void check() {
    if (_cancelled) throw const CastPreparationException('已取消投屏');
  }

  void report(String message) {
    check();
    _onUpdate(message);
  }

  void commit() {
    check();
    _committed = true;
  }

  void watch(Process? process) {
    _process = process;
    if (_cancelled) process?.kill();
  }

  void cancel() {
    if (!canCancel) return;
    _cancelled = true;
    _cancelledSignal.complete();
    _process?.kill();
    _onUpdate('正在取消投屏…');
  }
}

int? availableCastSpace(Directory directory) {
  if (!Platform.isWindows) return null;
  final free = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        Int32 Function(
          Pointer<Utf16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        ),
        int Function(
          Pointer<Utf16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetDiskFreeSpaceExW');
  return using((arena) {
    final bytes = arena<Uint64>();
    final path = directory.path.toNativeUtf16(allocator: arena);
    return free(path, bytes, nullptr, nullptr) == 0 ? null : bytes.value;
  });
}
