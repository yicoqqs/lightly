import 'dart:convert';
import 'dart:io';

bool isValidDownloadDirectory(String path) {
  if (path.trim().isEmpty) return false;
  if (!Platform.isWindows) return path.startsWith('/');
  return RegExp(r'^(?:[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+)').hasMatch(path);
}

class DownloadSettings {
  const DownloadSettings({
    required this.directory,
    required this.connections,
    this.httpLimitKiB = 0,
    this.taskLimit = 3,
  });

  final String directory;
  final int connections;
  final int httpLimitKiB;
  final int taskLimit;

  factory DownloadSettings.defaults() {
    final home = Platform.environment['USERPROFILE'];
    final directory = home == null
        ? Directory.current.path
        : '$home${Platform.pathSeparator}Downloads'
              '${Platform.pathSeparator}ClearDownload';
    return DownloadSettings(directory: directory, connections: 8);
  }

  factory DownloadSettings.fromJson(Map<String, dynamic> data) {
    final defaults = DownloadSettings.defaults();
    final directory = data['directory'];
    final connections = data['connections'];
    final limit = data['httpLimitKiB'];
    final taskLimit = data['taskLimit'] ?? data['httpTaskLimit'];
    return DownloadSettings(
      directory: directory is String && directory.isNotEmpty
          ? directory
          : defaults.directory,
      connections: connections is int && connections >= 1 && connections <= 32
          ? connections
          : defaults.connections,
      httpLimitKiB: limit is int && limit >= 0 && limit <= 1048576 ? limit : 0,
      taskLimit: taskLimit is int && taskLimit >= 1 && taskLimit <= 16
          ? taskLimit
          : defaults.taskLimit,
    );
  }

  Map<String, dynamic> toJson() => {
    'directory': directory,
    'connections': connections,
    'httpLimitKiB': httpLimitKiB,
    'taskLimit': taskLimit,
  };
}

class DownloadSettingsStore {
  DownloadSettingsStore(this.file);
  DownloadSettingsStore.memory() : file = null;

  final File? file;
  DownloadSettings? _memory;

  factory DownloadSettingsStore.forCurrentUser() {
    final local = Platform.environment['LOCALAPPDATA'];
    if (local == null) return DownloadSettingsStore.memory();
    return DownloadSettingsStore(
      File(
        '$local${Platform.pathSeparator}ClearDownload'
        '${Platform.pathSeparator}settings.json',
      ),
    );
  }

  DownloadSettings load() {
    if (file == null) return _memory ?? DownloadSettings.defaults();
    if (!file!.existsSync()) return DownloadSettings.defaults();
    final decoded = jsonDecode(file!.readAsStringSync());
    if (decoded is! Map) throw const FormatException('Invalid settings');
    return DownloadSettings.fromJson(Map<String, dynamic>.from(decoded));
  }

  void save(DownloadSettings settings) {
    if (file == null) {
      _memory = settings;
      return;
    }
    file!.parent.createSync(recursive: true);
    final temporary = File('${file!.path}.tmp');
    temporary.writeAsStringSync(jsonEncode(settings.toJson()), flush: true);
    temporary.renameSync(file!.path);
  }
}
