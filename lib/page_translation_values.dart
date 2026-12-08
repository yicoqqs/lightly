typedef _Unit = ({String family, int multiplier});

const _millisecond = (family: 'time', multiplier: 1);
const _second = (family: 'time', multiplier: 1000);
const _minute = (family: 'time', multiplier: 60000);
const _hour = (family: 'time', multiplier: 3600000);
const _day = (family: 'time', multiplier: 86400000);
const _percent = (family: 'percent', multiplier: 1);
const _byte = (family: 'B', multiplier: 1);
const _englishUnits = <String, _Unit>{
  'ms': _millisecond,
  'millisecond': _millisecond,
  'milliseconds': _millisecond,
  'sec': _second,
  'secs': _second,
  'second': _second,
  'seconds': _second,
  'min': _minute,
  'mins': _minute,
  'minute': _minute,
  'minutes': _minute,
  'hr': _hour,
  'hrs': _hour,
  'hour': _hour,
  'hours': _hour,
  'day': _day,
  'days': _day,
  '%': _percent,
  'percent': _percent,
  'byte': _byte,
  'bytes': _byte,
};
const _chineseUnits = <String, _Unit>{
  '毫秒': _millisecond,
  '秒钟': _second,
  '秒': _second,
  '分钟': _minute,
  '小时': _hour,
  '钟头': _hour,
  '天': _day,
  '字节': _byte,
  '千字节': (family: 'KB', multiplier: 1),
  '兆字节': (family: 'MB', multiplier: 1),
  '吉字节': (family: 'GB', multiplier: 1),
};
const _byteUnits = {'B', 'KB', 'MB', 'GB', 'TB', 'KiB', 'MiB', 'GiB', 'TiB'};
const _decimal = r'[+-]?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?';
const _chineseNumber = r'(?:半|[零〇一二两三四五六七八九十百千万亿]+(?:点[零〇一二两三四五六七八九]+)?)';
const _version = r'\d+(?:\.\d+){1,4}(?:[-+][a-z0-9]+(?:[.-][a-z0-9]+)*)?';
final _hasDigits = RegExp(r'[0-9０-９]');
final _sourceVersion = RegExp(
  r'(?<![\w.])(?:v\s*|version\s+v?)('
  '$_version)(?![a-z0-9]|\\.\\d)',
  caseSensitive: false,
);
final _translatedVersion = RegExp(
  '(?<![0-9.])($_version)(?![a-z0-9]|\\.\\d)',
  caseSensitive: false,
);
final _decimalPattern = RegExp(
  '^$_decimal'
  r'$',
);
final _quantity = _quantityPattern(includeChinese: false);
final _translatedQuantity = _quantityPattern(includeChinese: true);
final _chinesePercent = RegExp('百分之\\s*($_decimal|$_chineseNumber)');
final _quarterHour = RegExp(r'一刻钟');
final _retryTokens = RegExp(r'\bZX\s*7\d+\b', caseSensitive: false);
final _protectedCommands = RegExp(r'\bZX8[1-8]\b');
final _fullWidth = RegExp(r'[０-９Ａ-Ｚａ-ｚ．，％＋－−]');
final _englishBound = RegExp(
  r'\b(?:(at least|no less than|a minimum of)|(at most|up to|no more than|a maximum of))\s+$',
  caseSensitive: false,
);
final _chineseBound = RegExp(
  r'(?:(至少|最少|不少于|不低于)|(至多|最多|不超过|不高于))'
  r'(?:\s*(?:为|等待|等候|保留|使用|预留|持续|占用|保存|需要|释放|保持))?\s*$',
);
final _chineseBoundSuffix = RegExp(r'\s*(?:(及?以上)|(及?以下|以内))');
final _timeRelation = RegExp(
  r'\b(?:before|after|until|once)\b',
  caseSensitive: false,
);
final _translatedTimeRelation = RegExp(r'前|后|再|直至|直到|才');
final _prohibition = RegExp(
  r"\b(?:do not|don['’]t|must not|never)\b",
  caseSensitive: false,
);
final _translatedProhibition = RegExp(r'不|勿|禁止|方可|才能|才可|仅在|除非');

enum _Bound { lower, upper }

Match? _prefixBound(String text, int start, RegExp pattern) {
  final prefix = start > 24 ? start - 24 : 0;
  return pattern.firstMatch(text.substring(prefix, start));
}

_Bound? _boundDirection(Match? match) {
  if (match == null) return null;
  return match[1] != null ? _Bound.lower : _Bound.upper;
}

_Bound? _translatedBound(String text, Match quantity) => _boundDirection(
  _prefixBound(text, quantity.start, _chineseBound) ??
      _chineseBoundSuffix.matchAsPrefix(text, quantity.end),
);

