import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clear_download/partial_cache.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _footer(Map<String, dynamic> manifest) {
  final json = utf8.encode(jsonEncode(manifest));
  final length = ByteData(4)..setUint32(0, json.length, Endian.little);
  return (BytesBuilder()
        ..add(json)
        ..add(Sha256().toSync().hashSync(json).bytes)
        ..add(length.buffer.asUint8List())
        ..add(ascii.encode('LIGHTLY-PART-001')))
      .takeBytes();
}

void main() {
  test('Windows and temporary paths respect directory boundaries', () {
    const base = r'C:\Users\A\AppData\Local\Microsoft\Windows';
    bool cache(String path) => isPartialCachePath(path, tempPath: r'D:\Temp\');
    expect(cache('$base/INetCache/IE/ABC/file.clear-part'), isTrue);
    expect(
      cache('$base/Temporary Internet Files/Content.IE5/x/file.clear-part'),
      isTrue,
    );
    expect(cache(r'C:\Windows\Temp\file.clear-part'), isTrue);
    expect(cache(r'd:\TEMP\x\file.clear-part'), isTrue);
    expect(cache(r'D:\Temp\..\Downloads\file.clear-part'), isFalse);
    expect(cache(r'D:\Temporary\file.clear-part'), isFalse);
    expect(cache('$base/INetCache-backup/IE/file.clear-part'), isFalse);
    expect(cache(r'D:\Downloads\INetCache\file.clear-part'), isFalse);
    expect(
      isPartialCachePath('/tmp/dir/file.clear-part', tempPath: '/tmp'),
      isTrue,
    );
    expect(
      isPartialCachePath('/tmp2/file.clear-part', tempPath: '/tmp'),
      isFalse,
    );
  });

  group('Cached download', () {
    const length = 2 * 1024 * 1024;
    const prefix = 1024 * 1024 + 2;
    const completed = prefix + 3;
    const manifest = <String, dynamic>{
      'version': 1,
      'name': '模型.gguf',
      'length': length,
      'total': length + 10,
      'completed': completed,
      'ranges': [
        [0, prefix],
        [length - 4, 3],
      ],
      'source': 'https://example.test/file?download=1',
      'extra': {'key': 'future field'},
    };
    late Directory root;
    late Directory cache;
    late Directory output;
    late File source;
    final footer = _footer(manifest);

    setUp(() async {
      root = await Directory.systemTemp.createTemp('lightly-cache-test-');
      cache = await root.createTemp('cache-');
      output = Directory('${root.path}/downloads').absolute;
      source = File('${cache.path}/file.CLEAR-PART');
      final bytes = Uint8List(length + footer.length)
        ..fillRange(0, prefix, 7)
        ..fillRange(prefix, length - 4, 99)
        ..fillRange(length - 4, length - 1, 5)
        ..setRange(length, length + footer.length, footer);
      await source.writeAsBytes(bytes);
    });
    tearDown(() => root.delete(recursive: true));

    Future<File> stage({
      Map<String, dynamic> data = manifest,
      void Function(int, int)? onProgress,
    }) => stageCachedPartial(
      source,
      output.path,
      data,
      tempPath: cache.path,
      onProgress: onProgress,
    );

    test('ordinary downloads are used in place', () async {
      expect(
        await stageCachedPartial(
          source,
          output.path,
          {},
          tempPath: output.path,
        ),
        same(source),
      );
      expect(await output.exists(), isFalse);
    });

    test(
      'copy only completed ranges and the original footer, keeping the source',
      () async {
        final original = await source.readAsBytes();
        final progress = <int>[];
        final staged = await stage(
          onProgress: (copied, total) {
            expect(total, completed);
            progress.add(copied);
          },
        );
        expect(progress, contains(prefix));
        expect(progress.last, completed);
        expect(staged.parent.uri, output.uri);
        expect(staged.path, endsWith('.clear-part'));
        final contents = await staged.readAsBytes();
        expect(contents[0], 7);
        expect(contents[prefix - 1], 7);
        expect(contents[prefix], 0);
        expect(contents[length - 5], 0);
        expect(contents[length - 4], 5);
        expect(contents[length - 1], 0);
        expect(contents.sublist(length), footer);
        expect((await source.readAsBytes())[prefix], original[prefix]);
        expect(await source.length(), original.length);
        final next = await stage();
        expect(next.path, isNot(staged.path));
        expect(await staged.exists(), isTrue);
      },
    );

    test('changed or overlapping ranges cannot be staged', () async {
      await expectLater(
        stage(data: {...manifest, 'name': 'other.apk'}),
        throwsFormatException,
      );
      final bad = {
        ...manifest,
        'ranges': [
          [0, prefix],
          [prefix - 1, 3],
        ],
      };
      await source.writeAsBytes([...Uint8List(length), ..._footer(bad)]);
      await expectLater(stage(data: bad), throwsFormatException);
      expect(await output.exists(), isFalse);
      expect(await source.exists(), isTrue);
    });

    test('corrupt trailer is rejected before allocating a copy', () async {
      final bytes = await source.readAsBytes();
      bytes[bytes.length - 52] ^= 1;
      await source.writeAsBytes(bytes);
      await expectLater(stage(), throwsFormatException);
      expect(await output.exists(), isFalse);
      expect(await source.length(), bytes.length);
    });

    test(
      'interruption or a changed source only removes the staging file',
      () async {
        await output.create();
        final existing = await File(
          '${output.path}/file.CLEAR-PART',
        ).writeAsString('keep');
        await expectLater(
          stage(onProgress: (_, _) => throw StateError('cancelled')),
          throwsStateError,
        );
        await expectLater(
          stage(
            onProgress: (copied, _) {
              if (copied == completed) {
                source.setLastModifiedSync(DateTime.utc(2004));
              }
            },
          ),
          throwsFormatException,
        );
        expect(await existing.readAsString(), 'keep');
        expect(await output.list().length, 1);
        expect(await source.exists(), isTrue);
      },
    );
  });
}
