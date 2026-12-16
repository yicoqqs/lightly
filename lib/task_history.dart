import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'desktop_paths.dart';
import 'download_link_history.dart';

/// Stores task metadata separately from the Rust engine's resume state.
class TaskHistoryStore {
  TaskHistoryStore(this.file, {this.recoverLegacyFiles = false});
  TaskHistoryStore.memory() : file = null, recoverLegacyFiles = false;

  final File? file;
  late final downloadLinks = DownloadLinkHistory(
    file == null ? null : File('${file!.path}.submitted-links.json'),
  );
  final bool recoverLegacyFiles;
  List<Map<String, dynamic>> _memory = [];
  List<Map<String, dynamic>>? _pending;
  bool recoveredSnapshot = false;
  int invalidEntries = 0;
  final _progress = <String, Map<String, dynamic>>{};
  bool _progressDirty = false;
  bool _preserved = false;

  // Never replace an unreadable source unless its original bytes were copied.
  void preserveDamagedHistory() {
    final source = file;
    if (_preserved || source == null || !source.existsSync()) return;
    source.copySync(
      '${source.path}.damaged-${DateTime.now().microsecondsSinceEpoch}',
    );
    _preserved = true;
  }

  Future<void>? _writing;

  factory TaskHistoryStore.forCurrentUser() {
    final local = desktopDataPath;
    if (local == null) return TaskHistoryStore.memory();
    return TaskHistoryStore(
      File('$local${Platform.pathSeparator}tasks.json'),
      recoverLegacyFiles: true,
    );
  }

  bool get hasSnapshot {
    final source = file;
    return source != null &&
        (source.existsSync() || File('${source.path}.bak').existsSync());
  }

  List<Map<String, dynamic>> load() {
    if (file == null) return _memory;
    final source = file!;
    final backup = File('${source.path}.bak');
    if (!hasSnapshot) return [];
    List read(File input) {
      final decoded = jsonDecode(utf8.decode(input.readAsBytesSync()));
      if (decoded is! List) throw const FormatException('Invalid task history');
      return decoded;
    }

    List data;
    try {
      if (!source.existsSync()) {
        throw const FormatException('Missing task snapshot');
      }
      data = read(source);
    } on FormatException {
      preserveDamagedHistory();
      recoveredSnapshot = true;
      try {
        data = backup.existsSync() ? read(backup) : [];
      } on FormatException {
        data = [];
      }
    }
    final rows = data.whereType<Map<String, dynamic>>().toList();
    invalidEntries = data.length - rows.length;
    if (invalidEntries > 0) preserveDamagedHistory();
    final progress = File('${source.path}.progress');
    if (progress.existsSync()) {
      try {
        final changes = jsonDecode(utf8.decode(progress.readAsBytesSync()));
        if (changes is! Map) {
          throw const FormatException('Invalid task progress');
        }
        for (final row in rows) {
          final id = row['recordId'];
          if (id is! String) continue;
          final patch = changes[id];
          if (patch is Map<String, dynamic> && _applyPlayback(row, patch)) {
            _progress[id] = patch;
          }
        }
      } on FormatException {
        progress.copySync(
          '${progress.path}.damaged-${DateTime.now().microsecondsSinceEpoch}',
        );
        recoveredSnapshot = true;
      }
    }
    return rows;
  }

  static bool _applyPlayback(
    Map<String, dynamic> row,
    Map<String, dynamic> patch,
  ) {
    final revision = patch['playbackRevision'];
    final previous = row['playbackRevision'];
    if (revision is! int || revision <= (previous is int ? previous : 0)) {
      return false;
    }
    final position = patch['playbackPositionMs'];
    final tracks = patch['playbackTracks'];
    if (position != null && (position is! int || position < 0)) return false;
    if (tracks != null && tracks is! Map) return false;
    row['playbackRevision'] = revision;
    if (patch['playbackIdentity'] case final String identity
        when identity.isNotEmpty) {
      row['playbackIdentity'] = identity;
    }
    row.remove('playbackPositionMs');
    row.remove('playbackTracks');
    if (position != null) row['playbackPositionMs'] = position;
    if (tracks != null) row['playbackTracks'] = tracks;
    return true;
  }

  /// A checkpoint is the complete playback state of just one task. Absent
  /// fields deliberately clear the old position or track selection.
  Future<void> savePlayback(String id, Map<String, dynamic> patch) {
    if (file == null) {
      for (final row in _memory) {
        if (row['recordId'] == id) _applyPlayback(row, patch);
      }
      return Future.value();
    }
    _progress[id] = Map.of(patch);
    _progressDirty = true;
    return _schedule();
  }

  Future<void> save(List<Map<String, dynamic>> tasks) {
    if (file == null) {
      _memory = tasks.map((item) => Map<String, dynamic>.of(item)).toList();
      return Future.value();
    }
    // Every structural snapshot already includes all earlier checkpoints.
    // Later checkpoints are queued behind it, including those arriving on exit.
    _pending = tasks;
    _progress.clear();
    _progressDirty = false;
    return _schedule();
  }

  Future<void> _schedule() => _writing ??= Future.microtask(_writePending);

  Future<void> _writePending() async {
    final path = file!.path;
    try {
      while (_pending != null || _progressDirty) {
        if (_pending case final snapshot?) {
          _pending = null;
          await _saveSnapshot(path, snapshot, _preserved);
          _preserved = false;
        } else {
          _progressDirty = false;
          await _saveProgress(path, Map.of(_progress));
        }
      }
    } finally {
      _writing = null;
    }
  }

  static Future<void> _saveProgress(
    String path,
    Map<String, Map<String, dynamic>> changes,
  ) => Isolate.run(() {
    final temp = File('$path.progress.tmp');
    temp.parent.createSync(recursive: true);
    temp.writeAsStringSync(jsonEncode(changes), flush: true);
    temp.renameSync('$path.progress');
  });

  static Future<void> _saveSnapshot(
    String path,
    List<Map<String, dynamic>> snapshot,
    bool damaged,
  ) => Isolate.run(() {
    final destination = File(path);
    destination.parent.createSync(recursive: true);
    final temp = File('$path.tmp');
    temp.writeAsStringSync(jsonEncode(snapshot), flush: true);
    // Preserve unexpected damage before overwriting a running session's file.
    if (!damaged && destination.existsSync()) {
      try {
        final previous = jsonDecode(utf8.decode(destination.readAsBytesSync()));
        if (previous is! List || previous.any((item) => item is! Map)) {
          throw const FormatException('Invalid task snapshot');
        }
      } on FormatException {
        // The file may have been truncated *after* this window loaded it.
        destination.copySync(
          '$path.damaged-${DateTime.now().microsecondsSinceEpoch}',
        );
      }
    }
    // Mirror the newly serialized state, including removals and any absorbed
    // progress. A previous-generation backup could revive deleted tasks.
    final backup = temp.copySync('$path.bak.tmp');
    backup.renameSync('$path.bak');
    temp.renameSync(path);
    // If interrupted between rename and cleanup, playbackRevision prevents
    // stale sidecar entries from overwriting the newer snapshot on reload.
    final progress = File('$path.progress');
    if (progress.existsSync()) progress.deleteSync();
  });
}
