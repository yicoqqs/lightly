import 'dart:io';

import 'download_name_sort.dart';

enum VideoPlaylistMode {
  sequential('顺序播放'),
  repeat('循环播放'),
  shuffle('随机播放');

  const VideoPlaylistMode(this.label);

  final String label;
}

typedef VideoPlaylistItem = ({String path, String name});

final _videoExtension = RegExp(
  r'\.(mp4|mkv|mov|avi|webm|m4v|wmv|flv|mpg|mpeg|ts|m2ts|mts|3gp|asf|rm|rmvb|ogv|vob|mxf|f4v|divx)$',
  caseSensitive: false,
);

bool isWindowsVideoFileName(String name) => _videoExtension.hasMatch(name);

String videoPathKey(String path) {
  final normalized = File(path).absolute.uri.normalizePath().toFilePath();
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

class VideoPlaylist {
  VideoPlaylist._(this.items, this.currentIndex);

  final List<VideoPlaylistItem> items;
  int currentIndex;
  Future<bool> Function(String path)? verifyMedia;
  VideoPlaylistMode mode = VideoPlaylistMode.sequential;
  List<int> _shuffled = const [];

  static Future<VideoPlaylist?> load(String media) async {
    final file = File(media);
    if (!file.isAbsolute) return null;
    final items = <VideoPlaylistItem>[];
    try {
      await for (final entry in file.parent.list()) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (isWindowsVideoFileName(name)) {
          items.add((path: entry.path, name: name));
        }
      }
    } on FileSystemException {
      return null;
    }
    items.sort((a, b) => compareDownloadNames(a.name, b.name));
    final currentPath = videoPathKey(file.path);
    final index = items.indexWhere(
      (item) => videoPathKey(item.path) == currentPath,
    );
    return index < 0 ? null : VideoPlaylist._(List.unmodifiable(items), index);
  }

  void setMode(VideoPlaylistMode value) {
    if (value == mode) return;
    mode = value;
    if (mode == VideoPlaylistMode.shuffle) {
      final remaining = [
        for (var index = 0; index < items.length; index++)
          if (index != currentIndex) index,
      ]..shuffle();
      _shuffled = [currentIndex, ...remaining];
    }
  }

  int? adjacent({required bool forward}) {
    if (items.length < 2) return null;
    final shuffled = mode == VideoPlaylistMode.shuffle;
    final position = shuffled ? _shuffled.indexOf(currentIndex) : currentIndex;
    final target = position + (forward ? 1 : -1);
    if (mode == VideoPlaylistMode.sequential &&
        (target < 0 || target >= items.length)) {
      return null;
    }
    final next = target % items.length;
    return shuffled ? _shuffled[next] : next;
  }

  int? get nextOnEnd =>
      adjacent(forward: true) ??
      (mode == VideoPlaylistMode.repeat ? currentIndex : null);
}
