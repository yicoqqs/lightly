import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clear_download/quick_transfer.dart';
import 'package:clear_download/quick_transfer_files.dart';
import 'package:clear_download/quick_transfer_protocol.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

class _Socket extends Fake implements SecureSocket {
  _Socket([this.input]);
  final Uint8List? input;
  final sent = BytesBuilder();

  @override
  void add(List<int> data) => sent.add(data);
  @override
  Future<void> flush() async {}
  @override
  Future<void> get done async {}
  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<Uint8List>.fromIterable([
        Uint8List.sublistView(input!, 0, 3),
        Uint8List.sublistView(input!, 3),
      ]).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );
}

const _name = '多段.CLEAR-PART';
const _completed = quickTransferChunk + 39;
const _length = 2 * 1024 * 1024;

Uint8List _trailer({List<List<int>>? ranges}) {
  final metadata = utf8.encode(
    jsonEncode({
      'version': 1,
      'name': '模型.gguf',
      'source': 'https://example.test/model',
      'length': _length,
      'total': _length + 11,
      'completed': _completed,
      'ranges':
          ranges ??
          [
            [0, quickTransferChunk + 1],
            [_length - 39, 38],
          ],
      'other': 'optional trailer fields must be preserved',
    }),
  );
  return (BytesBuilder()
        ..add(metadata)
        ..add(Sha256().toSync().hashSync(metadata).bytes)
        ..add(
          (ByteData(
            4,
          )..setUint32(0, metadata.length, Endian.little)).buffer.asUint8List(),
        )
        ..add(ascii.encode('LIGHTLY-PART-001')))
      .toBytes();
}

