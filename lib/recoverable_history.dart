import 'dart:convert';
import 'dart:io';

typedef HistoryRead<T> = ({List<T> rows, String? warning});

/// Reads are side-effect free. Only the writer holding the profile lock may
/// quarantine the original, immediately before replacing it.
HistoryRead<T> readHistory<T>(File file, T? Function(Object?) decode) {
  var skipped = 0;
  List<T> parse(File input, {required bool allowPartial}) {
    final raw = jsonDecode(utf8.decode(input.readAsBytesSync()));
    if (raw is! List) throw const FormatException('Expected history list');
    final rows = <T>[];
    for (final entry in raw) {
      final row = decode(entry);
      if (row != null) rows.add(row);
    }
    if (rows.length != raw.length && (!allowPartial || rows.isEmpty)) {
      throw const FormatException('Invalid history rows');
    }
    if (rows.length != raw.length) skipped = raw.length - rows.length;
    return rows;
  }

  if (!file.existsSync()) return (rows: <T>[], warning: null);
  try {
    final rows = parse(file, allowPartial: true);
    return (rows: rows, warning: skipped > 0 ? '已跳过 $skipped 条损坏的记录' : null);
  } on FormatException {
    final backup = File('${file.path}.bak');
    if (backup.existsSync()) {
      try {
        return (
          rows: parse(backup, allowPartial: false),
          warning: '记录文件损坏，已从备份恢复',
        );
      } on FormatException {
        // Neither copy is usable. Keep the original before writing new rows.
      }
    }
    return (rows: <T>[], warning: '记录文件损坏，已启用新的记录');
  }
}

void writeHistory(File file, String json, {required bool damaged}) {
  final temp = File('${file.path}.tmp');
  temp.writeAsStringSync(json, flush: true);
  if (damaged && file.existsSync()) {
    file.copySync(
      '${file.path}.damaged-${DateTime.now().microsecondsSinceEpoch}',
    );
  }
  // Mirror the new state, so recovering after a clear cannot resurrect it.
  final backup = File('${file.path}.bak');
  final copy = temp.copySync('${backup.path}.tmp');
  copy.renameSync(backup.path);
  temp.renameSync(file.path);
}
