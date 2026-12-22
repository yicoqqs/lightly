import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'quick_transfer_sparse.dart' show createSparseTransferFile;

part 'quick_transfer_partial.dart';

const quickTransferPort = 47654;
const quickTransferTicketLimit = 2500;
const quickTransferChunk = 128 * 1024;
const quickTransferEntryLimit = 5000;
const quickTransferThumbnailRequest = 2;
const quickTransferSelectionRequest = 3;
const quickTransferThumbnailLimit = 64 * 1024;
const _messageLimit = 8 * 1024 * 1024;
final _sha256 = Sha256().toSync();
final _idPattern = RegExp(r'^[a-f0-9]{32}$');
final _pinPattern = RegExp(r'^[a-f0-9]{64}$');
final _unsafeName = RegExp(r'[\x00-\x1f\x7f/\\]');
final _windowsName = RegExp(r'[<>:"|?*]|[ .]$');
final _windowsDevice = RegExp(
  r'^(?:con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(?:\.|$)',
  caseSensitive: false,
);

String transferHex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

bool transferBytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var index = 0; index < a.length; index++) {
    difference |= a[index] ^ b[index];
  }
  return difference == 0;
}

bool transferCertificateMatches(X509Certificate certificate, String pin) =>
    transferBytesEqual(
      ascii.encode(transferHex(_sha256.hashSync(certificate.der).bytes)),
      ascii.encode(pin),
    );

bool isQuickTransferPrivateAddress(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final bytes = address.rawAddress;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168);
}

bool isQuickTransferIpv6Address(InternetAddress address) {
  if (address.type != InternetAddressType.IPv6 ||
      address.address.contains('%')) {
    return false;
  }
  final firstByte = address.rawAddress.first;
  // Global unicast (2000::/3) and unique local (fc00::/7) need no zone ID.
  return (firstByte & 0xe0) == 0x20 || (firstByte & 0xfe) == 0xfc;
}

bool isQuickTransferPublicIpv6Address(InternetAddress address) {
  if (!isQuickTransferIpv6Address(address)) return false;
  final prefix = ByteData.sublistView(address.rawAddress).getUint32(0);
  if ((prefix & 0xe0000000) != 0x20000000) return false;

  // Skip the IETF protocol, documentation, and 6to4 blocks. See
  // https://www.iana.org/assignments/iana-ipv6-special-registry/
  final ietfSpecial = (prefix & 0xfffffe00) == 0x20010000;
  final documentation =
      prefix == 0x20010db8 || (prefix & 0xfffff000) == 0x3fff0000;
  final sixToFour = (prefix & 0xffff0000) == 0x20020000;
  return !ietfSpecial && !documentation && !sixToFour;
}

class QuickTransferLink {
  QuickTransferLink(this.address, this.mask, this.broadcast);

  final InternetAddress address;
  final InternetAddress mask;
  final InternetAddress broadcast;

  bool contains(InternetAddress peer) {
    if (peer.type != InternetAddressType.IPv4 ||
        peer.isLoopback ||
        peer.isMulticast ||
        peer.address == '0.0.0.0' ||
        peer.address == '255.255.255.255') {
      return false;
    }
    final local = address.rawAddress;
    final candidate = peer.rawAddress;
    final bits = mask.rawAddress;
    for (var index = 0; index < 4; index++) {
      if ((local[index] & bits[index]) != (candidate[index] & bits[index])) {
        return false;
      }
    }
    return true;
  }
}

class QuickTransferOffer {
  const QuickTransferOffer({
    required this.id,
    required this.name,
    required this.address,
    required this.port,
    required this.fingerprint,
    this.requiresCode = false,
    this.queue = false,
    this.thumbnails = false,
    this.selectFiles = false,
    this.partialRanges = false,
    this.deviceType,
  });

  static const protocol = 'lightly-transfer-1';
  final String id;
  final String name;
  final InternetAddress address;
  final int port;
  final String fingerprint;
  final bool requiresCode;
  final bool queue;
  final bool thumbnails;
  final bool selectFiles;
  final bool partialRanges;
  final String? deviceType;

