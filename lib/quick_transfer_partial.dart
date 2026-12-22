part of 'quick_transfer_protocol.dart';

// Only this small description enters the peer's review list. The original
// trailer (which can include a download URL) is sent only after acceptance.
class QuickTransferPartial {
  const QuickTransferPartial._(this.fileBytes, this.trailerBytes, this.tag);

  final int fileBytes;
  final int trailerBytes;
  final String tag;

  Map<String, Object> toJson() => {
    'fileBytes': fileBytes,
    'trailerBytes': trailerBytes,
    'tag': tag,
  };

  static QuickTransferPartial _parse(Object? data, int? size) {
    if (data is! Map || size == null) throw _badPartial;
    final full = data['fileBytes'];
    final trailer = data['trailerBytes'];
    final tag = data['tag'];
    if (full is! int ||
        full < size ||
        trailer is! int ||
        trailer <= _fixedTail ||
        trailer > _maxTrailer ||
        trailer >= size ||
        tag is! String ||
        !_pinPattern.hasMatch(tag)) {
      throw _badPartial;
    }
    return QuickTransferPartial._(full, trailer, tag);
  }

  static Future<QuickTransferEntry> entryFor(
    File file,
    List<String> path,
  ) async {
    if (path.last.toLowerCase().endsWith('.clear-part')) {
      final input = await file.open();
      try {
        final part = await _PartialLayout.read(input);
        if (part != null) {
          return QuickTransferEntry(
            path,
            false,
            part.transferBytes,
            partial: part.info,
          );
        }
      } finally {
        await input.close();
      }
    }
    return QuickTransferEntry(path, false, await file.length());
  }
}

// Keep in sync with rust-http-engine/src/portable.rs. The transfer payload
// is [unaltered trailer][completed extents in order]. There are no holes on
// the wire. Unknown fields remain intact for future versions of the engine.
const _fixedTail = 52;
const _maxTrailer = 4 * 1024 * 1024 + _fixedTail;
const _badPartial = FormatException('续传文件的分段记录损坏，请在发送端重新暂停下载');
final _partialMagic = ascii.encode('LIGHTLY-PART-001');

class _PartialLayout {
  _PartialLayout(this.info, this.trailer, this.ranges, this.transferBytes);

  final QuickTransferPartial info;
  final Uint8List trailer;
  final List<(int, int)> ranges;
  final int transferBytes;

  static Future<_PartialLayout?> read(RandomAccessFile file) async {
    final length = await file.length();
    if (length <= _fixedTail) return null;
    await file.setPosition(length - _fixedTail);
    final tail = await file.read(_fixedTail);
    if (tail.length != _fixedTail ||
        !transferBytesEqual(Uint8List.sublistView(tail, 36), _partialMagic)) {
      return null;
    }
    final n =
        ByteData.sublistView(tail).getUint32(32, Endian.little) + _fixedTail;
    if (n >= length || n > _maxTrailer) throw _badPartial;
    await file.setPosition(length - n);
    final raw = await file.read(n);
    if (raw.length != n) throw _badPartial;
    return _PartialLayout.parse(length, raw);
  }

  factory _PartialLayout.parse(int size, Uint8List raw) {
    final n = raw.length - _fixedTail;
    if (n <= 0 ||
        raw.length > _maxTrailer ||
        raw.length >= size ||
        ByteData.sublistView(raw).getUint32(n + 32, Endian.little) != n ||
        !transferBytesEqual(
          Uint8List.sublistView(raw, n + 36),
          _partialMagic,
        )) {
      throw _badPartial;
    }
    final json = Uint8List.sublistView(raw, 0, n);
    final digest = _sha256.hashSync(json).bytes;
    if (!transferBytesEqual(Uint8List.sublistView(raw, n, n + 32), digest)) {
      throw _badPartial;
    }
    final data = jsonDecode(utf8.decode(json));
    if (data is! Map || data['version'] != 1) throw _badPartial;
    final length = data['length'];
    final completed = data['completed'];
    final total = data['total'];
    final parts = data['ranges'];
    final name = data['name'];
    if (length is! int ||
        length != size - raw.length ||
        completed is! int ||
        completed <= 0 ||
        completed > length ||
        total is! int ||
        total < length ||
        total <= completed ||
        name is! String ||
        name.trim().isEmpty ||
        utf8.encode(name).length > 200 ||
        _unsafeName.hasMatch(name) ||
        parts is! List ||
        parts.length > 100000) {
      throw _badPartial;
    }
    final ranges = <(int, int)>[];
    var next = 0;
    var sum = 0;
    for (final part in parts) {
      if (part is! List || part.length != 2) throw _badPartial;
      final start = part[0];
      final count = part[1];
      if (start is! int ||
          start < next ||
          start >= length ||
          count is! int ||
          count <= 0 ||
          count > length - start) {
        throw _badPartial;
      }
      ranges.add((start, count));
      next = start + count;
      sum += count;
    }
    if (sum != completed) throw _badPartial;
    return _PartialLayout(
      QuickTransferPartial._(size, raw.length, transferHex(digest)),
      raw,
      ranges,
      completed + raw.length,
    );
  }

  void check(QuickTransferPartial expected, int? bytes) {
    if (bytes != transferBytes ||
        expected.fileBytes != info.fileBytes ||
        expected.trailerBytes != info.trailerBytes ||
        expected.tag != info.tag) {
      throw const FormatException('续传文件已变化，请保持下载暂停并重新选择文件');
    }
  }
}
