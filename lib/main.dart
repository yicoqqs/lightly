import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_browser_home.dart';
import 'android_storage.dart';
import 'bilibili_video.dart';
import 'bilibili_video_dialog.dart';
import 'bt_file_dialog.dart';
import 'browser_home.dart';
import 'browser_profile_reset.dart';
import 'cast_dialog.dart';
import 'cloud_session_page.dart';
import 'cloud_share.dart';
import 'native_cloud_share.dart';
import 'dlna_cast.dart';
import 'download_engine.dart';
import 'download_settings.dart';
import 'windows_video_player.dart';
import 'douyin_video.dart';
import 'douyin_video_dialog.dart';
import 'ed2k_engine.dart';
import 'github_download.dart';
import 'hls_video_dialog.dart';
import 'linux_video_player.dart' show linuxMpvPlaybackOptions;
import 'quark_login_platform.dart';
import 'quark_share.dart';
import 'quark_share_dialog.dart';
import 'xunlei_share.dart';
import 'task_folder.dart';
import 'task_history.dart';
import 'transfer_format.dart';
import 'video_download_dialog.dart';
import 'video_playlist.dart';

bool get _isDesktop => Platform.isWindows || _isUnixDesktop;
bool get _isUnixDesktop => Platform.isLinux || Platform.isMacOS;
const _linuxFiles = MethodChannel('clear_download/linux_files');

Future<void> main(List<String> args) async {
  if (Platform.isAndroid) {
    WidgetsFlutterBinding.ensureInitialized();
    await AndroidStorage.initialize();
  }
  final urlIndex = args.indexOf('--open-url');
  final videoIndex = args.indexOf('--open-video');
  runApp(
    DownloadApp(
      browserOnly: args.contains('--browser-window'),
      privateBrowser: args.contains('--private-window'),
      initialUrl: urlIndex >= 0 && urlIndex + 1 < args.length
          ? args[urlIndex + 1]
          : null,
      initialVideo: videoIndex >= 0 && videoIndex + 1 < args.length
          ? args[videoIndex + 1]
          : null,
    ),
  );
}

Future<void> _attachEd2kProcess(Process process) async {
  try {
    await const MethodChannel(
      'clear_download/ed2k_process',
    ).invokeMethod<void>('attach', process.pid);
  } on MissingPluginException {
    // Older Windows runners still support process cleanup on the next launch.
  } on PlatformException {
    // Windows can deny assignment when the child already belongs to a job.
  }
}

class DownloadApp extends StatefulWidget {
  const DownloadApp({
    super.key,
    this.browserOnly = false,
    this.privateBrowser = false,
    this.initialUrl,
    this.initialVideo,
  });
  final bool browserOnly;
  final bool privateBrowser;
  final String? initialUrl;
  final String? initialVideo;

  @override
  State<DownloadApp> createState() => _DownloadAppState();
}

class _DownloadAppState extends State<DownloadApp> {
  final _downloadsKey = GlobalKey<_DownloadHomeState>();

  ThemeData _theme() {
    const brandRed = Color(0xffb92330);
    final colors = ColorScheme.fromSeed(seedColor: brandRed).copyWith(
      primary: brandRed,
      onPrimary: Colors.white,
      primaryContainer: const Color(0xffffe6e7),
      onPrimaryContainer: const Color(0xff8f1825),
      secondary: const Color(0xffe8ac27),
      onSecondary: const Color(0xff392700),
      secondaryContainer: const Color(0xffffe8ac),
      onSecondaryContainer: const Color(0xff654300),
      surface: const Color(0xfffffcf9),
      surfaceContainerLow: const Color(0xfffff8f2),
      surfaceContainerHigh: const Color(0xfff5ebe5),
      onSurface: const Color(0xff322724),
      onSurfaceVariant: const Color(0xff6b5751),
      outlineVariant: const Color(0xffeadbd3),
    );
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: colors.outlineVariant),
    );
    final buttonShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
    );
    return ThemeData(
      useMaterial3: true,
      splashFactory: InkRipple.splashFactory,
      colorScheme: colors,
      fontFamily: Platform.isWindows ? 'Segoe UI' : null,
      fontFamilyFallback: const [
        'Microsoft YaHei UI',
        'Microsoft YaHei',
        'DengXian',
      ],
      scaffoldBackgroundColor: colors.surfaceContainerLow,
      cardTheme: CardThemeData(
        color: colors.surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: colors.outlineVariant),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: colors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        titleTextStyle: TextStyle(
          color: colors.onSurface,
          fontSize: 22,
          fontWeight: FontWeight.w500,
          fontFamily: Platform.isWindows ? 'Segoe UI' : null,
          fontFamilyFallback: const [
            'Microsoft YaHei UI',
            'Microsoft YaHei',
            'DengXian',
          ],
        ),
      ),
      inputDecorationTheme: InputDecorationThemeData(
        filled: true,
        fillColor: colors.surfaceContainerLow,
        border: border,
        enabledBorder: border,
        focusedBorder: border.copyWith(
          borderSide: BorderSide(color: colors.primary, width: 1.5),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(shape: buttonShape),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: buttonShape,
          side: BorderSide(color: colors.outlineVariant),
        ),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        linearMinHeight: 6,
        borderRadius: BorderRadius.circular(8),
        color: colors.primary,
        linearTrackColor: colors.secondaryContainer,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: colors.surface,
        indicatorColor: colors.primaryContainer,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: '轻',
    debugShowCheckedModeBanner: false,
    theme: _theme(),
    home: _isDesktop
        ? BrowserHome(
            privateBrowser: widget.privateBrowser,
            initialUrl: widget.initialUrl,
            initialVideo: widget.initialVideo,
            downloadEngine: () => _downloadsKey.currentState?.engine,
            downloads: widget.browserOnly
                ? null
                : DownloadHome(key: _downloadsKey),
            onWindowClose: () async {
              await _downloadsKey.currentState?.persistHistory();
            },
            onBrowserDownload: (url, name) async {
              final downloads = _downloadsKey.currentState;
              if (downloads == null) return;
              if (name == youtubeDownloadAction) {
                final video = youtubeVideoUrl(url);
                if (video != null) await downloads.downloadYoutube(video);
                return;
              }
              final dash = name.startsWith(dashDownloadPrefix);
              if (dash || name.startsWith(hlsDownloadPrefix)) {
                final prefix = dash ? dashDownloadPrefix : hlsDownloadPrefix;
                final metadata = name.substring(prefix.length);
                final separator = metadata.indexOf('\n');
                await downloads.promptStreamVideo(
                  Uri.parse(url),
                  Uri.parse(
                    separator < 0 ? metadata : metadata.substring(0, separator),
                  ),
                  separator < 0 ? '' : metadata.substring(separator + 1),
                  dash: dash,
                );
                return;
              }
              if (DouyinLink.parse(url) case final link? when name.isEmpty) {
                await downloads.downloadDouyin(
                  link,
                  directory: downloads.settings.directory,
                  connections: downloads.settings.connections,
                );
                return;
              }
              if (BilibiliLink.parse(url) case final link? when name.isEmpty) {
                await downloads.downloadBilibili(
                  link,
                  directory: downloads.settings.directory,
                  connections: downloads.settings.connections,
                  useBrowserSession: true,
                );
                return;
              }
              if (downloads.mounted) await downloads.newBrowserTask(url, name);
            },
          )
        : Platform.isAndroid
        ? AndroidBrowserHome(
            downloads: DownloadHome(key: _downloadsKey),
            profileDirectory: Directory(AndroidStorage.files),
            onSyncedDownloadSettings: () {
              unawaited(_downloadsKey.currentState?.reloadSyncedSettings());
            },
            onSyncedQuarkSession: () async {
              await _downloadsKey.currentState?.engine.updateAndroidQuarkSession();
            },
            onDownload: (url, filename) async {
              final downloads = _downloadsKey.currentState;
              await downloads?.newBrowserTask(url, filename);
            },
          )
        : const DownloadHome(),
  );
}

class DownloadTask {
  DownloadTask(this.source, this.kind);
  final String source;
  final String kind;
  String? gid;
  List<int>? torrentBytes;
  List<int>? torrentFileIndices;
  ({String torrent, List<int> indices})? magnetSelection;
  String state = '正在提交';
  double progress = 0;
  bool checkingLocalFiles = false;
  String speed = '';
  int downloadBytesPerSecond = 0;
  String progressDetail = '';
  String? pendingAction;
  String? _streamStatus;
  Future<void>? _streamDownload;
  String? errorMessage;
  String? filename;
  String? outputPath;
  String? downloadDirectory;
  int? cloudFolderDepth;
  int? connections;
  final speedSamples = <int>[];
  String? expectedSha256;
  String? bilibiliAudio;
  String? hlsPage;
  String? hlsTaskId;
  int? youtubeHeight;
  HlsDownloadControl? hlsControl;
  bool hlsProgressIndeterminate = false;
  int? completedAt;
  int playbackPositionMs = 0;
  VideoTrackPreference? playbackTracks;
  factory DownloadTask.fromRecord(Map<String, dynamic> record) {
    final task = DownloadTask(
      record['source'] as String? ?? '',
      record['kind'] as String? ?? '下载任务',
    );
    task.gid = record['gid'] as String?;
    task.state = record['state'] as String? ?? 'waiting';
    task.progress = (record['progress'] as num?)?.toDouble() ?? 0;
    task.progressDetail = record['progressDetail'] as String? ?? '';
    task.errorMessage = record['errorMessage'] as String?;
    // Old browser downloads have no engine task to restore.
    if (record['browserSharePage'] is String &&
        ['active', 'waiting', 'paused'].contains(task.state)) {
      task.state = 'error';
      task.progressDetail = '';
      task.errorMessage = '此分享下载任务已停止支持';
    }
    task.filename = record['filename'] as String?;
    task.outputPath = record['outputPath'] as String?;
    task.downloadDirectory = record['downloadDirectory'] as String?;
    task.cloudFolderDepth = record['cloudFolderDepth'] as int?;
    task.connections = record['connections'] as int?;
    task.expectedSha256 = record['expectedSha256'] as String?;
    task.bilibiliAudio = record['bilibiliAudio'] as String?;
    task.hlsPage = record['hlsPage'] as String?;
    task.hlsTaskId = record['hlsTaskId'] as String?;
    task.youtubeHeight = record['youtubeHeight'] as int?;
    if (task.hlsPage != null &&
        !['complete', 'error', 'paused'].contains(task.state)) {
      task.state = 'paused';
      task.progressDetail = '上次下载中断，可继续';
    }
    task.completedAt = record['completedAt'] as int?;
    final playbackPosition = record['playbackPositionMs'];
    if (playbackPosition is int && playbackPosition > 0) {
      task.playbackPositionMs = playbackPosition;
    }
    final trackRecord = record['playbackTracks'];
    if (trackRecord is Map) {
      final audio = trackRecord['audio'];
      final subtitle = trackRecord['subtitle'];
      final external = trackRecord['externalSubtitle'];
      task.playbackTracks = (
        audio: audio is int && audio > 0 ? audio : null,
        subtitle: subtitle is int && subtitle >= 0 ? subtitle : null,
        externalSubtitle: external is String && external.isNotEmpty
            ? external
            : null,
      );
    }
    if (task.isLegacyEd2k && task.state != 'complete') {
      task.state = 'error';
      task.errorMessage = 'Gopeed 已移除，重试可用 aMule 从头下载';
    }
    return task;
  }

  bool get isLegacyEd2k => gid?.startsWith('ed2k-') == true;

  Map<String, dynamic> toRecord() => {
    'source': source,
    'kind': kind,
    'gid': gid,
    'state': state,
    'progress': progress,
    'progressDetail': progressDetail,
    'errorMessage': errorMessage,
    'filename': filename,
    'outputPath': outputPath,
    'downloadDirectory': downloadDirectory,
    if (cloudFolderDepth != null) 'cloudFolderDepth': cloudFolderDepth,
    'connections': connections,
    'expectedSha256': expectedSha256,
    if (bilibiliAudio != null) 'bilibiliAudio': bilibiliAudio,
    if (hlsPage != null) 'hlsPage': hlsPage,
    if (hlsTaskId != null) 'hlsTaskId': hlsTaskId,
    if (youtubeHeight != null) 'youtubeHeight': youtubeHeight,
    'completedAt': completedAt,
    if (playbackPositionMs > 0) 'playbackPositionMs': playbackPositionMs,
    if (playbackTracks case final tracks?)
      'playbackTracks': {
        'audio': tracks.audio,
        'subtitle': tracks.subtitle,
        'externalSubtitle': tracks.externalSubtitle,
      },
    if (kind == 'ED2K') 'ed2kBackend': isLegacyEd2k ? 'gopeed' : 'amule',
  };

  String? get downloadLink {
    if (kind == 'ED2K') return source;
    final uri = Uri.tryParse(source);
    if (uri == null) return null;
    if ((uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty) {
      return source;
    }
    return uri.scheme == 'magnet' ? source : null;
  }

  bool get hasEngineTask =>
      gid?.startsWith('http-') == true ||
      gid?.startsWith('bt-') == true ||
      gid?.startsWith('amule-') == true;

  String get displayName {
    if (filename != null && filename!.isNotEmpty) return filename!;
    if (kind == '种子文件') return source;
    if (kind == '磁力链接') return '正在获取磁力资源信息';
    final uri = Uri.tryParse(source);
    final name = uri?.pathSegments.where((part) => part.isNotEmpty).lastOrNull;
    return name == null || name.isEmpty ? kind : Uri.decodeComponent(name);
  }

  String get engineLabel {
    if (kind == 'ED2K') {
      return isLegacyEd2k ? 'ED2K · Gopeed（旧任务）' : 'ED2K · aMule';
    }
    if (gid?.startsWith('http-') == true) return 'HTTP · Rust';
    if (gid?.startsWith('bt-') == true) return 'BT · Rust';
    if (gid != null) return '旧版任务';
    if (kind == '磁力链接' || kind == '磁力 / BT' || kind == '种子文件') {
      return 'BT · Rust';
    }
    return kind;
  }

  String get statusLabel {
    if (pendingAction != null) return pendingAction!;
    if (_streamStatus != null) return _streamStatus!;
    if (checkingLocalFiles && state == 'active') return '正在校验本地文件';
    if (state == 'error') {
      return errorMessage?.isNotEmpty == true ? '下载失败：$errorMessage' : '下载失败';
    }
    if (state == 'active' && progress == 0 && speed == '0 B/s') {
      if (kind == '磁力链接' || kind == '磁力 / BT' || kind == '种子文件') {
        return progressDetail.isEmpty ? '正在寻找节点或获取种子信息' : '等待节点数据';
      }
      return progressDetail.isEmpty ? '正在连接源站' : '等待源站数据';
    }
    return const {
          'active': '下载中',
          'waiting': '排队中',
          'paused': '已暂停',
          'complete': '已完成',
          'removed': '已移除',
        }[state] ??
        state;
  }

}

class DownloadHome extends StatefulWidget {
  const DownloadHome({
    super.key,
    this.downloadEngine,
    this.historyStore,
    this.settingsStore,
  });
  final DownloadEngine? downloadEngine;
  final TaskHistoryStore? historyStore;
  final DownloadSettingsStore? settingsStore;
  @override
  State<DownloadHome> createState() => _DownloadHomeState();
}

class _DownloadHomeState extends State<DownloadHome> {
  int selected = 0;
  late CompletedView _completedView = settingsStore.loadCompletedView();
  bool get completedByFolder => _completedView.byFolder;
  CompletedSort get completedSort => _completedView.sort;
  List<String> _completedFolder = const [];
  final taskSearchController = TextEditingController();
  final tasks = <DownloadTask>[];
  final batchSelection = <DownloadTask>{};
  final _selectedCompletedFolders = <String, String>{};
  bool batchMode = false;
  bool batchBusy = false;
  bool get _showTaskSelection => _isDesktop || batchMode;
  late final DownloadEngine engine =
      widget.downloadEngine ??
      DownloadEngine(onEd2kProcessStarted: _attachEd2kProcess);
  late final TaskHistoryStore history =
      widget.historyStore ?? TaskHistoryStore.forCurrentUser();
  late final DownloadSettingsStore settingsStore =
      widget.settingsStore ?? DownloadSettingsStore.forCurrentUser();
  late DownloadSettings settings;
  late final TextEditingController settingsDirectoryController;
  late final TextEditingController httpLimitController;
  int draftConnections = 8;
  late int draftTaskLimit;
  String? settingsError;
  String? httpLimitError;
  Timer? poller;
  late final AppLifecycleListener _historyLifecycle;
  bool polling = false;
  bool restoring = true;
  bool _pendingRestored = false;
  int _pendingRetryTicks = 0;
  bool historyLoaded = false;
  String? historyError;
  String? appVersion;