  static QuickTransferOffer? parse(Object? json, InternetAddress address) {
    if (json is! Map || json['protocol'] != protocol) return null;
    final id = json['id'];
    final name = json['name'];
    final port = json['port'];
    final fingerprint = json['fingerprint'];
    final deviceType = json['deviceType'];
    if (id is! String ||
        !_idPattern.hasMatch(id) ||
        name is! String ||
        name.trim().isEmpty ||
        name.length > 240 ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        fingerprint is! String ||
        !_pinPattern.hasMatch(fingerprint)) {
      return null;
    }
    return QuickTransferOffer(
      id: id,
      name: quickTransferDeviceName(name),
      address: address,
      port: port,
      fingerprint: fingerprint,
      requiresCode: json['requiresCode'] == true,
      queue: json['queue'] == true,
      thumbnails: json['thumbnails'] == true,
      selectFiles: json['selectFiles'] == true,
      partialRanges: json['partialRanges'] == true,
      deviceType:
          deviceType is String &&
              (deviceType == 'desktop' || deviceType == 'mobile')
          ? deviceType
          : null,
    );
  }

  static ({QuickTransferOffer offer, String? crossSubnetKey})? parseTicket(
    String input,
  ) {
    if (input.length > quickTransferTicketLimit) return null;
    final Object? data;
    try {
      data = jsonDecode(input);
    } on FormatException {
      return null;
    }
    if (data is! Map || data['host'] is! String) return null;
    final address = InternetAddress.tryParse(data['host'] as String);
    final offer = address == null ? null : parse(data, address);
    if (offer == null) return null;
    final key = data['crossSubnetKey'];
    if (key != null && (key is! String || !_idPattern.hasMatch(key))) {
      return null;
    }
    if (offer.address.type == InternetAddressType.IPv6 &&
        (key == null || !isQuickTransferIpv6Address(offer.address))) {
      return null;
    }
    return (offer: offer, crossSubnetKey: key as String?);
  }

  Map<String, Object> toJson({bool ticket = false}) => {
    'protocol': protocol,
    'id': id,
    'name': name,
    'port': port,
    'fingerprint': fingerprint,
    'requiresCode': requiresCode,
    'queue': queue,
    if (thumbnails) 'thumbnails': true,
    if (selectFiles) 'selectFiles': true,
    if (partialRanges) 'partialRanges': true,
    if (deviceType != null) 'deviceType': deviceType!,
    if (ticket) 'host': address.address,
  };
}

String quickTransferDeviceName(String input) {
  final name = input.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
  return name.isEmpty ? '轻' : String.fromCharCodes(name.runes.take(60));
}

class QuickTransferEntry {
  const QuickTransferEntry(
    this.path,
    this.directory,
    this.bytes, {
    this.partial,
  });

  final List<String> path;
  final bool directory;
  final int? bytes;
  final QuickTransferPartial? partial;

  QuickTransferEntry forPeer({required bool partialRanges}) {
    if (partialRanges || partial == null) return this;
    return QuickTransferEntry(path, directory, partial!.fileBytes);
  }

  Map<String, Object?> toJson() => {
    'path': path,
    'directory': directory,
    'size': bytes,
    if (partial != null) 'partial': partial!.toJson(),
  };
}

int? quickTransferTotalBytes(Iterable<QuickTransferEntry> entries) {
  var total = 0;
  for (final entry in entries) {
    if (entry.directory) continue;
    final size = entry.bytes;
    if (size == null || size > 0x7fffffffffffffff - total) return null;
    total += size;
  }
  return total;
}

List<int> quickTransferSelectionWithParents(
  List<QuickTransferEntry> entries,
  List<int> selected, {
  bool windows = false,
}) {
  if (selected.isEmpty || selected.length > entries.length) {
    throw const FormatException('选择的接收文件无效');
  }
  String key(Iterable<String> parts) {
    final path = parts.join('/');
    return windows ? path.toLowerCase() : path;
  }

  final byPath = {
    for (final (index, entry) in entries.indexed) key(entry.path): index,
  };
  final included = <int>{};
  for (final index in selected) {
    if (index < 0 || index >= entries.length) {
      throw const FormatException('选择的接收文件无效');
    }
    included.add(index);
    final path = entries[index].path;
    for (var depth = 1; depth < path.length; depth++) {
      final parent = byPath[key(path.take(depth))];
      if (parent == null || !entries[parent].directory) {
        throw const FormatException('选择的接收文件无效');
      }
      included.add(parent);
    }
  }
  return included.toList()..sort();
}

