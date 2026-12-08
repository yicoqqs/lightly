import 'dart:convert';
import 'dart:io';

import 'bookmark_store.dart';
import 'desktop_paths.dart';

const videoPlaybackRates = [0.75, 1.0, 1.25, 1.5, 2.0];

class VideoPlaybackPreferences {
  VideoPlaybackPreferences(this.file);

  static final local = VideoPlaybackPreferences(switch (desktopDataPath) {
    final path? => File('$path/video-playback.json'),
    null => null,
  });

  final File? file;
  ({int volume, int speedIndex}) _values = (volume: 100, speedIndex: 1);

  ({int volume, int speedIndex}) load() {
    try {
      if (file case final target? when target.existsSync()) {
        if (jsonDecode(target.readAsStringSync()) case final Map fields) {
          final volume = fields['volume'];
          final speed = fields['speedIndex'];
          _values = (
            volume: volume is int && volume >= 0 && volume <= 100
                ? volume
                : 100,
            speedIndex:
                speed is int && speed >= 0 && speed < videoPlaybackRates.length
                ? speed
                : 1,
          );
        }
      }
    } on FileSystemException {
      // Keep the last available values if the local file can't be read.
    } on FormatException {
      // Ignore malformed preferences.
    }
    return _values;
  }

  void save({int? volume, int? speedIndex}) {
    try {
      withProfileFileWriteLock(file, () {
        final current = load();
        _values = (
          volume: volume ?? current.volume,
          speedIndex: speedIndex ?? current.speedIndex,
        );
        if (_values == current || file == null) return;
        final target = file!;
        final temporary = File('${target.path}.tmp');
        temporary.writeAsStringSync(
          jsonEncode({
            'volume': _values.volume,
            'speedIndex': _values.speedIndex,
          }),
        );
        temporary.renameSync(target.path);
      });
    } on FileSystemException {
      // A local write failure must not interrupt playback.
    }
  }
}
