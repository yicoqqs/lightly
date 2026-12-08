import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

import 'desktop_paths.dart';
import 'page_translation.dart';
import 'page_translation_values.dart';

typedef _ModelFile = ({
  String name,
  String remoteName,
  int compressedSize,
  int size,
  String sha256,
});

const _modelFiles = <_ModelFile>[
  (
    name: 'model',
    remoteName: 'model.enzh.intgemm.alphas.bin.gz',
    compressedSize: 33375922,
    size: 43849787,
    sha256: '4e5accc141373565ddc8fa1565bceaa8d0c3482a82cab8131c719ebcc6c2157c',
  ),
  (
    name: 'lex',
    remoteName: 'lex.50.50.enzh.s2t.bin.gz',
    compressedSize: 2536039,
    size: 4485184,
    sha256: '8575d8daa10e2dbff316dcdf8e1ce475357bcc2c92bdc63b736a2d5add22f681',
  ),
  (
    name: 'srcvocab',
    remoteName: 'srcvocab.enzh.spm.gz',
    compressedSize: 407784,
    size: 806952,
    sha256: 'bd9b65504acc6d9726dd281f7defc2adb7c2c22d0688fe2f84697de25197c8c5',
  ),
  (
    name: 'trgvocab',
    remoteName: 'trgvocab.enzh.spm.gz',
    compressedSize: 425748,
    size: 772004,
    sha256: 'aded6993c36e440284d11cec3f6b8aef9c0e43188a772d80be342a713adf223d',
  ),
];

const _mozillaModels =
    'https://storage.googleapis.com/moz-fx-translations-data--303e-prod-translations-data/'
    'models/en-zh/llmaat_finetune10M_qe8_f2_ByQcSxGXQRqGi-UTxYE43g/exported';
const _downloadTimeout = Duration(seconds: 30);
const _modelDirectory = 'Bergamot/en-zh-4e5accc1';

/// Runs the model in a dedicated Chromium renderer, separate from all web tabs.
class BergamotTranslation {
  BergamotTranslation(this._browser);

  static const _assets = 'assets/bergamot';
  static const _cacheEntries = 512;
  final MethodChannel _browser;
  final _translations = <String, String>{};
  Future<void> _queue = Future.value();
  bool _ready = false;

  Future<List<String>> translate(
    List<String> texts, {
    required bool Function() isCurrent,
    required void Function() onDownload,
  }) {
    final operation = _queue.then((_) async {
      if (!isCurrent()) return texts;
      final result = <String, String>{
        for (final text in texts)
          if (_translations.containsKey(text)) text: _translations[text]!,
      };
      final pending = texts.where((text) => !result.containsKey(text)).toList();
      if (pending.isEmpty) return [for (final text in texts) result[text]!];
      try {
        if (!_ready) {
          await _initialize(onDownload);
          _ready = true;
        }
        if (!isCurrent()) return texts;
        final output = await translateWithValueChecks(
          pending,
          _infer,
          isCurrent: isCurrent,
        );
        if (!isCurrent()) return texts;
        for (final (index, text) in pending.indexed) {
          final translation = output[index];
          result[text] = translation;
          if (text.length <= 1600) _translations[text] = translation;
        }
        while (_translations.length > _cacheEntries) {
          _translations.remove(_translations.keys.first);
        }
        return [for (final text in texts) result[text]!];
      } on Exception {
        _ready = false;
        rethrow;
      }
    });
    _queue = operation.then<void>((_) {}, onError: (Object error) {});
    return operation;
  }

  Future<List<String>> _infer(List<String> texts) async {
    final result = await _evaluate('engine.translate(${jsonEncode(texts)})');
    if (result is! List ||
        result.length != texts.length ||
        result.any((text) => text is! String || text.trim().isEmpty)) {
      throw const PageTranslationException('本地模型返回的译文不完整。');
    }
    return result.cast<String>();
  }

  Future<void> _initialize(void Function() onDownload) async {
    final modelPath = await _prepareModel(onDownload);
    final glue = await rootBundle.loadString('$_assets/bergamot.js');
    final engine = await rootBundle.loadString('$_assets/engine.js');
    final started = await _evaluate(
      '(() => {\n$glue\n globalThis.__lightlyBergamot = $engine;'
      'return globalThis.__lightlyBergamot.start(); })()',
      modelDirectory: modelPath,
    );
    if (started != true) {
      throw const PageTranslationException('无法初始化本地翻译模型。');
    }
  }

  Future<String> _prepareModel(void Function() onDownload) async {
    final application = File(Platform.resolvedExecutable).parent.path;
    final offlinePath = '$application/$_modelDirectory';
    if (await Directory(offlinePath).exists() &&
        (await Isolate.run(() => _missingFiles(offlinePath))).isEmpty) {
      return offlinePath;
    }
    final base = desktopDataPath;
    if (base == null) {
      throw const PageTranslationException('找不到离线翻译模型的保存目录。');
    }
    final cachePath = '$base/$_modelDirectory';
    final missing = await Isolate.run(() => _missingFiles(cachePath));
    if (missing.isNotEmpty) {
      onDownload();
      try {
        await Isolate.run(() => _downloadFiles(cachePath, missing));
      } on Exception {
        throw const PageTranslationException('离线翻译模型下载失败，请检查网络后重试。');
      }
    }

    return cachePath;
  }

  Future<Object?> _evaluate(String expression, {String? modelDirectory}) async {
    final result = await _browser
        .invokeMethod<String>('evaluateBergamot', {
          if (modelDirectory != null) 'modelDirectory': modelDirectory,
          'script':
              '((engine) => Promise.resolve($expression).then(JSON.stringify))'
              '(globalThis.__lightlyBergamot)',
        })
        .timeout(const Duration(seconds: 90));
    if (result == null) {
      throw const PageTranslationException('本地翻译引擎未能完成处理，请重试。');
    }
    return jsonDecode(result);
  }
}