RegExp _quantityPattern({required bool includeChinese}) {
  final units = [
    ..._englishUnits.keys,
    ..._byteUnits,
    if (includeChinese) ..._chineseUnits.keys,
  ]..sort((left, right) => right.length.compareTo(left.length));
  final number = includeChinese ? '$_decimal|$_chineseNumber' : _decimal;
  final separator = includeChinese ? r'[-–—~～到至]|to' : r'[-–—~]|to';
  final classifier = includeChinese ? r'(?:个\s*)?' : '';
  return RegExp(
    '(?<![a-z0-9.])($number)'
    '(?:\\s*(?:$separator)\\s*($number))?'
    '\\s*$classifier(${units.join('|')})(?![a-z0-9/]|\\s*per\\b)',
    caseSensitive: false,
  );
}

String _normalize(String text) => text.replaceAllMapped(_fullWidth, (match) {
  final code = match[0]!.codeUnitAt(0);
  return code == 0x2212 ? '-' : String.fromCharCode(code - 0xfee0);
});

String? _decimalValue(String raw) {
  if (_decimalPattern.hasMatch(raw)) return raw.replaceAll(',', '');
  if (raw == '半') return '0.5';
  const digits = {
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  const places = {'十': 10, '百': 100, '千': 1000, '万': 10000, '亿': 100000000};
  final parts = raw.split('点');
  if (parts.length > 2 || parts.first.length > 10) return null;
  var total = 0;
  var section = 0;
  int? digit;
  for (final character in parts.first.split('')) {
    final next = digits[character];
    if (next != null) {
      digit = (digit ?? 0) * 10 + next;
      continue;
    }
    final place = places[character];
    if (place == null) return null;
    if (place < 10000) {
      section += (digit ?? 1) * place;
    } else {
      section += digit ?? 0;
      total += section * place;
      section = 0;
    }
    digit = null;
  }
  final whole = total + section + (digit ?? 0);
  if (parts.length == 1) return '$whole';
  return '$whole.${parts.last.split('').map((character) => digits[character]).join()}';
}

String? _quantityValue(String raw, int multiplier) {
  final value = _decimalValue(raw);
  if (value == null || value.length > 24) return null;
  final parts = value.split('.');
  final fraction = parts.length == 2 ? parts.last : '';
  final denominator = BigInt.from(10).pow(fraction.length);
  final numerator =
      BigInt.parse(parts.first + fraction) * BigInt.from(multiplier);
  final divisor = numerator.abs().gcd(denominator);
  return '${numerator ~/ divisor}/${denominator ~/ divisor}';
}

class _Value {
  const _Value(
    this.start,
    this.end,
    this.key,
    this.literal,
    this.replacement, [
    this.bound,
    this.sourceUnit,
  ]);

  final int start;
  final int end;
  final String key;
  final String literal;
  final String replacement;
  final _Bound? bound;
  final String? sourceUnit;
}

Iterable<_Value> _quantities(String text, {required bool translated}) sync* {
  final normalized = _normalize(text);
  final pattern = translated ? _translatedQuantity : _quantity;
  for (final match in pattern.allMatches(normalized)) {
    final first = match[1]!;
    final last = match[2];
    final symbol = match[3]!;
    final unit = _byteUnits.contains(symbol)
        ? (family: symbol, multiplier: 1)
        : _englishUnits[symbol.toLowerCase()] ?? _chineseUnits[symbol];
    if (unit == null) continue;
    final begin = _quantityValue(first, unit.multiplier);
    final end = last == null ? null : _quantityValue(last, unit.multiplier);
    if (begin == null || (last != null && end == null)) continue;
    final amount = last == null ? first : '$first–$last';
    final prefix = translated
        ? null
        : _prefixBound(normalized, match.start, _englishBound);
    final literalStart = match.start - (prefix?[0]?.length ?? 0);
    yield _Value(
      match.start,
      match.end,
      '${unit.family}:$begin:${end ?? ''}',
      text.substring(literalStart, match.end),
      amount,
      translated
          ? _translatedBound(normalized, match)
          : _boundDirection(prefix),
      symbol,
    );
  }
  if (!translated) return;
  for (final match in _chinesePercent.allMatches(normalized)) {
    final value = _quantityValue(match[1]!, 1);
    if (value != null) {
      yield _Value(
        match.start,
        match.end,
        'percent:$value:',
        '',
        '',
        _translatedBound(normalized, match),
      );
    }
  }
  for (final match in _quarterHour.allMatches(normalized)) {
    yield _Value(
      match.start,
      match.end,
      'time:900000/1:',
      '',
      '',
      _translatedBound(normalized, match),
    );
  }
}

Iterable<_Value> _versions(String text, RegExp pattern) sync* {
  for (final match in pattern.allMatches(_normalize(text))) {
    final version = match[1]!;
    final literal = text.substring(match.start, match.end);
    final prefix = literal.toLowerCase();
    final localized = prefix.startsWith('v') && !prefix.startsWith('version')
        ? 'v$version'
        : '版本 $version';
    yield _Value(
      match.start,
      match.end,
      'version:$version',
      literal,
      localized,
    );
  }
}

bool _overlaps(_Value value, _Value other) =>
    value.start < other.end && other.start < value.end;

class PageTranslationValues {
  PageTranslationValues(this.source) {
    if (!_hasDigits.hasMatch(source)) {
      _expected = const [];
      return;
    }
    final versions = _versions(source, _sourceVersion).toList();
    _expected = [
      ...versions,
      ..._quantities(
        source,
        translated: false,
      ).where((value) => !versions.any((version) => _overlaps(value, version))),
    ]..sort((left, right) => left.start.compareTo(right.start));
  }

  final String source;
  late final List<_Value> _expected;

  List<String> unmatched(String translation, {bool requireBounds = false}) {
    if (_expected.isEmpty) return const [];
    final quantities = _quantities(translation, translated: true).toList();
    final available = <String, List<_Bound?>>{};
    for (final value in [
      ...quantities,
      ..._versions(translation, _translatedVersion).where(
        (version) => !quantities.any((value) => _overlaps(version, value)),
      ),
    ]) {
      (available[value.key] ??= []).add(value.bound);
    }
    final missing = <String>[];
    for (final value in _expected) {
      final directions = available[value.key];
      if (directions == null || directions.isEmpty) {
        missing.add(value.literal);
        continue;
      }
      var index = directions.indexOf(value.bound);
      if (index < 0 && value.bound == null) index = 0;
      if (index < 0 && !requireBounds) index = directions.indexOf(null);
      if (index < 0) {
        missing.add(value.literal);
        continue;
      }
      directions.removeAt(index);
    }
    return missing;
  }

  ({String text, Map<String, String> values})? retry() {
    if (_expected.isEmpty ||
        _expected.length > 8 ||
        _retryTokens.hasMatch(source)) {
      return null;
    }
    final values = <String, String>{};
    final text = StringBuffer();
    var cursor = 0;
    for (final value in _expected) {
      if (value.start < cursor) return null;
      final token = 'ZX7${values.length + 1}';
      values[token] = value.replacement;
      text.write(source.substring(cursor, value.start));
      text.write(token);
      if (value.sourceUnit case final unit?) text.write(' $unit');
      cursor = value.end;
    }
    text.write(source.substring(cursor));
    return (text: text.toString(), values: values);
  }
}

Future<List<String>> translateWithValueChecks(
  List<String> source,
  Future<List<String>> Function(List<String>) infer, {
  required bool Function() isCurrent,
}) async {
  final results = [...await infer(source)];
  if (!isCurrent()) return results;
  final checks =
      <
        ({
          int index,
          PageTranslationValues check,
          String text,
          Map<String, String> values,
        })
      >[];
  for (final (index, original) in source.indexed) {
    final check = PageTranslationValues(original);
    if (check.unmatched(results[index]).isEmpty) continue;
    final retry = check.retry();
    if (retry != null) {
      checks.add((
        index: index,
        check: check,
        text: retry.text,
        values: retry.values,
      ));
    }
  }
  if (checks.isEmpty || !isCurrent()) return results;

  final List<String> retried;
  try {
    retried = await infer([for (final item in checks) item.text]);
  } on Exception {
    return results;
  }
  if (!isCurrent()) return results;
  for (final (offset, item) in checks.indexed) {
    final remaining = {...item.values};
    var valid = true;
    final restored = retried[offset].replaceAllMapped(_retryTokens, (match) {
      final value = remaining.remove(match[0]);
      if (value != null) return value;
      valid = false;
      return match[0]!;
    });
    final commands =
        _protectedCommands
            .allMatches(item.check.source)
            .map((match) => match[0])
            .toList()
          ..sort();
    final restoredCommands =
        _protectedCommands
            .allMatches(restored)
            .map((match) => match[0])
            .toList()
          ..sort();
    if (valid &&
        remaining.isEmpty &&
        commands.join(',') == restoredCommands.join(',') &&
        (!_timeRelation.hasMatch(item.check.source) ||
            _translatedTimeRelation.hasMatch(restored)) &&
        (!_prohibition.hasMatch(item.check.source) ||
            _translatedProhibition.hasMatch(restored)) &&
        item.check.unmatched(restored, requireBounds: true).isEmpty) {
      results[item.index] = restored;
    }
  }
  return results;
}