List<QuickTransferEntry> parseQuickTransferEntries(
  Object? value, {
  required bool windows,
  bool partialRanges = false,
}) {
  if (value is! List ||
      value.isEmpty ||
      value.length > quickTransferEntryLimit) {
    throw const FormatException('文件清单无效');
  }
  final seen = <String, bool>{};
  return List.generate(value.length, (index) {
    final item = value[index];
    if (item is! Map ||
        item['path'] is! List ||
        item['directory'] is! bool ||
        (item['size'] != null && (item['size'] is! int || item['size'] < 0))) {
      throw const FormatException('文件清单无效');
    }
    final rawPath = item['path'] as List;
    if (rawPath.isEmpty || rawPath.length > 32) {
      throw const FormatException('文件路径过深');
    }
    final path = rawPath
        .map((name) {
          if (name is! String ||
              name.length > 255 ||
              name.trim().isEmpty ||
              name == '.' ||
              name == '..' ||
              _unsafeName.hasMatch(name) ||
              (windows &&
                  (_windowsName.hasMatch(name) ||
                      _windowsDevice.hasMatch(name)))) {
            throw const FormatException('文件名与此系统不兼容');
          }
          return name;
        })
        .toList(growable: false);
    final rawKey = path.join('/');
    final key = windows ? rawKey.toLowerCase() : rawKey;
    final slash = key.lastIndexOf('/');
    if (seen.containsKey(key) ||
        (slash != -1 && seen[key.substring(0, slash)] != true)) {
      throw const FormatException('文件清单存在重复或无效的路径');
    }
    final directory = item['directory'] as bool;
    seen[key] = directory;
    final size = item['size'] as int?;
    if (item['partial'] == null) {
      return QuickTransferEntry(path, directory, size);
    }
    if (!partialRanges ||
        directory ||
        !path.last.toLowerCase().endsWith('.clear-part')) {
      throw _badPartial;
    }
    return QuickTransferEntry(
      path,
      directory,
      size,
      partial: QuickTransferPartial._parse(item['partial'], size),
    );
  }, growable: false);
}

typedef QuickTransferProgress =
    void Function(int bytes, int files, String name);

class QuickTransferWire {
  QuickTransferWire(this.socket) : _input = StreamIterator(socket) {
    socket.done.ignore();
  }

  final SecureSocket socket;
  final StreamIterator<Uint8List> _input;
  Uint8List _chunk = Uint8List(0);
  int _offset = 0;
  Duration timeout = const Duration(seconds: 45);

  Future<Uint8List> read(int size) async {
    final result = Uint8List(size);
    var copied = 0;
    while (copied < size) {
      if (_offset == _chunk.length) {
        if (!await _input.moveNext().timeout(timeout)) {
          throw const SocketException('对方已断开连接');
        }
        _chunk = _input.current;
        _offset = 0;
      }
      final count = (size - copied).clamp(0, _chunk.length - _offset);
      result.setRange(copied, copied + count, _chunk, _offset);
      _offset += count;
      copied += count;
    }
    return result;
  }

  Future<int> byte() async => (await read(1)).single;
  Future<int> int32() async => ByteData.sublistView(await read(4)).getInt32(0);

  Future<Object?> message({int limit = _messageLimit}) async {
    final count = await int32();
    if (count < 1 || count > limit) throw const FormatException('快传消息过大');
    return jsonDecode(utf8.decode(await read(count)));
  }

  void writeByte(int value) => socket.add([value]);
  void writeInt(int value) =>
      socket.add((ByteData(4)..setInt32(0, value)).buffer.asUint8List());
  Future<void> flush() => socket.flush().timeout(timeout);

  Future<void> writeMessage(Object value) {
    final data = utf8.encode(jsonEncode(value));
    if (data.isEmpty || data.length > _messageLimit) {
      throw const FormatException('文件清单过大');
    }
    writeInt(data.length);
    socket.add(data);
    return flush();
  }

  Future<Uint8List?> requestThumbnail(int index) async {
    writeByte(quickTransferThumbnailRequest);
    writeInt(index);
    await flush();
    final size = await int32();
    if (size == 0) return null;
    if (size < 0 || size > quickTransferThumbnailLimit) {
      throw const FormatException('快传缩略图大小无效');
    }
    await read(8); // Optional video duration in milliseconds.
    return read(size);
  }

