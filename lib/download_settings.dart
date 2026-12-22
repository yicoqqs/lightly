import 'dart:convert';
import 'dart:io';

import 'bookmark_store.dart';
import 'desktop_paths.dart';
import 'download_name_sort.dart';

bool isValidDownloadDirectory(String path) {
  if (path.trim().isEmpty) return false;
  if (!Platform.isWindows) return path.startsWith('/');
  return _windowsDirectory(path);
}

bool _windowsDirectory(String path) =>
    RegExp(r'^(?:[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+)').hasMatch(path);

enum CompletedSort {
  completionTime('按完成时间'),
  nameAscending('名称升序'),
  nameDescending('名称降序');

  const CompletedSort(this.label);
  final String label;

  int compareNames(String a, String b) => this == nameDescending
      ? compareDownloadNames(b, a)
      : compareDownloadNames(a, b);
}

typedef CompletedView = ({CompletedSort sort, bool byFolder});

enum HttpVerification {
  smart('智能校验', '本机续传时复用已核验的记录，必要时在后台校验。'),
  strict('严格校验', '续传前逐段校验已下载的内容。');

  const HttpVerification(this.label, this.description);
  final String label;
  final String description;
}

class DownloadSettings {
  static const _maxWindowsTaskConnections = 2048;
  static final maxTaskConnections = Platform.isWindows
      ? _maxWindowsTaskConnections
      : 32;
  static const taskConnectionPresets = [
    1,
    4,
    8,
    16,
    32,
    64,
    128,
    256,
    512,
    1024,
    _maxWindowsTaskConnections,
  ];

  static const maxTaskLimit = 50;

  const DownloadSettings({
    required this.directory,
    required this.connections,
    this.httpLimitKiB = 0,
    this.httpVerification = HttpVerification.smart,
    this.taskLimit = 3,
  });

  final String directory;
  final int connections;
  final int httpLimitKiB;
  final HttpVerification httpVerification;
  final int taskLimit;

  factory DownloadSettings.defaults() {
    final linuxDirectory = Platform.isLinux
        ? Platform.environment['CLEAR_DOWNLOAD_DEFAULT_DIR']
        : null;
    if (linuxDirectory != null) {
      return DownloadSettings(directory: linuxDirectory, connections: 8);
    }
    final home = Platform.environment[Platform.isMacOS ? 'HOME' : 'USERPROFILE'];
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
      httpVerification: HttpVerification.values.firstWhere(
        (mode) => mode.name == data['httpVerification'],
        orElse: () => defaults.httpVerification,
      ),
      taskLimit: taskLimit is int && taskLimit >= 1 && taskLimit <= maxTaskLimit
          ? taskLimit
          : defaults.taskLimit,
    );
  }

  Map<String, dynamic> toJson() => {
    'directory': directory,
    'connections': connections,
    'httpLimitKiB': httpLimitKiB,
    'httpVerification': httpVerification.name,
    'taskLimit': taskLimit,
  };
}

class DownloadSettingsStore {
  DownloadSettingsStore(this.file);
  DownloadSettingsStore.memory() : file = null;

  final File? file;
  DownloadSettings? _memory;
  static const _defaultCompletedView = (
    sort: CompletedSort.completionTime,
    byFolder: true,
  );
  CompletedView _memoryCompletedView = _defaultCompletedView;

  File? get _completedViewFile =>
      file == null ? null : File('${file!.parent.path}/completed-view.json');

  factory DownloadSettingsStore.forCurrentUser() {
    final local = desktopDataPath;
    if (local == null) return DownloadSettingsStore.memory();
    return DownloadSettingsStore(
      File(
        '$local${Platform.pathSeparator}settings.json',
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

  CompletedView loadCompletedView() {
    final target = _completedViewFile;
    if (target == null) return _memoryCompletedView;
    try {
      return _readCompletedView(target);
    } on FileSystemException {
      return _defaultCompletedView;
    }
  }

  CompletedView saveCompletedView({CompletedSort? sort, bool? byFolder}) {
    final target = _completedViewFile;
    return withProfileFileWriteLock(target, () {
      final saved = target == null
          ? _memoryCompletedView
          : _readCompletedView(target);
      final updated = (
        sort: sort ?? saved.sort,
        byFolder: byFolder ?? saved.byFolder,
      );
      if (target == null) {
        _memoryCompletedView = updated;
      } else if (saved != updated) {
        _write(target, {'sort': updated.sort.name, 'byFolder': updated.byFolder});
      }
      return updated;
    });
  }

  CompletedView _readCompletedView(File target) {
    final data = _readDocument(target);
    final byFolder = data['byFolder'];
    return (
      sort: CompletedSort.values.firstWhere(
        (sort) => sort.name == data['sort'],
        orElse: () => _defaultCompletedView.sort,
      ),
      byFolder: byFolder is bool ? byFolder : _defaultCompletedView.byFolder,
    );
  }

  void save(DownloadSettings settings) {
    final target = file;
    if (target == null) {
      _memory = settings;
      return;
    }
    withProfileFileWriteLock(target, () {
      _write(target, settings.toJson());
    });
  }

  Map<String, dynamic> _readDocument(File target) {
    if (!target.existsSync()) return {};
    try {
      final data = jsonDecode(target.readAsStringSync());
      return data is Map<String, dynamic> ? data : {};
    } on FormatException {
      return {};
    }
  }

  void _write(File target, Map<String, dynamic> data) {
    final temporary = File('${target.path}.tmp');
    temporary.writeAsStringSync(jsonEncode(data), flush: true);
    temporary.renameSync(target.path);
  }
}