Future<List<_ModelFile>> _missingFiles(String path) async {
  final missing = <_ModelFile>[];
  for (final part in _modelFiles) {
    final file = File('$path/${part.name}');
    final valid =
        await file.exists() &&
        await file.length() == part.size &&
        (_matchesOnWindows(file, part) ??
            await _matches(file.openRead(), part));
    if (!valid) missing.add(part);
  }
  return missing;
}

typedef _NativeModelHash =
    Int32 Function(
      Pointer<Utf16>,
      Uint32,
      Pointer<Void>,
      Pointer<Uint8>,
      Uint32,
      Pointer<Uint8>,
      Pointer<Uint32>,
    );
typedef _ModelHash =
    int Function(
      Pointer<Utf16>,
      int,
      Pointer<Void>,
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
      Pointer<Uint32>,
    );

final _windowsModelHash = _loadWindowsModelHash();

_ModelHash? _loadWindowsModelHash() {
  if (!Platform.isWindows) return null;
  final systemRoot = Platform.environment['SystemRoot'];
  if (systemRoot == null) return null;
  try {
    return DynamicLibrary.open(
      '$systemRoot/System32/crypt32.dll',
    ).lookupFunction<_NativeModelHash, _ModelHash>('CryptHashCertificate2');
  } on ArgumentError {
    return null;
  }
}

// Installed files have bounded sizes and are checked in a background isolate.
bool? _matchesOnWindows(File file, _ModelFile part) {
  final hash = _windowsModelHash;
  if (hash == null) return null;
  const digestSize = 32;
  return using((arena) {
    final input = arena<Uint8>(part.size);
    final bytes = input.asTypedList(part.size);
    final source = file.openSync();
    try {
      var read = 0;
      while (read < bytes.length) {
        final count = source.readIntoSync(bytes, read);
        if (count == 0) return false;
        read += count;
      }
      if (source.readByteSync() != -1) return false;
    } finally {
      source.closeSync();
    }
    final digest = arena<Uint8>(digestSize);
    final length = arena<Uint32>()..value = digestSize;
    final algorithm = 'SHA256'.toNativeUtf16(allocator: arena);
    if (hash(algorithm, 0, nullptr, input, part.size, digest, length) == 0 ||
        length.value != digestSize) {
      return null;
    }
    return _hexDigest(digest.asTypedList(digestSize)) == part.sha256;
  });
}

String _hexDigest(Iterable<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

Future<bool> _matches(
  Stream<List<int>> stream,
  _ModelFile part, {
  IOSink? output,
}) async {
  final digest = const DartSha256().newHashSink();
  var count = 0;
  await for (final bytes in stream) {
    count += bytes.length;
    if (count > part.size) return false;
    digest.add(bytes);
    output?.add(bytes);
  }
  digest.close();
  return count == part.size &&
      _hexDigest((await digest.hash()).bytes) == part.sha256;
}

Future<void> _downloadFiles(String path, List<_ModelFile> missing) async {
  final cache = await Directory(path).create(recursive: true);
  final staging = await cache.createTemp('download-');
  final client = HttpClient()
    ..autoUncompress = false
    ..connectionTimeout = _downloadTimeout;
  final temp = File('${staging.path}/model.part');
  try {
    for (final part in missing) {
      final output = temp.openWrite();
      try {
        final valid = await _matches(
          gzip.decoder.bind(_downloadCompressed(client, part)),
          part,
          output: output,
        );
        if (!valid) {
          throw const FormatException('Bergamot model checksum mismatch');
        }
      } finally {
        await output.close();
      }
      await temp.rename('$path/${part.name}');
    }
  } finally {
    client.close(force: true);
    if (await temp.exists()) await temp.delete();
    await staging.delete();
  }
}

Stream<Uint8List> _downloadCompressed(
  HttpClient client,
  _ModelFile part,
) async* {
  const chunkSize = 4 * 1024 * 1024;
  final uri = Uri.parse('$_mozillaModels/${part.remoteName}');
  for (var start = 0; start < part.compressedSize; start += chunkSize) {
    final end = (start + chunkSize).clamp(0, part.compressedSize) - 1;
    for (var attempt = 0; ; attempt++) {
      try {
        yield await _readRange(client, uri, start, end, part.compressedSize);
        break;
      } on Exception {
        if (attempt >= 2) rethrow;
      }
    }
  }
}

Future<Uint8List> _readRange(
  HttpClient client,
  Uri uri,
  int start,
  int end,
  int total,
) async {
  final request = await client.getUrl(uri).timeout(_downloadTimeout);
  request.followRedirects = false;
  request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
  final response = await request.close().timeout(_downloadTimeout);
  final length = end - start + 1;
  if (response.statusCode != HttpStatus.partialContent ||
      response.headers.value(HttpHeaders.contentRangeHeader) !=
          'bytes $start-$end/$total') {
    final subscription = response.listen(null);
    await subscription.cancel();
    throw HttpException('Invalid Bergamot model response', uri: uri);
  }
  final result = BytesBuilder(copy: false);
  await for (final bytes in response.timeout(_downloadTimeout)) {
    if (result.length + bytes.length > length) {
      throw HttpException('Bergamot model response is too large', uri: uri);
    }
    result.add(bytes);
  }
  if (result.length != length) {
    throw HttpException('Bergamot model response is incomplete', uri: uri);
  }
  return result.takeBytes();
}