  Future<void> writeThumbnail(Uint8List? image) {
    final size = image?.length ?? 0;
    if (size == 0 || size > quickTransferThumbnailLimit) {
      writeInt(0);
    } else {
      writeInt(size);
      socket.add((ByteData(8)..setInt64(0, -1)).buffer.asUint8List());
      socket.add(image!);
    }
    return flush();
  }

  Future<int> sendFile(
    File file,
    int? expected,
    void Function(int) progress, {
    QuickTransferPartial? partial,
  }) async {
    final hash = _sha256.newHashSink();
    final input = await file.open();
    var bytes = 0;
    try {
      Future<void> sendChunk(Uint8List data) async {
        bytes += data.length;
        if (expected != null && bytes > expected) {
          throw const FileSystemException('发送期间文件大小已变化');
        }
        hash.add(data);
        writeInt(data.length);
        socket.add(data);
        await flush();
        progress(bytes);
      }

      if (partial == null) {
        while (true) {
          final data = await input.read(quickTransferChunk);
          if (data.isEmpty) break;
          await sendChunk(data);
        }
      } else {
        final layout = await _PartialLayout.read(input);
        if (layout == null) throw _badPartial;
        layout.check(partial, expected);
        hash.add(layout.trailer);
        socket.add(layout.trailer);
        await flush();
        bytes = layout.trailer.length;
        for (final (offset, length) in layout.ranges) {
          await input.setPosition(offset);
          var left = length;
          while (left > 0) {
            final data = await input.read(left.clamp(1, quickTransferChunk));
            if (data.isEmpty) throw _badPartial;
            await sendChunk(data);
            left -= data.length;
          }
        }
        // Resume detaches the trailer. Do not publish a transfer if the
        // sender resumed, replaced, or truncated this task while reading.
        final after = await _PartialLayout.read(input);
        if (after == null) throw _badPartial;
        after.check(partial, expected);
      }
    } finally {
      await input.close();
    }
    if (expected != null && bytes != expected) {
      throw const FileSystemException('发送期间文件大小已变化');
    }
    hash.close();
    writeInt(0);
    socket.add((await hash.hash()).bytes);
    await flush();
    return bytes;
  }

  Future<int> receiveFile(
    File file,
    int? expected,
    void Function(int) progress, {
    QuickTransferPartial? partial,
  }) async {
    final hash = _sha256.newHashSink();
    if (Platform.isWindows && partial != null) {
      createSparseTransferFile(file);
    } else {
      await file.create(exclusive: true);
    }
    // Windows truncation clears FILE_ATTRIBUTE_SPARSE_FILE. Reopen the
    // exclusively created empty file without truncating, then seek per range.
    final output = await file.open(
      mode: Platform.isWindows && partial != null
          ? FileMode.writeOnlyAppend
          : FileMode.writeOnly,
    );
    var bytes = 0;
    try {
      Future<void> receiveChunk(int count) async {
        if (count < 1 ||
            count > quickTransferChunk ||
            (expected != null && count > expected - bytes)) {
          throw const FormatException('收到的文件长度无效');
        }
        final data = await read(count);
        await output.writeFrom(data);
        hash.add(data);
        bytes += count;
        progress(bytes);
      }

      if (partial == null) {
        while (true) {
          final count = await int32();
          if (count == 0) break;
          await receiveChunk(count);
        }
      } else {
        final trailer = await read(partial.trailerBytes);
        final layout = _PartialLayout.parse(partial.fileBytes, trailer);
        layout.check(partial, expected);
        hash.add(trailer);
        bytes = trailer.length;
        for (final (offset, length) in layout.ranges) {
          await output.setPosition(offset);
          var left = length;
          while (left > 0) {
            final count = await int32();
            if (count > left) throw _badPartial;
            await receiveChunk(count);
            left -= count;
          }
        }
        if (await int32() != 0) throw _badPartial;
        await output.setPosition(partial.fileBytes - trailer.length);
        await output.writeFrom(trailer);
      }
      hash.close();
      if (!transferBytesEqual(await read(32), (await hash.hash()).bytes) ||
          (expected != null && bytes != expected)) {
        throw const FormatException('文件校验失败');
      }
      await output.flush();
      return bytes;
    } finally {
      await output.close();
    }
  }

  void destroy() {
    socket.destroy();
    _input.cancel().ignore();
  }
}
