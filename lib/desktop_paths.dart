import 'dart:io';

String? get desktopDataPath {
  final environment = Platform.environment;
  if (Platform.isMacOS) {
    final home = environment['HOME'];
    return home == null ? null : '$home/Library/Application Support/ClearDownload';
  }
  final local = environment['LOCALAPPDATA'];
  return local == null ? null : '$local${Platform.pathSeparator}ClearDownload';
}

String get ffmpegExecutable {
  final directory = File(Platform.resolvedExecutable).parent.path;
  final name = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
  final bundled = '$directory${Platform.pathSeparator}$name';
  if (File(bundled).existsSync()) return bundled;
  if (Platform.isMacOS && File('/usr/local/bin/ffmpeg').existsSync()) {
    return '/usr/local/bin/ffmpeg';
  }
  return 'ffmpeg';
}
