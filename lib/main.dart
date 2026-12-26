import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show AppExitResponse;

import 'package:clock/clock.dart';
import 'package:clear_download/editing_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
import 'download_files.dart';
import 'download_link_history.dart';
import 'download_link_history_dialog.dart';
import 'playback_file_check.dart';
import 'download_settings.dart';
import 'windows_video_player.dart';
import 'douyin_video.dart';
import 'douyin_video_dialog.dart';
import 'ed2k_engine.dart';
import 'floating_download_dialog.dart';
import 'github_download.dart';
import 'hls_video_dialog.dart';
import 'linux_video_player.dart' show linuxMpvPlaybackOptions;
import 'quark_login_platform.dart';
import 'quark_share.dart';
import 'quark_share_dialog.dart';
import 'quark_share_retry.dart';
import 'xunlei_share.dart';
import 'task_folder.dart';
import 'task_history.dart';
import 'transfer_format.dart';
import 'video_download_dialog.dart';
import 'video_playlist.dart';
import 'video_playback_records.dart';
import 'native_dialog.dart';
import 'partial_cache.dart';
import 'partial_link_dialog.dart';

part 'download_task.dart';
part 'download_batch.dart';
part 'download_input.dart';
part 'partial_transfer.dart';

bool get _isDesktop => Platform.isWindows || _isUnixDesktop;
bool get _isUnixDesktop => Platform.isLinux || Platform.isMacOS;
const _linuxFiles = MethodChannel('clear_download/linux_files');

Future<void> main(List<String> args) async {
  final partIndex = args.indexOf('--open-part');
  final urlIndex = args.indexOf('--open-url');
  final videoIndex = args.indexOf('--open-video');
  runApp(
    DownloadApp(
      browserOnly: args.contains('--browser-window'),
      privateBrowser: args.contains('--private-window'),
      initialPartial: partIndex >= 0 && partIndex + 1 < args.length ? args[partIndex + 1] : null,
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
    this.initialPartial,
  });
  final bool browserOnly;
  final bool privateBrowser;
  final String? initialUrl;
  final String? initialVideo;
  final String? initialPartial;

  @override
  State<DownloadApp> createState() => _DownloadAppState();
}

class _DownloadAppState extends State<DownloadApp> {
  final _downloadsKey = GlobalKey<_DownloadHomeState>();
  final _downloadTaskCount = ValueNotifier<int>(0);

  @override
  void dispose() {
    _downloadTaskCount.dispose();
    super.dispose();
  }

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
    localizationsDelegates: const [EditingLocalizationsDelegate()],
    title: '轻',
    debugShowCheckedModeBanner: false,
    theme: _theme(),
    builder: Platform.isWindows
        ? (_, child) => WindowsDialogHost(child: child!)
        : null,
    home: _isDesktop
        ? BrowserHome(
            privateBrowser: widget.privateBrowser,
            initialUrl: widget.initialUrl,
            initialVideo: widget.initialVideo,
            initialPartial: widget.initialPartial,
            onOpenPartial: (path) => _downloadsKey.currentState?._openPartial(path),
            downloadEngine: () => _downloadsKey.currentState?.engine,
            downloads: widget.browserOnly
                ? null
                : DownloadHome(
                    key: _downloadsKey,
                    downloadTaskCount: _downloadTaskCount,
                  ),
            downloadTaskCount: _downloadTaskCount,
            onWindowClose: () async {
              await _downloadsKey.currentState?.persistHistory();
            },
            downloadPlaybackIdentity: (path) =>
                _downloadsKey.currentState?._expectedPlaybackIdentity(path),
            onPlayRecordedDownload: (record, context, {showCastPicker}) async =>
                await _downloadsKey.currentState?._playRecordedDownload(
                  record,
                  context,
                  showCastPicker: showCastPicker,
                ) ??
                false,
            onBrowserDownload: (url, name, flow) async {
              await _downloadsKey.currentState?.downloadFromBrowser(url, name, flow);
            },
            onBrowserFileTransfer: (transfer) async =>
                await _downloadsKey.currentState?.applyBrowserFileTransfer(transfer) ??
                false,
          )
        : const DownloadHome(),
  );
}


class DownloadHome extends StatefulWidget {
  const DownloadHome({
    super.key,
    this.downloadEngine,
    this.historyStore,
    this.settingsStore,
    this.downloadTaskCount,
    this.playbackRecords,
  });
  final VideoPlaybackRecords? playbackRecords;
  final DownloadEngine? downloadEngine;
  final TaskHistoryStore? historyStore;
  final DownloadSettingsStore? settingsStore;
  final ValueNotifier<int>? downloadTaskCount;
  @override
  State<DownloadHome> createState() => _DownloadHomeState();
}

class _DownloadHomeState extends State<DownloadHome> {
  Future<void> _partialDialogs = Future<void>.value();
  final _pendingPartials = <String>{};
  void _updatePartial(VoidCallback update) => setState(update);
  int selected = 0;
  DownloadFilter _taskFilter = DownloadFilter.all;
  late CompletedView _completedView = settingsStore.loadCompletedView();
  bool get completedByFolder => _completedView.byFolder;
  CompletedSort get completedSort => _completedView.sort;
  List<String> _completedFolder = const [];
  final taskSearchController = TextEditingController();
  final tasks = <DownloadTask>[];
  final _browserFileTransfers = <int, DownloadTask>{};
  final _finishedBrowserFileTransfers = <int>{};
  final _browserFileCancelWaiters = <int, Completer<void>>{};
  final batchSelection = <DownloadTask>{};
  final _selectedCompletedFolders = <(String, int), List<String>>{};
  bool batchMode = false;
  _DownloadBatch? _batch;
  bool get batchBusy => _batch != null;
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
  late HttpVerification draftHttpVerification;
  late int draftTaskLimit;
  bool _savingSettings = false;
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

  @override
  void initState() {
    super.initState();
    _historyLifecycle = AppLifecycleListener(
      onExitRequested: () async {
        await persistHistory();
        if (Platform.isMacOS) engine.dispose();
        return AppExitResponse.exit;
      },
    );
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
    draftHttpVerification = settings.httpVerification;
    draftTaskLimit = settings.taskLimit;
    httpLimitController = TextEditingController(
      text: '${settings.httpLimitKiB}',
    );
    browserProfileResets.addListener(_onLocalProfileReset);
    poller = Timer.periodic(const Duration(seconds: 1), (_) => refresh());
    restoreHistoryAndPending();
  }

