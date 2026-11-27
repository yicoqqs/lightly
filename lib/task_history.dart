import 'dart:convert';
import 'dart:io';

import 'android_storage.dart';
import 'desktop_paths.dart';

/// Stores task metadata separately from the Rust engine's resume state.
class TaskHistoryStore {
  TaskHistoryStore(this.file, {this.recoverLegacyFiles = false});
  TaskHistoryStore.memory() : file = null, recoverLegacyFiles = false;

  final File? file;
  final bool recoverLegacyFiles;
  List<Map<String, dynamic>> _memory = [];
  List<Map<String, dynamic>>? _pending;
  Future<void>? _writing;

  factory TaskHistoryStore.forCurrentUser() {
    if (Platform.isAndroid) {
      return TaskHistoryStore(File('${AndroidStorage.files}/tasks.json'));
    }
    final local = desktopDataPath;
    if (local == null) return TaskHistoryStore.memory();
    return TaskHistoryStore(
      File(
        '$local${Platform.pathSeparator}tasks.json',
      ),
      recoverLegacyFiles: true,
    );
  }

  List<Map<String, dynamic>> load() {
    if (file == null) return _memory;
    if (!file!.existsSync()) return [];
    final decoded = jsonDecode(file!.readAsStringSync());
    if (decoded is! List) throw const FormatException('Invalid task history');
    return decoded
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<void> save(List<Map<String, dynamic>> tasks) async {
    final snapshot = tasks
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
    if (file == null) {
      _memory = snapshot;
      return;
    }
    _pending = snapshot;
    await (_writing ??= _writePending(
      file!,
    ).whenComplete(() => _writing = null));
  }

  Future<void> _writePending(File destination) async {
    while (_pending != null) {
      final snapshot = _pending!;
      _pending = null;
      await destination.parent.create(recursive: true);
      final temporary = File('${destination.path}.tmp');
      await temporary.writeAsString(jsonEncode(snapshot), flush: true);
      await temporary.rename(destination.path);
    }
  }
}