void main() {
  late Directory temp;
  late File source;
  late File target;
  late Uint8List original;
  late QuickTransferEntry item;
  final trailer = _trailer();

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('quick-partial-test-');
    source = File('${temp.path}/$_name');
    target = File('${temp.path}/received.clear-part');
    original = Uint8List(_length + trailer.length)
      ..fillRange(0, quickTransferChunk + 1, 7)
      ..fillRange(_length - 39, _length - 1, 91)
      ..setRange(_length, _length + trailer.length, trailer);
    await source.writeAsBytes(original);
    item = await QuickTransferPartial.entryFor(source, const [_name]);
  });

  tearDown(() async {
    await temp.delete(recursive: true);
  });

  Future<Uint8List> send(QuickTransferEntry entry) async {
    final socket = _Socket();
    var progress = 0;
    final size = await QuickTransferWire(socket).sendFile(
      source,
      entry.bytes,
      (sent) => progress = sent,
      partial: entry.partial,
    );
    expect(size, entry.bytes);
    expect(progress, entry.bytes);
    return socket.sent.takeBytes();
  }

  Future<int> receive(QuickTransferEntry entry, Uint8List packet) =>
      QuickTransferWire(
        _Socket(packet),
      ).receiveFile(target, entry.bytes, (_) {}, partial: entry.partial);

  test(
    'sparse files send only completed bytes and preserve the entire trailer',
    () async {
      final controller = QuickTransferController(privateWindow: true);
      addTearDown(controller.dispose);
      await controller.addPaths([source.path]);
      expect(
        controller.sources.single.entry.bytes,
        _completed + trailer.length,
      );
      expect(item.partial!.fileBytes, original.length);
      expect(jsonEncode(item.toJson()), isNot(contains('example.test')));
      final parsed = parseQuickTransferEntries(
        [item.toJson()],
        windows: true,
        partialRanges: true,
      ).single;
      await checkQuickTransferSpace(temp, [parsed]);
      final packet = await send(item);
      // Three data chunks, three lengths, EOF and the transfer SHA-256.
      expect(packet.length, _completed + trailer.length + 3 * 4 + 4 + 32);
      expect(await receive(parsed, packet), _completed + trailer.length);
      expect(transferBytesEqual(await target.readAsBytes(), original), isTrue);
      await expectLater(
        receive(parsed, packet),
        throwsA(isA<FileSystemException>()),
      );
    },
  );

  test('old peers use the same ordinary framing and full length', () async {
    expect(
      () => parseQuickTransferEntries([item.toJson()], windows: true),
      throwsFormatException,
    );
    final ordinary = item.forPeer(partialRanges: false);
    expect(ordinary.partial, isNull);
    expect(ordinary.toJson().containsKey('partial'), isFalse);
    expect(ordinary.bytes, original.length);
    expect(await receive(ordinary, await send(ordinary)), original.length);
    expect(transferBytesEqual(await target.readAsBytes(), original), isTrue);
  });

  test('the trailer and payload are both checked before publishing', () async {
    final packet = await send(item);
    for (final offset in [0, trailer.length + 4, packet.length - 1]) {
      final corrupted = Uint8List.fromList(packet);
      corrupted[offset] ^= 1;
      await expectLater(receive(item, corrupted), throwsFormatException);
      await target.delete();
    }
  });

  test('reject oversized sparse layout before disk allocation', () async {
    final huge = parseQuickTransferEntries(
      [
        {
          ...item.toJson(),
          'partial': {
            ...item.partial!.toJson(),
            'fileBytes': 0x7fffffffffffffff,
          },
        },
      ],
      windows: true,
      partialRanges: true,
    );
    await expectLater(
      checkQuickTransferSpace(temp, huge),
      throwsFormatException,
    );
    expect(await target.exists(), isFalse);
  });

  test('invalid, overlapping and inconsistent ranges are rejected', () async {
    for (final ranges in [
      [
        [_length, _completed],
      ],
      [
        [0, _completed - 1],
        [2, 1],
      ],
      [
        [-1, _completed],
      ],
      [
        [0, 1],
      ],
      [
        [1, 0x7fffffffffffffff],
      ],
    ]) {
      final bad =
          (BytesBuilder()
                ..add(Uint8List(_length))
                ..add(_trailer(ranges: ranges)))
              .takeBytes();
      await source.writeAsBytes(bad);
      await expectLater(
        QuickTransferPartial.entryFor(source, const [_name]),
        throwsFormatException,
      );
    }
  });

  test('resuming a selected file invalidates the old transfer', () async {
    await source.writeAsBytes(Uint8List(_length));
    await expectLater(send(item), throwsFormatException);
    final legacy = await QuickTransferPartial.entryFor(source, const [_name]);
    expect(legacy.partial, isNull);
    expect(legacy.bytes, _length);
  });

  test(
    'resume paths use actual top-level names for nested and renamed files',
    () async {
      final folder = Directory('${temp.path}/downloads')..createSync();
      final staged = await temp.createTemp('partial-receive');
      final sub = Directory('${staged.path}/downloads')..createSync();
      await source.copy('${sub.path}/$_name');
      await source.copy('${staged.path}/$_name');
      final nested = QuickTransferEntry(
        ['downloads', _name],
        false,
        item.bytes,
        partial: item.partial,
      );
      final all = [
        const QuickTransferEntry(['downloads'], true, null),
        nested,
        item,
      ];
      final names = publishQuickTransferFiles(staged, temp, all);
      final paths = quickTransferPublishedPaths(temp, all, names, [
        nested,
        item,
      ]);
      expect(paths.length, 2);
      expect(
        paths[0],
        isNot(startsWith('${folder.path}${Platform.pathSeparator}')),
      );
      expect(paths[1], isNot(source.path));
      for (final path in paths) {
        expect(File(path).existsSync(), isTrue);
      }
    },
  );

  test('sparse mode is explicitly advertised and optional', () {
    final offer = QuickTransferOffer(
      id: '0' * 32,
      name: '轻',
      address: InternetAddress.loopbackIPv4,
      port: 9001,
      fingerprint: 'a' * 64,
      partialRanges: true,
    );
    final ticket = offer.toJson(ticket: true);
    expect(
      QuickTransferOffer.parseTicket(jsonEncode(ticket))?.offer.partialRanges,
      isTrue,
    );
    ticket.remove('partialRanges');
    expect(
      QuickTransferOffer.parseTicket(jsonEncode(ticket))?.offer.partialRanges,
      isFalse,
    );
  });
}