  void _showTaskMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _castTaskVideo(
    DownloadTask task,
    String media, {
    required bool completed,
    String? expectedIdentity,
    int? resumeMs,
    VideoPlaybackRecord? castRecord,
    BuildContext? playbackContext,
    Future<void> Function(CastStartDialog)? showCastPicker,
  }) async {
    if (!mounted || !tasks.contains(task)) return;
    final history = _videoHistory(task);
    final historyForFile = completed ? _historyForCompletedVideo : null;
    final manager = CastManager.instance;
    final ownerContext = playbackContext ?? context;
    final records = BrowserHome.playbackRecordsOf(context);
    final recordId = castRecord?.id ?? _playbackRecordId(task, completed: completed);
    final picker = CastStartDialog(
      recordId: recordId,
      onDevice: (dialogContext, device, preparation) async {
        if (completed && !await File(media).exists()) return '找不到下载的视频';
        if (!mounted) return null;
        final recovery = BrowserHome.castRecoveryFor(context, castRecord);
        final playlist = completed ? await VideoPlaylist.load(media) : null;
        if (recovery != null) playlist?.setMode(recovery.mode);
        if (completed && !await matchesPlaybackFile(media, expectedIdentity)) {
          return '视频文件已变更，请关闭后重新确认';
        }
        playlist?.verifyMedia = (path) => matchesPlaybackFile(
          path, records?.identityForPath(path) ?? _expectedPlaybackIdentity(path),
        );
        if (!dialogContext.mounted) return null;
        if (!mounted || !ownerContext.mounted || !tasks.contains(task)) {
          Navigator.pop(dialogContext);
          return null;
        }
        final recording = BrowserHome.playbackRecording(
          context,
          media,
          id: recordId,
          downloadId: task.gid,
        );
        CastSession? started;
        final session = await manager.start(
          device: device,
          media: media,
          page: '',
          title: task.displayName,
          position: Duration(milliseconds: resumeMs ?? task.playbackPositionMs),
          playlist: playlist,
          preparation: preparation,
          initialSettings: castRecord?.castSettings ??
              (completed && Platform.isWindows ? records?.recordForPath(media)?.castSettings : null),
          initialResolution: recovery?.resolution,
          resumeActiveMedia: castRecord != null,
          onPlaybackStarted: recording?.start,
          resumePosition: historyForFile == null
              ? null
              : (path) => historyForFile(path)?.resumePosition() ?? 0,
          savePlayback: (path, position, settings) {
            if (position != null) {
              final entry = path == media ? history : historyForFile?.call(path);
              entry?.onProgress(position);
            }
            recording?.savePlayback(path, position, settings,
                durationMs: started?.cachedSourceDuration?.inMilliseconds);
          },
        );
        started = session;
        if (dialogContext.mounted) {
          Navigator.pop(dialogContext, session);
        } else {
          await manager.stop(expected: session);
        }
        return null;
      },
    );
    final showInBrowser = showCastPicker?.call(picker) ??
        BrowserHome.showDownloadCastPicker(context, picker);
    if (showInBrowser != null) {
      await showInBrowser;
      return;
    }
    final session = await showAppDialog<CastSession>(
      context: ownerContext,
      useRootNavigator: false,
      barrierDismissible: false,
      builder: (_) => picker,
    );
    if (!mounted || !ownerContext.mounted || session == null) return;
    await Navigator.of(ownerContext).push<void>(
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
    session.savePlaybackProgress();
  }

  Future<void> showTaskDiagnostics(DownloadTask task) async {
    try {
      final data = await engine.diagnostics(task.gid!);
      final report = const JsonEncoder.withIndent('  ').convert({
        'capturedAt': DateTime.now().toIso8601String(),
        'status': data['status'],
        'sourceUrl': data['sourceUrl'],
        'expectedSha256': data['expectedSha256'],
        'integrityStatus': data['integrityStatus'],
        for (final key in const [
          'verificationMode',
          'verificationPhase',
          'verificationCheckedBytes',
          'verificationTotalBytes',
          'verificationBytesPerSecond',
          'verificationEtaSeconds',
          'verificationReusedBytes',
          'verificationBackgroundBytes',
        ])
          if (data.containsKey(key)) key: data[key],
        'damagedBytes': data['damagedBytes'],
        'addressSpeedStats': data['addressStats'],
        'speedUnits':
            'bytes/second; average_connection_bps = bytes / summed request durations (includes response wait); peak = observed per-request sample, not aggregate bandwidth',
        'speedBytesPerSecond': data['downloadSpeed'],
        'connections': data['configuredConnections'],
        'targetConnections': data['targetConnections'],
        'connectionAdjustment': data['connectionAdjustment'],
        'slowReassignments': data['slowReassignments'],
        'active': data['activeConnections'],
        'retries': data['retryCount'],
        'rangeSupported': data['rangeSupported'],
        'liveRequests': data['connectionDiagnostics'],
        'recentRequests': data['recentRequests'],
      });
      if (!mounted) return;
      await showAppDialog<void>(
        context: context,
        useRootNavigator: false,
        builder: (dialogContext) => WindowAlertDialog(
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
      draftHttpVerification = updated.httpVerification;
      settingsError = httpLimitError = null;
    });
    unawaited(
      engine.resetConfiguredLimits().catchError((Object _) {
        if (mounted) setState(() => settingsError = '设置已恢复默认，下载引擎将在下次启动时应用');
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
          updated.httpVerification == before.httpVerification &&
          updated.httpLimitKiB == before.httpLimitKiB) {
        return;
      }
      setState(() {
        settings = updated;
        settingsDirectoryController.text = updated.directory;
        if (draftConnections == before.connections) {
          draftConnections = updated.connections;
        }
        if (draftHttpVerification == before.httpVerification) {
          draftHttpVerification = updated.httpVerification;
        }
        if (draftTaskLimit == before.taskLimit) {
          draftTaskLimit = updated.taskLimit;
        }
        if (httpLimitController.text == '${before.httpLimitKiB}') {
          httpLimitController.text = '${updated.httpLimitKiB}';
        }
        settingsError = null;
      });
      if (before.httpLimitKiB != updated.httpLimitKiB) {
        await engine.setHttpDownloadLimit(updated.httpLimitKiB);
      }
      if (before.httpVerification != updated.httpVerification) {
        await engine.setHttpVerification(updated.httpVerification);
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
    final verified = <DownloadTask, Map<String, String>>{};
    // Temporary snapshots only. Never persist these as original download IDs.
    final legacy = <DownloadTask, String>{};
    final pending = <DownloadTask>{};
    final paths = <(DownloadTask, String, bool)>[];
    for (final task in targets) {
      if (task.state != 'complete') {
        pending.add(task);
        continue;
      }
      if (task.completedFiles.isEmpty) {
        final path = task.outputPath;
        final root = task.downloadDirectory;
        if (path != null && root != null && File(path).isAbsolute &&
            Directory(root).isAbsolute &&
            File(path).uri.normalizePath().toString().startsWith(
                Directory(root).uri.normalizePath().toString()) &&
            FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.file) {
          final stamp = await downloadFileIdentity(File(path));
          if (!mounted) return;
          if (stamp != null && (task.playbackIdentity == null || task.playbackIdentity == stamp)) {
            legacy[task] = path;
            verified[task] = {path: stamp};
          }
        }
        paths.add((task, path ?? task.filename ?? task.kind, false));
      }
      for (final entry in task.completedFiles.entries) {
        final file = File(entry.key);
        final matches = file.isAbsolute && entry.value.isNotEmpty &&
            await downloadFileIdentity(file) == entry.value;
        if (!mounted) return;
        if (matches) (verified[task] ??= {})[entry.key] = entry.value;
        paths.add((task, entry.key, matches));
      }
    }
    final protected = paths.where((item) => !item.$3 && !legacy.containsKey(item.$1)).length;
    final canDelete = verified.isNotEmpty || pending.isNotEmpty;
    var deleteFiles = withFiles && canDelete;
    final folderName = folderPath?.split('/').last;
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, updateDialog) => WindowAlertDialog(
          title: Text(
            folderName != null
                ? '删除“$folderName”中的 ${targets.length} 个任务？'
                : targets.length == 1
                ? '移除下载任务？'
                : '删除这 ${targets.length} 个任务？',
          ),
          legacyCloseButton: IconButton(
            tooltip: '关闭',
            onPressed: () => Navigator.pop(dialogContext, false),
            icon: const Icon(Icons.close, size: 18),
          ),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (paths.isNotEmpty)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 160),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: paths.length,
                      itemBuilder: (context, index) {
                        final (task, path, matches) = paths[index];
                        return Row(children: [
                          Expanded(child: Tooltip(
                            message: path,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(path.replaceAll('\\', '/').split('/').last,
                                      style: Theme.of(context).textTheme.titleSmall,
                                      maxLines: 1, overflow: TextOverflow.ellipsis),
                                  Text(path,
                                      style: Theme.of(context).textTheme.bodySmall,
                                      maxLines: 1, overflow: TextOverflow.ellipsis),
                                ],
                              ),
                            ),
                          )),
                          if (!matches) Padding(
                            padding: const EdgeInsets.only(left: 8),
                            child: Text(legacy.containsKey(task) ? '无文件标识' : '文件已变更或不可用',
                                style: Theme.of(context).textTheme.labelMedium),
                          ),
                          IconButton(
                            tooltip: '打开所在目录',
                            icon: const Icon(Icons.folder_open_outlined, size: 19),
                            onPressed: () => openTaskFolder(task, output: path),
                          ),
                        ]);
                      },
                    ),
                  ),
                if (protected > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text('有 $protected 项无法确认是下载时的原文件，将保留本地文件。'),
                  ),
                if (legacy.isNotEmpty)
                  Text('有 ${legacy.length} 项缺少原文件标识，删除文件前需要再次确认。'),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('同时删除本地文件'),
                  subtitle: verified.isEmpty ? null : Text(Platform.isWindows
                      ? '文件将移到回收站，无法回收时保留文件。'
                      : '文件将从磁盘永久删除。'),
                  value: deleteFiles,
                  onChanged: canDelete
                      ? (value) => updateDialog(() => deleteFiles = value ?? false)
                      : null,
                ),
              ],
            ),
          ),
          actions: [
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(paths.isNotEmpty && !deleteFiles ? '仅移除任务' : '删除'),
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
    if (deleteFiles && legacy.isNotEmpty) {
      final files = legacy.values.toList();
      final accepted = await showAppDialog<bool>(
        context: context,
        useRootNavigator: false,
        builder: (dialog) => WindowAlertDialog(
          title: const Text('确认删除无标识文件？'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('无法确认以下文件是否为下载时的原文件。请核对完整路径，避免误删同名文件。'),
                const SizedBox(height: 12),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 180),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: files.length,
                    itemBuilder: (_, i) => Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(files[i]),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            OutlinedButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Theme.of(dialog).colorScheme.error),
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(Platform.isWindows ? '确认移入回收站' : '确认永久删除'),
            ),
          ],
        ),
      );
      if (!mounted || accepted != true) return;
    }
    var kept = 0;
    Future<void> remove(DownloadTask task, String? folder) => removeTask(
      task,
      deleteFiles && (pending.contains(task) || verified.containsKey(task)),
      approved: verified[task] ?? const {},
      legacyPath: legacy[task],
      inBatch: batch || folderPath != null,
      onKept: () => kept++,
      selectedFolder: folder,
    );
    if (batch || folderPath != null) {
      final selectedFolders = deleteFiles && folderPath == null
          ? _foldersForBatchDelete(targets)
          : const <DownloadTask, String>{};
      await runTaskBatch(
        targets,
        (task) => remove(task, folderPath ?? selectedFolders[task]),
        label: '移除任务',
      );
    } else {
      await remove(targets.single, null);
    }
    if (kept > 0 && mounted) {
      _showTaskMessage('$kept 个文件已变更或无法回收，已保留在原位置');
    }
  }

  Future<void> removeTask(
    DownloadTask task,
    bool deleteFiles, {
    required Map<String, String> approved,
    required String? legacyPath,
    required bool inBatch,
    required VoidCallback onKept,
    String? selectedFolder,
  }) async {
    if (!tasks.contains(task) || task.pendingAction != null) {
      if (inBatch) throw StateError('任务已移除或正在处理');
      return;
    }
    if (task.submitting) {
      if (inBatch) throw StateError('任务正在提交，请稍后再删除');
      _showTaskMessage('任务正在提交，请稍后再删除');
      return;
    }
    setState(() => task.pendingAction = '正在删除...');
    try {
      if (task._browserFileTransferId case final id?) {
        final terminal = Completer<void>();
        _browserFileCancelWaiters[id] = terminal;
        try {
          final accepted = await BrowserHome.controlBrowserFileDownload(id, 'cancel');
          if (!accepted && _browserFileTransfers[id] == task) {
            throw StateError('无法取消浏览器下载');
          }
          await terminal.future.timeout(
            const Duration(seconds: 10),
            onTimeout: () => throw StateError('浏览器尚未确认取消'),
          );
        } finally {
          _browserFileCancelWaiters.remove(id);
        }
        if (!mounted || !tasks.contains(task)) return;
        if (task.state == 'complete') {
          const message = '下载刚完成，已保留文件和记录';
          if (inBatch) throw StateError(message);
          setState(() => task.pendingAction = null);
          _showTaskMessage(message);
          return;
        }
      }
      if (task._streamDownload case final download?) {
        task.hlsControl?.cancel();
        await download;
      }
      final complete = task.state == 'complete';
      var partialFiles = const <String, String>{};
      final http = task.gid?.startsWith('http-') == true;
      if (http) {
        try {
          if (deleteFiles && task.state != 'complete') {
            await engine.removeHttpFiles(task.gid!);
          } else {
            await engine.remove(task.gid!);
          }
        } on DownloadTaskNotFound {
          // A missing engine task never authorizes deleting a cached path.
        }
      } else if (deleteFiles && !complete && task.gid?.startsWith('bt-') == true) {
        // The list can be one poll behind the engine. In particular a BT
        // task may have just published its files while the dialog was open.
        try {
          var status = await engine.status(task.gid!);
          if (status['status'] == 'active' || status['status'] == 'waiting') {
            await engine.pause(task.gid!);
            status = await engine.status(task.gid!);
          }
          if (status['status'] != 'paused' || status['checkingLocalFiles'] == true) {
            onKept();
          } else {
            partialFiles = await identifyDownloads([
              for (final item in status['files'] as List? ?? const [])
                if (item is Map && item['path'] is String)
                  item['path'] as String,
            ], task.downloadDirectory ?? settings.directory);
          }
        } on DownloadTaskNotFound {
          if (task.outputPath != null) onKept();
        }
      }
      if (!http &&
          task.gid != null &&
          task.hasEngineTask &&
          (task.kind == 'ED2K' || !['complete', 'error', 'removed'].contains(task.state))) {
        try {
          await engine.remove(task.gid!);
        } on DownloadTaskNotFound {
          // Removing an already absent task is successful.
        }
        task.state = 'removed';
      }
      final fileParents = <Directory>[];
      if (deleteFiles) {
        final entries = complete ? approved : partialFiles;
        if (complete && entries.isEmpty) onKept();
        for (final entry in entries.entries) {
          final file = File(entry.key);
          final authorized = legacyPath == null
              ? task.completedFiles[entry.key] == entry.value
              : task.completedFiles.isEmpty && task.outputPath == legacyPath &&
                  entry.key == legacyPath;
          if ((complete && !authorized) ||
              !await removeVerifiedDownload(file, entry.value)) {
            onKept();
          } else if (selectedFolder != null) {
            fileParents.add(file.parent);
          }
        }
      }
      await _clearHlsParts(task);
      if (deleteFiles && selectedFolder != null) {
        await removeEmptyDownloadFolders(selectedFolder, fileParents);
      }
      if (mounted) {
        setState(() => _removeTaskRow(task));
      }
      if (!inBatch) await persistHistory();
    } catch (error) {
      if (mounted) {
        setState(() => task.pendingAction = null);
        if (inBatch) rethrow;
        persistHistory();
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('删除失败，任务已保留：$error')));
      }
    }
  }

  void _removeTaskRow(DownloadTask task) {
    tasks.remove(task);
    batchSelection.remove(task);
    if (batchSelection.isEmpty) _selectedCompletedFolders.clear();
  }

  Future<void> restoreHistoryAndPending() async {
    final hadHistory = history.hasSnapshot;
    try {
      final records = history.load();
      var skipped = history.invalidEntries;
      for (final record in records) {
        try {
          final task = DownloadTask.fromRecord(record);
          if (task.gid == null && task.hlsPage == null &&
              const {'正在提交', 'waiting', 'active', 'paused', '连接中断'}.contains(task.state)) {
            final id = task.submissionId;
            if (id != null && RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
              task.gid = 'http-r-$id';
              task.state = 'waiting';
            } else {
              task.markMissing();
            }
          }
          tasks.add(task);
        } on FormatException {
          skipped++;
        } on TypeError {
          skipped++;
        }
      }
      if (skipped > 0 || history.recoveredSnapshot) {
        history.preserveDamagedHistory();
        historyError = history.recoveredSnapshot
            ? '任务历史已损坏，已保留原文件并载入可恢复的记录'
            : '已跳过 $skipped 条异常任务记录，其余记录可正常保存';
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
    final existing = tasks.map((task) => task.outputPath).toSet();
    for (final entry in directory.listSync(followLinks: false)) {
      if (entry is! File || entry.path.endsWith('.aria2') ||
          entry.path.endsWith('.clear-part')) {
        continue;
      }
      if (File('${entry.path}.aria2').existsSync()) continue;
      if (!existing.add(entry.path)) continue;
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

  Future<bool> applyBrowserFileTransfer(BrowserFileTransfer transfer) async {
    try {
      return await _applyBrowserFileTransfer(transfer);
    } finally {
      if (const {'complete', 'interrupted', 'canceled'}.contains(transfer.status)) {
        _browserFileCancelWaiters.remove(transfer.id)?.complete();
      }
    }
  }

  Future<bool> _applyBrowserFileTransfer(BrowserFileTransfer transfer) async {
    if (!mounted) return false;
    final id = transfer.id;
    if (_finishedBrowserFileTransfers.contains(id)) return true;
    final existing = _browserFileTransfers[id];
    final live = transfer.status == 'active' || transfer.status == 'paused';
    final completed = transfer.status == 'complete';
    final canceled = transfer.status == 'canceled';
    if (!live && !completed && !canceled && transfer.status != 'interrupted') {
      return false;
    }
    if (!live) {
      _finishedBrowserFileTransfers.add(id);
      _browserFileTransfers.remove(id);
    }
    if (canceled) {
      if (existing == null) return true;
      setState(() => _removeTaskRow(existing));
      return persistHistory();
    }

    final address =
        _browserDownloadAddress(transfer.url) ?? existing?.downloadLink;
    final file = File(transfer.path);
    final directory = file.isAbsolute ? file.parent.path : null;
    final saved = completed && directory != null;
    final completedAt = saved ? DateTime.now().millisecondsSinceEpoch : null;
    final completedFiles = saved
        ? await identifyDownloads([file.path], directory)
        : const <String, String>{};
    if (!mounted) return false;
    // Removing a task can race with the native file identity lookup.
    if (existing != null && !tasks.contains(existing)) return true;

    final task = existing ?? DownloadTask(address ?? '', '浏览器下载');
    final previous = (
      task.state,
      task.source,
      task.filename,
      task.downloadDirectory,
    );
    final received = max(0, transfer.received);
    final total = transfer.total;
    final progress = saved
        ? 1.0
        : total > 0
        ? (received / total).clamp(0.0, 1.0).toDouble()
        : 0.0;
    final speed = transfer.status == 'active' ? max(0, transfer.speed) : 0;
    setState(() {
      if (existing == null) tasks.add(task);
      if (live) _browserFileTransfers[id] = task;
      task
        .._browserFileTransferId = live ? id : null
        .._browserFileSizeUnknown = total <= 0
        ..state = saved ? 'complete' : live ? transfer.status : 'error'
        ..progress = progress
        ..progressDetail = total > 0
            ? '${formatTransferBytes(received)} / ${formatTransferBytes(total)} · ${(progress * 100).toStringAsFixed(1)}%'
            : received > 0
            ? '已下载 ${formatTransferBytes(received)}'
            : ''
        ..downloadBytesPerSecond = speed
        ..speed = speed > 0 ? '${formatTransferBytes(speed)}/s' : ''
        ..errorMessage = live || saved
            ? null
            : completed
            ? '浏览器未返回有效的保存位置'
            : '浏览器下载已中断';
      if (address != null) task.source = address;
      if (transfer.name.isNotEmpty) task.filename = transfer.name;
      if (directory != null) task.downloadDirectory = directory;
      if (saved) {
        task
          ..source = file.path
          ..filename = file.uri.pathSegments.lastOrNull
          ..outputPath = file.path
          ..completedAt = completedAt
          ..completedFiles = completedFiles;
        if (address != null) {
          task._newDownloadInput = _NewDownloadInput(task.recordId, address);
        }
        batchSelection.remove(task);
      }
    });
    final current = (
      task.state,
      task.source,
      task.filename,
      task.downloadDirectory,
    );
    if (existing == null || !live || previous != current) {
      return await persistHistory() && (!completed || saved);
    }
    return true;
  }

  Future<void> _saveTaskPlayback(DownloadTask task) async {
    if (mounted) setState(() {});
    if (!historyLoaded) return;
    task.playbackRevision++;
    try {
      await history.savePlayback(task.recordId, task.playbackRecord());
      if (mounted && historyError == '视频进度保存失败，请检查本地数据目录') {
        setState(() => historyError = null);
      }
    } catch (_) {
      if (mounted) setState(() => historyError ??= '视频进度保存失败，请检查本地数据目录');
    }
  }

  ValueChanged<String>? _rememberPreview(_NewDownloadInput? input) {
    if (input == null) return null;
    return (name) {
      if (input.recorded) return;
      try {
        history.downloadLinks.remember([
          MapEntry(input.id, (
            address: input.address,
            name: name,
            completedAt: DateTime.now().millisecondsSinceEpoch,
            inBrowser: false,
          )),
        ]);
        input.recorded = true;
      } on Exception {
        _showTaskMessage('无法保存下载记录，请检查本地数据目录');
      }
    };
  }

  void _rememberCompletedDownloadLinks({bool reportFailure = false}) {
    final completed = <MapEntry<String, DownloadLinkEntry>>[
      for (final task in tasks)
        if (task._newDownloadInput case final input?
            when task.state == 'complete' && task.outputPath?.isNotEmpty == true)
          MapEntry(input.id, (
            address: input.address,
            name: task.filename ?? '',
            completedAt: task.completedAt ?? DateTime.now().millisecondsSinceEpoch,
            inBrowser: task._isBrowserFileDownload,
          )),
    ];
    if (completed.isEmpty) return;
    try {
      history.downloadLinks.remember(completed);
    } on Exception {
      // Keep pending inputs in the task store so the next save can retry.
      if (reportFailure) _showTaskMessage('无法保存下载记录，请检查本地数据目录');
      return;
    }
    final recorded = completed.map((item) => item.key).toSet();
    for (final task in tasks) {
      if (recorded.contains(task._newDownloadInput?.id)) {
        task._newDownloadInput = null;
      }
    }
  }

  Future<bool> persistHistory() async {
    if (!historyLoaded) return false;
    _rememberCompletedDownloadLinks();
    try {
      await history.save(tasks.map((task) => task.toRecord()).toList());
      if (mounted && historyError == '任务历史保存失败，请检查本地数据目录') {
        setState(() => historyError = null);
      }
      return true;
    } catch (_) {
      historyError = '任务历史保存失败，请检查本地数据目录';
      if (mounted) setState(() {});
      return false;
    }
  }

  Future<bool> restorePending() async {
    if (!_isDesktop && widget.downloadEngine == null) {
      return true;
    }
    try {
      await engine.setDownloadTaskLimit(settings.taskLimit);
      await engine.ensureReady();
      await engine.setHttpVerification(settings.httpVerification);
      if (settings.httpLimitKiB > 0) {
        await engine.setHttpDownloadLimit(settings.httpLimitKiB);
      }
      final knownIds = tasks.map((task) => task.gid).toSet();
      final pending = await engine.pending();
      if (!mounted) return true;
      final byId = {for (final task in tasks) if (task.gid != null) task.gid!: task};
      final bySubmission = {
        for (final task in tasks)
          if (task.submissionId != null) task.submissionId!: task,
      };
      for (final item in pending) {
        final gid = item['gid'] as String?;
        if (gid == null) continue;
        final existing = byId[gid] ?? bySubmission[item['submissionId']];
        if (existing != null) {
          if ((restoring || existing.gid == null) && existing.pendingAction == null) {
            existing.gid = gid;
            existing.errorMessage = null;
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
            ..submissionId = item['submissionId'] as String?
            ..gid = gid
            ..state = '${item['status']}'
            ..downloadDirectory = item['dir'] as String?
            ..outputPath = first?['path'] as String?,
        );
        byId[gid] = tasks.last;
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
      // Capture revisions before the batch request. The same gid survives a
      // link update or a skip, even when the RPC finishes before this poll.
      final revisions = {
        for (final task in tasks)
          if (task.needsStatus) task: task._statusRevision,
      };
      final ids = [
        for (final task in revisions.keys)
          if (task.refreshDelay <= 0 && task.gid!.startsWith('http-'))
            task.gid!,
      ];
      Map<String, Map<String, dynamic>> batch = const {};
      if (ids.length > 1 || ids.isNotEmpty && _waitingPreview.isNotEmpty) {
        try {
          batch = await engine.httpProgress(ids);
        } on StateError {
          // Versions before batch queries can still answer tellStatus.
        } catch (_) {
          // Individual requests below retain the per-task backoff.
        }
        if (!mounted) return;
      }
      Future<void> refreshTask(DownloadTask task) async {
        final revision = revisions[task];
        bool current(String? id) =>
            mounted &&
            task._statusRevision == revision &&
            task.pendingAction == null &&
            task.gid == id &&
            tasks.contains(task);
        if (!task.needsStatus || task._statusRevision != revision) return;
        if (task.refreshDelay > 0) {
          task.refreshDelay--;
          return;
        }
        task._checkRestoredQuarkFailure = false;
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
          task.source,
        );
        final displayBefore = (
          task.progress,
          task._displayProgress,
          task._remoteVerificationGeneration,
          task.checkingLocalFiles,
          task.speed,
          task.downloadBytesPerSecond,
          task.connections,
        );
        try {
          final originalId = task.gid!;
          var data = batch[originalId] ?? await engine.status(originalId);
          if (!current(originalId)) return;
          final directory = data['dir'];
          final followed = data['followedBy'] as List?;
          if (followed != null && followed.isNotEmpty) {
            final nextId = followed.first as String;
            data = await engine.status(nextId);
            if (!current(originalId)) return;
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
          if (data['status'] == 'complete') {
            final id = task.gid;
            final outputs = await identifyDownloads([
              for (final item in files ?? const [])
                if (item is Map && item['selected'] != 'false' && item['selected'] != false &&
                    item['path'] is String) item['path'] as String,
            ], task.downloadDirectory ?? settings.directory);
            if (!current(id)) return;
            task.completedFiles = outputs;
          }
          // A share replacement remains provisional until the engine has
          // verified the old ranges and saved the new checkpoint.
          final source = data['sourceUrl'];
          if (task.kind == CloudPlatform.quark.label &&
              data['provider'] == 'quark' && data['gid'] == task.gid &&
              source is String && source != task.source) {
            final share = CloudShare.parse(source);
            if (share != null && share.platform == CloudPlatform.quark &&
                source == Uri.https('pan.quark.cn', '/s/${share.id}').toString()) {
              task.source = source;
            }
          }
          task.state = '${data['status']}';
          final queuePosition = data['queuePosition'] as int?;
          displayChanged |= task.queuePosition != queuePosition;
          task.queuePosition = queuePosition;
          task.connectionFailures = 0;
          task.refreshDelay = task.state == 'paused' ? 9 : 0;
          if (task.state == 'complete') {
            task.completedAt ??= DateTime.now().millisecondsSinceEpoch;
            batchSelection.remove(task);
          }
          task.errorMessage = task.state == 'error'
              ? '${data['errorMessage'] ?? ''}'
              : null;
          final retryOriginal = task.state == 'error' && data['quarkRetryOriginal'] == true;
          displayChanged |= task._quarkRetryOriginal != retryOriginal;
          task._quarkRetryOriginal = retryOriginal;
          if (data['configuredConnections'] is int) {
            task.connections = data['configuredConnections'] as int;
          }
          final phase = data['verificationPhase'];
          final generation = data['verificationGeneration'];
          task._remoteVerificationGeneration =
              task.state == 'active' &&
                  data['canSkipRemoteVerification'] == true &&
                  generation is int &&
                  (phase == 'remote' || phase == 'stream') &&
                  (_canReplaceSource(task) ||
                      (_canReplaceQuarkShare(task) &&
                          data['provider'] == 'quark' &&
                          data['gid'] == task.gid &&
                          data['sourceUrl'] == task.source))
              ? generation
              : null;
          final checkingShare = data['quarkReplacementPending'] == true &&
              task.state == 'active';
          final verifying = checkingShare || data['verifyingContent'] == true ||
              task._remoteVerificationGeneration != null;
          final background = phase == 'background';
          if (!verifying && !background && data['activeConnections'] != null) {
            final active = data['activeConnections'];
            final configured = data['configuredConnections'];
            final retries = data['retryCount'];
            final mode = data['rangeSupported'] == true ? '分段' : '单连接';
            task.progressDetail +=
                ' · $mode · 连接 $active/$configured · 累计重试 $retries';
            final target = data['targetConnections'];
            if (task.state == 'active' && target is int &&
                target > 0 && target != configured) {
              task.progressDetail += ' · 动态目标 $target';
            }
          }
          final integrity = data['integrityStatus'] as String? ?? '';
          task._verificationDetail = null;
          if (background) {
            task._verificationDetail = '$integrity · ${task.progressDetail}';
          } else if (verifying) {
            final fallback = checkingShare ? '正在校验新的夸克链接' : '正在核对远程内容';
            task._verificationDetail = '${integrity.isEmpty ? fallback : integrity} · 已下载 ${formatTransferBytes(done)} / ${formatTransferBytes(total)}';
          } else if (integrity.isNotEmpty) {
            task.progressDetail += ' · $integrity';
          }
          final bytes = int.tryParse('${data['downloadSpeed']}') ?? 0;
          if (task.gid!.startsWith('http-')) {
            if (task.state == 'active' && !verifying) {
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
          task.speed = task.state == 'active' && !task.checkingLocalFiles && !verifying
              ? '${formatTransferBytes(bytes)}/s'
              : '';
          task.downloadBytesPerSecond = verifying ? 0 : bytes;
        } on DownloadTaskNotFound {
          if (!current(before.$1)) return;
          task.markMissing();
        } catch (_) {
          if (!current(before.$1)) return;
          task.state = '连接中断';
          task.connectionFailures = min(task.connectionFailures + 1, 5);
          task.refreshDelay = (1 << task.connectionFailures) - 1;
        }
        if (task.state == '连接中断' || task.state == 'error') {
          task._remoteVerificationGeneration = null;
          task._verificationDetail = null;
          task.speed = '';
          task.downloadBytesPerSecond = 0;
        }
        displayChanged |=
            displayBefore !=
            (
              task.progress,
              task._displayProgress,
              task._remoteVerificationGeneration,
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
              task.source,
            )) {
          historyChanged = true;
        }
      }

      final pending = revisions.keys.iterator;
      Future<void> refreshNext() async {
        while (mounted && pending.moveNext()) {
          await refreshTask(pending.current);
        }
      }

      await Future.wait(List.generate(4, (_) => refreshNext()));
      if (historyChanged && !batchBusy) persistHistory();
      if (mounted && (historyChanged || displayChanged)) setState(() {});
    } finally {
      polling = false;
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
    engine.dispose();
    super.dispose();
  }

  String _newSubmissionId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<void> submit(
    DownloadTask task, {
    ({QuarkShareSession? session, QuarkShareEntry file, List<String> folders})? quark,
  }) async {
    task.downloadDirectory ??= settings.directory;
    task.connections ??= settings.connections;
    if (!_isDesktop || (!Platform.isWindows && !Platform.isMacOS && task.kind == 'ED2K')) {
      task.state = '当前平台下载引擎尚未接入';
      persistHistory();
      if (mounted) setState(() {});
      return;
    }
    final cloudShare = CloudShare.parse(task.source);
    if (quark == null && (cloudShare != null || task.kind == '夸克网盘')) {
      task.state = '${cloudShare?.platform.label ?? task.kind}分享下载尚未接入';
    } else {
      task.submitting = true;
      var submittingHttp = false;
      try {
        if (task.torrentBytes == null &&
            task.kind != 'ED2K' &&
            !task.source.startsWith('magnet:')) {
          task.submissionId ??= _newSubmissionId();
          task.state = '正在提交';
          if (!await persistHistory()) {
            throw StateError('无法保存任务，已暂停提交，请检查本地数据目录后重试');
          }
          if (!mounted || !tasks.contains(task)) return;
        }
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
        submittingHttp = task.submissionId != null;
        if (task.kind == 'ED2K') {
          final replacingLegacyTask = task.isLegacyEd2k;
          task.gid = await engine.addAmuleEd2k(task.source, directory: task.downloadDirectory!);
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
                  submissionId: task.submissionId,
                  directory: task.downloadDirectory!,
                  connections: task.connections!,
                  passcode: quark.session!.token,
                  file: quark.file,
                )
              : await engine.addQuarkFile(
                  task.source,
                  submissionId: task.submissionId,
                  directory: task.downloadDirectory!,
                  connections: task.connections!,
                  session: quark.session,
                  file: quark.file,
                );
        } else if (task.kind == '抖音视频') {
          task.gid = await engine.addDouyinVideo(
            task.source,
            submissionId: task.submissionId,
            directory: task.downloadDirectory!,
            connections: task.connections!,
            title: task.filename ?? '抖音视频',
          );
        } else if (task.kind == 'B 站视频') {
          task.gid = await engine.addBilibiliVideo(
            task.source,
            submissionId: task.submissionId,
            directory: task.downloadDirectory!,
            connections: task.connections!,
            title: task.filename ?? 'B 站视频',
            audio: task.bilibiliAudio,
            audioBackups: task.bilibiliAudioBackups,
          );
        } else if (Uri.tryParse(task.source)?.scheme == 'magnet') {
          final selection = task.magnetSelection ?? await selectMagnetFiles(task.source);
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
                  submissionId: task.submissionId,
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
        task.errorMessage = null;
      } catch (error) {
        // A lost RPC reply doesn't mean the engine rejected the task.
        // Query its preassigned ID, even if it completed in the meantime.
        if (submittingHttp &&
            (error is IOException || error is TimeoutException || error is FormatException)) {
          task.gid = 'http-r-${task.submissionId}';
          task.state = 'waiting';
          task.errorMessage = null;
          task.refreshDelay = 0;
        } else {
          task.state = 'error';
          task.errorMessage = error is StateError
              ? error.message.toString()
              : error is FileSystemException
              ? '无法创建下载目录：${task.downloadDirectory}'
              : task.kind == 'ED2K'
              ? '无法创建 ED2K 下载任务'
              : '下载引擎启动失败，请重试';
        }
      } finally {
        task.submitting = false;
      }
    }
    if (_batch?.targets.contains(task) != true) persistHistory();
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
    return _isDesktop &&
        isVideo &&
        ((task.state == 'complete' && task.outputPath != null) ||
            (task.gid?.startsWith('http-') == true &&
                task.bilibiliAudio == null));
  }

  final _startingPlayback = <DownloadTask, Object>{};
  final _waitingPreview = <DownloadTask>{};

  String _playTaskLabel(DownloadTask task) => switch (task.state) {
    'complete' => '播放视频',
    'error' || 'paused' => '播放已下载部分',
    _ => '边下边看',
  };

  void _cancelPreview(DownloadTask task) {
    setState(() {
      _startingPlayback.remove(task);
      _waitingPreview.remove(task);
    });
  }

  File _completedVideoFile(DownloadTask task) {
    final file = File(task.outputPath!);
    return file.isAbsolute
        ? file
        : File(
            '${task.downloadDirectory ?? settings.directory}${Platform.pathSeparator}${file.path}',
          );
  }

  String? _expectedPlaybackIdentity(String path) {
    final key = videoPathKey(path);
    for (final task in tasks) {
      if (task.state != 'complete') continue;
      if (task.outputPath != null && videoPathKey(_completedVideoFile(task).path) == key) {
        return _taskPlaybackIdentity(task, path);
      }
      if (task.completedFiles[path] case final stamp?) return stamp;
    }
    return null;
  }

  String? _taskPlaybackIdentity(DownloadTask task, String path) {
    final known = task.playbackIdentity ?? task.completedFiles[path];
    if (known != null) return known;
    final key = videoPathKey(path);
    return task.completedFiles.entries
        .where((item) => videoPathKey(item.key) == key).firstOrNull?.value;
  }

  String? _playbackRecordId(DownloadTask task, {required bool completed}) {
    if (completed) return null;
    if (task.outputPath != null) return videoPathKey(_completedVideoFile(task).path);
    return task.gid == null ? null : 'task:${task.gid}';
  }

  VideoPlaybackHistory _videoHistory(
    DownloadTask task, {
    bool startOver = false,
    int? resumeMs,
  }) {
    final identity = task.playbackIdentity;
    bool current() => tasks.contains(task) && identity == task.playbackIdentity;
    return (
      resumePosition: () => startOver ? 0 : resumeMs ?? task.playbackPositionMs,
      savedTracks: () => task.playbackTracks,
      onTracks: (tracks) {
        if (!current() || task.playbackTracks == tracks) return;
        task.playbackTracks = tracks;
        unawaited(_saveTaskPlayback(task));
      },
      onProgress: (position) {
        if (!current() || task.playbackPositionMs == position) return;
        task.playbackPositionMs = position;
        unawaited(_saveTaskPlayback(task));
      },
    );
  }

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

  Future<bool> _playRecordedDownload(
    VideoPlaybackRecord record,
    BuildContext playbackContext, {
    Future<void> Function(CastStartDialog)? showCastPicker,
  }) async {
    bool canPlay(DownloadTask task) => task.state == 'complete' ||
        (task.gid != null &&
            const {'active', 'waiting', 'paused', 'error'}.contains(task.state));
    final path = record.path;
    final key = path == null ? null : videoPathKey(path);
    final downloadId = record.downloadId;
    final byId = downloadId == null ? null : tasks.where((task) =>
        task.gid == downloadId && canPlay(task)).firstOrNull;
    final task = byId ?? (key == null ? null : tasks.where((task) =>
        canPlay(task) && task.outputPath != null &&
        videoPathKey(_completedVideoFile(task).path) == key).firstOrNull);
    if (task == null) return false;
    if (task.state == 'complete' &&
        (task.outputPath == null || !await _completedVideoFile(task).exists())) {
      return false;
    }
    if (!mounted || !playbackContext.mounted) return true;
    if (task.pendingAction != null) {
      _showTaskMessage('下载任务正在处理，请稍后重试');
      return true;
    }
    await playTask(
      task,
      resumeMs: record.positionMs,
      playbackContext: playbackContext,
      castDirectly: showCastPicker != null,
      castRecord: record,
      showCastPicker: showCastPicker,
    );
    return true;
  }

  Future<void> playTask(
    DownloadTask task, {
    bool Function()? stillRequested,
    bool startOver = false,
    int? resumeMs,
    bool castDirectly = false,
    VideoPlaybackRecord? castRecord,
    BuildContext? playbackContext,
    Future<void> Function(CastStartDialog)? showCastPicker,
  }) async {
    if (_startingPlayback.containsKey(task) || task.pendingAction != null) return;
    final request = Object();
    bool canContinue() =>
        mounted &&
        identical(_startingPlayback[task], request) &&
        (playbackContext?.mounted ?? true) &&
        tasks.contains(task) &&
        (stillRequested?.call() ?? true);
    _startingPlayback[task] = request;
    if (!canContinue()) {
      _startingPlayback.remove(task);
      return;
    }
    setState(() {
      if (task.state != 'complete') _waitingPreview.add(task);
    });
    try {
      final activeTime = clock.stopwatch();
      final queuedTime = clock.stopwatch();
      while (canContinue()) {
        // A stopped download has a read-only local preview. Retrying here
        // would require valid credentials and could restart non-range files.
        if (task.state == 'complete' ||
            task.state == 'paused' ||
            task.state == 'error') {
          break;
        }
        if (task.state == 'active') {
          queuedTime.stop();
          activeTime.start();
          final status = await engine.status(task.gid!);
          if ((int.tryParse('${status['totalLength']}') ?? 0) > 0 ||
              activeTime.elapsed >= const Duration(seconds: 15)) {
            break;
          }
        } else if (task.state != 'waiting') {
          _showTaskMessage('未能开始播放，${task.statusLabel}');
          return;
        } else {
          activeTime.stop();
          queuedTime.start();
          if (queuedTime.elapsed >= const Duration(seconds: 90)) {
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: const Text('等待播放已超时，下载仍在排队'),
                action: SnackBarAction(
                  label: '继续等待',
                  onPressed: () {
                    if (!mounted ||
                        !tasks.contains(task) ||
                        !(playbackContext?.mounted ?? true)) {
                      return;
                    }
                    unawaited(
                      playTask(
                        task,
                        stillRequested: stillRequested,
                        startOver: startOver,
                        resumeMs: resumeMs,
                        castDirectly: castDirectly,
                        castRecord: castRecord,
                        playbackContext: playbackContext,
                        showCastPicker: showCastPicker,
                      ),
                    );
                  },
                ),
              ),
            );
            return;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      if (!canContinue()) return;
      final completed = task.state == 'complete';
      if (completed && task.outputPath == null) {
        _showTaskMessage('找不到下载的视频');
        return;
      }
      final media = completed
          ? (_isDesktop
                ? _completedVideoFile(task).absolute.path
                : task.outputPath!)
          : (await engine.previewUri(task.gid!)).toString();
      if (completed && !await File(media).exists()) {
        if (canContinue()) _showTaskMessage('找不到下载的视频');
        return;
      }
      if (!mounted || !canContinue()) return;
      if (playbackContext != null && !playbackContext.mounted) return;
      if (_waitingPreview.remove(task)) setState(() {});
      String? expectedIdentity;
      if (completed) {
        final records = BrowserHome.playbackRecordsOf(context);
        final previous = castRecord ?? records?.recordForPath(media);
        final stamp = _taskPlaybackIdentity(task, media);
        final recorded = previous == null ? null : records?.fileIdentity(previous);
        final check = await checkPlaybackFile(
          playbackContext ?? context, media, castRecord != null ? recorded ?? stamp : stamp ?? recorded,
          casting: castDirectly,
        );
        if (check == null || !mounted || !canContinue()) return;
        expectedIdentity = check.identity;
        if (check.replaced || (stamp != null && expectedIdentity != stamp)) {
          if (previous != null && expectedIdentity != null) {
            records?.acceptFileIdentity(previous, expectedIdentity);
          }
          task
            ..playbackIdentity = expectedIdentity
            ..playbackPositionMs = 0
            ..playbackTracks = null;
          unawaited(_saveTaskPlayback(task));
          if (check.replaced) {
            startOver = true;
            castRecord = null;
            resumeMs = 0;
          }
        }
      }
      if (playbackContext != null && !playbackContext.mounted) return;
      if (castDirectly) {
        await _castTaskVideo(
          task,
          media,
          completed: completed,
          expectedIdentity: expectedIdentity,
          resumeMs: startOver ? 0 : resumeMs,
          castRecord: castRecord,
          playbackContext: playbackContext,
          showCastPicker: showCastPicker,
        );
        return;
      }
      final title = task.filename ?? '视频播放';
      final playbackHistory = _videoHistory(
        task,
        startOver: startOver,
        resumeMs: resumeMs,
      );
      if (Platform.isMacOS) {
        final position = await _linuxFiles.invokeMethod<int>('playMedia', {
          'source': media,
          'title': title,
          'positionMs': playbackHistory.resumePosition(),
        });
        if (position != null && canContinue()) {
          task.playbackPositionMs = position;
          await _saveTaskPlayback(task);
        }
        return;
      }
      if (_isDesktop &&
          await BrowserHome.openVideoTab(
            playbackContext ?? context,
            media,
            title,
            history: playbackHistory,
            historyForFile: completed ? _historyForCompletedVideo : null,
            stillRequested: canContinue,
            playbackRecordId: _playbackRecordId(task, completed: completed),
            playbackDownloadId: task.gid,
            onRetry: (stillCurrent, fromStart) => playTask(
              task,
              stillRequested: stillCurrent,
              startOver: fromStart,
              resumeMs: resumeMs,
              playbackContext: playbackContext?.mounted == true ? playbackContext : null,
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
        if (playbackHistory.resumePosition() > 0)
          '--start=${playbackHistory.resumePosition() / 1000}',
        '--',
        media,
      ], mode: ProcessStartMode.detached);
    } on ProcessException catch (error) {
      if (!canContinue()) return;
      _showTaskMessage(
        castDirectly ? '无法开始投屏：$error' : '找不到 mpv，请安装后重试',
      );
    } catch (error) {
      if (!canContinue()) return;
      final detail = error is StateError ? error.message : error;
      _showTaskMessage('无法开始${castDirectly ? '投屏' : '播放'}：$detail');
    } finally {
      if (identical(_startingPlayback[task], request)) {
        _startingPlayback.remove(task);
        _waitingPreview.remove(task);
        if (mounted) setState(() {});
      }
    }
  }

  Future<void> openTaskFolder(DownloadTask task, {String? output}) async {
    try {
      await revealTaskInExplorer(
        downloadDirectory: task.downloadDirectory ?? settings.directory,
        outputPath: output ?? task.outputPath,
        gid: task.state == 'complete' ? null : task.gid,
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法打开下载目录')),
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
    if (_savingSettings) return;
    _savingSettings = true;
    var restoreSpeed = false;
    var restoreVerification = false;
    var restoreTasks = false;
    final previous = settings;
    try {
      final destination = Directory(directory);
      if (!destination.existsSync()) {
        await destination.create(recursive: true);
      }
      final updated = DownloadSettings(
        directory: directory,
        connections: draftConnections,
        httpLimitKiB: limit,
        httpVerification: draftHttpVerification,
        taskLimit: draftTaskLimit,
      );
      if (_isDesktop && updated.httpLimitKiB != settings.httpLimitKiB) {
        restoreSpeed = true;
        await engine.setHttpDownloadLimit(updated.httpLimitKiB);
      }
      if (_isDesktop && updated.httpVerification != settings.httpVerification) {
        restoreVerification = true;
        await engine.setHttpVerification(updated.httpVerification);
      }
      if (_isDesktop && updated.taskLimit != settings.taskLimit) {
        restoreTasks = true;
        await engine.setDownloadTaskLimit(updated.taskLimit);
      }
      settingsStore.save(updated);
      if (mounted) {
        setState(() {
          settings = updated;
          settingsError = null;
        });
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('下载设置已保存')));
      }
    } catch (error) {
      var rollbackFailed = false;
      if (restoreTasks) {
        try {
          await engine.setDownloadTaskLimit(previous.taskLimit);
        } catch (_) {
          rollbackFailed = true;
        }
      }
      if (restoreVerification) {
        try {
          await engine.setHttpVerification(previous.httpVerification);
        } catch (_) {
          rollbackFailed = true;
        }
      }
      if (restoreSpeed) {
        try {
          await engine.setHttpDownloadLimit(previous.httpLimitKiB);
        } catch (_) {
          rollbackFailed = true;
        }
      }
      if (mounted) {
        setState(
          () => settingsError = rollbackFailed
              ? '设置未保存，部分下载设置无法恢复，请重新保存：$error'
              : '无法保存下载设置：$error',
        );
      }
    } finally {
      _savingSettings = false;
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
                if (Platform.isWindows || Platform.isMacOS) ...[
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
                const Text('新建下载时会再次显示目录，也可以为单个任务修改。'),
                const SizedBox(height: 16),
                TextField(
                  controller: settingsDirectoryController,
                  decoration: InputDecoration(
                    labelText: '下载目录',
                    errorText: settingsError,
                  ),
                ),
                const SizedBox(height: 12),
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
                    DownloadSettings.maxTaskLimit,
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
                const Text(
                  'HTTP 续传校验',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final mode in HttpVerification.values)
                      ChoiceChip(
                        label: Text(mode.label),
                        selected: draftHttpVerification == mode,
                        onSelected: (_) =>
                            setState(() => draftHttpVerification = mode),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  engine.supportsHttpVerification
                      ? '${draftHttpVerification.description}'
                          '已开始的任务下次续传时生效。两种模式都会按需核对下载源，并在下载完成前执行完整校验。'
                      : '当前下载引擎暂不支持切换校验模式，更新引擎后将应用已保存的选择。',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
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
    final directoryController = TextEditingController(text: settings.directory);
    String? directoryError;
    return showAppDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, update) => WindowAlertDialog(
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
      final name = file.uri.pathSegments.last;
      final bytes = await file.readAsBytes();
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

  Future<void> downloadFromBrowser(
    String url,
    String name,
    BrowserDownloadFlow browser,
  ) async {
    if (name == youtubeDownloadAction) {
      final video = youtubeVideoUrl(url);
      if (video != null) await downloadYoutube(video, browser: browser);
      return;
    }
    final dash = name.startsWith(dashDownloadPrefix);
    if (dash || name.startsWith(hlsDownloadPrefix)) {
      final prefix = dash ? dashDownloadPrefix : hlsDownloadPrefix;
      final metadata = name.substring(prefix.length);
      final separator = metadata.indexOf('\n');
      await promptStreamVideo(
        Uri.parse(url),
        Uri.parse(separator < 0 ? metadata : metadata.substring(0, separator)),
        separator < 0 ? '' : metadata.substring(separator + 1),
        dash: dash,
        browser: browser,
      );
      return;
    }
    if (name.isEmpty) {
      if (DouyinLink.parse(url) case final link?) {
        await downloadDouyin(link, browser: browser);
        return;
      }
      if (BilibiliLink.parse(url) case final link?) {
        await downloadBilibili(link, useBrowserSession: true, browser: browser);
        return;
      }
    }
    await newTask(url: url, suggestedName: name, browser: browser);
  }

  Future<T?> _showDownloadDialog<T>(
    WidgetBuilder builder, {
    BrowserDownloadFlow? browser,
    bool barrierDismissible = true,
  }) =>
      browser?.showDialog<T>(builder, barrierDismissible: barrierDismissible) ??
      showDialog<T>(
        context: context,
        useRootNavigator: false,
        barrierDismissible: barrierDismissible,
        barrierColor: const Color(0x38251C22),
        builder: builder,
      );

  Future<bool> _openConfirmedDownload(BrowserDownloadFlow? browser) async {
    if (!mounted) return false;
    if (browser != null) {
      if (!await browser.openDownloads() || !mounted) return false;
      selectPage(0);
    }
    return true;
  }

  Future<void> downloadDouyin(
    DouyinLink link, {
    String? directory,
    int? connections,
    _NewDownloadInput? downloadInput,
    BrowserDownloadFlow? browser,
  }) async {
    final video = await _showDownloadDialog<VideoSelection>(
      (_) => FloatingDialogPresentation(
        child: DouyinVideoDialog(
          link: link,
          onPreviewReady: _rememberPreview(downloadInput),
        ),
      ),
      browser: browser,
    );
    if (video == null || !mounted) return;
    final download = DownloadTask(video.url.toString(), '抖音视频')
      .._newDownloadInput = downloadInput?.pending
      ..filename = video.title
      ..downloadDirectory = directory
      ..connections = connections;
    setState(() => tasks.add(download));
    await submit(download);
  }

  Future<void> downloadBilibili(
    BilibiliLink link, {
    String? directory,
    int? connections,
    _NewDownloadInput? downloadInput,
    bool useBrowserSession = false,
    BrowserDownloadFlow? browser,
  }) async {
    final selection = await _showDownloadDialog<VideoSelection>(
      (_) => FloatingDialogPresentation(
        child: BilibiliVideoDialog(
          link: link,
          engine: engine,
          useBrowserSession: useBrowserSession,
          onPreviewReady: _rememberPreview(downloadInput),
        ),
      ),
      browser: browser,
    );
    if (selection == null || !mounted) return;
    final download = DownloadTask(selection.url.toString(), 'B 站视频')
      .._newDownloadInput = downloadInput?.pending
      ..filename = selection.title
      ..bilibiliAudio = selection.audioUrl?.toString()
      ..bilibiliAudioBackups =
          selection.audioBackups.map((url) => url.toString()).toList()
      ..downloadDirectory = directory
      ..connections = connections;
    setState(() => tasks.add(download));
    await submit(download);
  }

  Future<void> downloadYoutube(
    Uri url, {
    String? directory,
    _NewDownloadInput? downloadInput,
    BrowserDownloadFlow? browser,
  }) async {
    final selection = await _showDownloadDialog<YoutubeSelection>(
      (_) => YoutubeVideoDialog(
        url: url,
        onPreviewReady: _rememberPreview(downloadInput),
      ),
      browser: browser,
    );
    if (selection == null || !mounted) return;
    final task = DownloadTask(url.toString(), 'YouTube 视频')
      .._newDownloadInput = downloadInput?.pending
      ..filename = selection.filename
      ..youtubeHeight = selection.height
      ..hlsPage = url.toString()
      ..downloadDirectory = directory ?? settings.directory;
    setState(() => tasks.add(task));
    unawaited(_runStreamVideo(task));
  }

  Future<void> promptStreamVideo(
    Uri playlist,
    Uri page,
    String title, {
    required bool dash,
    String? directory,
    int? connections,
    _NewDownloadInput? downloadInput,
    BrowserDownloadFlow? browser,
  }) async {
    final selection = await _showDownloadDialog<HlsSelection>(
      (_) => FloatingDialogPresentation(
        child: HlsVideoDialog(
          playlist: playlist,
          page: page,
          title: title,
          dash: dash,
          onPreviewReady: _rememberPreview(downloadInput),
        ),
      ),
      browser: browser,
      barrierDismissible: false,
    );
    if (selection == null || !mounted) return;
    enqueueStreamVideo(
      selection,
      dash: dash,
      downloadInput: downloadInput,
      directory: directory,
      connections: connections,
    );
  }

  void enqueueStreamVideo(
    HlsSelection selection, {
    required bool dash,
    String? directory,
    int? connections,
    _NewDownloadInput? downloadInput,
  }) {
    final task =
        DownloadTask(selection.playlist.toString(), dash ? 'DASH 视频' : 'HLS 视频')
          .._newDownloadInput = downloadInput?.pending
          ..filename = selection.filename
          ..hlsPage = selection.page.toString()
          ..downloadDirectory = directory ?? settings.directory
          ..connections = dash ? null : connections ?? settings.connections;
    setState(() => tasks.add(task));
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
      task.completedFiles = await identifyDownloads([file.path], file.parent.path);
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
      if (_batch?.targets.contains(task) != true) await persistHistory();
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

  Future<void> _openDownloadLinkHistory() async {
    _rememberCompletedDownloadLinks(reportFailure: true);
    final entry = await showAppDialog<DownloadLinkEntry>(
      context: context,
      builder: (_) => DownloadLinkHistoryDialog(history: history.downloadLinks),
    );
    if (entry == null || !mounted) return;
    if (entry.inBrowser) {
      await BrowserHome.openBrowserDownloadLink(context, entry.address);
      return;
    }
    final List<DownloadTask> batch;
    try {
      batch = _parseNewDownloads(
        entry.address,
        directory: settings.directory,
        connections: settings.connections,
        recordInput: false,
      );
      if (batch.length != 1) throw const FormatException('下载链接无效');
    } on FormatException catch (failure) {
      _showTaskMessage(failure.message);
      return;
    }
    taskSearchController.clear();
    _setTaskFilter(DownloadFilter.all);
    selectPage(0);
    await _submitNewDownloads(batch);
  }

  Future<void> newTask({
    String? url,
    String? suggestedName,
    BrowserDownloadFlow? browser,
  }) async {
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
    final result = await _showDownloadDialog<List<DownloadTask>>(
      (context) => StatefulBuilder(
        builder: (context, update) => FloatingDownloadDialog(
          title: '添加下载链接',
          subtitle: suggestedName?.isNotEmpty == true ? suggestedName : null,
          width: 600,
          action: TextButton(
            onPressed: () async {
              try {
                final data = await Clipboard.getData(Clipboard.kTextPlain);
                if (!context.mounted) return;
                final pasted = data?.text?.trim() ?? '';
                if (pasted.isEmpty) {
                  update(() => error = '剪贴板没有文本');
                  return;
                }
                final current = controller.text.trimRight();
                final text = current.isEmpty ? pasted : '$current\n$pasted';
                controller.value = TextEditingValue(
                  text: text,
                  selection: TextSelection.collapsed(offset: text.length),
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
                      autocorrect: false,
                      enableSuggestions: false,
                      onChanged: (_) {
                        if (directoryError != null) {
                          update(() => directoryError = null);
                        }
                      },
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
                            '电脑',
                            style: TextStyle(fontSize: 13, color: muted),
                          ),
                        ),
                        prefixIconConstraints: const BoxConstraints(),
                        suffixIcon: IconButton(
                          tooltip: '更改目录',
                          visualDensity: VisualDensity.compact,
                          onPressed: () async {
                            try {
                              final chosen = await browseDownloadDirectory(
                                directoryController.text.trim(),
                              );
                              if (chosen != null && context.mounted) {
                                update(() {
                                  directoryController.text = chosen;
                                  directoryError = null;
                                });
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
                                  try {
                                    final batch = _parseNewDownloads(
                                      value.text,
                                      directory: directory,
                                      connections: connections,
                                      recordInput: true,
                                      url: url,
                                      suggestedName: suggestedName,
                                    );
                                    Navigator.pop(context, batch);
                                  } on FormatException catch (failure) {
                                    update(() {
                                      if (!isValidDownloadDirectory(directory)) {
                                        directoryError = failure.message;
                                      } else {
                                        error = failure.message;
                                      }
                                    });
                                  }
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
      browser: browser,
    );
    if (result != null) await _submitNewDownloads(result, browser: browser);
  }

  Future<void> _submitNewDownloads(
    List<DownloadTask> result, {
    BrowserDownloadFlow? browser,
  }) async {
    for (final task in result) {
      if (!mounted) return;
      final input = task._newDownloadInput;
      if (youtubeVideoUrl(task.source) case final video?
          when Platform.isWindows || Platform.isMacOS) {
        await downloadYoutube(
          video,
          downloadInput: input,
          directory: task.downloadDirectory,
          browser: browser,
        );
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
            downloadInput: input,
            directory: task.downloadDirectory,
            connections: task.connections,
            browser: browser,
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
            downloadInput: input,
            directory: task.downloadDirectory,
          );
          continue;
        }
      }
      if (BilibiliLink.parse(task.source) case final link?
          when task.kind == 'B 站视频') {
        await downloadBilibili(
          link,
          downloadInput: input,
          directory: task.downloadDirectory,
          connections: task.connections,
          browser: browser,
        );
        continue;
      }
      final douyin = DouyinLink.parse(task.source);
      if (douyin != null) {
        await downloadDouyin(
          douyin,
          downloadInput: input,
          directory: task.downloadDirectory,
          connections: task.connections,
          browser: browser,
        );
        if (!mounted) return;
        continue;
      }
      final share = CloudShare.parse(task.source);
      if (share != null && share.platform == CloudPlatform.xunlei) {
        await openXunleiShare(context, share);
        continue;
      }
      if (share != null && share.platform.hasNativeSharePreview) {
        final client = NativeCloudShareClient(engine, share);
        final selection = await _showDownloadDialog<QuarkSelection>(
          (_) => QuarkShareDialog(
            share: share,
            client: client,
            onPreviewReady: _rememberPreview(input),
          ),
          browser: browser,
        );
        client.close();
        if (!mounted) return;
        if (selection != null) {
          if (!await _openConfirmedDownload(browser)) return;
          await enqueueCloudFiles(
            selection,
            downloadInput: input,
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
        if (Platform.isWindows || Platform.isMacOS) {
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
        final selection = await _showDownloadDialog<QuarkSelection>(
          (_) => QuarkShareDialog(
            share: share,
            cookie: cookie,
            onPreviewReady: _rememberPreview(input),
            resolveLink: (Platform.isWindows || Platform.isMacOS)
                ? (session, file) => engine.resolveQuarkShareLink(
                    Uri.https('pan.quark.cn', '/s/${share.id}').toString(),
                    session,
                    file,
                  )
                : null,
          ),
          browser: browser,
        );
        if (selection == null) continue;
        if (!await _openConfirmedDownload(browser)) return;
        await enqueueCloudFiles(
          selection,
          downloadInput: input,
          shareSource: Uri.https('pan.quark.cn', '/s/${share.id}').toString(),
          directory: task.downloadDirectory,
          connections: task.connections,
        );
        continue;
      }
      if (Uri.tryParse(task.source)?.scheme == 'magnet' &&
          _isDesktop) {
        task.magnetSelection = await selectMagnetFiles(
          task.source,
          browser: browser,
          onPreviewReady: _rememberPreview(input),
        );
        task._newDownloadInput = input?.pending;
        if (!mounted) return;
        if (task.magnetSelection == null) continue;
      }
      setState(() => tasks.add(task));
      await submit(task);
    }
  }

  Future<({String torrent, List<int> indices})?> selectMagnetFiles(
    String source, {
    BrowserDownloadFlow? browser,
    ValueChanged<String>? onPreviewReady,
  }) => selectBtFiles(
    engine.resolveMagnet(source),
    title: '选择磁力链接中的文件',
    loading: '正在向节点获取文件列表…',
    browser: browser,
    onPreviewReady: onPreviewReady,
  );

  Future<void> enqueueCloudFiles(
    QuarkSelection selection, {
    CloudPlatform platform = CloudPlatform.quark,
    _NewDownloadInput? downloadInput,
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
            .._newDownloadInput = downloadInput?.pending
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
    BrowserDownloadFlow? browser,
    ValueChanged<String>? onPreviewReady,
  }) {
    if (!mounted) return Future.value();
    return _showDownloadDialog<BtFileSelection>(
      (_) => BtFileDialog(
        preview: preview,
        title: title,
        loading: loading,
        onPreviewReady: onPreviewReady,
      ),
      browser: browser,
    );
  }

  bool canToggleTask(DownloadTask task) {
    if (task._isBrowserFileDownload) {
      return (task._browserFileTransferId != null &&
              (task.state == 'active' || task.state == 'paused')) ||
          (task.state == 'error' && task.downloadLink != null);
    }
    return (task.hlsPage != null &&
          ((task.state == 'active' && task.hlsControl?.canPause == true) ||
              (task._streamDownload == null &&
                  ['paused', 'error'].contains(task.state)))) ||
      !task.source.startsWith('baidu-cloud:') &&
          (task.gid != null ||
              (task.canResubmit && task.state == 'error')) &&
          (['active', 'waiting', 'paused', 'error'].contains(task.state) ||
              (task.kind == 'ED2K' && task.state == '连接中断'));
  }

  String taskActionLabel(DownloadTask task) => switch (task.state) {
    'error' when task._quarkRetryOriginal && task._failedQuarkShare != null => '用原分享续传',
    'error' when task.expiredQuarkShare != null => '重试并续传',
    'error' => '重试',
    'paused' => '继续',
    _ => '暂停',
  };

  Future<void> _retryQuarkShare(
    DownloadTask task,
    CloudShare share,
    _DownloadBatch? batch,
  ) async {
    final gid = task.gid!;
    bool current() => mounted && tasks.contains(task) && task.gid == gid;
    final status = await engine.status(gid);
    if (!current() || status['gid'] != gid) throw StateError('原下载任务已变更');
    final retryOriginal = status['quarkRetryOriginal'] == true;
    final generation = status['verificationGeneration'];
    if (retryOriginal != task._quarkRetryOriginal || (retryOriginal && generation is! int)) {
      throw StateError('原下载任务已变更，请刷新后重试');
    }
    final retry = batch?.quarkRetries[share.id] ??
        QuarkShareRetry(share, await engine.openQuarkPreviewClient());
    batch?.quarkRetries[share.id] = retry;
    try {
      final selection = await retry.resolve(
        status,
        confirm: (id) async {
          if (!current()) return null;
          final picked = await _showDownloadDialog<QuarkSelection>(
            (_) => QuarkShareDialog(
              share: share,
              client: retry.client,
              resumeFileId: id,
              resumeFileName: task.filename,
            ),
          );
          if (picked == null || picked.session == null || picked.files.length != 1) {
            return null;
          }
          return (session: picked.session!, file: picked.files.single.entry);
        },
      );
      if (!current()) throw StateError('原下载任务已变更');
      if (retryOriginal) {
        // Keep the previous source until the engine checks this selection.
        await engine.replaceQuarkShare(
          gid, task.source, generation as int, selection.session, selection.file,
        );
      } else {
        await engine.resumeQuarkShare(gid, selection.session, selection.file);
      }
    } on TimeoutException {
      throw StateError('重新确认夸克分享超时，已保留进度');
    } on IOException {
      throw StateError('无法连接夸克网盘，已保留进度');
    } finally {
      if (batch == null) retry.close();
    }
  }

  Future<void> toggleTask(DownloadTask task, {bool refreshAfter = true}) async {
    if (!canToggleTask(task) || task.pendingAction != null) {
      return;
    }
    if (task._isBrowserFileDownload) {
      await _toggleBrowserFileTransfer(task, inBatch: !refreshAfter);
      return;
    }
    if (task.isLegacyEd2k) {
      final confirmed = await showAppDialog<bool>(
        context: context,
        useRootNavigator: false,
        builder: (context) => WindowAlertDialog(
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
      if (confirmed != true || !mounted || !tasks.contains(task)) {
        if (!refreshAfter) throw StateError('已取消重新下载');
        return;
      }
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
    final share = task._retryableQuarkShare;
    setState(() => task.pendingAction = share != null
        ? '正在重新验证夸克分享…'
        : resuming ? '正在继续...' : '正在暂停...');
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
        } else if (share != null) {
          await _retryQuarkShare(task, share, refreshAfter ? null : _batch);
        } else {
          await engine.resume(task.gid!);
        }
      } else {
        await engine.pause(task.gid!);
      }
      if (mounted) {
        setState(() {
          task.state = resuming ? 'waiting' : 'paused';
          task.errorMessage = null;
          task.refreshDelay = 0;
          task.pendingAction = null;
          task.downloadBytesPerSecond = 0;
          if (!resuming) {
            task.speed = '';
          }
        });
      }
      if (refreshAfter) {
        persistHistory();
        await refresh();
      }
    } catch (error) {
      if (mounted) {
        setState(() => task.pendingAction = null);
        if (!refreshAfter) rethrow;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('操作失败：$error')));
      }
    }
  }

  Future<void> _toggleBrowserFileTransfer(
    DownloadTask task, {
    required bool inBatch,
  }) async {
    final address = task.state == 'error' ? task.downloadLink : null;
    final id = task._browserFileTransferId;
    if (id == null && address == null) return;
    final resuming = task.state == 'paused';
    setState(() => task.pendingAction = address != null
        ? '正在打开浏览器...'
        : resuming
        ? '正在继续...'
        : '正在暂停...');
    try {
      if (address != null) {
        await BrowserHome.openBrowserDownloadLink(context, address);
        return;
      }
      final accepted = await BrowserHome.controlBrowserFileDownload(
        id!,
        resuming ? 'resume' : 'pause',
      );
      if (!accepted && _browserFileTransfers[id] == task) {
        throw StateError(resuming ? '无法继续浏览器下载' : '无法暂停浏览器下载');
      }
    } catch (error) {
      if (inBatch) rethrow;
      _showTaskMessage('操作失败：$error');
    } finally {
      if (mounted && tasks.contains(task)) setState(() => task.pendingAction = null);
    }
  }

  Future<void> runTaskBatch(
    List<DownloadTask> targets,
    Future<void> Function(DownloadTask) action, {
    required String label,
  }) async {
    if (batchBusy || targets.isEmpty) return;
    final batch = _DownloadBatch(label, targets);
    setState(() => _batch = batch);
    try {
      for (final task in batch.targets) {
        if (!mounted) return;
        try {
          if (!tasks.contains(task)) throw StateError('任务已移除');
          await action(task);
        } catch (error) {
          batch.failed(task, error);
        }
        if (mounted) setState(() => batch.finished++);
      }
      if (mounted) await refresh();
    } finally {
      // One snapshot for the whole batch. Keep pre-submission saves and
      // explicit window-close flushes independent of this optimization.
      for (final retry in batch.quarkRetries.values) {
        retry.close();
      }
      if (mounted) setState(() => _batch = null);
      final saved = await persistHistory();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(batch.result(context, saved: saved));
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
        if (task.state == 'complete') task: completedFolderPath(task),
    };
    final folders = <DownloadTask, String>{};
    for (final folder in _selectedCompletedFolders.values) {
      final folderTasks = taskPaths.entries
          .where((task) => _isInCompletedFolder(task.value, folder))
          .map((task) => task.key);
      if (!folderTasks.every(selectedTasks.contains)) continue;
      final folderPath = _completedFolderLocation(folder);
      for (final task in folderTasks) {
        final previous = folders[task];
        if (previous == null || folderPath.length < previous.length) {
          folders[task] = folderPath;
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
                if (!canSetTaskRunning(task, running)) throw StateError('任务状态已改变');
                await toggleTask(task, refreshAfter: false);
              }, label: label),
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

  bool _canReplaceSource(DownloadTask task) {
    if (task.gid?.startsWith('http-') != true ||
        !const {'HTTP 文件', '下载任务'}.contains(task.kind) ||
        task.hlsPage != null ||
        !const {'active', 'waiting', 'paused', 'error'}.contains(task.state)) {
      return false;
    }
    final uri = Uri.tryParse(task.source);
    return uri != null &&
        uri.host.isNotEmpty &&
        (uri.scheme == 'http' || uri.scheme == 'https');
  }

  bool _canReplaceQuarkShare(DownloadTask task) =>
      task.kind == CloudPlatform.quark.label &&
      task.gid?.startsWith('http-') == true &&
      const {'active', 'waiting', 'paused', 'error'}.contains(task.state) &&
      CloudShare.parse(task.source)?.platform == CloudPlatform.quark;

  Future<({String raw, CloudShare? share})?> _askQuarkLink(DownloadTask task) {
    final form = GlobalKey<FormState>();
    var direct = false;
    var raw = '';
    CloudShare? share;
    void submit() {
      if (!form.currentState!.validate()) return;
      Navigator.pop(form.currentContext!, (raw: raw, share: share));
    }

    return showAppDialog<({String raw, CloudShare? share})>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => WindowAlertDialog(
          title: const Text('更新下载链接'),
          constraints: const BoxConstraints.tightFor(width: 500),
          scrollable: true,
          content: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(task.displayName, maxLines: 2, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 12),
                const Text('下载直链可直接校验。分享链接可附提取码，预览后请选择同一文件。'),
                const SizedBox(height: 16),
                TextFormField(
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    labelText: '夸克下载直链或分享链接',
                    hintText: '粘贴完整的 HTTPS 链接',
                  ),
                  onChanged: (value) {
                    final next = isQuarkDownloadLink(value.trim());
                    if (next != direct) update(() => direct = next);
                  },
                  validator: (value) {
                    raw = value?.trim() ?? '';
                    share = null;
                    if (isQuarkDownloadLink(raw)) return null;
                    final parsed = CloudShare.singlePreviewPaste(raw);
                    if (parsed == null || parsed.platform != CloudPlatform.quark ||
                        parsed.uri.hasPort) {
                      return '请粘贴一条有效的夸克下载直链或分享链接';
                    }
                    share = parsed;
                    return null;
                  },
                ),
                const SizedBox(height: 12),
                Text(
                  '${direct ? '部分直链需要原登录会话。如被拒绝，可在任务菜单用原分享续传。' : ''}'
                  '校验可能需要重新读取整个文件并产生流量。失败时保留原链接和进度。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
            FilledButton(
              onPressed: submit,
              child: Text(direct ? '校验并续传' : '预览分享'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _replaceQuarkShare(DownloadTask task) async {
    if (!_canReplaceQuarkShare(task) || task.pendingAction != null) return;
    final gid = task.gid!;
    final revision = task._statusRevision;
    final original = task.source;
    bool current() => mounted && tasks.contains(task) && task.gid == gid &&
        task.source == original && task._statusRevision == revision &&
        task.pendingAction == null && _canReplaceQuarkShare(task);
    final input = await _askQuarkLink(task);
    if (input == null || !mounted) return;
    SharePreviewClient? client;
    try {
      final status = await engine.status(gid);
      if (!current()) return;
      final generation = status['verificationGeneration'];
      final target = status['quarkShareFile'];
      final length = int.tryParse('${status['totalLength']}') ?? 0;
      final shareSize = status['quarkShareSize'] ?? (target is Map ? target['size'] : null);
      final size = length > 0 ? length : int.tryParse('$shareSize') ?? 0;
      if (status['gid'] != gid || status['provider'] != 'quark' ||
          status['sourceUrl'] != original || generation is! int ||
          !const {'active', 'waiting', 'paused', 'error'}.contains(status['status'])) {
        _showTaskMessage('原夸克任务已变化，请刷新下载列表后重试');
        return;
      }
      final share = input.share;
      final Future<void> Function() submit;
      if (share == null) {
        submit = () => engine.replaceQuarkDirect(gid, original, generation, input.raw);
      } else {
        client = await engine.openQuarkPreviewClient();
        if (!current()) return;
        final selected = await _showDownloadDialog<QuarkSelection>(
          (_) => QuarkShareDialog(
            share: share,
            client: client,
            resumeFileName: task.displayName,
            replacementSize: size,
          ),
        );
        if (selected == null || !mounted) return;
        if (!current()) {
          _showTaskMessage('任务状态已变化，未更新下载链接');
          return;
        }
        final session = selected.session;
        final file = selected.files.length == 1 ? selected.files.single.entry : null;
        if (session == null || session.id != share.id || session.token.isEmpty ||
            file == null || file.isDirectory || file.token.isEmpty || file.size <= 0 ||
            (size > 0 && file.size != size)) {
          _showTaskMessage('请选择与原任务一致的文件，原下载进度已保留');
          return;
        }
        submit = () => engine.replaceQuarkShare(gid, original, generation, session, file);
      }
      // A failed task normally stops polling. Save it in a pollable state
      // before submitting, in case the worker accepts but its reply is lost
      // or the app exits before recording the result.
      setState(() {
        task.pendingAction = '正在提交夸克链接校验…';
        task.state = 'waiting';
        task.queuePosition = null;
        task.speed = '';
        task.downloadBytesPerSecond = 0;
        task.speedSamples.clear();
        task.errorMessage = null;
        task.refreshDelay = 0;
      });
      try {
        await persistHistory();
        if (!mounted || !tasks.contains(task) || task.gid != gid) return;
        await submit();
      } finally {
        if (mounted && tasks.contains(task)) setState(() => task.pendingAction = null);
      }
    } catch (error) {
      if (!mounted) return;
      _showTaskMessage(error is StateError
          ? '更新下载链接失败，${error.message}'
          : '暂时无法确认下载链接状态，请稍后查看下载进度');
    } finally {
      client?.close();
    }
    if (mounted) await refresh();
  }

  static const _skipRemoteLabel = '跳过本次远程核对';
  String _skipVerificationLabel(DownloadTask task) =>
      task.kind == CloudPlatform.quark.label ? '跳过本次校验' : _skipRemoteLabel;

  static const _skipRemoteRisk =
      '如果新旧内容不同，文件会拼接错误。本地分段校验无法证明是同一版本。'
      '仍会检查文件大小和下载范围，并在下载完成前进行最终校验。';

  Future<void> _replaceSource(DownloadTask task) async {
    if (!_canReplaceSource(task) || task.pendingAction != null) return;
    final gid = task.gid!;
    final revision = task._statusRevision;
    final form = GlobalKey<FormState>();
    var url = '';
    var skipRemote = false;
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => WindowAlertDialog(
          title: const Text('更新下载链接'),
          constraints: const BoxConstraints.tightFor(width: 500),
          scrollable: true,
          content: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(task.displayName, maxLines: 2, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 12),
                const Text(
                  '请粘贴同一文件的新直链。默认先确认文件版本。无法确认时会从服务器核对已有内容，'
                  '最多可能重新读取整个文件。发现不一致时会停止并保留原进度。',
                ),
                const SizedBox(height: 16),
                TextFormField(
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(labelText: '新下载链接'),
                  onChanged: (value) => url = value.trim(),
                  validator: (_) {
                    final uri = Uri.tryParse(url);
                    if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty ||
                        !const {'http', 'https'}.contains(uri.scheme)) {
                      return '请输入有效的 HTTP 或 HTTPS 直链';
                    }
                    if (Uri.parse(task.source).scheme == 'https' && uri.scheme != 'https') {
                      return '原链接使用 HTTPS，请提供 HTTPS 直链';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 8),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text(_skipRemoteLabel),
                  subtitle: const Text('我已确认新旧链接指向同一文件的同一版本。'),
                  value: skipRemote,
                  onChanged: (value) => update(() => skipRemote = value == true),
                ),
                if (skipRemote)
                  Text(
                    _skipRemoteRisk,
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
            FilledButton(
              onPressed: () {
                if (form.currentState!.validate()) Navigator.pop(context, true);
              },
              child: Text(skipRemote ? '直接续传' : '校验并继续'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted || !tasks.contains(task)) return;
    if (task.gid != gid || task._statusRevision != revision ||
        task.pendingAction != null || !_canReplaceSource(task)) {
      _showTaskMessage('任务状态已变化，未更新下载链接');
      return;
    }
    setState(() => task.pendingAction = '正在更新下载链接…');
    try {
      final source = await engine.replaceHttpSource(
        gid,
        url,
        skipRemoteVerification: skipRemote,
      );
      if (!mounted || !tasks.contains(task) || task.gid != gid) return;
      setState(() {
        task.source = source;
        task.state = 'waiting';
        task.queuePosition = null;
        task.speed = '';
        task.downloadBytesPerSecond = 0;
        task.speedSamples.clear();
        task.errorMessage = null;
        task.refreshDelay = 0;
        task.pendingAction = null;
      });
      await persistHistory();
    } catch (error) {
      if (!mounted || !tasks.contains(task) || task.gid != gid) return;
      setState(() => task.pendingAction = null);
      _showTaskMessage('更新下载链接失败：$error');
    }
    if (mounted) await refresh();
  }

  Future<void> _skipRemoteVerification(DownloadTask task, int generation) async {
    final gid = task.gid;
    final source = task.source;
    final quark = _canReplaceQuarkShare(task);
    bool current() =>
        task.gid == gid &&
        task.state == 'active' &&
        task.pendingAction == null &&
        task._remoteVerificationGeneration == generation &&
        (quark ? task.source == source && _canReplaceQuarkShare(task) : _canReplaceSource(task));
    if (gid == null || !current()) return;
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => WindowAlertDialog(
        title: Text('${_skipVerificationLabel(task)}？'),
        constraints: const BoxConstraints.tightFor(width: 460),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(task.displayName, maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 12),
            const Text('请确认下载源和已下载的内容属于同一文件的同一版本。'),
            const SizedBox(height: 8),
            if (quark)
              const Text('仅本次跳过已下载内容的远程比对。仍会检查文件大小和下载范围，只补下载缺失的分段。')
            else
              const Text('本次已校验且未改动的本地分段会直接复用。缺少校验记录时，仍需先检查本地分段。'),
            const SizedBox(height: 8),
            Text(
              quark ? '即使大小相同，版本不同也可能导致拼接后的文件损坏。' : _skipRemoteRisk,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('直接续传'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !tasks.contains(task)) return;
    if (!current()) {
      _showTaskMessage('本次远程核对已结束或任务状态已变化');
      return;
    }
    setState(() => task.pendingAction = '正在跳过远程核对…');
    try {
      await engine.skipHttpVerification(gid, generation);
    } catch (error) {
      _showTaskMessage('跳过远程核对失败：$error');
    }
    if (!mounted || !tasks.contains(task) || task.gid != gid) return;
    setState(() => task.pendingAction = null);
    await refresh();
  }

  Future<void> showTaskMenu(DownloadTask task, Offset anchor) async {
    final position = _taskMenuPosition(anchor);
    final available = task.pendingAction == null;
    final generation = task._remoteVerificationGeneration;
    final http = task.gid?.startsWith('http-') == true;
    final playable = showsTaskPlayback(task);
    final canStartPlayback = available && !_startingPlayback.containsKey(task);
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
            _playTaskLabel(task),
            Icons.play_circle_outline,
            enabled: canStartPlayback,
          ),
        if (playable &&
            (task.state == 'complete' || Platform.isWindows || Platform.isMacOS))
          item('cast', '投屏到电视', Icons.cast, enabled: canStartPlayback),
        if (canToggleTask(task))
          item(
            'toggle',
            taskActionLabel(task),
            taskActionLabel(task) == '暂停' ? Icons.pause : Icons.play_arrow,
            enabled: available,
          ),
        item(
          'folder',
          '打开所在文件夹',
          Icons.folder_open_outlined,
          enabled: _isDesktop &&
              (!task._isBrowserFileDownload || task.downloadDirectory != null),
        ),
        item('copy', '复制下载链接', Icons.link, enabled: task.downloadLink != null),
        if (http) ...[
          const PopupMenuDivider(),
          if (_canReplaceSource(task))
            item('replaceSource', '更新下载链接', Icons.edit_outlined, enabled: available),
          if (_canReplaceQuarkShare(task))
            item('replaceQuarkShare', '更新下载链接', Icons.edit_outlined, enabled: available),
          if (generation != null)
            item('skipRemote', _skipVerificationLabel(task), Icons.fast_forward_outlined, enabled: available),
          if (const {'HTTP 文件', '下载任务'}.contains(task.kind) &&
              const {'active', 'waiting', 'paused', 'error'}.contains(task.state)) ...[
            item('locatePart', task.state == 'active' ? '暂停并定位续传文件' : '定位续传文件',
                Icons.folder_copy_outlined, enabled: available),
            item('sendPart', '发送下载任务到其他设备', Icons.send_outlined, enabled: available),
          ],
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
        await playTask(task, castDirectly: true);
      case 'toggle':
        await toggleTask(task);
      case 'folder':
        await openTaskFolder(task);
      case 'copy':
        await copyTaskLink(task);
      case 'replaceSource':
        await _replaceSource(task);
      case 'replaceQuarkShare':
        await _replaceQuarkShare(task);
      case 'skipRemote':
        if (generation != null) await _skipRemoteVerification(task, generation);
      case 'locatePart':
        await _sharePartial(task, send: false);
      case 'sendPart':
        await _sharePartial(task, send: true);
      case 'diagnostics':
        await showTaskDiagnostics(task);
      case 'connections':
        final count = await showMenu<int>(
          context: context,
          position: position,
          color: Theme.of(context).colorScheme.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          items: [
            for (final count in DownloadSettings.taskConnectionPresets)
              if (count <= DownloadSettings.maxTaskConnections)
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

  Widget _taskWatchProgress(DownloadTask task) {
    final records = widget.playbackRecords ?? BrowserHome.playbackRecordsOf(context);
    final path = task.outputPath == null ? null : _completedVideoFile(task).path;
    Widget progress(BuildContext context, Widget? _) {
      final record = records?.recordForDownload(path, task.gid);
      final identity = record == null ? null : records?.fileIdentity(record);
      final expected = path == null ? null : _taskPlaybackIdentity(task, path);
      if (identity != null && expected != null && identity != expected) {
        return const SizedBox.shrink();
      }
      final position = record?.positionMs ?? task.playbackPositionMs;
      if (position <= 0) return const SizedBox.shrink();
      final total = record == null ? null : records?.durationMs(record);
      final label = total == null
          ? '播放到 ${playbackClock(position)}'
          : position >= total
          ? '已播完 · ${playbackClock(total)}'
          : '播放到 ${playbackClock(position)} / ${playbackClock(total)}';
      final color = Theme.of(context).colorScheme.primary;
      return Padding(
        padding: const EdgeInsets.only(top: 5),
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: [
            Text(label, style: TextStyle(fontSize: 12, color: color)),
            if (total != null)
              SizedBox(
                width: 108,
                child: LinearProgressIndicator(
                  value: (position / total).clamp(0.0, 1.0),
                  minHeight: 4,
                  borderRadius: BorderRadius.circular(4),
                  semanticsLabel: '${task.displayName} 播放进度',
                ),
              ),
          ],
        ),
      );
    }
    return records == null
        ? progress(context, null)
        : ListenableBuilder(listenable: records, builder: progress);
  }

  Widget buildTaskRow(DownloadTask task) {
    final colors = Theme.of(context).colorScheme;
    final muted = colors.onSurfaceVariant;
    final bt =
        task.source.startsWith('magnet:') ||
        task.kind == '种子文件' ||
        task.gid?.startsWith('bt-') == true;
    final complete = task.state == 'complete';
    final playable = showsTaskPlayback(task);
    return Material(
      color: colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        hoverColor: colors.primaryContainer,
        onDoubleTap: playable && (complete || task.state == 'error' || task.state == 'paused')
            ? () => playTask(task)
            : complete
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
                    if (!complete && task.state != 'error') ...[
                      const SizedBox(height: 5),
                      LinearProgressIndicator(
                        value: task.hlsProgressIndeterminate ||
                                task._browserFileSizeUnknown && task.state == 'active'
                            ? null
                            : task.progress,
                        minHeight: 3,
                      ),
                    ],
                    const SizedBox(height: 5),
                    Tooltip(
                      message: '${task.engineLabel} · ${task.statusLabel}  ${task._displayProgress}',
                      child: Text(
                        [
                          if (_waitingPreview.contains(task))
                            task.state == 'waiting'
                                ? task.queuePosition == null
                                    ? '排队等待播放，可取消'
                                    : '排队第 ${task.queuePosition} 位，等待下载后播放'
                                : '正在准备播放…'
                          else if (task.speed.isNotEmpty) '${task.statusLabel}  ${task.speed}'
                          else task.statusLabel,
                          if (task._displayProgress.isNotEmpty)
                            task._displayProgress.split(' · 近').first,
                        ].join(' · '),
                        style: TextStyle(fontSize: 12, color: task.state == 'error' ? colors.error : muted),
                      ),
                    ),
                    if (playable) _taskWatchProgress(task),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              if (playable)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: _waitingPreview.contains(task)
                      ? '取消等待播放'
                      : _playTaskLabel(task),
                  onPressed: _waitingPreview.contains(task)
                      ? () => _cancelPreview(task)
                      : task.pendingAction == null && !_startingPlayback.containsKey(task)
                      ? () => playTask(task)
                      : null,
                  icon: Icon(
                    _waitingPreview.contains(task)
                        ? Icons.cancel_outlined
                        : Icons.play_circle_outline,
                    size: 18,
                  ),
                ),
              if (task._remoteVerificationGeneration case final generation?)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: _skipVerificationLabel(task),
                  onPressed: () => _skipRemoteVerification(task, generation),
                  icon: const Icon(Icons.fast_forward_outlined, size: 18),
                ),
              if (canToggleTask(task))
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: task.pendingAction ?? taskActionLabel(task),
                  onPressed: task.pendingAction == null
                      ? () => toggleTask(task)
                      : null,
                  icon: Icon(
                    task.state == 'error' ? Icons.refresh :
                    task.state == 'paused' ? Icons.play_arrow : Icons.pause,
                    size: 18,
                    color: task.state == 'error' ? colors.error : muted,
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

  void _setTaskFilter(DownloadFilter filter) {
    setState(() {
      _taskFilter = filter;
      batchSelection.clear();
      _selectedCompletedFolders.clear();
    });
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
      _showTaskMessage('无法保存已完成列表的展示设置');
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
    if (Platform.isWindows &&
        task.downloadDirectory?.isNotEmpty == true &&
        destination.isNotEmpty) {
      return [
        rootPath(destination, downloadDirectory),
        ...folder.skip(destination.length),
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

  bool _isInCompletedFolder(List<String> path, List<String> folder) =>
      path.length >= folder.length &&
      _completedFolderKey(_completedFolderLocation(path.take(folder.length))) ==
          _completedFolderKey(_completedFolderLocation(folder));

  Future<void> _showCompletedFolderMenu(
    List<String> folder,
    Offset anchor,
  ) async {
    final folderPath = _completedFolderLocation(folder);
    List<DownloadTask> matchingTasks() => [
      for (final task in tasks)
        if (task.state == 'complete' &&
            _isInCompletedFolder(completedFolderPath(task), folder))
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
    final folderKey = (_completedFolderKey(folderPath), folder.length);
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
                        _selectedCompletedFolders[folderKey] = folder;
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
                  _showCompletedFolderMenu(folder, details.globalPosition),
              child: row,
            )
          : row,
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      if (widget.downloadTaskCount case final counter?) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || widget.downloadTaskCount != counter) return;
          counter.value = tasks.where((task) => task.inQueue).length;
        });
      }
      final wide = constraints.maxWidth >= 760;
      final theme = Theme.of(context);
      final colors = theme.colorScheme;
      final titleStyle = theme.textTheme.titleLarge?.copyWith(
        fontSize: 18,
        fontWeight: FontWeight.w500,
      );
      final search = taskSearchController.text.trim().toLowerCase();
      final pendingCounts = <DownloadFilter, int>{};
      for (final task in tasks.where((task) => task.inQueue)) {
        pendingCounts.update(task.filter, (n) => n + 1, ifAbsent: () => 1);
      }
      final matches = tasks.indexed
          .where(
            (entry) => selected == 1
                ? entry.$2.state == 'complete'
                : entry.$2.inQueue && (_taskFilter == DownloadFilter.all || entry.$2.filter == _taskFilter),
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
      final showActionLabels =
          wide && (!insideFolder || constraints.maxWidth >= 1000);
      final folderKey = (
        _completedFolderKey(_completedFolderLocation(_completedFolder)),
        _completedFolder.length,
      );
      final entries = <(DownloadTask, List<String>)>[];
      for (final (_, task) in matches) {
        final path = folderView ? completedFolderPath(task) : const <String>[];
        if (insideFolder && !_isInCompletedFolder(path, _completedFolder)) {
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
                if (selected == 0)
                  IconButton(
                    tooltip: '打开续传文件 (.clear-part)',
                    icon: const Icon(Icons.file_open_outlined),
                    onPressed: () => _openPartial(),
                  ),
                if (selected != 2 && showActionLabels) ...[
                  OutlinedButton.icon(
                    onPressed: pickTorrent,
                    icon: const Icon(Icons.upload_file_outlined),
                    label: const Text('打开种子'),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton.icon(
                    onPressed: _openDownloadLinkHistory,
                    icon: const Icon(Icons.history_rounded),
                    label: const Text('下载记录'),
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
                    tooltip: '下载记录',
                    onPressed: _openDownloadLinkHistory,
                    icon: const Icon(Icons.history_rounded),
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
                    if (_taskFilter == DownloadFilter.all && pendingCounts[DownloadFilter.failed] != null)
                      TextButton.icon(
                        onPressed: () => _setTaskFilter(DownloadFilter.failed),
                        icon: const Icon(Icons.error_outline, size: 16),
                        label: Text('失败 ${pendingCounts[DownloadFilter.failed]}'),
                      ),
                    PopupMenuButton<DownloadFilter>(
                      tooltip: '筛选下载任务',
                      initialValue: _taskFilter,
                      onSelected: _setTaskFilter,
                      itemBuilder: (_) => [
                        for (final filter in DownloadFilter.values)
                          CheckedPopupMenuItem(
                            value: filter,
                            checked: _taskFilter == filter,
                            child: Text('${filter.label}  ${filter == DownloadFilter.all ? tasks.where((t) => t.inQueue).length : pendingCounts[filter] ?? 0}'),
                          ),
                      ],
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.filter_list, size: 18),
                          const SizedBox(width: 6),
                          Text(_taskFilter.label),
                        ]),
                      ),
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
              if (_batch case final batch?)
                batch.progress()
              else if (_showTaskSelection)
                buildBatchToolbar(visibleTasks),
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
                  : selected < 2 && (search.isNotEmpty || (selected == 0 && _taskFilter != DownloadFilter.all))
                  ? const Center(child: Text('没有匹配的下载任务'))
                  : insideFolder
                  ? const Center(child: Text('此文件夹中没有已完成的下载'))
                  : Center(
                      child: SingleChildScrollView(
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
                          '版本 ${appBuildName ?? '未知'}',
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
