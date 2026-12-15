import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'bookmark_store.dart' show withProfileFileWriteLock;
import 'desktop_paths.dart';

enum CastCloseBehavior { ask, background, exit }

enum CastOption {
  autoOpenRemote,
  checkOnStartup,
  restoreSpeed,
  restoreVolume,
  originalResolution,
  exitAfterCast,
  preventSleep,
}

/// Local preferences only. No media URLs or device information are stored here.
class CastPreferences extends ChangeNotifier {
  CastPreferences(File file) : _file = file {
    reload();
  }

  CastPreferences.memory() : _file = null;

  static final instance = switch (desktopDataPath) {
    final path? => CastPreferences(
      File('$path${Platform.pathSeparator}cast-settings.json'),
    ),
    null => CastPreferences.memory(),
  };

  final File? _file;
  Map<String, dynamic> _data = {};

  CastCloseBehavior get closeBehavior =>
      CastCloseBehavior.values
          .where((mode) => mode.name == _data['closeBehavior'])
          .firstOrNull ??
      CastCloseBehavior.ask;

  bool enabled(CastOption option) => _data[option.name] != false;
  bool get autoOpenRemote => enabled(CastOption.autoOpenRemote);
  bool get checkOnStartup => enabled(CastOption.checkOnStartup);
  bool get restoreSpeed => enabled(CastOption.restoreSpeed);
  bool get restoreVolume => enabled(CastOption.restoreVolume);
  bool get originalResolution => enabled(CastOption.originalResolution);
  bool get exitAfterCast => enabled(CastOption.exitAfterCast);
  bool get preventSleep => enabled(CastOption.preventSleep);

  Future<void> setCloseBehavior(CastCloseBehavior value) =>
      _save('closeBehavior', value.name);

  Future<void> setEnabled(CastOption option, bool value) =>
      _save(option.name, value);

  Map<String, dynamic> _read(File file) {
    try {
      final data = jsonDecode(file.readAsStringSync());
      if (data is Map<String, dynamic>) return data;
    } on PathNotFoundException {
      // First use.
    } on FormatException {
      // Repair invalid JSON on the next successful edit.
    }
    return {};
  }

  void reload() {
    final file = _file;
    if (file == null) return;
    try {
      _apply(_read(file));
    } on FileSystemException {
      // Keep the last usable preferences if the directory is inaccessible.
    }
  }

  void _apply(Map<String, dynamic> data) {
    if (mapEquals(_data, data)) return;
    _data = data;
    notifyListeners();
  }

  Future<void> _save(String key, Object value) async {
    final file = _file;
    if (file == null) {
      _apply({..._data, key: value});
      return;
    }
    // Merge just this control so an edit in another window is preserved.
    _apply(
      withProfileFileWriteLock(file, () {
        final data = _read(file)..[key] = value;
        final temporary = File('${file.path}.$pid.tmp');
        temporary.writeAsStringSync(jsonEncode(data), flush: true);
        temporary.renameSync(file.path);
        return data;
      }),
    );
  }
}