  @override
  void initState() {
    super.initState();
    _historyLifecycle = AppLifecycleListener(
      onExitRequested: () async {
        if (mounted) BrowserHome.saveVideoProgress(context);
        await persistHistory();
        if (Platform.isMacOS) engine.dispose();
        return AppExitResponse.exit;
      },
    );
    loadAppVersion();
    try {
      settings = settingsStore.load();
    } catch (_) {
      settings = DownloadSettings.defaults();
      settingsError = '下载设置读取失败，请重新保存设置';
    }
    settingsDirectoryController = TextEditingController(
      text: settings.directory,
    );
    draftConnections = settings.connections;
    draftTaskLimit = settings.taskLimit;
    httpLimitController = TextEditingController(
      text: '${settings.httpLimitKiB}',
    );
    browserProfileResets.addListener(_onLocalProfileReset);
    poller = Timer.periodic(const Duration(seconds: 1), (_) => refresh());
    restoreHistoryAndPending();
  }

  bool _androidBackgroundActive = false;
  bool _updatingAndroidBackground = false;

  Future<void> _syncAndroidBackground() async {
    if (!Platform.isAndroid || _updatingAndroidBackground || !mounted) return;
    final active = tasks.any(
      (task) => task.state == 'active' || task.state == 'waiting',
    );
    if (active == _androidBackgroundActive) return;
    _updatingAndroidBackground = true;
    try {
      await androidDownloads.invokeMethod<void>('setBackgroundDownload', {
        'active': active,
      });
      _androidBackgroundActive = active;
    } on PlatformException {
      // The foreground service can start the next time this activity is visible.
    } finally {
      _updatingAndroidBackground = false;
    }
  }

  void _mobileMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _exportAndroidDownload(String path) async {
    try {
      final saved = await androidDownloads.invokeMethod<bool>(
        'exportDownload',
        {'path': path},
      );
      if (saved == true) _mobileMessage('文件已保存');
    } on PlatformException {
      _mobileMessage('无法保存下载文件');
    }
  }

  Future<void> _castTaskVideo(DownloadTask task) async {
    final file = task.outputPath == null ? null : _completedVideoFile(task);
    if (file == null || !file.existsSync()) {
      _mobileMessage('找不到下载的视频');
      return;
    }
    final path = file.absolute.path;
    final historyForFile = _isDesktop ? _historyForCompletedVideo : null;
    final manager = CastManager.instance;
    var connecting = false;
    final session = await showDialog<CastSession>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, update) => PopScope(
          canPop: !connecting,
          child: AlertDialog(
            title: const Text('投屏到电视'),
            content: SizedBox(
              width: 360,
              height: 280,
              child: CastDevicePicker(
                recent: manager.lastDevice,
                onRemote: manager.session == null
                    ? null
                    : () => Navigator.pop(dialogContext, manager.session),
                onDevice: (device) async {
                  update(() => connecting = true);
                  try {
                    final playlist = _isDesktop
                        ? await VideoPlaylist.load(path)
                        : null;
                    if (!dialogContext.mounted) return null;
                    final session = await manager.start(
                      device: device,
                      media: path,
                      page: '',
                      title: task.displayName,
                      position: Duration(milliseconds: task.playbackPositionMs),
                      playlist: playlist,
                      resumePosition: historyForFile == null
                          ? null
                          : (path) => historyForFile(path)?.resumePosition() ?? 0,
                      savePosition: historyForFile == null
                          ? null
                          : (path, position) =>
                                historyForFile(path)?.onProgress(position),
                    );
                    if (dialogContext.mounted) {
                      Navigator.pop(dialogContext, session);
                    }
                    return null;
                  } catch (_) {
                    if (dialogContext.mounted) update(() => connecting = false);
                    return '无法连接设备，请检查本机和电视是否在同一局域网';
                  }
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: connecting
                    ? null
                    : () => Navigator.pop(dialogContext),
                child: const Text('关闭'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || session == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (routeContext) => Scaffold(
          appBar: AppBar(title: const Text('投屏遥控')),
          body: CastRemotePage(
            session: session,
            onStop: () async {
              await manager.stop(expected: session);
              if (routeContext.mounted) Navigator.pop(routeContext);
            },
          ),
        ),
      ),
    );
  }

  Future<void> showTaskDiagnostics(DownloadTask task) async {
    try {
      final data = await engine.status(task.gid!);
      final report = const JsonEncoder.withIndent('  ').convert({
        'capturedAt': DateTime.now().toIso8601String(),
        'status': data['status'],
        'sourceUrl': data['sourceUrl'],
        'expectedSha256': data['expectedSha256'],
        'integrityStatus': data['integrityStatus'],
        'addressSpeedStats': data['addressStats'],
        'speedUnits':
            'bytes/second; average_connection_bps = bytes / summed request durations (includes response wait); peak = observed per-request sample, not aggregate bandwidth',
        'speedBytesPerSecond': data['downloadSpeed'],
        'connections': data['configuredConnections'],
        'active': data['activeConnections'],
        'retries': data['retryCount'],
        'rangeSupported': data['rangeSupported'],
        'liveRequests': data['connectionDiagnostics'],
        'recentRequests': data['recentRequests'],
      });
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        useRootNavigator: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('HTTP 下载诊断（当前快照）'),
          content: SizedBox(
            width: 760,
            height: 460,
            child: SingleChildScrollView(child: SelectableText(report)),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: report));
                if (dialogContext.mounted) {
                  ScaffoldMessenger.of(
                    dialogContext,
                  ).showSnackBar(const SnackBar(content: Text('诊断信息已复制')));
                }
              },
              child: const Text('复制诊断信息'),
            ),
            TextButton(
              onPressed: () async {
                try {
                  final directory = Directory(
                    task.downloadDirectory ?? settings.directory,
                  );
                  await directory.create(recursive: true);
                  final file = File(
                    '${directory.path}${Platform.pathSeparator}http-diagnostics-${task.gid}-${DateTime.now().millisecondsSinceEpoch}.json',
                  );
                  await file.writeAsString(report, flush: true);
                  if (dialogContext.mounted) {
                    ScaffoldMessenger.of(
                      dialogContext,
                    ).showSnackBar(SnackBar(content: Text('已导出：${file.path}')));
                  }
                } catch (error) {
                  if (dialogContext.mounted) {
                    ScaffoldMessenger.of(
                      dialogContext,
                    ).showSnackBar(SnackBar(content: Text('导出失败：$error')));
                  }
                }
              },
              child: const Text('导出地址测速记录'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('读取诊断失败：$error')));
      }
    }
  }

  void _onLocalProfileReset() {
    final notice = browserProfileResets.value;
    final file = settingsStore.file;
    if (!mounted ||
        notice == null ||
        file == null ||
        !sameProfileDirectory(notice.directory, file.parent.path)) {
      return;
    }
    final updated = DownloadSettings.defaults();
    setState(() {
      settings = updated;
      settingsDirectoryController.text = updated.directory;
      httpLimitController.text = '${updated.httpLimitKiB}';
      draftConnections = updated.connections;
      draftTaskLimit = updated.taskLimit;
      settingsError = httpLimitError = null;
    });
    unawaited(
      engine.resetConfiguredLimits().catchError((Object _) {
        if (mounted) setState(() => settingsError = '设置已恢复默认，下载引擎限制将在下次启动时重置');
      }),
    );
  }

  Future<void> reloadSyncedSettings() async {
    if (!mounted) return;
    try {
      final updated = settingsStore.load();
      final before = settings;
      if (updated.directory == before.directory &&
          updated.connections == before.connections &&
          updated.taskLimit == before.taskLimit &&
          updated.httpLimitKiB == before.httpLimitKiB) {
        return;
      }
      setState(() {
        settings = updated;
        settingsDirectoryController.text = updated.directory;
        if (draftConnections == before.connections) {
          draftConnections = updated.connections;
        }
        if (draftTaskLimit == before.taskLimit)
          draftTaskLimit = updated.taskLimit;
        if (httpLimitController.text == '${before.httpLimitKiB}') {
          httpLimitController.text = '${updated.httpLimitKiB}';
        }
        settingsError = null;
      });
      if (before.httpLimitKiB != updated.httpLimitKiB) {
        await engine.setHttpDownloadLimit(updated.httpLimitKiB);
      }
      if (before.taskLimit != updated.taskLimit) {
        await engine.setDownloadTaskLimit(updated.taskLimit);
      }
    } catch (_) {
      if (mounted) {
        setState(() => settingsError = '无法应用同步的下载设置，请重新保存设置');
      }
    }
  }

