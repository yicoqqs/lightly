import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'desktop_paths.dart';
import 'file_icon.dart';
import 'quick_transfer_protocol.dart';

bool supportsQuickTransferThumbnail(QuickTransferEntry entry) {
  if (entry.directory) return false;
  final name = entry.path.last;
  final type = fileIconForName(name);
  return type == 'file-image' ||
      (type == 'file-video' && !name.toLowerCase().endsWith('.m3u8'));
}

class QuickTransferThumbnails {
  QuickTransferThumbnails({this.videoSize = 320});

  final int videoSize;
  final _cache = <String, Future<Uint8List?>>{};
  Future<void> _queue = Future.value();
  Process? _running;
  bool _disposed = false;

  Future<Uint8List?> forFile(File file, QuickTransferEntry entry) {
    if (_disposed || !supportsQuickTransferThumbnail(entry)) {
      return Future.value();
    }
    if (_cache[file.path] case final cached?) return cached;
    if (_cache.length >= 64) _cache.remove(_cache.keys.first);
    final next = _queue.then((_) => _read(file, entry));
    _cache[file.path] = next;
    _queue = next.then<void>((_) {});
    return next;
  }

  Future<Uint8List?> _read(File file, QuickTransferEntry entry) async {
    if (_disposed) return null;
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      if (_disposed) return null;
      if (fileIconForName(entry.path.last) == 'file-image') {
        return await _readImage(file);
      }
      final process = await Process.start(ffmpegExecutable, [
        '-nostdin',
        '-v',
        'error',
        '-protocol_whitelist',
        'file,pipe',
        '-i',
        file.path,
        '-map',
        '0:v:0',
        '-frames:v',
        '1',
        '-vf',
        'scale=$videoSize:$videoSize:force_original_aspect_ratio=decrease',
        '-an',
        '-threads',
        '1',
        '-f',
        'image2pipe',
        '-vcodec',
        'mjpeg',
        'pipe:1',
      ]);
      _running = process;
      if (_disposed) process.kill();
      final (code, data, _) = await (
        process.exitCode,
        process.stdout.fold<BytesBuilder>(
          BytesBuilder(),
          (buffer, chunk) => buffer..add(chunk),
        ),
        process.stderr.drain<void>(),
      ).wait.timeout(const Duration(seconds: 5));
      return code == 0 && data.isNotEmpty ? data.takeBytes() : null;
    } on TimeoutException {
      _running?.kill();
      return null;
    } catch (_) {
      return null;
    } finally {
      _running = null;
    }
  }

  Future<Uint8List?> _readImage(File file) async {
    if (await file.length() > 32 * 1024 * 1024) return null;
    final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (_disposed ||
          descriptor.width * descriptor.height > 64 * 1000 * 1000) {
        return null;
      }
      // A PNG at this resolution fits the thumbnail wire limit even with alpha.
      const edge = 120;
      final landscape = descriptor.width >= descriptor.height;
      codec = await descriptor.instantiateCodec(
        targetWidth: landscape && descriptor.width > edge ? edge : null,
        targetHeight: !landscape && descriptor.height > edge ? edge : null,
      );
      image = (await codec.getNextFrame()).image;
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      return bytes?.buffer.asUint8List(
        bytes.offsetInBytes,
        bytes.lengthInBytes,
      );
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  void dispose() {
    _disposed = true;
    _running?.kill();
    _cache.clear();
  }
}

Future<Uint8List?> _validatedThumbnail(Uint8List? image) async {
  if (image == null) return null;
  final buffer = await ui.ImmutableBuffer.fromUint8List(image);
  ui.ImageDescriptor? descriptor;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (descriptor.width < 1 ||
        descriptor.width > 512 ||
        descriptor.height < 1 ||
        descriptor.height > 512) {
      return null;
    }
    return image;
  } catch (_) {
    return null;
  } finally {
    descriptor?.dispose();
    buffer.dispose();
  }
}

class QuickTransferIncomingThumbnails {
  QuickTransferIncomingThumbnails(this._wire);

  final QuickTransferWire _wire;
  final _cache = <int, Future<Uint8List?>>{};
  Future<void> _pending = Future.value();
  bool _closed = false;
  Object? _failure;

  Future<Uint8List?> read(int index) {
    if (_closed || index < 0) return Future.value();
    if (_cache[index] case final cached?) return cached;
    if (_cache.length >= 64) _cache.remove(_cache.keys.first);
    final next = _pending.then((_) async {
      if (_closed || _failure != null) return null;
      final previousTimeout = _wire.timeout;
      try {
        _wire.timeout = const Duration(seconds: 8);
        return await _validatedThumbnail(await _wire.requestThumbnail(index));
      } catch (cause) {
        _failure = cause;
        return null;
      } finally {
        _wire.timeout = previousTimeout;
      }
    });
    _cache[index] = next;
    _pending = next.then<void>((_) {});
    return next;
  }

  void close() {
    _closed = true;
    _cache.clear();
  }

  Future<void> finish() async {
    close();
    // Finish the single in-flight frame before accepting or rejecting the offer.
    await _pending;
    if (_failure case final cause?) throw cause;
  }
}