  Future<void> changeTaskConnections(DownloadTask task, int count) async {
    setState(() => task.pendingAction = '正在调整连接...');
    try {
      await engine.changeConnections(task.gid!, count);
      if (!mounted) return;
      setState(() {
        task.connections = count;
        task.speedSamples.clear();
        task.pendingAction = null;
      });
      persistHistory();
      await refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => task.pendingAction = null);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('调整失败：$error')));
    }
  }

  Future<void> confirmRemoveTask(
    DownloadTask task, {
    required bool withFiles,
  }) => confirmRemoveTasks([task], withFiles: withFiles);

  Future<void> confirmRemoveTasks(
    List<DownloadTask> targets, {
    required bool withFiles,
    bool batch = false,
    String? folderPath,
  }) async {
    var deleteFiles = withFiles;
    final folderName = folderPath?.split('/').last;
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, updateDialog) => AlertDialog(
          title: Row(
            children: [
              Expanded(
                child: Text(
                  folderName != null
                      ? '删除“$folderName”中的 ${targets.length} 个任务？'
                      : targets.length == 1
                      ? '确定要删除吗？'
                      : '删除这 ${targets.length} 个任务？',
                ),
              ),
              IconButton(
                tooltip: '关闭',
                onPressed: () => Navigator.pop(dialogContext, false),
                icon: const Icon(Icons.close, size: 18),
              ),
            ],
          ),
          content: CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: const Text('同时删除本地文件'),
            value: deleteFiles,
            onChanged: (value) =>
                updateDialog(() => deleteFiles = value ?? false),
          ),
          actions: [
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除'),
            ),
            OutlinedButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    if (batch || folderPath != null) {
      final selectedFolders = deleteFiles && folderPath == null
          ? _foldersForBatchDelete(targets)
          : const <DownloadTask, String>{};
      await runTaskBatch(
        targets,
        (task) => removeTask(
          task,
          deleteFiles,
          selectedFolder: folderPath ?? selectedFolders[task],
        ),
      );
    } else {
      await removeTask(targets.single, deleteFiles);
    }
  }

  Future<void> removeTask(
    DownloadTask task,
    bool deleteFiles, {
    String? selectedFolder,
  }) async {
    if (!tasks.contains(task) || task.pendingAction != null) return;
    setState(() => task.pendingAction = '正在删除...');
    try {
      if (task._streamDownload case final download?) {
        task.hlsControl?.cancel();
        await download;
      }
      final paths = <String>{};
      if (deleteFiles) {
        if (task.outputPath?.isNotEmpty == true) paths.add(task.outputPath!);
        if (task.gid != null) {
          try {
            final status = await engine.status(task.gid!);
            for (final file in (status['files'] as List? ?? [])) {
              final path = (file as Map)['path'] as String?;
              if (path != null && path.isNotEmpty) paths.add(path);
            }
          } on DownloadTaskNotFound {
            // The engine already discarded this task; use recorded file paths.
          } catch (_) {
            if (paths.isEmpty) rethrow;
          }
        }
      }
      if (task.gid != null &&
          task.hasEngineTask &&
          (task.kind == 'ED2K' ||
              !['complete', 'error', 'removed'].contains(task.state))) {
        try {
          await engine.remove(task.gid!);
        } on DownloadTaskNotFound {
          // Removing an already absent task is successful.
        }
        task.state = 'removed';
      }
      final fileParents = <Directory>[];
      if (deleteFiles) {
        for (final path in paths) {
          final file = File(path);
          final resolved = file.isAbsolute
              ? file
              : File(
                  '${task.downloadDirectory ?? settings.directory}${Platform.pathSeparator}$path',
                );
          if (await resolved.exists()) await resolved.delete();
          final controlFile = File('${resolved.path}.aria2');
          if (await controlFile.exists()) await controlFile.delete();
          if (selectedFolder != null) fileParents.add(resolved.parent);
        }
      }
      await _clearHlsParts(task);
      if (deleteFiles && selectedFolder != null) {
        await removeEmptyDownloadFolders(selectedFolder, fileParents);
      }
      if (mounted) {
        setState(() {
          tasks.remove(task);
          batchSelection.remove(task);
          if (batchSelection.isEmpty) _selectedCompletedFolders.clear();
        });
      }
      persistHistory();
    } catch (error) {
      if (mounted) {
        setState(() => task.pendingAction = null);
        persistHistory();
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('删除失败，任务已保留：$error')));
      }
    }
  }

  Future<void> loadAppVersion() async {
    try {
      final metadata = await rootBundle.loadString('pubspec.yaml');
      final match = RegExp(
        r'^version:\s*([^\s+]+)',
        multiLine: true,
      ).firstMatch(metadata);
      if (mounted) setState(() => appVersion = match?.group(1) ?? '未知');
    } catch (_) {
      if (mounted) setState(() => appVersion = '未知');
    }
  }

  Future<void> restoreHistoryAndPending() async {
    final hadHistory = history.file?.existsSync() == true;
    try {
      for (final record in history.load()) {
        tasks.add(DownloadTask.fromRecord(record));
      }
      historyLoaded = true;
      if (mounted) setState(() {});
    } catch (_) {
      historyError = '任务历史读取失败，请检查本地数据文件';
      if (mounted) setState(() {});
    }
    _pendingRestored = await restorePending();
    if (!hadHistory && historyLoaded && history.recoverLegacyFiles) {
      try {
        recoverExistingFiles();
      } catch (_) {
        historyError = '已有文件扫描失败，任务历史仍可正常使用';
      }
    }
    restoring = false;
    if (historyLoaded) persistHistory();
    await refresh();
  }

  void recoverExistingFiles() {
    if (!Platform.isWindows) return;
    final home = Platform.environment['USERPROFILE'];
    if (home == null) return;
    final directory = Directory(
      '$home${Platform.pathSeparator}Downloads'
      '${Platform.pathSeparator}ClearDownload',
    );
    if (!directory.existsSync()) return;
    for (final entry in directory.listSync(followLinks: false)) {
      if (entry is! File || entry.path.endsWith('.aria2')) continue;
      if (File('${entry.path}.aria2').existsSync()) continue;
      if (tasks.any((task) => task.outputPath == entry.path)) continue;
      final size = entry.lengthSync();
      tasks.add(
        DownloadTask(entry.path, '已有文件')
          ..state = 'complete'
          ..progress = 1
          ..progressDetail =
              '${formatTransferBytes(size)} / ${formatTransferBytes(size)} · 100.0%'
          ..filename = entry.uri.pathSegments.last
          ..outputPath = entry.path,
      );
    }
    if (mounted) setState(() {});
  }

  Future<void> persistHistory() async {
    if (!historyLoaded) return;
    try {
      await history.save(tasks.map((task) => task.toRecord()).toList());
      if (mounted && historyError == '任务历史保存失败，请检查本地数据目录') {
        setState(() => historyError = null);
      }
    } catch (_) {
      historyError = '任务历史保存失败，请检查本地数据目录';
      if (mounted) setState(() {});
    }
  }

  Future<bool> restorePending() async {
    if (!_isDesktop && !Platform.isAndroid && widget.downloadEngine == null) {
      return true;
    }
    try {
      await engine.setDownloadTaskLimit(settings.taskLimit);
      await engine.ensureReady();
      if (settings.httpLimitKiB > 0) {
        await engine.setHttpDownloadLimit(settings.httpLimitKiB);
      }
      final knownIds = tasks.map((task) => task.gid).toSet();
      final pending = await engine.pending();
      if (!mounted) return true;
      for (final item in pending) {
        final gid = item['gid'] as String?;
        if (gid == null) continue;
        final existing = tasks.where((task) => task.gid == gid).firstOrNull;
        if (existing != null) {
          if (restoring && existing.pendingAction == null) {
            existing.state = '${item['status']}';
            existing.downloadDirectory ??= item['dir'] as String?;
          }
          continue;
        }
        // A task removed or replaced while the query was running stays gone.
        if (knownIds.contains(gid)) continue;
        final files = item['files'] as List?;
        final first = files?.isNotEmpty == true ? files!.first as Map : null;
        final uris = first?['uris'] as List?;
        final source =
            item['source'] is String && (item['source'] as String).isNotEmpty
            ? item['source'] as String
            : uris?.isNotEmpty == true
            ? '${(uris!.first as Map)['uri']}'
            : '${first?['path'] ?? gid}';
        final kind = item['bittorrent'] != null
            ? '磁力 / BT'
            : switch (item['provider']) {
                'quark' => CloudPlatform.quark.label,
                'uc' => CloudPlatform.uc.label,
                'lanzou' => CloudPlatform.lanzou.label,
                'baidu' => '百度网盘',
                'douyin' => '抖音视频',
                'bilibili' => 'B 站视频',
                _ => 'HTTP 文件',
              };
        tasks.add(
          DownloadTask(source, kind)
            ..gid = gid
            ..state = '${item['status']}'
            ..downloadDirectory = item['dir'] as String?
            ..outputPath = first?['path'] as String?,
        );
      }
      setState(() {});
      return true;
    } catch (_) {
      _pendingRetryTicks = 5;
      return false;
    }
  }

  Future<void> refresh() async {
    if (polling || restoring) return;
    polling = true;
    var historyChanged = false;
    var displayChanged = false;
    try {
      if (!_pendingRestored && _pendingRetryTicks-- <= 0) {
        _pendingRestored = await restorePending();
        if (!mounted) return;
        if (_pendingRestored) await persistHistory();
      }
      Future<void> refreshTask(DownloadTask task) async {
        if (task.pendingAction != null ||
            task.gid == null ||
            task.state == 'complete' ||
            task.state == 'error') {
          return;
        }
        if (!task.hasEngineTask) {
          task.state = 'error';
          task.errorMessage = task.kind == '种子文件'
              ? '旧版种子任务请重新选择 .torrent 文件'
              : '旧版任务请点击重试，使用 Rust 引擎重新下载';
          historyChanged = true;
          displayChanged = true;
          return;
        }
        final before = (
          task.gid,
          task.state,
          task.filename,
          task.outputPath,
          task.downloadDirectory,
          task.errorMessage,
        );
        final displayBefore = (
          task.progress,
          task.progressDetail,
          task.checkingLocalFiles,
          task.speed,
          task.downloadBytesPerSecond,
          task.connections,
        );
        try {
          final originalId = task.gid!;
          var data = await engine.status(originalId);
          if (!mounted ||
              !tasks.contains(task) ||
              task.pendingAction != null ||
              task.gid != originalId) {
            return;
          }
          final directory = data['dir'];
          final followed = data['followedBy'] as List?;
          if (followed != null && followed.isNotEmpty) {
            final nextId = followed.first as String;
            data = await engine.status(nextId);
            if (!mounted ||
                !tasks.contains(task) ||
                task.pendingAction != null ||
                task.gid != originalId) {
              return;
            }
            task.gid = nextId;
          }
          if (directory is String && directory.isNotEmpty) {
            task.downloadDirectory = directory;
          }
          final files = data['files'] as List?;
          final bt = data['bittorrent'] as Map?;
          final info = bt?['info'] as Map?;
          if (info?['name'] is String) task.filename = info!['name'] as String;
          if (files != null && files.isNotEmpty) {
            final path = '${files.first['path']}';
            if (path.isNotEmpty) {
              task.outputPath = path;
              task.filename ??= path.replaceAll('\\', '/').split('/').last;
            }
          }
          final total = int.tryParse('${data['totalLength']}') ?? 0;
          final done = int.tryParse('${data['completedLength']}') ?? 0;
          task.checkingLocalFiles = data['checkingLocalFiles'] == true;
          if (task.checkingLocalFiles) {
            final checked = int.tryParse('${data['checkedLength']}') ?? 0;
            task.progressDetail = total > 0 && data['status'] == 'active'
                ? '校验进度 ${(checked / total * 100).clamp(0, 100).toStringAsFixed(1)}%'
                : '';
          } else {
            task.progress = total > 0
                ? (done / total).clamp(0.0, 1.0).toDouble()
                : 0;
            task.progressDetail = total > 0
                ? '${formatTransferBytes(done)} / ${formatTransferBytes(total)} · ${(task.progress * 100).toStringAsFixed(1)}%'
                : done > 0
                ? '已下载 ${formatTransferBytes(done)}'
                : '';
          }
          if (bt != null &&
              !task.checkingLocalFiles &&
              total > 0 &&
              data['status'] == 'active') {
            final connected = int.tryParse('${data['peersConnected']}') ?? 0;
            final seen = int.tryParse('${data['peersSeen']}') ?? 0;
            task.progressDetail =
                '已下载 ${task.progressDetail} · 已连接 $connected / 已发现 $seen 节点';
            if (data['receivedBytes'] case final int received) {
              task.progressDetail += ' · 本轮接收 ${formatTransferBytes(received)}';
            }
            if (data['peersReceiving'] case final int receiving) {
              task.progressDetail += ' · 近 10 秒供数 $receiving 个节点';
            }
            if (data['pieceCoverage'] case {
              'covered': final int covered,
              'missing': final int missing,
            } when missing > 0) {
              task.progressDetail += ' · 已连接节点覆盖剩余分片 $covered/$missing';
            }
            if (data['lastReceivedSeconds'] case final int seconds
                when seconds >= 10) {
              task.progressDetail += ' · ${seconds}s 未收到数据';
            }
          }
          task.state = '${data['status']}';
          if (task.state == 'complete') {
            task.completedAt ??= DateTime.now().millisecondsSinceEpoch;
            batchSelection.remove(task);
          }
          task.errorMessage = task.state == 'error'
              ? '${data['errorMessage'] ?? ''}'
              : null;
          if (data['configuredConnections'] is int) {
            task.connections = data['configuredConnections'] as int;
          }
          if (data['activeConnections'] != null) {
            final active = data['activeConnections'];
            final configured = data['configuredConnections'];
            final retries = data['retryCount'];
            final mode = data['rangeSupported'] == true ? '分段' : '单连接';
            task.progressDetail +=
                ' · $mode · 连接 $active/$configured · 重试 $retries';
          }
          final integrity = data['integrityStatus'] as String? ?? '';
          if (integrity.isNotEmpty) task.progressDetail += ' · $integrity';
          final bytes = int.tryParse('${data['downloadSpeed']}') ?? 0;
          if (task.gid!.startsWith('http-')) {
            if (task.state == 'active') {
              task.speedSamples.add(bytes);
              if (task.speedSamples.length > 30) task.speedSamples.removeAt(0);
              final average =
                  task.speedSamples.reduce((a, b) => a + b) ~/
                  task.speedSamples.length;
              task.progressDetail +=
                  ' · 近${task.speedSamples.length}次均速 ${formatTransferBytes(average)}/s';
            } else {
              task.speedSamples.clear();
            }
          }
          task.speed = task.state == 'active' && !task.checkingLocalFiles
              ? '${formatTransferBytes(bytes)}/s'
              : '';
          task.downloadBytesPerSecond = bytes;
        } on DownloadTaskNotFound {
          if (!mounted ||
              !tasks.contains(task) ||
              task.pendingAction != null ||
              task.gid != before.$1) {
            return;
          }
          if (task.kind == 'ED2K') {
            task.gid = null;
            task.state = 'error';
            task.errorMessage = 'ED2K 引擎中找不到此任务，请重试';
          } else {
            task.state = '连接中断';
          }
        } catch (_) {
          if (!mounted ||
              !tasks.contains(task) ||
              task.pendingAction != null ||
              task.gid != before.$1) {
            return;
          }
          task.state = '连接中断';
        }
        if (task.state == '连接中断' || task.state == 'error') {
          task.speed = '';
          task.downloadBytesPerSecond = 0;
        }
        displayChanged |=
            displayBefore !=
            (
              task.progress,
              task.progressDetail,
              task.checkingLocalFiles,
              task.speed,
              task.downloadBytesPerSecond,
              task.connections,
            );
        if (before !=
            (
              task.gid,
              task.state,
              task.filename,
              task.outputPath,
              task.downloadDirectory,
              task.errorMessage,
            )) {
          historyChanged = true;
        }
      }

      final pending = List<DownloadTask>.of(tasks).iterator;
      Future<void> refreshNext() async {
        while (mounted && pending.moveNext()) {
          await refreshTask(pending.current);
        }
      }

      await Future.wait(List.generate(4, (_) => refreshNext()));
      if (historyChanged) persistHistory();
      if (mounted && (historyChanged || displayChanged)) setState(() {});
    } finally {
      polling = false;
      unawaited(_syncAndroidBackground());
    }
  }

  @override
  void dispose() {
    browserProfileResets.removeListener(_onLocalProfileReset);
    _historyLifecycle.dispose();
    poller?.cancel();
    settingsDirectoryController.dispose();
    httpLimitController.dispose();
    taskSearchController.dispose();
    if (Platform.isAndroid) {
      if (_androidBackgroundActive) {
        unawaited(
          androidDownloads
              .invokeMethod<void>('setBackgroundDownload', {'active': false})
              .catchError((Object _) {}),
        );
      }
    }
    engine.dispose();
    super.dispose();
  }

  Future<void> submit(
    DownloadTask task, {
    ({QuarkShareSession? session, QuarkShareEntry file, List<String> folders})?
    quark,
  }) async {
    task.downloadDirectory ??= settings.directory;
    task.connections ??= settings.connections;
    if ((!_isDesktop && !Platform.isAndroid) ||
        (!Platform.isWindows && !Platform.isMacOS && task.kind == 'ED2K')) {
      task.state = '当前平台下载引擎尚未接入';
      persistHistory();
      if (mounted) setState(() {});
      return;
    }
    final cloudShare = CloudShare.parse(task.source);
    if (quark == null && (cloudShare != null || task.kind == '夸克网盘')) {
      task.state = '${cloudShare?.platform.label ?? task.kind}分享下载尚未接入';
    } else {
      try {
        if (!isValidDownloadDirectory(task.downloadDirectory!)) {
          throw StateError('下载目录必须是绝对路径');
        }
        final destination = Directory(task.downloadDirectory!);
        if (!destination.existsSync()) {
          await destination.create(recursive: true);
        }
        final folders = quark?.folders;
        if (folders != null && folders.isNotEmpty) {
          task.downloadDirectory = (await createDownloadSubdirectory(
            destination,
            folders,
          )).path;
          task.cloudFolderDepth = folders.length;
        }
        if (task.kind != 'ED2K') await engine.ensureReady();
        if (task.kind == 'ED2K') {
          final replacingLegacyTask = task.isLegacyEd2k;
          task.gid = await engine.addAmuleEd2k(
            task.source,
            directory: task.downloadDirectory!,
          );
          task.errorMessage = null;
          if (replacingLegacyTask) {
            task.progress = 0;
            task.progressDetail = '';
            task.outputPath = null;
          }
        } else if (quark != null) {
          final provider = cloudShare?.platform;
          task.gid = provider?.hasNativeSharePreview == true
              ? await engine.addCloudShareFile(
                  task.source,
                  directory: task.downloadDirectory!,
                  connections: task.connections!,
                  passcode: quark.session!.token,
                  file: quark.file,
                )
              : await engine.addQuarkFile(
                  task.source,
                  directory: task.downloadDirectory!,
                  connections: task.connections!,
                  session: quark.session,
                  file: quark.file,
                );
        } else if (task.kind == '抖音视频') {
          task.gid = await engine.addDouyinVideo(
            task.source,
            directory: task.downloadDirectory!,
            connections: task.connections!,
            title: task.filename ?? '抖音视频',
          );
        } else if (task.kind == 'B 站视频') {
          task.gid = await engine.addBilibiliVideo(
            task.source,
            directory: task.downloadDirectory!,
            connections: task.connections!,
            title: task.filename ?? 'B 站视频',
            audio: task.bilibiliAudio,
          );
        } else if (Uri.tryParse(task.source)?.scheme == 'magnet') {
          final selection =
              task.magnetSelection ?? await selectMagnetFiles(task.source);
          if (selection == null) return;
          task.gid = await engine.addSelectedMagnet(
            task.source,
            directory: task.downloadDirectory!,
            torrent: selection.torrent,
            fileIndices: selection.indices,
          );
          task.magnetSelection = null;
        } else {
          task.gid = task.torrentBytes == null
              ? await engine.add(
                  resolveGitHubDownload(task.source),
                  directory: task.downloadDirectory,
                  connections: task.connections!,
                  sha256: task.expectedSha256,
                  filename: task.filename,
                )
              : await engine.addTorrent(
                  task.torrentBytes!,
                  directory: task.downloadDirectory,
                  fileIndices: task.torrentFileIndices,
                );
        }
        task.torrentBytes = null;
        task.torrentFileIndices = null;
        task.state = 'waiting';
        unawaited(_syncAndroidBackground());
      } catch (error) {
        if (task.kind == 'ED2K') {
          task.state = 'error';
          task.errorMessage = error is StateError
              ? error.message.toString()
              : '无法创建 ED2K 下载任务';
        } else {
          task.state = error is StateError
              ? error.message.toString()
              : error is FileSystemException
              ? '无法创建下载目录：${task.downloadDirectory}'
              : '下载引擎启动失败，请检查程序目录中的引擎文件';
        }
      }
    }
    persistHistory();
    if (mounted) setState(() {});
  }

  bool showsTaskPlayback(DownloadTask task) {
    final name =
        task.outputPath ??
        task.filename ??
        Uri.tryParse(task.source)?.path ??
        '';
    final isVideo = _isDesktop
        ? isWindowsVideoFileName(name)
        : RegExp(
            r'\.(mp4|m4v|mkv|webm|mov|ts|avi)$',
            caseSensitive: false,
          ).hasMatch(name);
    return (_isDesktop || Platform.isAndroid) &&
        isVideo &&
        ((task.state == 'complete' && task.outputPath != null) ||
            (task.gid?.startsWith('http-') == true &&
                task.bilibiliAudio == null));
  }

  final _startingPlayback = <DownloadTask>{};

  File _completedVideoFile(DownloadTask task) {
    final file = File(task.outputPath!);
    return file.isAbsolute
        ? file
        : File(
            '${task.downloadDirectory ?? settings.directory}${Platform.pathSeparator}${file.path}',
          );
  }

  VideoPlaybackHistory _videoHistory(
    DownloadTask task, {
    bool startOver = false,
  }) => (
    resumePosition: () => startOver ? 0 : task.playbackPositionMs,
    savedTracks: () => task.playbackTracks,
    onTracks: (tracks) {
      if (!tasks.contains(task) || task.playbackTracks == tracks) return;
      task.playbackTracks = tracks;
      unawaited(persistHistory());
    },
    onProgress: (position) {
      if (!tasks.contains(task) || task.playbackPositionMs == position) return;
      task.playbackPositionMs = position;
      unawaited(persistHistory());
    },
  );

  VideoPlaybackHistory? _historyForCompletedVideo(String path) {
    final key = videoPathKey(path);
    for (final task in tasks) {
      if (task.state == 'complete' &&
          task.outputPath != null &&
          videoPathKey(_completedVideoFile(task).path) == key) {
        return _videoHistory(task);
      }
    }
    return null;
  }

  Future<void> playTask(
    DownloadTask task, {
    bool Function()? stillRequested,
    bool startOver = false,
  }) async {
    bool canContinue() =>
        mounted && tasks.contains(task) && (stillRequested?.call() ?? true);
    if (!canContinue() ||
        task.pendingAction != null ||
        !_startingPlayback.add(task)) {
      return;
    }
    setState(() {});
    try {
      if (task.state == 'paused' || task.state == 'error') {
        await toggleTask(task);
      }
      DateTime? activeSince;
      while (canContinue()) {
        if (task.state == 'complete') break;
        if (task.state == 'active') {
          activeSince ??= DateTime.now();
          final status = await engine.status(task.gid!);
          if ((int.tryParse('${status['totalLength']}') ?? 0) > 0 ||
              DateTime.now().difference(activeSince) >=
                  const Duration(seconds: 15)) {
            break;
          }
        } else if (task.state != 'waiting') {
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      if (!canContinue()) return;
      final completed = task.state == 'complete';
      final media = completed
          ? (_isDesktop
                ? _completedVideoFile(task).absolute.path
                : task.outputPath!)
          : (await engine.previewUri(task.gid!)).toString();
      if (!mounted || !canContinue()) return;
      final title = task.filename ?? '视频播放';
      if (Platform.isMacOS) {
        final position = await _linuxFiles.invokeMethod<int>('playMedia', {
          'source': media,
          'title': title,
          'positionMs': startOver ? 0 : task.playbackPositionMs,
        });
        if (position != null && canContinue()) {
          task.playbackPositionMs = position;
          await persistHistory();
        }
        return;
      }
      if (Platform.isAndroid) {
        final position = await androidDownloads.invokeMethod<int>('playMedia', {
          'source': media,
          'title': title,
          'positionMs': startOver ? 0 : task.playbackPositionMs,
        });
        if (position != null && canContinue()) {
          task.playbackPositionMs = position;
          await persistHistory();
        }
        return;
      }
      if (_isDesktop &&
          await BrowserHome.openVideoTab(
            context,
            media,
            title,
            history: _videoHistory(task, startOver: startOver),
            historyForFile: completed ? _historyForCompletedVideo : null,
            stillRequested: canContinue,
            onRetry: (stillCurrent, fromStart) => playTask(
              task,
              stillRequested: stillCurrent,
              startOver: fromStart,
            ),
          )) {
        return;
      }
      if (!canContinue()) return;
      if (Platform.isWindows && WindowsVideoPlayer.open(media, title)) return;
      final separator = Platform.pathSeparator;
      final playerName = Platform.isLinux ? 'mpv' : 'mpv.exe';
      final bundled = File(
        '${File(Platform.resolvedExecutable).parent.path}$separator$playerName',
      );
      final executable = await bundled.exists() ? bundled.path : playerName;
      await Process.start(executable, [
        '--no-config',
        if (Platform.isLinux) ...linuxMpvPlaybackOptions else '--hwdec=auto-safe',
        '--network-timeout=60',
        '--title=$title',
        if (Platform.isLinux && !startOver && task.playbackPositionMs > 0)
          '--start=${task.playbackPositionMs / 1000}',
        '--',
        media,
      ], mode: ProcessStartMode.detached);
    } on ProcessException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('找不到 mpv，请安装后重试'),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('无法开始播放：$error')));
      }
    } finally {
      _startingPlayback.remove(task);
      if (mounted) setState(() {});
    }
  }

  Future<void> openTaskFolder(DownloadTask task) async {
    try {
      if (Platform.isAndroid) {
        await androidDownloads.invokeMethod<void>('openDownload', {
          'path': task.outputPath,
        });
        return;
      }
      await revealTaskInExplorer(
        downloadDirectory: task.downloadDirectory ?? settings.directory,
        outputPath: task.outputPath,
        gid: task.state == 'complete' ? null : task.gid,
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(Platform.isAndroid ? '无法打开下载文件' : '无法打开下载目录')),
        );
      }
    }
  }

  Future<void> copyTaskLink(DownloadTask task) async {
    final link = task.downloadLink;
    if (link == null) return;
    try {
      await Clipboard.setData(ClipboardData(text: link));
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('下载链接已复制')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('复制下载链接失败')));
      }
    }
  }

  Future<String?> browseDownloadDirectory(String initial) async {
    if (_isUnixDesktop) {
      return _linuxFiles.invokeMethod<String>('folder', initial);
    }
    if (!Platform.isWindows) return null;
    const picker =
        r"Add-Type -AssemblyName System.Windows.Forms; $dialog = New-Object System.Windows.Forms.FolderBrowserDialog; $dialog.Description = '选择下载目录'; $dialog.ShowNewFolderButton = $true; if (Test-Path -LiteralPath $env:CLEAR_DOWNLOAD_INITIAL_DIR) { $dialog.SelectedPath = $env:CLEAR_DOWNLOAD_INITIAL_DIR }; if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { [Console]::Out.Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dialog.SelectedPath))) }";
    final result = await Process.run(
      'powershell.exe',
      ['-NoProfile', '-STA', '-Command', picker],
      environment: {'CLEAR_DOWNLOAD_INITIAL_DIR': initial},
    );
    if (result.exitCode != 0) throw StateError('无法打开目录选择器');
    final encoded = (result.stdout as String).trim();
    return encoded.isEmpty ? null : utf8.decode(base64Decode(encoded));
  }

  Future<void> saveDownloadSettings() async {
    final directory = settingsDirectoryController.text.trim();
    final limit = int.tryParse(httpLimitController.text.trim());
    if (limit == null || limit < 0 || limit > 1048576) {
      setState(() => httpLimitError = '请输入 0 到 1048576 之间的整数');
      return;
    }
    if (!isValidDownloadDirectory(directory)) {
      setState(() => settingsError = '请输入完整的下载目录路径');
      return;
    }
    try {
      final destination = Directory(directory);
      if (!destination.existsSync()) {
        await destination.create(recursive: true);
      }
      final updated = DownloadSettings(
        directory: directory,
        connections: draftConnections,
        httpLimitKiB: limit,
        taskLimit: draftTaskLimit,
      );
      if ((_isDesktop || Platform.isAndroid) &&
          updated.httpLimitKiB != settings.httpLimitKiB) {
        await engine.setHttpDownloadLimit(updated.httpLimitKiB);
      }
      if ((_isDesktop || Platform.isAndroid) &&
          updated.taskLimit != settings.taskLimit) {
        await engine.setDownloadTaskLimit(updated.taskLimit);
      }
      settingsStore.save(updated);
      if (mounted) {
        setState(() {
          settings = updated;
          settingsError = null;
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('下载设置已保存')));
      }
    } catch (error) {
      if (mounted) setState(() => settingsError = '无法保存下载设置：$error');
    }
  }

  Widget buildSettingsPanel() => SingleChildScrollView(
    child: Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640),
        child: Card(
          elevation: 0,
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (Platform.isWindows || Platform.isAndroid || Platform.isMacOS) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.manage_accounts_outlined),
                    title: const Text('网盘登录会话'),
                    subtitle: const Text('管理夸克和 UC 网盘的登录会话'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => CloudSessionPage(
                          quark: QuarkLoginPlatform(engine),
                        ),
                      ),
                    ),
                  ),
                  const Divider(height: 32),
                ],
                const Text(
                  '默认下载目录',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                Text(
                  Platform.isAndroid
                      ? '下载保存在应用目录。已完成的文件可以另存到手机。'
                      : '新建下载时会再次显示目录，也可以为单个任务修改。',
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: settingsDirectoryController,
                  readOnly: Platform.isAndroid,
                  decoration: InputDecoration(
                    labelText: '下载目录',
                    errorText: settingsError,
                  ),
                ),
                const SizedBox(height: 12),
                if (!Platform.isAndroid)
                  OutlinedButton.icon(
                    onPressed: () async {
                      try {
                        final chosen = await browseDownloadDirectory(
                          settingsDirectoryController.text.trim(),
                        );
                        if (chosen != null && mounted) {
                          setState(
                            () => settingsDirectoryController.text = chosen,
                          );
                        }
                      } catch (_) {
                        if (mounted) {
                          setState(() => settingsError = '无法打开目录选择器');
                        }
                      }
                    },
                    icon: const Icon(Icons.folder_open_outlined),
                    label: const Text('选择文件夹'),
                  ),
                const SizedBox(height: 28),
                Text(
                  'HTTP 下载连接数：$draftConnections',
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Slider(
                  value: draftConnections.toDouble(),
                  min: 1,
                  max: 32,
                  divisions: 31,
                  label: '$draftConnections',
                  onChanged: (value) =>
                      setState(() => draftConnections = value.round()),
                ),
                Wrap(
                  spacing: 8,
                  children: [8, 16, 32]
                      .map(
                        (count) => ChoiceChip(
                          label: Text('$count 个连接'),
                          selected: draftConnections == count,
                          onSelected: (_) =>
                              setState(() => draftConnections = count),
                        ),
                      )
                      .toList(),
                ),
                const SizedBox(height: 12),
                Text(
                  '连接数用于之后新建的任务。HTTP 并发取决于服务器是否支持分段，'
                  'HLS 同时下载最多 $hlsMaxConnections 个分片。',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: httpLimitController,
                  keyboardType: TextInputType.number,
                  onChanged: (_) {
                    if (httpLimitError != null) {
                      setState(() => httpLimitError = null);
                    }
                  },
                  decoration: InputDecoration(
                    labelText: '全局 HTTP 限速（KiB/s）',
                    helperText: '所有 HTTP 任务共享，0 表示不限速。',
                    errorText: httpLimitError,
                  ),
                ),
                const SizedBox(height: 24),
                DropdownButtonFormField<int>(
                  initialValue: draftTaskLimit,
                  decoration: const InputDecoration(
                    labelText: '最大同时下载任务数',
                    helperText: 'HTTP、磁力链接和种子任务共享队列。',
                  ),
                  items: List.generate(
                    16,
                    (index) => DropdownMenuItem(
                      value: index + 1,
                      child: Text('${index + 1} 个任务'),
                    ),
                  ),
                  onChanged: (value) {
                    if (value != null) setState(() => draftTaskLimit = value);
                  },
                ),
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: saveDownloadSettings,
                  icon: const Icon(Icons.save_outlined),
                  label: const Text('保存设置'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  final titles = ['下载任务', '已完成', '下载设置'];

  Future<String?> confirmDownloadDirectory() async {
    if (Platform.isAndroid) return settings.directory;
    final directoryController = TextEditingController(text: settings.directory);
    String? directoryError;
    return showDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, update) => AlertDialog(
          scrollable: true,
          title: const Text('确认下载目录'),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('选择本次下载的保存位置。'),
                const SizedBox(height: 16),
                TextField(
                  controller: directoryController,
                  maxLines: 2,
                  decoration: InputDecoration(
                    labelText: '本次下载目录',
                    errorText: directoryError,
                  ),
                ),
                const SizedBox(height: 8),
                TextButton.icon(
                  onPressed: () async {
                    try {
                      final chosen = await browseDownloadDirectory(
                        directoryController.text.trim(),
                      );
                      if (chosen != null && dialogContext.mounted) {
                        update(() => directoryController.text = chosen);
                      }
                    } catch (_) {
                      if (dialogContext.mounted) {
                        update(() => directoryError = '无法打开目录选择器');
                      }
                    }
                  },
                  icon: const Icon(Icons.folder_open_outlined),
                  label: const Text('更改目录'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final directory = directoryController.text.trim();
                if (!isValidDownloadDirectory(directory)) {
                  update(() => directoryError = '请输入完整的下载目录路径');
                  return;
                }
                Navigator.pop(dialogContext, directory);
              },
              child: const Text('开始下载'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> pickTorrent() async {
    try {
      final String name;
      final List<int> bytes;
      if (Platform.isAndroid) {
        final chosen = await androidDownloads.invokeMapMethod<String, Object>(
          'pickTorrent',
        );
        if (chosen == null || !mounted) return;
        name = chosen['name'] as String;
        bytes = chosen['bytes'] as List<int>;
      } else {
        final String? path;
        if (_isUnixDesktop) {
          path = await _linuxFiles.invokeMethod<String>('torrent');
        } else if (Platform.isWindows) {
          const picker =
            r"Add-Type -AssemblyName System.Windows.Forms; $dialog = New-Object System.Windows.Forms.OpenFileDialog; $dialog.Filter = 'Torrent files (*.torrent)|*.torrent'; if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { [Console]::Out.Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dialog.FileName))) }";
          final chosen = await Process.run('powershell.exe', [
            '-NoProfile',
            '-STA',
            '-Command',
            picker,
          ]);
          if (chosen.exitCode != 0) throw StateError('无法打开文件选择器');
          final encoded = (chosen.stdout as String).trim();
          path = encoded.isEmpty ? null : utf8.decode(base64Decode(encoded));
        } else {
          throw StateError('当前平台不支持选择种子文件');
        }
        if (path == null || !mounted) return;
        final file = File(path);
        name = file.uri.pathSegments.last;
        bytes = await file.readAsBytes();
      }
      if (!mounted) return;
      final directory = await confirmDownloadDirectory();
      if (directory == null || !mounted) return;
      final selection = await selectBtFiles(
        engine.inspectTorrent(bytes),
        title: '选择种子文件中的内容',
        loading: '正在读取种子文件…',
      );
      if (selection == null || !mounted) return;
      final task = DownloadTask(name, '种子文件')
        ..torrentBytes = bytes
        ..torrentFileIndices = selection.indices
        ..downloadDirectory = directory
        ..connections = settings.connections;
      setState(() {
        tasks.add(task);
        selected = 0;
      });
      persistHistory();
      await submit(task);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法读取种子文件')));
      }
    }
  }

  Future<void> downloadDouyin(
    DouyinLink link, {
    String? directory,
    int? connections,
  }) async {
    final video = await showDialog<VideoSelection>(
      context: context,
      useRootNavigator: false,
      builder: (_) => DouyinVideoDialog(link: link),
    );
    if (!mounted || video == null) return;
    final download = DownloadTask(video.url.toString(), '抖音视频')
      ..filename = video.title
      ..downloadDirectory = directory
      ..connections = connections;
    setState(() {
      tasks.add(download);
      selected = 0;
    });
    persistHistory();
    await submit(download);
  }

  Future<void> downloadBilibili(
    BilibiliLink link, {
    String? directory,
    int? connections,
    bool useBrowserSession = false,
  }) async {
    final selection = await showDialog<VideoSelection>(
      context: context,
      useRootNavigator: false,
      builder: (_) => BilibiliVideoDialog(
        link: link,
        engine: engine,
        useBrowserSession: useBrowserSession,
      ),
    );
    if (!mounted || selection == null) return;
    final download = DownloadTask(selection.url.toString(), 'B 站视频')
      ..filename = selection.title
      ..bilibiliAudio = selection.audioUrl?.toString()
      ..downloadDirectory = directory
      ..connections = connections;
    setState(() {
      tasks.add(download);
      selected = 0;
    });
    persistHistory();
    await submit(download);
  }

  Future<void> downloadYoutube(Uri url, {String? directory}) async {
    final selection = await showDialog<YoutubeSelection>(
      context: context,
      useRootNavigator: false,
      builder: (_) => YoutubeVideoDialog(url: url),
    );
    if (selection == null || !mounted) return;
    final task = DownloadTask(url.toString(), 'YouTube 视频')
      ..filename = selection.filename
      ..youtubeHeight = selection.height
      ..hlsPage = url.toString()
      ..downloadDirectory = directory ?? settings.directory;
    setState(() {
      tasks.add(task);
      selected = 0;
    });
    unawaited(_runStreamVideo(task));
  }

  Future<void> promptStreamVideo(
    Uri playlist,
    Uri page,
    String title, {
    required bool dash,
    String? directory,
    int? connections,
  }) async {
    final selection = await showDialog<HlsSelection>(
      context: context,
      useRootNavigator: false,
      barrierDismissible: false,
      builder: (_) => HlsVideoDialog(
        playlist: playlist,
        page: page,
        title: title,
        dash: dash,
      ),
    );
    if (selection == null || !mounted) return;
    enqueueStreamVideo(
      selection,
      dash: dash,
      directory: directory,
      connections: connections,
    );
  }

  void enqueueStreamVideo(
    HlsSelection selection, {
    required bool dash,
    String? directory,
    int? connections,
  }) {
    final task =
        DownloadTask(selection.playlist.toString(), dash ? 'DASH 视频' : 'HLS 视频')
          ..filename = selection.filename
          ..hlsPage = selection.page.toString()
          ..downloadDirectory = directory ?? settings.directory
          ..connections = dash ? null : connections ?? settings.connections;
    setState(() {
      tasks.add(task);
      selected = 0;
    });
    unawaited(_runStreamVideo(task));
  }

  Future<void> _runStreamVideo(DownloadTask task) =>
      task._streamDownload ??= _downloadStreamVideo(task).whenComplete(() {
        task
          .._streamDownload = null
          ..hlsControl = null
          ..hlsProgressIndeterminate = false
          ..speed = ''
          ..downloadBytesPerSecond = 0
          .._streamStatus = null;
        if (mounted) setState(() {});
      });

  Future<void> _downloadStreamVideo(DownloadTask task) async {
    final dash = task.kind == 'DASH 视频';
    final youtube = task.kind == 'YouTube 视频';
    if (!dash && !youtube) task.connections ??= settings.connections;
    final control = HlsDownloadControl();
    final random = Random.secure();
    final taskId = task.hlsTaskId ??= List.generate(
      12,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    setState(() {
      task
        ..state = 'active'
        ..hlsControl = control
        ..hlsProgressIndeterminate = true
        .._streamStatus = '正在下载 ${task.kind}'
        ..progressDetail = '正在读取播放列表'
        ..errorMessage = null;
    });
    try {
      await persistHistory();
      final directory = task.downloadDirectory ?? settings.directory;
      if (!isValidDownloadDirectory(directory)) {
        throw const FormatException('下载目录必须是绝对路径');
      }
      final selection = (
        playlist: Uri.parse(task.source),
        page: Uri.parse(task.hlsPage!),
        filename: task.filename ?? '${task.kind}.mp4',
      );
      final file = youtube
          ? await downloadYoutubeVideo(
              (
                url: selection.playlist,
                filename: selection.filename,
                height: task.youtubeHeight ?? 360,
              ),
              Directory(directory),
              taskId,
              control,
              (progress, speed, merging) {
                task
                  ..hlsProgressIndeterminate = progress == null
                  ..progress = progress ?? 0
                  ..downloadBytesPerSecond = speed
                  ..speed = speed > 0 ? '${formatTransferBytes(speed)}/s' : ''
                  ..progressDetail = progress == null
                      ? ''
                      : '当前轨道 ${(progress * 100).toStringAsFixed(1)}%'
                  .._streamStatus = merging ? '正在合并 MP4' : '正在下载 YouTube 视频';
                if (mounted) setState(() {});
              },
            )
          : dash
          ? await downloadDashVideo(
              selection,
              Directory(directory),
              taskId,
              control,
              (progress, speed, merging) {
                task
                  ..hlsProgressIndeterminate = progress == null
                  ..progress = progress ?? 0
                  ..downloadBytesPerSecond = speed
                  ..speed = speed > 0 ? '${formatTransferBytes(speed)}/s' : ''
                  ..progressDetail = progress == null
                      ? ''
                      : '当前轨道 ${(progress * 100).toStringAsFixed(1)}%'
                  .._streamStatus = merging ? '正在合并 MP4' : '正在下载 DASH 视频';
                if (mounted) setState(() {});
              },
            )
          : await downloadHlsVideo(
              selection,
              Directory(directory),
              taskId,
              control,
              (progress) {
                task
                  ..hlsProgressIndeterminate = false
                  ..progress = progress.fraction
                  ..downloadBytesPerSecond = progress.bytesPerSecond
                  ..speed = '${formatTransferBytes(progress.bytesPerSecond)}/s'
                  ..progressDetail =
                      '下载 ${(progress.fraction * 100).toStringAsFixed(1)}%'
                      ' · 分片 ${progress.completed} / ${progress.total}'
                      ' · ${formatTransferBytes(progress.bytes)}';
                if (mounted) setState(() {});
              },
              (progress) {
                task
                  ..hlsProgressIndeterminate = progress == null
                  ..progress = progress ?? 0
                  ..speed = ''
                  ..downloadBytesPerSecond = 0
                  ..progressDetail = progress == null
                      ? '分片已下载'
                      : '转换 ${(progress * 100).toStringAsFixed(1)}%'
                  .._streamStatus = '正在转换 MP4';
                if (mounted) setState(() {});
              },
              connections: task.connections!,
            );
      task
        ..state = 'complete'
        ..progress = 1
        ..progressDetail = ''
        ..outputPath = file.path
        ..filename = file.uri.pathSegments.last
        ..completedAt = DateTime.now().millisecondsSinceEpoch;
    } catch (error) {
      task
        ..state = control.paused ? 'paused' : 'error'
        ..progressDetail = control.paused ? '已保留下载进度，可继续' : ''
        ..errorMessage = control.paused
            ? null
            : error is FormatException
            ? error.message
            : '视频下载失败';
    } finally {
      await persistHistory();
    }
    if (task.state == 'complete') await _clearHlsParts(task);
  }

  Future<void> _clearHlsParts(DownloadTask task) async {
    final id = task.hlsTaskId;
    final directory = task.downloadDirectory;
    if (id == null || directory == null) return;
    try {
      final workspace = hlsTaskDirectory(Directory(directory), id);
      if (await FileSystemEntity.type(workspace.path, followLinks: false) ==
          FileSystemEntityType.directory) {
        await workspace.delete(recursive: true);
      }
    } on FileSystemException {
      // An open temporary file can be cleaned up later.
    } on FormatException {
      // A malformed history entry does not identify a task directory.
    }
  }

  Future<void> newBrowserTask(String url, String? filename) {
    selectPage(0);
    return newTask(url: url, suggestedName: filename);
  }

  Future<void> newTask({String? url, String? suggestedName}) async {
    final controller = TextEditingController(text: url);
    final directoryController = TextEditingController(text: settings.directory);
    var connections = settings.connections;
    final colors = Theme.of(context).colorScheme;
    final textColor = colors.onSurface;
    final muted = colors.onSurfaceVariant;
    final inputBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(6),
      borderSide: BorderSide(color: colors.outlineVariant),
    );
    String? error;
    String? directoryError;
    final result = await showDialog<List<DownloadTask>>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => Dialog(
          backgroundColor: colors.surface,
          surfaceTintColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: SizedBox(
              width: 560,
              child: Theme(
                data: Theme.of(context).copyWith(
                  inputDecorationTheme: InputDecorationThemeData(
                    filled: false,
                    enabledBorder: inputBorder,
                    border: inputBorder,
                    focusedBorder: inputBorder.copyWith(
                      borderSide: BorderSide(color: colors.primary),
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    hintStyle: TextStyle(color: muted, fontSize: 13),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (suggestedName != null && suggestedName.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                          suggestedName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '添加下载链接',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                              color: textColor,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: () async {
                            try {
                              final data = await Clipboard.getData(
                                Clipboard.kTextPlain,
                              );
                              if (!context.mounted) return;
                              final pasted = data?.text?.trim() ?? '';
                              if (pasted.isEmpty) {
                                update(() => error = '剪贴板没有文本');
                                return;
                              }
                              final current = controller.text.trimRight();
                              final text = current.isEmpty
                                  ? pasted
                                  : '$current\n$pasted';
                              controller.value = TextEditingValue(
                                text: text,
                                selection: TextSelection.collapsed(
                                  offset: text.length,
                                ),
                              );
                              update(() => error = null);
                            } on PlatformException {
                              if (context.mounted) {
                                update(() => error = '无法读取剪贴板');
                              }
                            }
                          },
                          child: const Text('粘贴'),
                        ),
                        IconButton(
                          tooltip: '关闭',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => Navigator.pop(context),
                          icon: Icon(Icons.close, size: 18, color: muted),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: controller,
                      autofocus: true,
                      maxLines: 5,
                      style: TextStyle(
                        fontSize: 13,
                        color: textColor,
                        height: 1.45,
                      ),
                      decoration: InputDecoration(
                        hintText: '粘贴下载链接，每行一个。',
                        errorText: error,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      '下载到',
                      style: TextStyle(fontSize: 13, color: textColor),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: directoryController,
                      readOnly: Platform.isAndroid,
                      style: TextStyle(fontSize: 13, color: textColor),
                      decoration: InputDecoration(
                        hintText: '本次下载目录',
                        errorText: directoryError,
                        prefixIcon: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          child: Text(
                            Platform.isAndroid ? '手机' : '电脑',
                            style: TextStyle(fontSize: 13, color: muted),
                          ),
                        ),
                        prefixIconConstraints: const BoxConstraints(),
                        suffixIcon: Platform.isAndroid
                            ? null
                            : IconButton(
                                tooltip: '更改目录',
                                visualDensity: VisualDensity.compact,
                                onPressed: () async {
                                  try {
                                    final chosen =
                                        await browseDownloadDirectory(
                                          directoryController.text.trim(),
                                        );
                                    if (chosen != null && context.mounted) {
                                      update(
                                        () => directoryController.text = chosen,
                                      );
                                    }
                                  } catch (_) {
                                    if (context.mounted) {
                                      update(
                                        () => directoryError = '无法打开目录选择器',
                                      );
                                    }
                                  }
                                },
                                icon: Icon(
                                  Icons.folder_open_outlined,
                                  size: 18,
                                  color: muted,
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '本次 HTTP 连接数',
                            style: TextStyle(fontSize: 13, color: textColor),
                          ),
                        ),
                        DropdownButton<int>(
                          value: connections,
                          menuMaxHeight: 320,
                          isDense: true,
                          items: [
                            for (var count = 1; count <= 32; count++)
                              DropdownMenuItem(
                                value: count,
                                child: Text('$count 条'),
                              ),
                          ],
                          onChanged: (value) {
                            if (value != null) {
                              update(() => connections = value);
                            }
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: ValueListenableBuilder(
                        valueListenable: controller,
                        builder: (context, value, _) => FilledButton(
                          style: FilledButton.styleFrom(
                            disabledBackgroundColor:
                                colors.surfaceContainerHigh,
                            disabledForegroundColor: colors.onSurfaceVariant,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(7),
                            ),
                            textStyle: const TextStyle(fontSize: 16),
                          ),
                          onPressed: value.text.trim().isEmpty
                              ? null
                              : () {
                                  final directory = directoryController.text
                                      .trim();
                                  if (CloudShare.singleXunleiPaste(value.text)
                                      case final share?) {
                                    Navigator.pop(context, [
                                      DownloadTask(
                                        value.text,
                                        share.platform.label,
                                      ),
                                    ]);
                                    return;
                                  }
                                  if (!isValidDownloadDirectory(directory)) {
                                    update(
                                      () => directoryError = '请输入完整的下载目录路径',
                                    );
                                    return;
                                  }
                                  final batch = <DownloadTask>[];
                                  final seen = <String>{};
                                  final lines = CloudShare.singlePreviewPaste(value.text) == null
                                      ? const LineSplitter().convert(value.text)
                                      : [value.text];
                                  final hasVideo = lines.any(
                                    (line) =>
                                        DouyinLink.parse(line) != null ||
                                        BilibiliLink.parse(line) != null,
                                  );
                                  for (final (index, line) in lines.indexed) {
                                    final source = line.trim();
                                    if (source.isEmpty) continue;
                                    if (CloudShare.singlePreviewPaste(source) case final share?) {
                                      if (seen.add(share.uri.toString())) {
                                        batch.add(
                                          DownloadTask(source, share.platform.label)
                                            ..downloadDirectory = directory
                                            ..connections = connections,
                                        );
                                      }
                                      continue;
                                    }
                                    final douyin = DouyinLink.parse(source);
                                    final bilibili = BilibiliLink.parse(source);
                                    if (douyin != null || bilibili != null) {
                                      final url = (douyin?.uri ?? bilibili!.uri)
                                          .toString();
                                      if (seen.add(url)) {
                                        batch.add(
                                          DownloadTask(
                                              url,
                                              douyin != null ? '抖音视频' : 'B 站视频',
                                            )
                                            ..downloadDirectory = directory
                                            ..connections = connections,
                                        );
                                      }
                                      continue;
                                    }
                                    if (hasVideo &&
                                        !RegExp(
                                          r'https?://|magnet:|ed2k:',
                                          caseSensitive: false,
                                        ).hasMatch(source)) {
                                      continue;
                                    }
                                    if (!seen.add(source)) continue;
                                    if (source.toLowerCase().startsWith(
                                      'ed2k:',
                                    )) {
                                      final link = Ed2kLink.parse(source);
                                      if (link == null) {
                                        update(
                                          () => error =
                                              '第 ${index + 1} 行不是有效的 ED2K 文件链接',
                                        );
                                        return;
                                      }
                                      batch.add(
                                        DownloadTask(source, 'ED2K')
                                          ..filename = link.name
                                          ..downloadDirectory = directory,
                                      );
                                      continue;
                                    }
                                    final share = CloudShare.parse(source);
                                    if (share != null) {
                                      batch.add(
                                        DownloadTask(
                                            source,
                                            share.platform.label,
                                          )
                                          ..downloadDirectory = directory
                                          ..connections = connections,
                                      );
                                      continue;
                                    }
                                    final uri = Uri.tryParse(source);
                                    if (uri != null &&
                                        BilibiliLink.isUnsupportedWork(uri)) {
                                      update(
                                        () => error = '当前支持普通 B 站视频，番剧和课程暂未接入',
                                      );
                                      return;
                                    }
                                    if (uri == null ||
                                        !([
                                                  'http',
                                                  'https',
                                                ].contains(uri.scheme) &&
                                                uri.host.isNotEmpty ||
                                            uri.scheme == 'magnet' &&
                                                uri.queryParameters.containsKey(
                                                  'xt',
                                                ))) {
                                      update(
                                        () => error =
                                            '第 ${index + 1} 行请输入有效的 HTTP、磁力或 ED2K 链接',
                                      );
                                      return;
                                    }
                                    final host = uri.host.toLowerCase();
                                    final sharePath =
                                        uri.pathSegments.firstOrNull;
                                    if ((host == 'pan.baidu.com' &&
                                            sharePath == 's') ||
                                        (const {
                                              'alipan.com',
                                              'www.alipan.com',
                                              'aliyundrive.com',
                                              'www.aliyundrive.com',
                                            }.contains(host) &&
                                            (sharePath == 's' ||
                                                sharePath == 't'))) {
                                      update(() => error = '此版本不再支持此网盘的分享链接');
                                      return;
                                    }
                                    final kind = uri.scheme == 'magnet'
                                        ? '磁力链接'
                                        : host == 'pan.quark.cn'
                                        ? '夸克网盘'
                                        : 'HTTP 文件';
                                    batch.add(
                                      DownloadTask(source, kind)
                                        ..filename =
                                            source == url && kind == 'HTTP 文件'
                                            ? suggestedName
                                            : null
                                        ..downloadDirectory = directory
                                        ..connections = connections,
                                    );
                                  }
                                  Navigator.pop(context, batch);
                                },
                          child: Text(
                            DouyinLink.parse(value.text) != null
                                ? '解析抖音视频'
                                : BilibiliLink.parse(value.text) != null
                                ? '解析 B 站视频'
                                : CloudShare.singleXunleiPaste(value.text) !=
                                      null
                                ? '预览迅雷分享'
                                : CloudShare.singlePreviewPaste(value.text) != null
                                ? '预览分享'
                                : '立即下载',
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (result == null) return;
    for (final task in result) {
      if (!mounted) return;
      if (youtubeVideoUrl(task.source) case final video?
          when Platform.isWindows || Platform.isMacOS) {
        await downloadYoutube(video, directory: task.downloadDirectory);
        continue;
      }
      final source = Uri.tryParse(task.source);
      if ((Platform.isWindows || Platform.isMacOS) &&
          source != null &&
          (source.scheme == 'http' || source.scheme == 'https')) {
        final path = source.path.toLowerCase();
        final name = task.filename ?? source.pathSegments.lastOrNull ?? '';
        if (path.endsWith('.m3u8') && source.userInfo.isEmpty) {
          await promptStreamVideo(
            source,
            source,
            name.replaceFirst(RegExp(r'\.m3u8$', caseSensitive: false), ''),
            dash: false,
            directory: task.downloadDirectory,
            connections: task.connections,
          );
          continue;
        }
        if (path.endsWith('.mpd')) {
          enqueueStreamVideo(
            (
              playlist: source,
              page: source,
              filename: name.replaceFirst(
                RegExp(r'\.mpd$', caseSensitive: false),
                '',
              ),
            ),
            dash: true,
            directory: task.downloadDirectory,
          );
          continue;
        }
      }
      if (BilibiliLink.parse(task.source) case final link?
          when task.kind == 'B 站视频') {
        await downloadBilibili(
          link,
          directory: task.downloadDirectory,
          connections: task.connections,
        );
        continue;
      }
      final douyin = DouyinLink.parse(task.source);
      if (douyin != null) {
        await downloadDouyin(
          douyin,
          directory: task.downloadDirectory,
          connections: task.connections,
        );
        if (!mounted) return;
        continue;
      }
      final share = CloudShare.parse(task.source);
      if (share != null && share.platform == CloudPlatform.xunlei) {
        await showXunleiShare(context, share);
        continue;
      }
      if (share != null && share.platform.hasNativeSharePreview) {
        final client = NativeCloudShareClient(engine, share);
        final selection = await showDialog<QuarkSelection>(
          context: context,
          useRootNavigator: false,
          builder: (_) => QuarkShareDialog(
            share: share,
            client: client,
          ),
        );
        client.close();
        if (!mounted) return;
        if (selection != null) {
          await enqueueCloudFiles(
            selection,
            platform: share.platform,
            shareSource: NativeCloudShareClient.source(share),
            directory: task.downloadDirectory,
            connections: task.connections,
          );
        }
        continue;
      }
      if (share != null && share.platform == CloudPlatform.quark) {
        String? cookie;
        if (Platform.isWindows || Platform.isAndroid || Platform.isMacOS) {
          try {
            cookie = await QuarkLoginPlatform(engine).previewCookie();
          } catch (_) {
            if (!mounted) return;
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(const SnackBar(content: Text('无法读取夸克会话，本次以游客身份预览')));
          }
        }
        if (!mounted) return;
        final selection = await showDialog<QuarkSelection>(
          context: context,
          useRootNavigator: false,
          builder: (_) => QuarkShareDialog(
            share: share,
            cookie: cookie,
            resolveLink: (Platform.isWindows || Platform.isAndroid || Platform.isMacOS)
                ? (session, file) => engine.resolveQuarkShareLink(
                    Uri.https('pan.quark.cn', '/s/${share.id}').toString(),
                    session,
                    file,
                  )
                : null,
          ),
        );
        if (selection == null) continue;
        await enqueueCloudFiles(
          selection,
          shareSource: Uri.https('pan.quark.cn', '/s/${share.id}').toString(),
          directory: task.downloadDirectory,
          connections: task.connections,
        );
        continue;
      }
      if (Uri.tryParse(task.source)?.scheme == 'magnet' &&
          (_isDesktop || Platform.isAndroid)) {
        task.magnetSelection = await selectMagnetFiles(task.source);
        if (!mounted) return;
        if (task.magnetSelection == null) continue;
      }
      setState(() {
        tasks.add(task);
        selected = 0;
      });
      persistHistory();
      await submit(task);
    }
  }

  Future<({String torrent, List<int> indices})?> selectMagnetFiles(
    String source,
  ) => selectBtFiles(
    engine.resolveMagnet(source),
    title: '选择磁力链接中的文件',
    loading: '正在向节点获取文件列表…',
  );

  Future<void> enqueueCloudFiles(
    QuarkSelection selection, {
    CloudPlatform platform = CloudPlatform.quark,
    String? shareSource,
    String? directory,
    int? connections,
  }) async {
    for (final item in selection.files) {
      if (!mounted) return;
      final file = item.entry;
      final download =
          DownloadTask(
              shareSource ?? 'quark-cloud:${file.id}',
              platform.label,
            )
            ..filename = file.name
            ..downloadDirectory = directory
            ..connections = connections;
      setState(() {
        tasks.add(download);
        selected = 0;
      });
      await submit(
        download,
        quark: (session: selection.session, file: file, folders: item.folders),
      );
    }
    if (mounted && selection.skipped > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${selection.skipped} 个文件暂无下载凭证，未加入队列')),
      );
    }
  }

  Future<({String torrent, List<int> indices})?> selectBtFiles(
    Future<Map<String, dynamic>> preview, {
    required String title,
    required String loading,
  }) {
    if (!mounted) return Future.value();
    return showDialog<BtFileSelection>(
      context: context,
      useRootNavigator: false,
      builder: (_) =>
          BtFileDialog(preview: preview, title: title, loading: loading),
    );
  }

  bool canToggleTask(DownloadTask task) =>
      (task.hlsPage != null &&
          ((task.state == 'active' && task.hlsControl?.canPause == true) ||
              (task._streamDownload == null &&
                  ['paused', 'error'].contains(task.state)))) ||
      !task.source.startsWith('baidu-cloud:') &&
          (task.gid != null ||
              (task.kind == 'ED2K' && task.state == 'error')) &&
          (['active', 'waiting', 'paused', 'error'].contains(task.state) ||
              (task.kind == 'ED2K' && task.state == '连接中断'));

  String taskActionLabel(DownloadTask task) => switch (task.state) {
    'error' => '重试',
    'paused' => '继续',
    _ => '暂停',
  };

  Future<void> toggleTask(DownloadTask task, {bool refreshAfter = true}) async {
    if (!canToggleTask(task) || task.pendingAction != null) {
      return;
    }
    if (task.isLegacyEd2k) {
      final confirmed = await showDialog<bool>(
        context: context,
        useRootNavigator: false,
        builder: (context) => AlertDialog(
          title: const Text('用 aMule 重新下载？'),
          content: const Text('Gopeed 的续传进度无法转移，任务将从头下载。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('重新下载'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || !tasks.contains(task)) return;
    }
    if (task.hlsPage != null) {
      if (task.hlsControl case final control?) {
        setState(() {
          control.pause();
          task.pendingAction = '正在暂停…';
        });
        try {
          await task._streamDownload;
        } finally {
          task.pendingAction = null;
          if (mounted) setState(() {});
        }
        return;
      }
      if (task.pendingAction != null) return;
      unawaited(_runStreamVideo(task));
      return;
    }
    if (task.pendingAction != null) return;
    final resuming = task.state == 'paused' || task.state == 'error';
    setState(() => task.pendingAction = resuming ? '正在继续...' : '正在暂停...');
    try {
      if (resuming) {
        if (!task.hasEngineTask) {
          if (task.kind == 'ED2K' ||
              task.source.startsWith('magnet:') ||
              task.source.startsWith('http://') ||
              task.source.startsWith('https://')) {
            await submit(task);
            if (!task.hasEngineTask) {
              throw StateError(task.errorMessage ?? task.state);
            }
          } else {
            throw StateError('请重新选择原始 .torrent 文件');
          }
        } else {
          await engine.resume(task.gid!);
        }
      } else {
        await engine.pause(task.gid!);
      }
      if (mounted) {
        setState(() {
          task.state = resuming ? 'waiting' : 'paused';
          task.pendingAction = null;
          task.downloadBytesPerSecond = 0;
          if (!resuming) {
            task.speed = '';
          }
        });
      }
      persistHistory();
      if (refreshAfter) await refresh();
    } catch (error) {
      if (mounted) {
        setState(() => task.pendingAction = null);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('操作失败：$error')));
      }
    }
  }

  Future<void> runTaskBatch(
    List<DownloadTask> targets,
    Future<void> Function(DownloadTask) action,
  ) async {
    if (batchBusy) return;
    setState(() => batchBusy = true);
    try {
      for (final task in targets) {
        if (!mounted) return;
        if (tasks.contains(task)) {
          await action(task);
        }
      }
    } finally {
      if (mounted) {
        setState(() => batchBusy = false);
        await refresh();
      }
    }
  }

  bool canSetTaskRunning(DownloadTask task, bool running) =>
      task.pendingAction == null &&
      canToggleTask(task) &&
      (running
          ? task.state == 'paused' || task.state == 'error'
          : task.state == 'active' ||
                task.state == 'waiting' ||
                (task.kind == 'ED2K' && task.state == '连接中断'));

  Map<DownloadTask, String> _foldersForBatchDelete(List<DownloadTask> targets) {
    if (selected != 1 ||
        !completedByFolder ||
        _selectedCompletedFolders.isEmpty) {
      return const {};
    }
    final selectedTasks = targets.toSet();
    final taskPaths = {
      for (final task in tasks)
        if (task.state == 'complete')
          task: _completedFolderKey(
            _completedFolderLocation(completedFolderPath(task)),
          ),
    };
    final folders = <DownloadTask, String>{};
    for (final folder in _selectedCompletedFolders.entries) {
      final folderTasks = taskPaths.entries
          .where((task) => _isInCompletedFolder(task.value, folder.key))
          .map((task) => task.key);
      if (!folderTasks.every(selectedTasks.contains)) continue;
      for (final task in folderTasks) {
        final previous = folders[task];
        if (previous == null || folder.value.length < previous.length) {
          folders[task] = folder.value;
        }
      }
    }
    return folders;
  }

  Widget buildBatchToolbar(List<DownloadTask> visibleTasks) {
    final selectable = visibleTasks.where((task) => task.pendingAction == null);
    final targets = visibleTasks.where(batchSelection.contains).toList();
    final allSelected =
        selectable.isNotEmpty && selectable.every(batchSelection.contains);

    Widget action(String label, IconData icon, bool running) {
      final matching = targets
          .where((task) => canSetTaskRunning(task, running))
          .toList();
      return TextButton.icon(
        onPressed: batchBusy || matching.isEmpty
            ? null
            : () => runTaskBatch(matching, (task) async {
                if (canSetTaskRunning(task, running)) {
                  await toggleTask(task, refreshAfter: false);
                }
              }),
        icon: Icon(icon, size: 18),
        label: Text(label),
      );
    }

    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        TextButton.icon(
          onPressed: batchBusy || selectable.isEmpty
              ? null
              : () => setState(() {
                  if (allSelected) {
                    batchSelection.removeAll(selectable);
                    if (batchSelection.isEmpty) _selectedCompletedFolders.clear();
                  } else {
                    batchSelection.addAll(selectable);
                  }
                }),
          icon: Icon(allSelected ? Icons.deselect : Icons.select_all, size: 18),
          label: Text(allSelected ? '取消全选' : '全选'),
        ),
        Text('已选 ${targets.length} 项'),
        if (selected == 0) ...[
          action('开始下载', Icons.play_arrow_outlined, true),
          action('暂停', Icons.pause, false),
        ],
        TextButton.icon(
          onPressed: batchBusy ||
                  targets.isEmpty ||
                  targets.any((task) => task.pendingAction != null)
              ? null
              : () =>
                    confirmRemoveTasks(targets, withFiles: false, batch: true),
          icon: const Icon(Icons.delete_outline, size: 18),
          label: const Text('删除'),
        ),
      ],
    );
  }

  RelativeRect _taskMenuPosition(Offset anchor) {
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final point = overlay.globalToLocal(anchor);
    return RelativeRect.fromSize(point & Size.zero, overlay.size);
  }

  PopupMenuItem<String> _taskMenuItem(
    String action,
    String label,
    IconData icon, {
    bool enabled = true,
  }) => PopupMenuItem(
    value: action,
    enabled: enabled,
    height: 34,
    child: Row(
      children: [
        Icon(icon, size: 16),
        const SizedBox(width: 10),
        Text(label, style: const TextStyle(fontSize: 13)),
      ],
    ),
  );

  Future<void> showTaskMenu(DownloadTask task, Offset anchor) async {
    final position = _taskMenuPosition(anchor);
    final available = task.pendingAction == null;
    final http = task.gid?.startsWith('http-') == true;
    final playable = showsTaskPlayback(task);
    final item = _taskMenuItem;
    final action = await showMenu<String>(
      context: context,
      position: position,
      color: Theme.of(context).colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      items: [
        if (playable)
          item(
            'play',
            task.state == 'complete' ? '播放视频' : '边下边看',
            Icons.play_circle_outline,
            enabled: available && !_startingPlayback.contains(task),
          ),
        if (playable && task.state == 'complete')
          item('cast', '投屏到电视', Icons.cast, enabled: available),
        if (canToggleTask(task))
          item(
            'toggle',
            taskActionLabel(task),
            taskActionLabel(task) == '暂停' ? Icons.pause : Icons.play_arrow,
            enabled: available,
          ),
        item(
          'folder',
          Platform.isAndroid ? '打开下载文件' : '打开所在文件夹',
          Icons.folder_open_outlined,
          enabled:
              _isDesktop ||
              (Platform.isAndroid &&
                  task.state == 'complete' &&
                  task.outputPath != null),
        ),
        if (Platform.isAndroid &&
            task.state == 'complete' &&
            task.outputPath != null)
          item('export', '另存到手机', Icons.save_alt_outlined),
        item('copy', '复制下载链接', Icons.link, enabled: task.downloadLink != null),
        if (http) ...[
          const PopupMenuDivider(),
          item('diagnostics', '下载诊断', Icons.monitor_heart_outlined),
          if (canToggleTask(task))
            item('connections', '调整连接数', Icons.tune, enabled: available),
        ],
        const PopupMenuDivider(),
        item('remove', '移除任务', Icons.delete_outline, enabled: available),
        item('delete', '删除任务和文件', Icons.close, enabled: available),
      ],
    );
    if (!mounted || !tasks.contains(task)) return;
    switch (action) {
      case 'play':
        await playTask(task);
      case 'cast':
        await _castTaskVideo(task);
      case 'toggle':
        await toggleTask(task);
      case 'folder':
        await openTaskFolder(task);
      case 'export':
        if (task.outputPath case final path?)
          await _exportAndroidDownload(path);
      case 'copy':
        await copyTaskLink(task);
      case 'diagnostics':
        await showTaskDiagnostics(task);
      case 'connections':
        final count = await showMenu<int>(
          context: context,
          position: position,
          items: [
            for (final count in [1, 4, 8, 16, 32])
              CheckedPopupMenuItem(
                value: count,
                checked: task.connections == count,
                child: Text('$count 个连接'),
              ),
          ],
        );
        if (count != null &&
            mounted &&
            tasks.contains(task) &&
            task.pendingAction == null) {
          await changeTaskConnections(task, count);
        }
      case 'remove':
      case 'delete':
        if (task.pendingAction == null) {
          await confirmRemoveTask(task, withFiles: action == 'delete');
        }
    }
  }

  Widget buildTaskRow(DownloadTask task) {
    final colors = Theme.of(context).colorScheme;
    final muted = colors.onSurfaceVariant;
    final bt =
        task.source.startsWith('magnet:') ||
        task.kind == '种子文件' ||
        task.gid?.startsWith('bt-') == true;
    final complete = task.state == 'complete';
    return Material(
      color: colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        hoverColor: colors.primaryContainer,
        onDoubleTap: complete
            ? () => openTaskFolder(task)
            : canToggleTask(task) && task.state != 'error'
            ? () => toggleTask(task)
            : null,
        onSecondaryTapDown: (details) =>
            showTaskMenu(task, details.globalPosition),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          child: Row(
            children: [
              if (_showTaskSelection)
                Checkbox(
                  semanticLabel: '选择 ${task.displayName}',
                  value: batchSelection.contains(task),
                  onChanged: batchBusy || task.pendingAction != null
                      ? null
                      : (checked) => setState(() {
                          if (checked == true) {
                            batchSelection.add(task);
                          } else {
                            batchSelection.remove(task);
                            if (batchSelection.isEmpty) {
                              _selectedCompletedFolders.clear();
                            }
                          }
                        }),
                ),
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: bt
                      ? colors.secondaryContainer
                      : colors.primaryContainer,
                  borderRadius: BorderRadius.circular(7),
                ),
                alignment: Alignment.center,
                child: bt
                    ? Text(
                        'BT',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: colors.onSecondaryContainer,
                        ),
                      )
                    : Icon(
                        complete
                            ? Icons.task_alt
                            : Icons.insert_drive_file_outlined,
                        color: colors.primary,
                        size: 18,
                      ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: task.displayName,
                      child: Text(
                        task.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    if (!complete) ...[
                      const SizedBox(height: 5),
                      LinearProgressIndicator(
                        value: task.hlsProgressIndeterminate
                            ? null
                            : task.progress,
                        minHeight: 3,
                      ),
                    ],
                    const SizedBox(height: 5),
                    Text(
                      [
                        if (task.progressDetail.isNotEmpty) task.progressDetail,
                        '${task.engineLabel} · ${task.statusLabel}  ${task.speed}',
                      ].join(' · '),
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              if (showsTaskPlayback(task))
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: _startingPlayback.contains(task)
                      ? '等待播放…'
                      : complete
                      ? '播放视频'
                      : '边下边看',
                  onPressed:
                      task.pendingAction == null &&
                          !_startingPlayback.contains(task)
                      ? () => playTask(task)
                      : null,
                  icon: Icon(
                    _startingPlayback.contains(task)
                        ? Icons.hourglass_empty
                        : Icons.play_circle_outline,
                    size: 18,
                  ),
                ),
              if (canToggleTask(task))
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: task.pendingAction ?? taskActionLabel(task),
                  onPressed: task.pendingAction == null
                      ? () => toggleTask(task)
                      : null,
                  icon: Icon(
                    task.state == 'paused' || task.state == 'error'
                        ? Icons.play_arrow
                        : Icons.pause,
                    size: 18,
                    color: muted,
                  ),
                ),
              Builder(
                builder: (buttonContext) => IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '更多操作',
                  icon: Icon(Icons.settings_outlined, color: muted, size: 18),
                  onPressed: () {
                    final button =
                        buttonContext.findRenderObject()! as RenderBox;
                    showTaskMenu(
                      task,
                      button.localToGlobal(Offset(0, button.size.height)),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget buildDesktopNavigation() {
    final colors = Theme.of(context).colorScheme;
    final muted = colors.onSurfaceVariant;
    final heading = TextStyle(color: muted, fontSize: 12);
    final completed = tasks.where((task) => task.state == 'complete').length;

    Widget destination(int index, IconData icon, {int? count}) {
      final active = selected == index;
      final foreground = active ? colors.onPrimaryContainer : colors.onSurface;
      return Semantics(
        button: true,
        selected: active,
        child: Material(
          color: active ? colors.primaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => selectPage(index),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Icon(icon, size: 17, color: active ? colors.primary : muted),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      titles[index],
                      style: TextStyle(fontSize: 13, color: foreground),
                    ),
                  ),
                  if (count != null)
                    Text(
                      '$count',
                      style: TextStyle(
                        fontSize: 12,
                        color: active ? colors.primary : muted,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: Text('我的下载', style: heading),
        ),
        destination(
          0,
          Icons.downloading_outlined,
          count: tasks.length - completed,
        ),
        const SizedBox(height: 2),
        destination(1, Icons.task_alt, count: completed),
        Divider(height: 26, color: colors.outlineVariant),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: Text('常用', style: heading),
        ),
        destination(2, Icons.settings_outlined),
      ],
    );
  }

  void selectPage(int index) {
    if (selected == index) return;
    setState(() {
      selected = index;
      if (index == 1 && _isDesktop) {
        _completedView = settingsStore.loadCompletedView();
      }
      batchMode = false;
      batchSelection.clear();
      _selectedCompletedFolders.clear();
    });
  }

  void _updateCompletedView({CompletedSort? sort, bool? byFolder}) {
    try {
      final saved = settingsStore.saveCompletedView(
        sort: sort,
        byFolder: byFolder,
      );
      setState(() => _completedView = saved);
    } on FileSystemException {
      _mobileMessage('无法保存已完成列表的展示设置');
    }
  }

  List<String> completedFolderPath(DownloadTask task) {
    List<String> parts(String path) {
      final segments = _isUnixDesktop
          ? Directory(path).absolute.uri.normalizePath().toFilePath().split('/')
          : path.split(RegExp(r'[/\\]+'));
      return segments.where((part) => part.isNotEmpty).toList();
    }

    String rootPath(Iterable<String> path, String source) {
      if (_isUnixDesktop) return '/${path.join('/')}';
      final unc =
          Platform.isWindows &&
          (source.startsWith(r'\\') || source.startsWith('//'));
      return '${unc ? '//' : ''}${path.join('/')}';
    }

    bool startsWith(List<String> path, List<String> prefix) =>
        path.length >= prefix.length &&
        Iterable<int>.generate(prefix.length).every(
          (index) => _completedFolderKey(path[index]) ==
              _completedFolderKey(prefix[index]),
        );

    final root = parts(settings.directory);
    final downloadDirectory = task.downloadDirectory ?? settings.directory;
    final destination = parts(downloadDirectory);
    final output = task.outputPath;
    var folder = [...destination];
    if (output != null && output.isNotEmpty) {
      final relative = !File(output).isAbsolute;
      final filePath =
          _isUnixDesktop && relative ? '$downloadDirectory/$output' : output;
      final parent = parts(filePath);
      if (parent.isNotEmpty) parent.removeLast();
      if (!relative || _isUnixDesktop) {
        if (startsWith(parent, destination)) {
          folder.addAll(parent.skip(destination.length));
        } else if (_isUnixDesktop) {
          folder = parent;
        }
      } else {
        folder.addAll(parent);
      }
    }
    final cloudDepth = task.cloudFolderDepth;
    if (cloudDepth != null &&
        cloudDepth > 0 &&
        cloudDepth < destination.length &&
        startsWith(folder, destination)) {
      final rootLength = destination.length - cloudDepth;
      return [
        rootPath(destination.take(rootLength), downloadDirectory),
        ...folder.skip(rootLength),
      ];
    }
    if (startsWith(folder, root)) {
      return [rootPath(root, settings.directory), ...folder.skip(root.length)];
    }
    final anchor = startsWith(folder, destination) ? destination : folder;
    if (anchor.isEmpty) return [rootPath(anchor, downloadDirectory)];
    return [
      rootPath(anchor.take(anchor.length - 1), downloadDirectory),
      ...folder.skip(anchor.length - 1),
    ];
  }

  List<({
    DownloadTask? task,
    List<String>? folder,
    int depth,
    List<DownloadTask> folderTasks,
  })>
  completedRows(
    List<(DownloadTask, List<String>)> entries, {
    required bool showDescendants,
  }) {
    final rows =
        <({
          DownloadTask? task,
          List<String>? folder,
          int depth,
          List<DownloadTask> folderTasks,
        })>[];
    final rootLength = max(1, _completedFolder.length);
    void addRows(
      List<(DownloadTask, List<String>)> entries,
      List<String> parent,
    ) {
      final folderLength = max(1, parent.length);
      final depth = folderLength - rootLength;
      final groups = <String, List<(DownloadTask, List<String>)>>{};
      for (final (task, path) in entries) {
        if (path.length <= folderLength) continue;
        final key = _completedFolderKey(
          _completedFolderLocation(path.take(folderLength + 1)),
        );
        (groups[key] ??= []).add((task, path));
      }
      final emitted = <String>{};
      final ordered = [...entries];
      if (completedSort != CompletedSort.completionTime) {
        String name((DownloadTask, List<String>) entry) =>
            entry.$2.length <= folderLength
            ? entry.$1.displayName
            : entry.$2[folderLength];
        ordered.sort((a, b) => completedSort.compareNames(name(a), name(b)));
      }
      for (final (task, path) in ordered) {
        if (path.length <= folderLength) {
          rows.add((task: task, folder: null, depth: depth, folderTasks: const []));
          continue;
        }
        final key = _completedFolderKey(
          _completedFolderLocation(path.take(folderLength + 1)),
        );
        if (!emitted.add(key)) continue;
        final folder = [
          ...(parent.isEmpty ? [path.first] : parent),
          path[folderLength],
        ];
        final group = groups[key]!;
        rows.add((
          task: null,
          folder: folder,
          depth: depth,
          folderTasks: [for (final (child, _) in group) child],
        ));
        if (showDescendants) {
          addRows(group, folder);
        }
      }
    }

    addRows(entries, _completedFolder);
    return rows;
  }

  void openCompletedFolder(List<String> folder) {
    setState(() => _completedFolder = folder);
  }

  Widget buildCompletedBreadcrumb(TextStyle? titleStyle) {
    Widget label(String name) => ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 180),
      child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
    );

    return Row(
      children: [
        TextButton(
          onPressed: () => openCompletedFolder(const []),
          child: Text(titles[1]),
        ),
        Flexible(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            reverse: true,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (
                  var index = 1;
                  index < _completedFolder.length;
                  index++
                ) ...[
                  const Icon(Icons.chevron_right, size: 16),
                  if (index == _completedFolder.length - 1)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: DefaultTextStyle.merge(
                        style: titleStyle,
                        child: label(_completedFolder[index]),
                      ),
                    )
                  else
                    TextButton(
                      onPressed: () => openCompletedFolder(
                        _completedFolder.take(index + 1).toList(),
                      ),
                      child: label(_completedFolder[index]),
                    ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  String _completedFolderLocation(Iterable<String> path) =>
      path.isNotEmpty && path.first == '/'
          ? '/${path.skip(1).join('/')}'
          : path.join('/');

  String _completedFolderKey(String path) =>
      Platform.isWindows ? path.toLowerCase() : path;

  bool _isInCompletedFolder(String path, String folder) =>
      path == folder ||
      path.startsWith(folder.endsWith('/') ? folder : '$folder/');

  Future<void> _showCompletedFolderMenu(String folderPath, Offset anchor) async {
    final folderKey = _completedFolderKey(folderPath);
    List<DownloadTask> matchingTasks() => [
      for (final task in tasks)
        if (task.state == 'complete' &&
            _isInCompletedFolder(
              _completedFolderKey(
                _completedFolderLocation(completedFolderPath(task)),
              ),
              folderKey,
            ))
          task,
    ];
    bool canDelete(List<DownloadTask> targets) =>
        !batchBusy &&
        targets.isNotEmpty &&
        targets.every((task) => task.pendingAction == null);

    final action = await showMenu<String>(
      context: context,
      position: _taskMenuPosition(anchor),
      color: Theme.of(context).colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      items: [
        _taskMenuItem('folder', '打开文件夹所在位置', Icons.folder_open_outlined),
        _taskMenuItem(
          'delete',
          '删除任务文件夹',
          Icons.delete_outline,
          enabled: canDelete(matchingTasks()),
        ),
      ],
    );
    if (!mounted) return;
    switch (action) {
      case 'folder':
        try {
          await revealDownloadFolderInExplorer(folderPath);
        } catch (_) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('无法打开文件夹所在位置')),
            );
          }
        }
      case 'delete':
        final targets = matchingTasks();
        if (!canDelete(targets)) return;
        await confirmRemoveTasks(
          targets,
          withFiles: true,
          folderPath: folderPath,
        );
    }
  }

  Widget buildCompletedFolderRow(
    List<String> folder,
    List<DownloadTask> folderTasks,
  ) {
    void open() => openCompletedFolder(folder);

    final folderPath = _completedFolderLocation(folder);
    final folderKey = _completedFolderKey(folderPath);
    final allSelected = folderTasks.every(batchSelection.contains);
    final borderRadius = BorderRadius.circular(8);
    final row = Row(
      children: [
        if (_isDesktop)
          Padding(
            padding: const EdgeInsets.only(left: 12),
            child: Checkbox(
              semanticLabel: '选择文件夹 ${folder.last}',
              tristate: true,
              value: allSelected
                  ? true
                  : folderTasks.any(batchSelection.contains)
                  ? null
                  : false,
              onChanged:
                  batchBusy ||
                      folderTasks.any((task) => task.pendingAction != null)
                  ? null
                  : (_) => setState(() {
                      if (allSelected) {
                        batchSelection.removeAll(folderTasks);
                        _selectedCompletedFolders.remove(folderKey);
                        if (batchSelection.isEmpty) {
                          _selectedCompletedFolders.clear();
                        }
                      } else {
                        batchSelection.addAll(folderTasks);
                        _selectedCompletedFolders[folderKey] = folderPath;
                      }
                    }),
            ),
          ),
        Expanded(
          child: InkWell(
            borderRadius: borderRadius,
            onDoubleTap: open,
            child: ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: Text(
                folder.last,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text('${folderTasks.length} 个已完成任务'),
              trailing: IconButton(
                tooltip: '进入 ${folder.last}',
                onPressed: open,
                icon: const Icon(Icons.chevron_right),
              ),
            ),
          ),
        ),
      ],
    );
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      borderRadius: borderRadius,
      child: _isDesktop
          ? GestureDetector(
              behavior: HitTestBehavior.opaque,
              onSecondaryTapDown: (details) =>
                  _showCompletedFolderMenu(folderPath, details.globalPosition),
              child: row,
            )
          : row,
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final wide = constraints.maxWidth >= 760;
      final theme = Theme.of(context);
      final colors = theme.colorScheme;
      final titleStyle = theme.textTheme.titleLarge?.copyWith(
        fontSize: 18,
        fontWeight: FontWeight.w500,
      );
      final search = taskSearchController.text.trim().toLowerCase();
      final matches = tasks.indexed
          .where(
            (entry) => selected == 1
                ? entry.$2.state == 'complete'
                : entry.$2.state != 'complete',
          )
          .toList();
      final windowsCompleted = selected == 1 && _isDesktop;
      if (selected == 1) {
        matches.sort((a, b) {
          if (windowsCompleted &&
              completedSort != CompletedSort.completionTime) {
            final byName = completedSort.compareNames(
              a.$2.displayName,
              b.$2.displayName,
            );
            if (byName != 0) return byName;
          }
          final byCompletion = (b.$2.completedAt ?? 0).compareTo(
            a.$2.completedAt ?? 0,
          );
          return byCompletion == 0 ? b.$1.compareTo(a.$1) : byCompletion;
        });
      }
      final folderView = windowsCompleted && completedByFolder;
      final insideFolder = folderView && _completedFolder.isNotEmpty;
      final folderKey = _completedFolderKey(
        _completedFolderLocation(_completedFolder),
      );
      final entries = <(DownloadTask, List<String>)>[];
      for (final (_, task) in matches) {
        final path = folderView ? completedFolderPath(task) : const <String>[];
        if (insideFolder &&
            (path.length < _completedFolder.length ||
                _completedFolderKey(
                      _completedFolderLocation(path.take(_completedFolder.length)),
                    ) !=
                    folderKey)) {
          continue;
        }
        if (search.isEmpty ||
            task.displayName.toLowerCase().contains(search) ||
            path
                .skip(1)
                .any((folder) => folder.toLowerCase().contains(search)) ||
            (task.downloadLink?.toLowerCase().contains(search) ?? false)) {
          entries.add((task, path));
        }
      }
      final visibleTasks = [for (final (task, _) in entries) task];
      final folderRows = folderView
          ? completedRows(
              entries,
              showDescendants: batchMode || search.isNotEmpty,
            )
          : null;
      final totalSpeed = tasks.fold<int>(
        0,
        (total, task) => task.state == 'active' && !task.checkingLocalFiles
            ? total + task.downloadBytesPerSecond
            : total,
      );
      final content = Padding(
        padding: EdgeInsets.all(wide ? 24 : 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (selected < 2) ...[
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: TextField(
                  controller: taskSearchController,
                  style: const TextStyle(fontSize: 13),
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    hintText: '搜索任务名称或链接',
                    isDense: true,
                    prefixIcon: const Icon(Icons.search, size: 18),
                    suffixIcon: taskSearchController.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清除搜索',
                            onPressed: () =>
                                setState(taskSearchController.clear),
                            icon: const Icon(Icons.close, size: 16),
                          ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],
            Row(
              children: [
                Expanded(
                  child: insideFolder
                      ? buildCompletedBreadcrumb(titleStyle)
                      : Text(titles[selected], style: titleStyle),
                ),
                if (selected != 2 && wide) ...[
                  OutlinedButton.icon(
                    onPressed: pickTorrent,
                    icon: const Icon(Icons.upload_file_outlined),
                    label: const Text('打开种子'),
                  ),
                  const SizedBox(width: 12),
                  FilledButton.icon(
                    onPressed: newTask,
                    icon: const Icon(Icons.add),
                    label: const Text('新建下载'),
                  ),
                ] else if (selected != 2) ...[
                  IconButton(
                    tooltip: '打开种子文件',
                    onPressed: pickTorrent,
                    icon: const Icon(Icons.upload_file_outlined),
                  ),
                  IconButton(
                    tooltip: '新建下载',
                    onPressed: newTask,
                    icon: const Icon(Icons.add_circle_outline),
                  ),
                ],
              ],
            ),
            if (selected < 2) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  if (selected == 0) ...[
                    Icon(Icons.speed, size: 18, color: colors.primary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text('总下载速度 ${formatTransferBytes(totalSpeed)}/s'),
                    ),
                  ] else ...[
                    if (windowsCompleted) ...[
                      PopupMenuButton<CompletedSort>(
                        tooltip: '排序方式',
                        initialValue: completedSort,
                        onSelected: (sort) =>
                            _updateCompletedView(sort: sort),
                        itemBuilder: (_) => [
                          for (final sort in CompletedSort.values)
                            PopupMenuItem(value: sort, child: Text(sort.label)),
                        ],
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: Text('${completedSort.label} ▾'),
                        ),
                      ),
                      TextButton(
                        onPressed: () =>
                            _updateCompletedView(byFolder: !completedByFolder),
                        child: Text(completedByFolder ? '文件夹视图' : '文件列表'),
                      ),
                    ],
                    const Spacer(),
                  ],
                  if (!_isDesktop)
                    TextButton.icon(
                      onPressed: batchBusy || (!batchMode && visibleTasks.isEmpty)
                          ? null
                          : () => setState(() {
                              batchMode = !batchMode;
                              batchSelection.clear();
                            }),
                      icon: Icon(
                        batchMode ? Icons.close : Icons.checklist,
                        size: 18,
                      ),
                      label: Text(batchMode ? '退出批量操作' : '批量操作'),
                    ),
                ],
              ),
              if (_showTaskSelection) buildBatchToolbar(visibleTasks),
            ],
            const SizedBox(height: 16),
            Expanded(
              child: selected == 2
                  ? buildSettingsPanel()
                  : visibleTasks.isNotEmpty
                  ? ListView.separated(
                      key: folderView ? ValueKey(folderKey) : null,
                      itemCount: folderRows?.length ?? visibleTasks.length,
                      separatorBuilder: (_, index) => const SizedBox(height: 6),
                      itemBuilder: (context, index) {
                        if (folderRows == null) {
                          return buildTaskRow(visibleTasks[index]);
                        }
                        final row = folderRows[index];
                        return Padding(
                          padding: EdgeInsets.only(left: 16.0 * row.depth),
                          child: row.task != null
                              ? buildTaskRow(row.task!)
                              : buildCompletedFolderRow(
                                  row.folder!,
                                  row.folderTasks,
                                ),
                        );
                      },
                    )
                  : selected < 2 && search.isNotEmpty
                  ? const Center(child: Text('没有匹配的下载任务'))
                  : insideFolder
                  ? const Center(child: Text('此文件夹中没有已完成的下载'))
                  : Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.all(24),
                            decoration: BoxDecoration(
                              color: colors.primaryContainer,
                              borderRadius: BorderRadius.circular(26),
                            ),
                            child: Icon(
                              selected == 1
                                  ? Icons.task_alt
                                  : Icons.downloading_rounded,
                              size: 38,
                              color: colors.onPrimaryContainer,
                            ),
                          ),
                          const SizedBox(height: 24),
                          Text(
                            selected == 1 ? '还没有已完成的下载' : '从第一个链接开始',
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            selected == 1
                                ? '完成后的任务将统一收纳在这里'
                                : Platform.isAndroid
                                ? '支持 HTTP、磁力链接和种子文件'
                                : '支持 HTTP、磁力链接、种子文件和 ED2K',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                          if (selected == 0) ...[
                            const SizedBox(height: 24),
                            OutlinedButton.icon(
                              onPressed: newTask,
                              icon: const Icon(Icons.add_link),
                              label: const Text('添加下载链接'),
                            ),
                            const SizedBox(height: 8),
                            TextButton.icon(
                              onPressed: pickTorrent,
                              icon: const Icon(Icons.upload_file_outlined),
                              label: const Text('打开种子文件'),
                            ),
                          ],
                        ],
                      ),
                    ),
            ),
            if (historyError case final String message) ...[
              const SizedBox(height: 12),
              Text(message, style: TextStyle(color: colors.error)),
            ],
          ],
        ),
      );
      return Scaffold(
        backgroundColor: selected < 2 ? colors.surface : null,
        body: SafeArea(
          child: Row(
            children: [
              if (wide)
                Container(
                  width: 177,
                  decoration: BoxDecoration(
                    color: colors.surface,
                    border: Border(
                      right: BorderSide(color: colors.outlineVariant),
                    ),
                  ),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(24, 28, 20, 24),
                        child: Row(
                          children: [
                            Image.asset(
                              'assets/red-pony-swallow.png',
                              width: 36,
                              height: 36,
                              fit: BoxFit.contain,
                              cacheWidth: 108,
                              excludeFromSemantics: true,
                            ),
                            const SizedBox(width: 10),
                            Text(
                              '轻',
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(child: buildDesktopNavigation()),
                      Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          '版本 ${appVersion ?? '…'}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(child: content),
            ],
          ),
        ),
        bottomNavigationBar: wide
            ? null
            : NavigationBar(
                selectedIndex: selected,
                onDestinationSelected: selectPage,
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.downloading_outlined),
                    label: '下载',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.task_alt),
                    label: '已完成',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.settings_outlined),
                    label: '设置',
                  ),
                ],
              ),
      );
    },
  );
}
