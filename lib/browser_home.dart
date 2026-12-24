import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data' show BytesBuilder, Endian;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable, listEquals, mapEquals, setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';

import 'desktop_paths.dart';

import 'bergamot_translation.dart';
import 'bookmark_html.dart';
import 'bookmark_store.dart';
import 'bilibili_video.dart';
import 'bilibili_video_dialog.dart';
import 'browser_about_dialog.dart';
import 'browser_chrome.dart';
import 'browser_history.dart';
import 'browser_list_search.dart';
import 'browser_navigation.dart';
import 'browser_passwords.dart';
import 'browser_privacy_settings.dart';
import 'browser_settings.dart';
import 'cast_dialog.dart';
import 'cast_preparation.dart';
import 'cast_preferences.dart';
import 'cast_recovery.dart';
import 'cast_server.dart' show CastTranscodeResolution;
import 'cast_window_dialogs.dart';
import 'dlna_cast.dart';
import 'douyin_video.dart';
import 'douyin_video_dialog.dart';
import 'direct_download.dart';
import 'download_engine.dart';
import 'hls_video_dialog.dart';
import 'page_translation.dart';
import 'quick_transfer.dart';
import 'quick_transfer_panel.dart';
import 'task_folder.dart';
import 'video_download_dialog.dart';
import 'video_playback_records.dart';
import 'playback_file_check.dart';
import 'video_playlist.dart';
import 'windows_video_player.dart';
import 'linux_video_player.dart';
import 'browser_site_data.dart';
import 'browser_sync.dart';
import 'quark_session_sync.dart';
import 'browser_profile_reset.dart';
import 'native_dialog.dart';

part 'browser_cast_window.dart';

typedef _BookmarkRow = ({String? url, String? folder});

class _BookmarkDraggable extends Draggable<List<_BookmarkRow>> {
  const _BookmarkDraggable({
    required super.data,
    required super.feedback,
    required super.child,
    required this.onDragClient,
    super.onDragStarted,
    super.onDragUpdate,
    super.onDragCompleted,
    super.onDraggableCanceled,
  }) : super(
         maxSimultaneousDrags: 1,
         dragAnchorStrategy: pointerDragAnchorStrategy,
         feedbackOffset: Offset.zero,
       );

  final ValueChanged<Drag> onDragClient;

  @override
  MultiDragGestureRecognizer createRecognizer(
    GestureMultiDragStartCallback onStart,
  ) => super.createRecognizer((position) {
    final drag = onStart(position);
    if (drag != null) onDragClient(drag);
    return drag;
  })..supportedDevices = {PointerDeviceKind.mouse};
}

class _BookmarkMenuScroll extends StatefulWidget {
  const _BookmarkMenuScroll({required this.child});

  final Widget child;

  @override
  State<_BookmarkMenuScroll> createState() => _BookmarkMenuScrollState();
}

class _BookmarkMenuScrollState extends State<_BookmarkMenuScroll> {
  static const _arrowHeight = 18.0;
  final _controller = ScrollController();
  Timer? _hoverScroll;
  bool _hasOverflow = false;
  bool _hasAbove = false;
  bool _hasBelow = false;

  void _stopHoverScroll() {
    _hoverScroll?.cancel();
    _hoverScroll = null;
  }

  void _startHoverScroll({required bool up}) {
    _stopHoverScroll();
    _hoverScroll = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (!_controller.hasClients) {
        _stopHoverScroll();
        return;
      }
      final position = _controller.position;
      final next = (position.pixels + (up ? -4 : 4)).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if (next == position.pixels) {
        _stopHoverScroll();
        return;
      }
      position.jumpTo(next);
    });
  }

  void _updateEdges(ScrollMetrics metrics) {
    final reservedHeight = _hasOverflow ? 2 * _arrowHeight : 0.0;
    final hasOverflow =
        metrics.maxScrollExtent - metrics.minScrollExtent > reservedHeight + 1;
    final above = hasOverflow && metrics.extentBefore > 1;
    final below = hasOverflow && metrics.extentAfter > 1;
    if (hasOverflow == _hasOverflow &&
        above == _hasAbove &&
        below == _hasBelow) {
      return;
    }
    setState(() {
      _hasOverflow = hasOverflow;
      _hasAbove = above;
      _hasBelow = below;
    });
  }

  @override
  void dispose() {
    _stopHoverScroll();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget edge({required bool top}) => Positioned(
      top: top ? 0 : null,
      bottom: top ? null : 0,
      left: 0,
      right: 0,
      height: _arrowHeight,
      child: MouseRegion(
        key: ValueKey(
          top ? 'bookmark-menu-scroll-up' : 'bookmark-menu-scroll-down',
        ),
        opaque: false,
        hitTestBehavior: HitTestBehavior.translucent,
        onHover: (_) {
          if (_hoverScroll == null) {
            _startHoverScroll(up: top);
          }
        },
        onExit: (_) => _stopHoverScroll(),
        child: IgnorePointer(
          child: ColoredBox(
            color: Colors.white,
            child: Center(
              child: Icon(
                top ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
                size: 16,
                color: const Color(0xff51445e),
              ),
            ),
          ),
        ),
      ),
    );

    return Stack(
      children: [
        Padding(
          padding: EdgeInsets.symmetric(
            vertical: _hasOverflow ? _arrowHeight : 0,
          ),
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (event) {
              if (event.depth == 0) _updateEdges(event.metrics);
              return false;
            },
            child: NotificationListener<ScrollNotification>(
              onNotification: (event) {
                if (event.depth == 0) _updateEdges(event.metrics);
                return false;
              },
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(
                  context,
                ).copyWith(scrollbars: false),
                child: SingleChildScrollView(
                  controller: _controller,
                  child: widget.child,
                ),
              ),
            ),
          ),
        ),
        if (_hasAbove) edge(top: true),
        if (_hasBelow) edge(top: false),
      ],
    );
  }
}

class _BookmarkMenuPanelProbe extends StatefulWidget {
  const _BookmarkMenuPanelProbe({
    required this.onMount,
    required this.onUnmount,
    required this.child,
  });

  final ValueChanged<BuildContext> onMount;
  final ValueChanged<BuildContext> onUnmount;
  final Widget child;

  @override
  State<_BookmarkMenuPanelProbe> createState() =>
      _BookmarkMenuPanelProbeState();
}

class _BookmarkMenuPanelProbeState extends State<_BookmarkMenuPanelProbe> {
  @override
  void initState() {
    super.initState();
    widget.onMount(context);
  }

  @override
  void dispose() {
    widget.onUnmount(context);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

enum _VideoControls { speed, subtitles, audio, cast, info, playlist }

class _PageDialogHost {
  final ready = Completer<NavigatorState?>();
  final closed = Completer<void>();
}

typedef BrowserFileTransfer = ({
  int id,
  String status,
  String path,
  String url,
  String name,
  int received,
  int total,
  int speed,
});

class BrowserDownloadFlow {
  const BrowserDownloadFlow({
    required this.showDialog,
    required this.openDownloads,
  });

  final Future<T?> Function<T>(
    WidgetBuilder builder, {
    required bool barrierDismissible,
  }) showDialog;
  final Future<bool> Function() openDownloads;
}

class BrowserHome extends StatefulWidget {
  const BrowserHome({
    super.key,
    required this.downloads,
    this.downloadTaskCount,
    this.onBrowserDownload,
    this.onBrowserFileTransfer,
    this.onPlayRecordedDownload,
    this.downloadPlaybackIdentity,
    this.onWindowClose,
    this.castPreferences,
    this.downloadEngine,
    this.privateBrowser = false,
    this.initialUrl,
    this.initialVideo,
    this.initialPartial,
    this.onOpenPartial,
    this.bookmarksFile,
    this.chooseBookmarkHtmlFile,
  });

  static Future<void> sendPartial(BuildContext context, String path) async {
    final transfer = context.findAncestorStateOfType<_BrowserHomeState>()?._quickTransfer;
    if (transfer == null || !transfer.canSelectSources || transfer.choosing) {
      throw StateError('请先结束当前快传，再发送下载任务');
    }
    transfer.setVisible(true);
    transfer.selectFiles();
    await transfer.addPaths([path]);
    if (transfer.error != null) throw StateError(transfer.error!);
  }

  static Future<void> openBrowserDownloadLink(
    BuildContext context,
    String address,
  ) async {
    final owner = context.findAncestorStateOfType<_BrowserHomeState>();
    if (owner == null) return;
    final window = owner._detachedWindows[View.of(context).viewId];
    await owner._openWebLink(
      address,
      background: false,
      sourceId: window?.active ?? owner._active,
      useBrowser: true,
    );
  }

  static Future<bool> controlBrowserFileDownload(
    int downloadId,
    String action,
  ) async =>
      await _BrowserHomeState._channel.invokeMethod<bool>(
        'controlBrowserFileDownload',
        {'id': browserDownloadsTab, 'downloadId': downloadId, 'action': action},
      ) ??
      false;

  static Future<bool> openVideoTab(
    BuildContext context,
    String media,
    String title, {
    required VideoPlaybackHistory history,
    required Future<void> Function(bool Function(), bool) onRetry,
    VideoPlaybackHistory? Function(String path)? historyForFile,
    bool Function()? stillRequested,
    String? playbackRecordId,
    String? playbackDownloadId,
  }) async {
    final owner = context.findAncestorStateOfType<_BrowserHomeState>();
    return await owner?._openVideoTab(
      media,
      title,
      history: history,
      onRetry: onRetry,
      historyForFile: historyForFile,
      stillRequested: stillRequested,
      playbackRecordId: playbackRecordId,
      playbackDownloadId: playbackDownloadId,
      window: owner._detachedWindows[View.of(context).viewId],
    ) ?? false;
  }

  static VideoPlaybackRecords? playbackRecordsOf(BuildContext context) {
    final owner = context.findAncestorStateOfType<_BrowserHomeState>();
    return owner != null && owner._showsVideoPlaybackRecords
        ? owner._videoPlaybackRecords
        : null;
  }

  static VideoPlaybackRecording? playbackRecording(
    BuildContext context,
    String media, {
    String? id,
    String? downloadId,
  }) {
    if (!context.mounted) return null;
    return context.findAncestorStateOfType<_BrowserHomeState>()?._playbackRecording(
      media,
      id: id,
      downloadId: downloadId,
    );
  }

  final Widget? downloads;
  final ValueListenable<int>? downloadTaskCount;
  final File? bookmarksFile;
  final Future<File?> Function(bool export)? chooseBookmarkHtmlFile;
  final Future<void> Function(String url, String name, BrowserDownloadFlow flow)?
      onBrowserDownload;
  final Future<bool> Function(BrowserFileTransfer transfer)? onBrowserFileTransfer;
  final Future<bool> Function(
    VideoPlaybackRecord,
    BuildContext, {
    Future<void> Function(CastStartDialog)? showCastPicker,
  })? onPlayRecordedDownload;
  final String? Function(String path)? downloadPlaybackIdentity;
  final Future<void> Function()? onWindowClose;
  final CastPreferences? castPreferences;

  static Future<void>? showDownloadCastPicker(BuildContext context, CastStartDialog picker) {
    final owner = context.findAncestorStateOfType<_BrowserHomeState>();
    if (owner == null || !Platform.isWindows) return null;
    return owner._showRecordedCastPicker(_BrowserHomeState._downloads, picker);
  }

  static CastRecovery? castRecoveryFor(BuildContext context, VideoPlaybackRecord? record) {
    if (record == null) return null;
    final last = context.findAncestorStateOfType<_BrowserHomeState>()?._casting.resuming;
    return last?.recordId == record.id ? last : null;
  }
  final DownloadEngine? Function()? downloadEngine;
  final bool privateBrowser;
  final String? initialUrl;
  final String? initialVideo;
  final String? initialPartial;
  final ValueChanged<String>? onOpenPartial;

  @override
  State<BrowserHome> createState() => _BrowserHomeState();
}

class _BrowserTab {
  _BrowserTab(this.id);
  final int id;
  String url = '';
  BrowserVisit? lastVisit;
  String? pendingUrl;
  bool loading = false;
  bool pageClosed = false;
  ({int? code, bool httpsUpgrade, int? certificateRequest})? connectionFailure;
  double? loadingProgress;
  int navigation = 0;
  Uint8List? favicon;
  String? faviconData;
  String? attemptedIconOrigin;
  Uint8List? fallbackIcon;
  bool requestedPage = false;
  bool playingAudio = false;
  bool audioMuted = false;
  bool pinned = false;
  bool changingMute = false;
  String title = '新标签页';
  bool back = false;
  bool forward = false;
  String? translation;
  bool watchTranslation = false;
  bool canCompareTranslation = false;
  String? translating;
  bool stoppingTranslation = false;
  bool autoTranslationAttempted = false;
  Object? translationLanguageCheck;
  DateTime? translationLanguageCheckedAt;
  String? requestedTranslationHost;

  void resetTranslation({bool keepRequestedTranslation = false}) {
    translation = null;
    watchTranslation = false;
    canCompareTranslation = false;
    translating = null;
    stoppingTranslation = false;
    autoTranslationAttempted = false;
    translationLanguageCheck = null;
    translationLanguageCheckedAt = null;
    if (!keepRequestedTranslation) requestedTranslationHost = null;
  }
}

class _DetachedBrowserWindow {
  _DetachedBrowserWindow(this.viewId, this.window, int firstTab)
    : active = firstTab,
      tabs = [firstTab];

  final int viewId;
  final int window;
  final List<int> tabs;
  int active;
  final address = TextEditingController();
  final addressFocus = FocusNode();
  final stripKey = GlobalKey();
  final scroll = ScrollController();
  int pageInset = 0;
  bool acceptsTransferDrop = false;
  bool shown = false;
  bool fullscreen = false;
  BuildContext? chromeContext;
  List<({Rect bounds, int? diameter})> menuRegions = const [];
  (Size, double)? menuWindowMetrics;

  void dispose() {
    address.dispose();
    addressFocus.dispose();
    scroll.dispose();
  }
}

class _BrowserHomeState extends State<BrowserHome> with WidgetsBindingObserver {
  final _history = BrowserHistory.shared;
  Future<void> _externalNavigation = Future<void>.value();

  void _openExternalUrl(String input) {
    final url = browserWebAddress(input);
    if (url == null) return;
    _externalNavigation = _externalNavigation.then((_) async {
      if (mounted) await _openUrlInTab(url.toString(), reuseBlank: true);
    });
  }

  Future<void> _openHistory({_DetachedBrowserWindow? window}) async {
    final refresh = _history.refreshIfChanged();
    _historyOpen = true;
    _openTabInWindow(_historyTab, window);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _isSelectedTab(_historyTab)) _historySearchFocus.requestFocus();
    });
    try {
      await refresh;
    } catch (_) {
      if (!mounted || !_isSelectedTab(_historyTab)) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('无法读取浏览历史')));
    }
  }

  Future<void> _recordVisit(BrowserVisit visit, {String? updatedTitle}) async {
    if (widget.privateBrowser ||
        _cloudSync?.clearingLocalData == true ||
        !_preferences.recordHistory) {
      return;
    }
    try {
      if (updatedTitle == null) {
        await _history.record(visit);
      } else {
        await _history.updateTitle(visit, updatedTitle);
      }
    } catch (error, stack) {
      debugPrint('无法保存浏览历史：$error\n$stack');
    }
  }

  File? get _bookmarkFile {
    if (widget.bookmarksFile case final file?) return file;
    final local = desktopDataPath;
    return local == null ? null : File('$local/bookmarks.json');
  }

  Map<String, String> _bookmarks = {};
  static const _defaultFolder = '\u0000';
  static const _legacyDefaultFolder = '收藏夹';
  Set<String> _bookmarkFolders = {_defaultFolder};
  Map<String, String> _bookmarkLocations = {};
  String? _selectedBookmarkFolder;
  DateTime? _bookmarksModified;

  void _syncBookmarks() {
    final file = _bookmarkFile;
    if (file == null) return;
    try {
      final modified = file.lastModifiedSync();
      if (_bookmarksModified == modified) return;
      final bookmarks = _readBookmarks();
      setState(() {
        _bookmarks = bookmarks;
        _bookmarksModified = modified;
        if (!_bookmarkFolders.contains(_selectedBookmarkFolder)) {
          _selectedBookmarkFolder = null;
        }
      });
    } on FileSystemException {
      // Retry on the next tick if another window is replacing the file.
    } on FormatException {
      // Keep the last readable snapshot.
    }
  }

  Map<String, List<String>> _bookmarkOrder = {};
  Map<String, String> _bookmarkIcons = {};
  final _visitedBookmarkIcons = <String, Uint8List>{};
  bool _openBookmarksInNewTab = true;

  Map<String, String> _readBookmarks() {
    final file = _bookmarkFile;
    if (file == null) return Map.of(_bookmarks);
    if (!file.existsSync()) return {};
    final data = jsonDecode(file.readAsStringSync()) as Map;
    if (data['bookmarks'] case final Map entries) {
      final legacy = data['defaultFolderId'] != _defaultFolder;
      String folderId(String path) =>
          legacy && path == _legacyDefaultFolder ? _defaultFolder : path;
      _sortBookmarksByName = data['sortByName'] == true;
      _openBookmarksInNewTab = data['openInNewTab'] != false;
      _bookmarkIcons = {
        if (data['icons'] case final Map icons)
          for (final entry in icons.entries)
            if (entry.key is String && entry.value is String)
              entry.key as String: entry.value as String,
      };
      _bookmarkOrder = {
        if (data['order'] case final Map order)
          for (final entry in order.entries)
            if (entry.key is String && entry.value is List)
              folderId(entry.key as String): (entry.value as List)
                  .whereType<String>()
                  .toList(),
      };
      final oldRootOrder = _bookmarkOrder.remove(_defaultFolder);
      if (oldRootOrder != null) {
        _bookmarkOrder.putIfAbsent('', () => oldRootOrder);
      }
      _bookmarkFolders = {
        _defaultFolder,
        ...(data['folders'] as List).cast<String>().map(folderId),
      };
      if (legacy &&
          _bookmarkFolders.any(
            (path) => path.startsWith(
              '$_legacyDefaultFolder$bookmarkFolderSeparator',
            ),
          )) {
        _bookmarkFolders.add(_legacyDefaultFolder);
      }
      _bookmarkLocations = Map<String, String>.from(data['locations'] as Map)
        ..updateAll((_, path) => folderId(path))
        ..removeWhere((_, folder) => !_bookmarkFolders.contains(folder));
      return Map<String, String>.from(entries);
    }
    return Map<String, String>.from(data);
  }

  void _bookmarkError() {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('无法读取或保存书签，请检查本地数据目录')));
  }

  bool _saveBookmark(
    String? url,
    String? title, {
    String? replacementUrl,
    String? folder,
    String? newFolder,
    String? oldFolder,
    bool? sortByName,
    bool? openInNewTab,
    bool requireExisting = false,
    bool keepCurrentTitle = false,
    bool deleteFolderBookmarks = false,
    bool createCopy = false,
    bool skipExistingInFolder = false,
  }) {
    try {
      return _withBookmarkWriteLock(() {
        var bookmarkKey = url;
        var next = _readBookmarks();
        if (bookmarkKey != null &&
            skipExistingInFolder &&
            next.keys.any(
              (key) =>
                  _bookmarkUrl(key) == bookmarkKey &&
                  (_bookmarkLocations[key] ?? _defaultFolder) ==
                      (folder ?? _defaultFolder),
            )) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('这里已收藏此网页')));
          return false;
        }
        if (bookmarkKey != null && createCopy) {
          bookmarkKey = _newBookmarkKey(bookmarkKey);
        }
        if (requireExisting && !next.containsKey(bookmarkKey)) {
          setState(() => _bookmarks = next);
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('此书签已删除，请重新收藏')));
          return false;
        }
        final originalKey = bookmarkKey;
        final sort = sortByName ?? _sortBookmarksByName;
        final folders = {..._bookmarkFolders, if (newFolder != null) newFolder};
        final locations = {..._bookmarkLocations};
        final order = {..._bookmarkOrder};
        if (oldFolder != null) {
          if (oldFolder == _defaultFolder ||
              !_bookmarkFolders.contains(oldFolder)) {
            return false;
          }
          if (newFolder == oldFolder) return true;
          if (newFolder != null && _bookmarkFolders.contains(newFolder)) {
            return false;
          }
          final descendants = folders
              .where((path) => _inBookmarkFolder(path, oldFolder))
              .toList();
          folders.removeAll(descendants);
          if (newFolder != null) {
            folders.addAll(
              descendants.map(
                (path) => '$newFolder${path.substring(oldFolder.length)}',
              ),
            );
          }
          if (newFolder == null && deleteFolderBookmarks) {
            next.removeWhere(
              (bookmarkKey, _) =>
                  _inBookmarkFolder(locations[bookmarkKey], oldFolder),
            );
            locations.removeWhere(
              (_, folder) => _inBookmarkFolder(folder, oldFolder),
            );
          }
          locations.updateAll(
            (_, folder) => !_inBookmarkFolder(folder, oldFolder)
                ? folder
                : newFolder == null
                ? _defaultFolder
                : '$newFolder${folder.substring(oldFolder.length)}',
          );
          _relocateBookmarkOrder(order, oldFolder, newFolder);
        } else if (newFolder != null && _bookmarkFolders.contains(newFolder)) {
          return false;
        }
        if (bookmarkKey != null) {
          if (title == null) {
            next.remove(bookmarkKey);
            locations.remove(bookmarkKey);
          } else {
            if (replacementUrl != null &&
                replacementUrl != _bookmarkUrl(bookmarkKey)) {
              final oldKey = bookmarkKey;
              final newKey = _newBookmarkKey(replacementUrl);
              next = next.map(
                (key, currentTitle) => MapEntry(
                  key == oldKey ? newKey : key,
                  currentTitle,
                ),
              );
              final location = locations.remove(oldKey);
              if (location != null) locations[newKey] = location;
              order.updateAll((_, rows) => [
                for (final row in rows) row == 'url:$oldKey' ? 'url:$newKey' : row,
              ]);
              bookmarkKey = newKey;
            }
            if (!keepCurrentTitle) next[bookmarkKey] = title;
            if (folder != null) {
              locations[bookmarkKey] = folders.contains(folder)
                  ? folder
                  : locations[bookmarkKey] ?? _defaultFolder;
            }
          }
        }
        final origin = bookmarkKey == null || title == null
            ? null
            : _pageOrigin(_bookmarkUrl(bookmarkKey));
        final icon = _visitedBookmarkIcons[origin];
        final icons = {
          ..._bookmarkIcons,
          if (origin != null && icon != null) origin: base64Encode(icon),
        };
        _writeBookmarks(
          next,
          folders,
          locations,
          sort,
          order: order,
          icons: icons,
          openInNewTab: openInNewTab,
        );
        setState(() {
          _bookmarks = next;
          _bookmarkFolders = folders;
          _bookmarkLocations = locations;
          _bookmarkOrder = order;
          _bookmarkIcons = icons;
          _sortBookmarksByName = sort;
          _openBookmarksInNewTab = openInNewTab ?? _openBookmarksInNewTab;
          if (originalKey != bookmarkKey) {
            final oldRow = (url: originalKey, folder: null);
            final newRow = (url: bookmarkKey, folder: null);
            if (_selectedBookmarkRow == oldRow) _selectedBookmarkRow = newRow;
            if (_selectedBookmarkRows.remove(oldRow)) {
              _selectedBookmarkRows.add(newRow);
            }
            if (_bookmarkToReveal == originalKey) _bookmarkToReveal = bookmarkKey;
            if (_bookmarkClipboard case final clipboard?) {
              _bookmarkClipboard = (
                rows: [
                  for (final row in clipboard.rows) row == oldRow ? newRow : row,
                ],
                cut: clipboard.cut,
              );
            }
          }
          if (oldFolder != null &&
              _inBookmarkFolder(_selectedBookmarkFolder, oldFolder)) {
            _selectedBookmarkFolder = newFolder == null
                ? null
                : '$newFolder${_selectedBookmarkFolder!.substring(oldFolder.length)}';
          }
        });
        return true;
      });
    } on Exception {
      _bookmarkError();
      return false;
    }
  }

  T _withBookmarkWriteLock<T>(T Function() update) =>
      withProfileFileWriteLock(_bookmarkFile, update);

  void _writeBookmarks(
    Map<String, String> next,
    Set<String> folders,
    Map<String, String> locations,
    bool sort, {
    Map<String, List<String>>? order,
    Map<String, String>? icons,
    bool? openInNewTab,
  }) {
    final file = _bookmarkFile;
    if (file != null) {
      file.parent.createSync(recursive: true);
      final temporary = File('${file.path}.tmp');
      temporary.writeAsStringSync(
        jsonEncode({
          'bookmarks': next,
          'defaultFolderId': _defaultFolder,
          'folders': folders.toList(),
          'locations': locations,
          'sortByName': sort,
          'openInNewTab': openInNewTab ?? _openBookmarksInNewTab,
          'order': order ?? _bookmarkOrder,
          'icons': icons ?? _bookmarkIcons,
        }),
        flush: true,
      );
      temporary.renameSync(file.path);
    }
  }

  bool _bookmarkTransferInProgress = false;

  Future<File?> _chooseBookmarkHtmlFile(bool export) async {
    const config = r"""
Add-Type -AssemblyName System.Windows.Forms
$dialog = New-Object System.Windows.Forms.__DIALOG__
$dialog.Filter = 'HTML (*.html;*.htm)|*.html;*.htm'
$dialog.DefaultExt = 'html'
__FILENAME__
if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
  [Console]::Out.Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dialog.FileName)))
}
""";
    final chosen = await Process.run('powershell.exe', [
      '-NoProfile',
      '-STA',
      '-Command',
      config
          .replaceFirst(
            '__DIALOG__',
            export ? 'SaveFileDialog' : 'OpenFileDialog',
          )
          .replaceFirst(
            '__FILENAME__',
            export ? r"$dialog.FileName = 'bookmarks.html'" : '',
          ),
    ]);
    if (chosen.exitCode != 0) throw StateError('无法打开文件选择器');
    final encoded = (chosen.stdout as String).trim();
    return encoded.isEmpty ? null : File(utf8.decode(base64Decode(encoded)));
  }

  Future<void> _transferBookmarks({required bool export}) async {
    setState(() => _bookmarkTransferInProgress = true);
    try {
      final chooseFile =
          widget.chooseBookmarkHtmlFile ?? _chooseBookmarkHtmlFile;
      final file = await chooseFile(export);
      if (file == null || !mounted) return;
      final message = export
          ? await _exportBookmarks(file)
          : await _importBookmarks(file);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    } on FormatException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error.message)));
      }
    } on Exception {
      if (mounted) _bookmarkError();
    } on StateError {
      if (mounted) _bookmarkError();
    } finally {
      if (mounted) setState(() => _bookmarkTransferInProgress = false);
    }
  }

  // Existing keys may be bare URLs or have a numeric suffix. New records
  // get a unique suffix so a stale clipboard cannot target a replacement.
  static const _bookmarkCopySeparator = '\u0000';
  static final _bookmarkIdRandom = Random.secure();

  String _bookmarkUrl(String key) => key.split(_bookmarkCopySeparator).first;

  String _newBookmarkKey(String url) {
    final id = base64UrlEncode(
      List.generate(16, (_) => _bookmarkIdRandom.nextInt(256)),
    );
    return '$url$_bookmarkCopySeparator$id';
  }

  String? _bookmarkKeyForUrl(String url) =>
      _bookmarks.keys.where((key) => _bookmarkUrl(key) == url).firstOrNull;

  Future<String> _importBookmarks(File file) async {
    final imported = parseBookmarkHtml(await file.readAsString());
    if (!mounted) return '';
    return _withBookmarkWriteLock(() {
      final next = _readBookmarks();
      final folders = {..._bookmarkFolders, ...imported.folders};
      final locations = {..._bookmarkLocations};
      var added = 0;
      var duplicates = 0;
      final existing = <(String, String, String), List<String>>{};
      for (final entry in next.entries.toList().reversed) {
        final identity = (
          _bookmarkUrl(entry.key),
          entry.value,
          locations[entry.key] ?? _defaultFolder,
        );
        existing.putIfAbsent(identity, () => []).add(entry.key);
      }
      final importedIds = <String, String>{};
      for (final entry in imported.entries) {
        final folder = entry.folder ?? _defaultFolder;
        final matches = existing[(entry.url, entry.title, folder)];
        if (matches != null && matches.isNotEmpty) {
          importedIds[entry.id] = matches.removeLast();
          duplicates++;
          continue;
        }
        final key = _newBookmarkKey(entry.url);
        next[key] = entry.title;
        locations[key] = folder;
        importedIds[entry.id] = key;
        added++;
      }
      final icons = {..._bookmarkIcons, ...imported.icons};
      final order = {..._bookmarkOrder};
      for (final entry in imported.order.entries) {
        final importedKeys = <String>[
          for (final key in entry.value)
            if (key.startsWith('folder:'))
              key
            else
              'url:${importedIds[key.substring(4)]!}',
        ];
        order[entry.key] = {...?order[entry.key], ...importedKeys}.toList();
      }
      _writeBookmarks(
        next,
        folders,
        locations,
        _sortBookmarksByName,
        icons: icons,
        order: order,
      );
      setState(() {
        _bookmarks = next;
        _bookmarkFolders = folders;
        _bookmarkLocations = locations;
        _bookmarkIcons = icons;
        _bookmarkOrder = order;
      });
      return '已导入 $added 条书签，跳过 $duplicates 条已有书签';
    });
  }

  Future<String> _exportBookmarks(File file) async {
    final bookmarks = _readBookmarks();
    await file.writeAsString(
      exportBookmarkHtml(
        bookmarks.entries.map(
          (entry) => (
            id: entry.key,
            url: _bookmarkUrl(entry.key),
            title: entry.value,
            folder: switch (_bookmarkLocations[entry.key]) {
              _defaultFolder => null,
              final folder => folder,
            },
          ),
        ),
        _bookmarkFolders.where((folder) => folder != _defaultFolder),
        order: _bookmarkOrder,
        icons: _bookmarkIcons,
      ),
      flush: true,
    );
    return '已导出 ${bookmarks.length} 条书签';
  }

  Future<void> _editBookmark(
    String url,
    String title, {
    bool fromManager = false,
    int? tabId,
  }) async {
    final ownerTab = tabId ?? (fromManager ? _bookmarksTab : _active);
    try {
      _bookmarks = _readBookmarks();
    } on Exception {
      _bookmarkError();
      return;
    }
    if (!fromManager) url = _bookmarkKeyForUrl(url) ?? url;
    final existing = _bookmarks[url];
    if (existing == null) {
      if (fromManager) return;
      url = _newBookmarkKey(url);
      if (!_saveBookmark(url, title)) return;
    }
    final originalName = existing ?? title;
    final originalAddress = _bookmarkUrl(url).trim();
    final originalFolder = _bookmarkLocations[url] ?? _defaultFolder;
    final addressKey = GlobalKey<FormFieldState<String>>();
    var name = originalName;
    var folder = originalFolder;
    final children = <String, List<String>>{};
    void rebuildFolderTree() {
      children.clear();
      for (final item in _bookmarkFolders) {
        if (item == _defaultFolder) continue;
        final parent = _bookmarkParent(item);
        final branch = parent != null && _bookmarkFolders.contains(parent)
            ? parent
            : _defaultFolder;
        children.putIfAbsent(branch, () => []).add(item);
      }
    }
    rebuildFolderTree();
    final expanded = {_defaultFolder};
    for (
      var parent = _bookmarkParent(originalFolder);
      parent != null;
      parent = _bookmarkParent(parent)
    ) {
      expanded.add(parent);
    }
    if (!mounted) return;
    await _showTabDialog<void>(
      tabId: ownerTab,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refreshTree) {
          void submit() {
            final addressField = addressKey.currentState;
            if (addressField == null || !addressField.validate()) return;
            final address = addressField.value?.trim() ?? '';
            if (_saveBookmark(
              url,
              name.trim().isEmpty ? title : name.trim(),
              replacementUrl: address == originalAddress ? null : address,
              folder: folder == originalFolder ? null : folder,
              requireExisting: true,
              keepCurrentTitle: name.trim() == originalName.trim(),
            )) {
              Navigator.pop(dialogContext);
            }
          }

          final colors = Theme.of(context).colorScheme;
          Iterable<Widget> branch(String item, int depth) sync* {
            final nested = children[item] ?? const <String>[];
            final open = expanded.contains(item);
            final selected = folder == item;
            final label = item == _defaultFolder
                ? _bookmarkFolderLabel(item)
                : item.split(bookmarkFolderSeparator).last;
            yield Padding(
              padding: EdgeInsets.only(left: depth.clamp(0, 8) * 14.0),
              child: Row(
                children: [
                  if (nested.isEmpty)
                    const SizedBox(width: 32)
                  else
                    IconButton(
                      tooltip: open ? '折叠「$label」' : '展开「$label」',
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 36,
                      ),
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        open ? Icons.expand_more : Icons.chevron_right,
                        size: 19,
                      ),
                      onPressed: () => refreshTree(() {
                        if (open) {
                          expanded.remove(item);
                        } else {
                          expanded.add(item);
                        }
                      }),
                    ),
                  Expanded(
                    child: Semantics(
                      selected: selected,
                      child: Material(
                        color: selected
                            ? colors.primaryContainer
                            : Colors.transparent,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                          side: selected
                              ? BorderSide(color: colors.primary)
                              : BorderSide.none,
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => refreshTree(() => folder = item),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 8,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  open
                                      ? Icons.folder_open_outlined
                                      : Icons.folder_outlined,
                                  size: 18,
                                  color: selected
                                      ? colors.onPrimaryContainer
                                      : null,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    label,
                                    style: selected
                                        ? TextStyle(
                                            color: colors
                                                .onPrimaryContainer,
                                            fontWeight: FontWeight.w600,
                                          )
                                        : null,
                                  ),
                                ),
                                if (selected)
                                  Icon(
                                    Icons.check,
                                    size: 17,
                                    color: colors.onPrimaryContainer,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
            if (open) {
              for (final child in nested) {
                yield* branch(child, depth + 1);
              }
            }
          }

          return WindowAlertDialog(
            title: Text(existing == null ? '已添加书签' : '编辑书签'),
            closeTooltip: '关闭书签弹窗',
            constraints: const BoxConstraints.tightFor(width: 500),
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  initialValue: name,
                  autofocus: true,
                  selectAllOnFocus: true,
                  decoration: const InputDecoration(labelText: '名称'),
                  onFieldSubmitted: (_) => submit(),
                  onChanged: (value) => name = value,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: addressKey,
                  initialValue: originalAddress,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(labelText: '网址'),
                  validator: (value) {
                    final address = value?.trim() ?? '';
                    if (address == originalAddress ||
                        (!address.contains(_bookmarkCopySeparator) &&
                            _pageOrigin(address) != null)) {
                      return null;
                    }
                    return '请输入有效的 HTTP 或 HTTPS 网址';
                  },
                  onFieldSubmitted: (_) => submit(),
                ),
                const SizedBox(height: 12),
                InputDecorator(
                  decoration: const InputDecoration(labelText: '文件夹'),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 190),
                    child: SingleChildScrollView(
                      primary: false,
                      child: Column(
                        children: branch(_defaultFolder, 0).toList(),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            actionsAlignment: MainAxisAlignment.spaceBetween,
            actions: [
              TextButton.icon(
                icon: const Icon(Icons.create_new_folder_outlined),
                label: const Text('新建文件夹'),
                onPressed: () async {
                  final parent = folder;
                  final created = await _createBookmarkFolder(
                    parentFolder: parent,
                    selectInManager: false,
                    tabId: ownerTab,
                  );
                  if (created == null || !context.mounted) return;
                  refreshTree(() {
                    rebuildFolderTree();
                    expanded.addAll({_defaultFolder, parent});
                    folder = created;
                  });
                },
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed: () {
                      if (_saveBookmark(url, null)) Navigator.pop(dialogContext);
                    },
                    child: const Text('移除'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(onPressed: submit, child: const Text('完成')),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  void _manageBookmarks({_DetachedBrowserWindow? window}) {
    try {
      _bookmarks = _readBookmarks();
    } on Exception {
      _bookmarkError();
      return;
    }
    _bookmarksOpen = true;
    _openTabInWindow(_bookmarksTab, window);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _isSelectedTab(_bookmarksTab)) {
        _bookmarkSearchFocus.requestFocus();
      }
    });
  }

  Future<void> _openBookmarkInNewTab(String url, {_DetachedBrowserWindow? window}) =>
      _openUrlInTab(_bookmarkUrl(url), window: window, reuseBlank: window == null);

  Future<void> _openUrlInTab(
    String url, {
    _DetachedBrowserWindow? window,
    required bool reuseBlank,
  }) {
    bool isBlank(_BrowserTab tab) =>
        tab.url.isEmpty &&
        tab.pendingUrl == null &&
        !tab.loading &&
        !tab.requestedPage;
    if (reuseBlank) {
      final active = _webTabIn(window);
      final blank = active != null && isBlank(active)
          ? active
          : _tabs.where((tab) =>
              _detachedTabs[tab.id] == window && isBlank(tab)).firstOrNull;
      if (blank != null) {
        if (blank != active) _select(blank.id);
        return _navigate(url, detachedTab: window == null ? null : blank);
      }
    }
    if (window != null) return _newDetachedWebTab(window, url: url);
    _newTab(openHome: false);
    return _navigate(url);
  }

  int _openingBookmarkBatches = 0;

  Future<void> _openBookmarksInNewTabs(
    List<String> urls, {
    _DetachedBrowserWindow? window,
  }) async {
    final targets = urls.map(_bookmarkUrl).where((url) => _pageOrigin(url) != null).toList();
    if (targets.isEmpty || !mounted) return;
    if (window != null) {
      for (final target in targets) {
        if (!mounted || !_detachedWindows.containsKey(window.viewId)) return;
        await _newDetachedWebTab(window, url: target);
      }
      return;
    }
    if (targets.length == 1) {
      await _openBookmarkInNewTab(urls.firstWhere((url) => _bookmarkUrl(url) == targets.single));
      return;
    }
    _openingBookmarkBatches++;
    try {
      final blank = _attachedWebTabs.where((tab) =>
          !tab.pinned && !tab.requestedPage && tab.url.isEmpty &&
          tab.pendingUrl == null).firstOrNull;
      final requests = <(_BrowserTab, int, String)>[];
      for (final (index, url) in targets.indexed) {
        final tab = index == 0 && blank != null ? blank : _BrowserTab(_nextId++);
        if (tab != blank) _tabs.add(tab);
        tab.requestedPage = true;
        tab.pendingUrl = url;
        requests.add((tab, ++tab.navigation, url));
      }
      _startupHome = null;
      _select(requests.last.$1.id);
      _addressFocus.unfocus();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      await Future.wait([
        for (final (tab, navigation, url) in requests)
          if (_tabs.contains(tab) && tab.navigation == navigation)
            _send('navigate', tab.id, url, 'bookmark_batch'),
      ]);
    } finally {
      _openingBookmarkBatches--;
    }
  }

  File? get _bookmarksBarPreference {
    final directory = _bookmarkFile?.parent;
    return directory == null
        ? null
        : File('${directory.path}/bookmarks-bar.json');
  }

  Future<void> _setNativeBookmarksBar(bool visible) async {
    // Linux updates the native page bounds after Flutter lays out the toolbar.
    if (Platform.isLinux) return;
    await _channel.invokeMethod<void>(
      visible ? 'showBookmarksBar' : 'hideBookmarksBar',
      {'id': _active},
    );
  }

  Future<void> _restoreBookmarksBar() async {
    if (_changingBookmarksBar) return;
    final preference = _bookmarksBarPreference;
    if (preference == null) return;
    _changingBookmarksBar = true;
    try {
      final stat = await preference.stat();
      if (!mounted ||
          stat.type != FileSystemEntityType.file ||
          stat.modified == _bookmarksBarModified) {
        return;
      }
      final visible = jsonDecode(await preference.readAsString()) == true;
      if (!mounted) return;
      if (visible != _bookmarksBarVisible) {
        await _setNativeBookmarksBar(visible);
        if (!mounted) return;
        setState(() => _bookmarksBarVisible = visible);
        for (final window in _detachedWindows.values) {
          _syncDetachedSelection(window);
        }
      }
      _bookmarksBarModified = stat.modified;
    } on Exception {
      // Keep the default layout when the preference cannot be restored.
    } finally {
      _changingBookmarksBar = false;
    }
  }

  Future<void> _toggleBookmarksBar() async {
    if (_changingBookmarksBar) return;
    setState(() => _changingBookmarksBar = true);
    final visible = !_bookmarksBarVisible;
    try {
      final bookmarks = _readBookmarks();
      await _setNativeBookmarksBar(visible);
      if (!mounted) return;
      setState(() {
        _bookmarks = bookmarks;
        _bookmarksBarVisible = visible;
      });
      for (final window in _detachedWindows.values) {
        _syncDetachedSelection(window);
      }
      final preference = _bookmarksBarPreference;
      if (preference != null) {
        preference.parent.createSync(recursive: true);
        final temporary = File('${preference.path}.tmp');
        temporary.writeAsStringSync(jsonEncode(visible), flush: true);
        temporary.renameSync(preference.path);
        _bookmarksBarModified = preference.lastModifiedSync();
      }
    } on Exception {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法更新或保存书签栏设置')));
      }
    } finally {
      if (mounted) setState(() => _changingBookmarksBar = false);
    }
  }

  static final _bookmarkMenuStyle = MenuStyle(
    backgroundColor: const WidgetStatePropertyAll(Colors.white),
    elevation: const WidgetStatePropertyAll(3),
    surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
    padding: const WidgetStatePropertyAll(EdgeInsets.all(8)),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(23),
        side: const BorderSide(color: Color(0xffdcd5e4)),
      ),
    ),
  );

  static final _bookmarkBarMenuStyle = _bookmarkMenuStyle.copyWith(
    alignment: AlignmentDirectional.bottomStart,
  );

  static final _bookmarkButtonStyle = ButtonStyle(
    foregroundColor: const WidgetStatePropertyAll(_ink),
    minimumSize: const WidgetStatePropertyAll(Size(0, 30)),
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 6)),
    shape: const WidgetStatePropertyAll(StadiumBorder()),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    overlayColor: WidgetStateProperty.resolveWith(
      (states) =>
          states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.focused)
          ? const Color(0xffe9def5)
          : null,
    ),
  );

  static final _bookmarkBarIconStyle = _bookmarkButtonStyle.copyWith(
    padding: const WidgetStatePropertyAll(EdgeInsets.zero),
  );

  static final _bookmarkMenuItemStyle = _bookmarkButtonStyle.copyWith(
    foregroundColor: const WidgetStatePropertyAll(Color(0xff21172f)),
    minimumSize: const WidgetStatePropertyAll(Size(0, 32)),
    visualDensity: VisualDensity.standard,
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
    shape: const WidgetStatePropertyAll(StadiumBorder()),
    overlayColor: WidgetStateProperty.resolveWith(
      (states) =>
          states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.focused)
          ? const Color(0xffd4c6ef)
          : null,
    ),
  );

  final _decodedBookmarkIcons = <String, ({String source, Uint8List? bytes})>{};

  Widget _bookmarkIcon(String url) {
    const fallback = Icon(Icons.language, size: 16);
    final origin = _pageOrigin(_bookmarkUrl(url));
    if (origin == null) return fallback;
    var icon = _visitedBookmarkIcons[origin];
    final encoded = _bookmarkIcons[origin];
    if (icon == null && encoded != null) {
      var cached = _decodedBookmarkIcons[origin];
      if (cached?.source != encoded) {
        Uint8List? bytes;
        try {
          bytes = base64Decode(encoded);
        } on FormatException {
          // Invalid icons use the default globe.
        }
        cached = (source: encoded, bytes: bytes);
        _decodedBookmarkIcons[origin] = cached;
      }
      icon = cached?.bytes;
    }
    if (icon == null) return fallback;
    return Image.memory(
      icon,
      width: 16,
      height: 16,
      cacheWidth: 32,
      fit: BoxFit.contain,
      errorBuilder: (_, _, _) => fallback,
    );
  }

  void _openBookmark(String url, {_DetachedBrowserWindow? window}) {
    if (window != null) {
      final tab = _webTabIn(window);
      if (_openBookmarksInNewTab ||
          HardwareKeyboard.instance.isControlPressed ||
          tab == null) {
        unawaited(_openBookmarkInNewTab(url, window: window));
      } else {
        unawaited(_navigate(_bookmarkUrl(url), detachedTab: tab));
      }
      return;
    }
    if (_openBookmarksInNewTab ||
        HardwareKeyboard.instance.isControlPressed ||
        _attachedWebTabs.isEmpty) {
      _openBookmarkInNewTab(url);
      return;
    }
    if (_active < 0) {
      _select(
        _attachedWebTabs
            .firstWhere(
              (tab) => tab.id == _lastBrowserTab,
              orElse: () => _attachedWebTabs.last,
            )
            .id,
      );
    }
    unawaited(_navigate(_bookmarkUrl(url)));
  }

  final _bookmarkMenuPanels = <BuildContext>{};
  final _tabMenuPanels = <BuildContext>{};
  BuildContext? _browserMenuPanel;
  Timer? _bookmarkMenuRegionTimer;
  Timer? _bookmarkMenuSwitchTimer;
  MenuController? _openBookmarkMenu;
  MenuController? _hoveredBookmarkMenu;
  bool _draggingOnBookmarkBar = false;
  final _bookmarkTooltipsVisible = ValueNotifier(true);
  final _bookmarkFolderMenus = <(int?, String, bool), MenuController>{};

  MenuController _bookmarkFolderMenu(
    String folder, {
    required bool root,
    _DetachedBrowserWindow? window,
  }) => _bookmarkFolderMenus.putIfAbsent((
    window?.viewId,
    folder,
    root,
  ), MenuController.new);

  void _toggleBookmarkMenu(MenuController menu) {
    _bookmarkMenuSwitchTimer?.cancel();
    if (menu.isOpen) {
      menu.close();
      return;
    }
    _openBookmarkMenu?.close();
    _openBookmarkMenu = menu;
    menu.open();
  }

  void _hoverBookmarkMenu(MenuController menu, bool hovering) {
    if (_draggingOnBookmarkBar) return;
    if (!hovering) {
      if (_hoveredBookmarkMenu == menu) {
        _bookmarkMenuSwitchTimer?.cancel();
        _hoveredBookmarkMenu = null;
      }
      return;
    }
    _bookmarkMenuSwitchTimer?.cancel();
    _hoveredBookmarkMenu = menu;
    if (_openBookmarkMenu?.isOpen != true || menu.isOpen) return;
    _bookmarkMenuSwitchTimer = Timer(const Duration(milliseconds: 160), () {
      if (mounted &&
          _hoveredBookmarkMenu == menu &&
          _openBookmarkMenu?.isOpen == true &&
          !menu.isOpen) {
        _toggleBookmarkMenu(menu);
      }
    });
  }

  Widget _bookmarkOverflowDropTarget(MenuController menu, Widget child) =>
      DragTarget<List<_BookmarkRow>>(
        onWillAcceptWithDetails: (_) => false,
        onMove: (_) {
          if (!_draggingOnBookmarkBar ||
              menu.isOpen ||
              _bookmarkHoverTarget == menu) {
            return;
          }
          _clearBookmarkHover(_bookmarkHoverTarget);
          _bookmarkHoverTarget = menu;
          _bookmarkExpandTimer = Timer(const Duration(milliseconds: 550), () {
            if (mounted &&
                _draggingOnBookmarkBar &&
                _bookmarkHoverTarget == menu &&
                !menu.isOpen) {
              _toggleBookmarkMenu(menu);
            }
          });
        },
        onLeave: (_) => _clearBookmarkHover(menu),
        builder: (_, _, _) => child,
      );

  List<({Rect bounds, int? diameter})> _lastBookmarkMenuRegions = const [];
  (Size, double)? _lastBookmarkMenuWindowMetrics;

  void _mountBookmarkMenuPanel(BuildContext context) {
    _bookmarkMenuPanels.add(context);
    _bookmarkMenuRegionTimer ??= Timer.periodic(
      const Duration(milliseconds: 16),
      (_) => _syncBookmarkMenuRegions(),
    );
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _syncBookmarkMenuRegions(),
    );
  }

  void _unmountBookmarkMenuPanel(BuildContext context) {
    _bookmarkMenuPanels.remove(context);
    if (_bookmarkMenuPanels.isEmpty) {
      _bookmarkMenuRegionTimer?.cancel();
      _bookmarkMenuRegionTimer = null;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _syncBookmarkMenuRegions(),
      );
    }
  }

  void _syncBookmarkMenuRegions() {
    if (!mounted) return;
    final regionsByView = <int, List<({Rect bounds, int? diameter})>>{};
    for (final context in _bookmarkMenuPanels) {
      if (!context.mounted) continue;
      final regions = regionsByView.putIfAbsent(
        View.of(context).viewId,
        () => [],
      );
      context.visitAncestorElements((element) {
        if (element.widget is! Material) return true;
        if (_bookmarkBounds(element) case final bounds?) {
          // The native CEF child window would otherwise cover the elevation
          // shadow and the antialiased edge outside the menu surface.
          regions.add((
            bounds: identical(context, _browserMenuPanel)
                ? bounds.inflate(_browserMenuShadowInset)
                : bounds,
            diameter: _tabMenuPanels.contains(context)
                ? (_tabMenuRadius * 2).round()
                : null,
          ));
        }
        return false;
      });
    }
    // The native cutouts use physical pixels. A DPI switch can keep both the
    // logical window size and every logical menu rectangle unchanged.
    final mainView = View.of(context);
    final mainViewId = mainView.viewId;
    final regions = regionsByView[mainViewId] ?? const [];
    for (final window in _detachedWindows.values) {
      final windowRegions = regionsByView[window.viewId] ?? const [];
      final view = WidgetsBinding.instance.platformDispatcher.views
          .where((view) => view.viewId == window.viewId)
          .firstOrNull;
      final metrics = view == null
          ? null
          : (view.physicalSize, view.devicePixelRatio);
      if (listEquals(window.menuRegions, windowRegions) &&
          (windowRegions.isEmpty || metrics == window.menuWindowMetrics)) {
        continue;
      }
      window.menuRegions = windowRegions;
      window.menuWindowMetrics = metrics;
      unawaited(_applyBookmarkMenuRegions(windowRegions, window: window));
    }
    final playerView = _detachedTabs[_playerTab]?.viewId ?? mainViewId;
    final videoMenuOpen = regionsByView[playerView]?.isNotEmpty == true;
    if (_videoMenuOpen != videoMenuOpen) {
      _videoMenuOpen = videoMenuOpen;
      if (_playerVisible) {
        if (videoMenuOpen) _videoTab?.hide();
        setState(() {});
      }
    }
    final metrics = (mainView.physicalSize, mainView.devicePixelRatio);
    if (listEquals(_lastBookmarkMenuRegions, regions) &&
        (regions.isEmpty || metrics == _lastBookmarkMenuWindowMetrics)) {
      return;
    }
    _lastBookmarkMenuRegions = regions;
    _lastBookmarkMenuWindowMetrics = metrics;
    unawaited(_applyBookmarkMenuRegions(regions));
  }

  Future<void> _applyBookmarkMenuRegions(
    List<({Rect bounds, int? diameter})> regions, {
    _DetachedBrowserWindow? window,
  }) async {
    try {
      await _channel.invokeMethod<bool>('setBookmarkMenuRegions', {
        'id': window?.active ?? _active,
        if (window != null) 'viewId': window.viewId,
        'rectangles': [
          for (final (:bounds, :diameter) in regions)
            [
              bounds.left.round(),
              bounds.top.round(),
              bounds.right.round(),
              bounds.bottom.round(),
              if (diameter != null) diameter,
            ],
        ],
      });
    } on MissingPluginException {
      // Native browser windows are only used on supported desktop runtimes.
    } on PlatformException {
      // Closing the menu or switching tabs restores the native window region.
    }
  }

  List<Widget> _bookmarkFolderItems(
    String folder,
    Map<String?, List<String>> children,
    Map<String, List<MapEntry<String, String>>> entries, {
    bool showOpenAll = true,
    bool showManager = false,
    List<_BookmarkRow>? rootOrder,
    _DetachedBrowserWindow? window,
  }) {
    final links = entries[folder] ?? const [];
    final rows = <_BookmarkRow>[
      for (final child in children[folder] ?? const <String>[])
        (url: null, folder: child),
      for (final link in links) (url: link.key, folder: null),
    ];
    _applyBookmarkOrder(rows, folder, toolbar: true);
    Widget folderItem(String child) => _bookmarkDropTarget(
      child,
      _draggableBookmark(
        (url: null, folder: child),
        child.split(bookmarkFolderSeparator).last,
        Builder(
          builder: (context) => GestureDetector(
            onSecondaryTapUp: (event) {
              unawaited(
                _bookmarkContextMenu(
                  event.globalPosition,
                  folder: child,
                  expandedMenu: MenuController.maybeOf(context),
                  window: window,
                ),
              );
            },
            child: SubmenuButton(
              controller: _bookmarkFolderMenu(child, root: false, window: window),
              onOpen: _refreshBookmarkMenuHighlight,
              onClose: _refreshBookmarkMenuHighlight,
              hoverOpenDelay: const Duration(milliseconds: 180),
              style: _bookmarkFolderStyle(
                _bookmarkMenuItemStyle,
                _bookmarkFolderMenu(child, root: false, window: window),
              ),
              menuStyle: _bookmarkMenuStyle,
              submenuIcon: const WidgetStatePropertyAll(
                Icon(Icons.chevron_right, size: 17),
              ),
              leadingIcon: const Icon(Icons.folder_outlined, size: 16),
              menuChildren: _bookmarkFolderItems(child, children, entries, window: window),
              child: _bookmarkMenuTitle(
                child.split(bookmarkFolderSeparator).last,
              ),
            ),
          ),
        ),
        toolbar: true,
      ),
      toolbar: true,
      row: (url: null, folder: child),
      displayed: rootOrder ?? rows,
      menuFolder: folder,
      hoverMenu: _bookmarkFolderMenu(child, root: false, window: window),
    );
    Widget linkItem(MapEntry<String, String> link) => _bookmarkDropTarget(
      null,
      _draggableBookmark(
        (url: link.key, folder: null),
        link.value,
        Builder(
          builder: (context) => GestureDetector(
            onSecondaryTapUp: (event) {
              unawaited(
                _bookmarkContextMenu(
                  event.globalPosition,
                  url: link.key,
                  expandedMenu: MenuController.maybeOf(context),
                  window: window,
                ),
              );
            },
            onTertiaryTapUp: (_) {
              MenuController.maybeOf(context)?.close();
              _openBookmarkInNewTab(link.key, window: window);
            },
            child: MenuItemButton(
              style: _bookmarkMenuItemStyle,
              leadingIcon: _bookmarkIcon(link.key),
              onPressed: () => _openBookmark(link.key, window: window),
              child: _bookmarkMenuTitle(link.value, url: link.key),
            ),
          ),
        ),
        toolbar: true,
      ),
      toolbar: true,
      row: (url: link.key, folder: null),
      displayed: rootOrder ?? rows,
      menuFolder: folder,
    );
    final names = Map<String, String>.fromEntries(links);
    final items = <Widget>[
      for (final row in rows)
        if (row.folder case final child?)
          KeyedSubtree(key: ValueKey(row), child: folderItem(child))
        else
          KeyedSubtree(
            key: ValueKey(row),
            child: linkItem(MapEntry(row.url!, names[row.url]!)),
          ),
      if (!showManager && links.isEmpty && (children[folder]?.isEmpty ?? true))
        const MenuItemButton(child: Text('此文件夹没有书签')),
    ];
    final folderUrls = showOpenAll
        ? _directBookmarkUrls(folder)
        : const <String>[];
    final footer = <Widget>[
      if (folderUrls.isNotEmpty) ...[
        MenuItemButton(
          style: _bookmarkMenuItemStyle,
          onPressed: () => _openBookmarksInNewTabs(folderUrls, window: window),
          child: const Text('全部打开'),
        ),
      ],
      if (showManager) ...[
        if (rows.isNotEmpty) const Divider(height: 8),
        MenuItemButton(
          style: _bookmarkMenuItemStyle,
          leadingIcon: const Icon(Icons.bookmarks_outlined, size: 16),
          onPressed: () => _manageBookmarks(window: window),
          child: const Text('管理书签'),
        ),
      ],
    ];
    Widget probe(Widget child) => _BookmarkMenuPanelProbe(
      onMount: _mountBookmarkMenuPanel,
      onUnmount: _unmountBookmarkMenuPanel,
      child: child,
    );
    if (items.isEmpty) return [probe(footer.single)];
    items[0] = probe(items.first);
    return [
      Builder(
        builder: (context) {
          // Reserve the browser toolbar, bookmark bar, menu padding and gap.
          final maxHeight = (MediaQuery.sizeOf(context).height - 152).clamp(
            70.0,
            double.infinity,
          );
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight:
                      maxHeight -
                      (showManager ? 40 : (footer.isEmpty ? 0 : 32)),
                ),
                child: _BookmarkMenuScroll(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: items,
                  ),
                ),
              ),
              ...footer,
            ],
          );
        },
      ),
    ];
  }

  Widget _bookmarkTooltip(String title, Widget child, {String? url}) =>
      ValueListenableBuilder<bool>(
        valueListenable: _bookmarkTooltipsVisible,
        child: child,
        builder: (_, visible, child) => TooltipVisibility(
          visible: visible,
          child: Tooltip(
            message: url == null ? title : '$title\n${_bookmarkUrl(url)}',
            waitDuration: const Duration(milliseconds: 700),
            child: child!,
          ),
        ),
      );

  Widget _bookmarkMenuTitle(String title, {String? url}) => _bookmarkTooltip(
    title,
    ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: (MediaQuery.sizeOf(context).width * .62).clamp(120.0, 346.0),
      ),
      child: Text(
        title,
        overflow: TextOverflow.ellipsis,
        maxLines: 1,
        style: const TextStyle(fontSize: 13),
      ),
    ),
    url: url,
  );

  ButtonStyle _bookmarkFolderStyle(ButtonStyle style, MenuController menu) =>
      menu.isOpen
      ? style.copyWith(
          backgroundColor: const WidgetStatePropertyAll(Color(0xffd4c6ef)),
          shape: const WidgetStatePropertyAll(StadiumBorder()),
        )
      : style;

  void _refreshBookmarkMenuHighlight() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Widget _buildBookmarksBar({_DetachedBrowserWindow? window}) {
    final children = <String?, List<String>>{};
    for (final folder in _bookmarkFolders) {
      if (folder == _defaultFolder) continue;
      final split = folder.lastIndexOf(bookmarkFolderSeparator);
      final parent = split < 0 ? null : folder.substring(0, split);
      children
          .putIfAbsent(
            _bookmarkFolders.contains(parent) ? parent : null,
            () => [],
          )
          .add(folder);
    }
    final entries = <String, List<MapEntry<String, String>>>{};
    for (final entry in _bookmarks.entries) {
      entries
          .putIfAbsent(
            _bookmarkLocations[entry.key] ?? _defaultFolder,
            () => [],
          )
          .add(entry);
    }
    if (_sortBookmarksByName) {
      for (final folders in children.values) {
        folders.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      }
      for (final links in entries.values) {
        links.sort(
          (a, b) => a.value.toLowerCase().compareTo(b.value.toLowerCase()),
        );
      }
    }
    return Container(
      height: 32,
      decoration: const BoxDecoration(
        color: Color(0xfffaf4f7),
        border: Border(bottom: BorderSide(color: Color(0xffe5dceb))),
      ),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapUp: (event) => _bookmarkContextMenu(event.globalPosition, window: window),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final rootFolders = children[null] ?? const <String>[];
              final rootLinks =
                  entries[_defaultFolder] ?? const <MapEntry<String, String>>[];
              final rows = <_BookmarkRow>[
                for (final folder in rootFolders) (url: null, folder: folder),
                for (final link in rootLinks) (url: link.key, folder: null),
              ];
              _applyBookmarkOrder(rows, null, toolbar: true);
              String label(_BookmarkRow row) =>
                  row.folder?.split(bookmarkFolderSeparator).last ??
                  _bookmarks[row.url]!;
              final widths = [
                for (final row in rows) _bookmarkBarWidth(context, label(row)),
              ];
              const overflowWidth = 34.0;
              final compact = constraints.maxWidth < 640;
              final manageWidth = compact ? 0.0 : 34.0;
              final space = constraints.maxWidth - manageWidth;
              final needsOverflow =
                  compact ||
                  widths.fold(0.0, (total, width) => total + width) > space;
              var remaining = space - (needsOverflow ? overflowWidth : 0);
              var visible = 0;
              for (final width in widths) {
                if (width > remaining) break;
                remaining -= width;
                visible++;
              }

              Widget buildItem(_BookmarkRow row) {
                final folder = row.folder;
                final entry = row.url == null
                    ? null
                    : MapEntry(row.url!, label(row));
                final button = folder != null
                    ? GestureDetector(
                        onSecondaryTapUp: (event) => _bookmarkContextMenu(
                          event.globalPosition,
                          folder: folder,
                          window: window,
                        ),
                        child: MenuAnchor(
                          controller: _bookmarkFolderMenu(folder, root: true, window: window),
                          onOpen: _refreshBookmarkMenuHighlight,
                          onClose: _refreshBookmarkMenuHighlight,
                          style: _bookmarkBarMenuStyle,
                          alignmentOffset: const Offset(0, 6),
                          menuChildren: _bookmarkFolderItems(
                            folder,
                            children,
                            entries,
                            window: window,
                          ),
                          builder: (_, menu, _) => TextButton(
                            style: _bookmarkFolderStyle(
                              _bookmarkButtonStyle,
                              menu,
                            ),
                            onHover: (hovering) =>
                                _hoverBookmarkMenu(menu, hovering),
                            onPressed: () => _toggleBookmarkMenu(menu),
                            child: _bookmarkBarLabel(
                              folder.split(bookmarkFolderSeparator).last,
                              const Icon(Icons.folder_outlined, size: 16),
                            ),
                          ),
                        ),
                      )
                    : _bookmarkTooltip(
                        entry!.value,
                        GestureDetector(
                          onSecondaryTapUp: (event) => _bookmarkContextMenu(
                            event.globalPosition,
                            url: entry.key,
                            window: window,
                          ),
                          onTertiaryTapUp: (_) =>
                              _openBookmarkInNewTab(entry.key, window: window),
                          child: TextButton(
                            style: _bookmarkButtonStyle,
                            onPressed: () => _openBookmark(entry.key, window: window),
                            child: _bookmarkBarLabel(
                              entry.value,
                              _bookmarkIcon(entry.key),
                            ),
                          ),
                        ),
                        url: entry.key,
                      );
                return _bookmarkDropTarget(
                  folder,
                  _draggableBookmark(row, label(row), button, toolbar: true),
                  row: row,
                  displayed: rows,
                  toolbar: true,
                  hoverMenu: folder == null
                      ? null
                      : _bookmarkFolderMenu(folder, root: true, window: window),
                );
              }

              return Row(
                children: [
                  for (var i = 0; i < visible; i++)
                    SizedBox(
                      key: ValueKey(rows[i]),
                      width: widths[i],
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(end: 2),
                        child: buildItem(rows[i]),
                      ),
                    ),
                  Expanded(
                    child: _bookmarkDropTarget(
                      null,
                      const SizedBox.expand(),
                      displayed: rows,
                      toolbar: true,
                    ),
                  ),
                  if (needsOverflow)
                    SizedBox(
                      width: overflowWidth,
                      child: MenuAnchor(
                        style: _bookmarkBarMenuStyle,
                        alignmentOffset: const Offset(0, 6),
                        onOpen: _refreshBookmarkMenuHighlight,
                        onClose: _refreshBookmarkMenuHighlight,
                        menuChildren: _bookmarkFolderItems(
                          '',
                          {
                            ...children,
                            '': rows
                                .skip(visible)
                                .map((row) => row.folder)
                                .whereType<String>()
                                .toList(),
                          },
                          {
                            ...entries,
                            '': [
                              for (final row in rows.skip(visible))
                                if (row.url case final url?)
                                  MapEntry(url, _bookmarks[url]!),
                            ],
                          },
                          showOpenAll: false,
                          showManager: compact,
                          rootOrder: rows,
                          window: window,
                        ),
                        builder: (_, menu, _) => _bookmarkOverflowDropTarget(
                          menu,
                          MouseRegion(
                            onEnter: (_) => _hoverBookmarkMenu(menu, true),
                            onExit: (_) => _hoverBookmarkMenu(menu, false),
                            child: IconButton(
                              style: _bookmarkFolderStyle(
                                _bookmarkBarIconStyle,
                                menu,
                              ),
                              tooltip: '更多书签',
                              color: _ink,
                              onPressed: () => _toggleBookmarkMenu(menu),
                              icon: const Icon(
                                Icons.keyboard_double_arrow_right,
                                size: 18,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (!compact)
                    SizedBox(
                      width: manageWidth,
                      child: IconButton(
                        style: _bookmarkBarIconStyle,
                        tooltip: '管理书签',
                        color: _ink,
                        icon: const Icon(Icons.bookmarks_outlined, size: 17),
                        onPressed: () => _manageBookmarks(window: window),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  ({List<_BookmarkRow> rows, bool cut})? _bookmarkClipboard;

  bool _inBookmarkFolder(String? location, String folder) =>
      location == folder ||
      (location?.startsWith('$folder$bookmarkFolderSeparator') ?? false);

  Future<void> _bookmarkContextMenu(
    Offset point, {
    String? folder,
    String? url,
    MenuController? expandedMenu,
    bool fromManager = false,
    List<_BookmarkRow> selection = const [],
    _DetachedBrowserWindow? window,
  }) async {
    final menuContext = window?.chromeContext ?? context;
    final tabId = fromManager ? _bookmarksTab : window?.active ?? _active;
    final batch = selection.length > 1;
    final folderUrls = folder == null
        ? const <String>[]
        : _directBookmarkUrls(folder);
    final page = !fromManager && url == null ? _webTabIn(window) : null;
    final pageUrl = page?.url ?? '';
    final pageTitle = page?.title ?? '';
    final target =
        folder ??
        (url == null
            ? (fromManager ? _selectedBookmarkFolder : null)
            : _bookmarkLocations[url]);
    final clipboard = _bookmarkClipboard;
    final canPaste =
        clipboard != null &&
        !clipboard.rows.any(
          (row) => row.folder != null && _inBookmarkFolder(target, row.folder!),
        );
    final overlay =
        Overlay.of(menuContext).context.findRenderObject()! as RenderBox;
    final position = RelativeRect.fromSize(
      overlay.globalToLocal(point) & Size.zero,
      overlay.size,
    );
    var probePending = !fromManager;
    PopupMenuItem<String> item(String key, String text, {bool enabled = true}) {
      Widget label = Text(text);
      if (probePending) {
        probePending = false;
        label = _BookmarkMenuPanelProbe(
          onMount: _mountBookmarkMenuPanel,
          onUnmount: _unmountBookmarkMenuPanel,
          child: label,
        );
      }
      return PopupMenuItem(
        value: key,
        enabled: enabled,
        height: 32,
        child: label,
      );
    }

    final action = await showMenu<String>(
      context: menuContext,
      requestFocus: false,
      position: position,
      // The native page needs one stable cutout for the popup.
      popUpAnimationStyle: fromManager ? null : AnimationStyle.noAnimation,
      color: const Color(0xfffaf8fb),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(fromManager ? 8 : 23),
      ),
      items: !fromManager
          ? [
              if (url != null) ...[
                item('openDefault', '打开'),
                item('open', '在新标签页打开'),
                item('copyUrls', '复制网址'),
                item('edit', '编辑书签…'),
              ] else if (folder != null) ...[
                item('open', '打开所有书签', enabled: folderUrls.isNotEmpty),
                item(
                  'bookmarkHere',
                  '收藏到这里',
                  enabled: _pageOrigin(pageUrl) != null,
                ),
                item('newFolder', '新建子文件夹…'),
                item('edit', '重命名文件夹…'),
              ] else ...[
                item(
                  'bookmarkHere',
                  '收藏当前网页',
                  enabled: _pageOrigin(pageUrl) != null,
                ),
                item('newBookmark', '新建书签…'),
                item('newFolder', '新建文件夹…'),
              ],
              if (url != null || folder != null || canPaste) ...[
                const PopupMenuDivider(),
                if (url != null || folder != null) ...[
                  item('cut', '剪切'),
                  item('copy', '复制项目'),
                ],
                if (canPaste) item('paste', '粘贴'),
              ],
              const PopupMenuDivider(),
              if (url != null || folder != null)
                item('delete', url != null ? '删除书签' : '删除文件夹')
              else ...[
                item('manage', '管理书签'),
                item('hide', '隐藏书签栏'),
              ],
            ]
          : [
              if (batch) ...[
                item('batchDelete', '删除所选项目'),
                const PopupMenuDivider(),
              ] else if (folder != null || url != null) ...[
                if (url != null) item('openDefault', '打开'),
                item(
                  'open',
                  folder == null ? '在新标签页打开' : '打开所有书签',
                  enabled: url != null || folderUrls.isNotEmpty,
                ),
                if (url != null && _bookmarkQuery.isNotEmpty)
                  item('reveal', '在文件夹中显示'),
                const PopupMenuDivider(),
                item('edit', folder == null ? '编辑书签…' : '编辑文件夹…'),
                item('delete', folder == null ? '删除书签' : '删除文件夹'),
              ],
              if (!batch && url == null) item('sort', '按名称排序'),
              const PopupMenuDivider(),
              if (folder != null || url != null) ...[
                item('cut', '剪切'),
                item('copy', '复制项目'),
                if (batch || url != null)
                  item('copyUrls', batch ? '复制所选网址' : '复制网址'),
              ],
              item('paste', '粘贴', enabled: canPaste),
              const PopupMenuDivider(),
              item('newBookmark', '新建书签…'),
              item('newFolder', '新建文件夹…'),
            ],
    );
    if (!mounted) return;
    final hidePage =
        !fromManager &&
        (action == 'edit' ||
            action == 'newBookmark' ||
            action == 'newFolder' ||
            (action == 'delete' && folder != null));
    if (hidePage ||
        action == 'open' ||
        action == 'openDefault' ||
        action == 'hide' ||
        action == 'manage') {
      MenuController.maybeOf(context)?.close();
      expandedMenu?.close();
    }
    switch (action) {
      case 'reveal':
        if (url != null) _revealBookmarkInFolder(url);
      case 'openDefault':
        if (url != null) _openBookmark(url, window: window);
      case 'open':
        final urls = url == null ? folderUrls : [url];
        await _openBookmarksInNewTabs(urls, window: window);
      case 'edit':
        if (folder != null) {
          await _createBookmarkFolder(oldFolder: folder, tabId: tabId);
        } else if (_bookmarks[url] case final title?) {
          await _editBookmark(url!, title, fromManager: true, tabId: tabId);
        }
      case 'delete':
        if (folder != null) {
          await _deleteBookmarkFolder(folder, tabId: tabId);
        } else if (url != null) {
          _saveBookmark(url, null);
        }
      case 'sort':
        _saveBookmark(null, null, sortByName: true);
      case 'batchDelete':
        await _deleteBookmarkSelection(selection, tabId: tabId);
      case 'cut':
      case 'copy':
        final rows = batch ? selection : [(url: url, folder: folder)];
        setState(
          () => _bookmarkClipboard = (rows: rows, cut: action == 'cut'),
        );
      case 'copyUrls':
        final rows = batch ? selection : [(url: url, folder: folder)];
        final urls = _bookmarks.keys.where(
          (link) => rows.any(
            (row) =>
                row.url == link ||
                (row.folder != null &&
                    _inBookmarkFolder(_bookmarkLocations[link], row.folder!)),
          ),
        );
        await Clipboard.setData(
          ClipboardData(text: urls.map(_bookmarkUrl).join('\n')),
        );
      case 'paste':
        if (canPaste) await _pasteBookmark(target);
      case 'newBookmark':
        await _newBookmark(target, tabId: tabId);
      case 'bookmarkHere':
        if (_pageOrigin(pageUrl) != null &&
            _saveBookmark(
              pageUrl,
              pageTitle.trim().isEmpty ? pageUrl : pageTitle,
              folder: target ?? _defaultFolder,
              createCopy: true,
              skipExistingInFolder: true,
            )) {
          final label = target == null ? '书签栏' : '「${_bookmarkPath(target)}」';
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('已收藏到$label')));
        }
      case 'newFolder':
        await _createBookmarkFolder(parentFolder: target, tabId: tabId);
      case 'hide':
        await _toggleBookmarksBar();
      case 'manage':
        _manageBookmarks(window: window);
    }
  }

  Future<void> _deleteBookmarkSelection(
    List<_BookmarkRow> rows, {
    int tabId = _bookmarksTab,
  }) async {
    final confirmed = await _showTabDialog<bool>(
      tabId: tabId,
      builder: (dialogContext) => WindowAlertDialog(
        title: Text('删除所选的 ${rows.length} 个项目？'),
        content: const Text('所选文件夹及其子文件夹中的书签也会删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      _withBookmarkWriteLock(() {
        final bookmarks = _readBookmarks();
        final folders = {..._bookmarkFolders};
        final locations = {..._bookmarkLocations};
        bool selectedFolder(String? path) => rows.any(
          (row) => row.folder != null && _inBookmarkFolder(path, row.folder!),
        );
        final urls = rows.map((row) => row.url).whereType<String>().toSet();
        bookmarks.removeWhere(
          (url, _) => urls.contains(url) || selectedFolder(locations[url]),
        );
        locations.removeWhere((url, _) => !bookmarks.containsKey(url));
        folders.removeWhere(selectedFolder);
        _writeBookmarks(bookmarks, folders, locations, _sortBookmarksByName);
        setState(() {
          _bookmarks = bookmarks;
          _bookmarkFolders = folders;
          _bookmarkLocations = locations;
          _selectedBookmarkRow = null;
          _selectedBookmarkRows.clear();
        });
      });
    } on Exception {
      _bookmarkError();
    }
  }

  Future<void> _pasteBookmark(String? target) async {
    final clipboard = _bookmarkClipboard;
    if (clipboard == null) return;
    await _transferBookmarkRows(
      clipboard.rows,
      target,
      move: clipboard.cut,
      clearClipboard: clipboard.cut,
    );
  }

  Future<void> _transferBookmarkRows(
    List<_BookmarkRow> rows,
    String? target, {
    required bool move,
    bool clearClipboard = false,
    ({List<_BookmarkRow> rows, _BookmarkRow? anchor, bool after})?
    toolbarInsertion,
  }) async {
    try {
      _withBookmarkWriteLock(() {
        final bookmarks = _readBookmarks();
        final folders = {..._bookmarkFolders};
        final locations = {..._bookmarkLocations};
        final destination = target ?? _defaultFolder;
        if (!folders.contains(destination)) return;
        final order = {..._bookmarkOrder};
        final inserted = <_BookmarkRow>[];
        for (final row in rows) {
          if (row.url case final url?) {
            if (!bookmarks.containsKey(url)) continue;
            if (move) {
              locations[url] = destination;
              inserted.add(row);
            } else {
              final key = _newBookmarkKey(_bookmarkUrl(url));
              bookmarks[key] = bookmarks[url]!;
              locations[key] = destination;
            }
          } else if (row.folder case final source?) {
            if (!folders.contains(source) ||
                _inBookmarkFolder(target, source)) {
              continue;
            }
            final name = source.split(bookmarkFolderSeparator).last;
            final prefix = destination == _defaultFolder
                ? ''
                : '$destination$bookmarkFolderSeparator';
            var newFolder = '$prefix$name';
            if (newFolder == source && move) {
              inserted.add(row);
              continue;
            }
            for (var index = 2; folders.contains(newFolder); index++) {
              newFolder = '$prefix$name ($index)';
            }
            final moved = folders
                .where((path) => _inBookmarkFolder(path, source))
                .toList();
            folders.addAll(
              moved.map((path) => '$newFolder${path.substring(source.length)}'),
            );
            if (move) {
              folders.removeAll(moved);
              inserted.add((url: null, folder: newFolder));
              _relocateBookmarkOrder(order, source, newFolder);
              locations.updateAll(
                (_, path) => _inBookmarkFolder(path, source)
                    ? '$newFolder${path.substring(source.length)}'
                    : path,
              );
            } else {
              final copiedKeys = <String, String>{};
              for (final entry in locations.entries.toList()) {
                if (!_inBookmarkFolder(entry.value, source) ||
                    !bookmarks.containsKey(entry.key)) {
                  continue;
                }
                final key = _newBookmarkKey(_bookmarkUrl(entry.key));
                bookmarks[key] = bookmarks[entry.key]!;
                locations[key] =
                    '$newFolder${entry.value.substring(source.length)}';
                copiedKeys['url:${entry.key}'] = 'url:$key';
              }
              for (final path in moved) {
                copiedKeys['folder:$path'] =
                    'folder:$newFolder${path.substring(source.length)}';
              }
              for (final path in moved) {
                if (_bookmarkOrder[path] case final originalOrder?) {
                  order['$newFolder${path.substring(source.length)}'] =
                      originalOrder
                          .map((key) => copiedKeys[key])
                          .whereType<String>()
                          .toList();
                }
              }
            }
          }
        }
        if (toolbarInsertion != null && inserted.isNotEmpty) {
          final ordered = toolbarInsertion.rows
              .where((row) => !rows.contains(row))
              .toList();
          final anchor = ordered.indexOf(
            toolbarInsertion.anchor ?? (url: null, folder: null),
          );
          ordered.insertAll(
            anchor < 0
                ? ordered.length
                : anchor + (toolbarInsertion.after ? 1 : 0),
            inserted,
          );
          order[''] = ordered.map(_bookmarkRowKey).toList();
        }
        _writeBookmarks(
          bookmarks,
          folders,
          locations,
          _sortBookmarksByName,
          order: order,
        );
        setState(() {
          _bookmarks = bookmarks;
          _bookmarkFolders = folders;
          _bookmarkLocations = locations;
          _bookmarkOrder = order;
          if (!folders.contains(_selectedBookmarkFolder)) {
            _selectedBookmarkFolder = null;
          }
          if (clearClipboard) _bookmarkClipboard = null;
        });
        if (rows.any((row) => row.folder != null) && !move && mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('已复制文件夹及其中的书签')));
        }
      });
    } on Exception {
      _bookmarkError();
    }
  }

  Future<void> _newBookmark(
    String? folder, {
    required int tabId,
  }) async {
    final tab = _tabs.where((tab) => tab.id == tabId).firstOrNull;
    var url = tab?.url ?? '';
    var title = url.isEmpty ? '' : tab?.title ?? '';
    final saved = await _showTabDialog<bool>(
      tabId: tabId,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) {
          final uri = Uri.tryParse(url.trim());
          return WindowAlertDialog(
            title: const Text('新建书签'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  initialValue: title,
                  decoration: const InputDecoration(labelText: '名称'),
                  onChanged: (value) => title = value,
                ),
                TextFormField(
                  initialValue: url,
                  decoration: const InputDecoration(labelText: '网址'),
                  onChanged: (value) => refresh(() => url = value),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed:
                    uri != null &&
                        (uri.scheme == 'https' || uri.scheme == 'http') &&
                        uri.host.isNotEmpty
                    ? () => Navigator.pop(dialogContext, true)
                    : null,
                child: const Text('保存'),
              ),
            ],
          );
        },
      ),
    );
    if (mounted && saved == true) {
      _saveBookmark(
        url.trim(),
        title.trim().isEmpty ? url.trim() : title.trim(),
        folder: folder ?? _defaultFolder,
        createCopy: true,
      );
    }
  }

  double _bookmarkBarWidth(BuildContext context, String title) {
    final painter = TextPainter(
      text: TextSpan(text: title, style: _bookmarkBarTextStyle(context)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout(maxWidth: 140);
    final width = painter.width.ceilToDouble() + 34;
    painter.dispose();
    return width;
  }

  TextStyle _bookmarkBarTextStyle(BuildContext context) =>
      (Theme.of(context).textTheme.labelLarge ?? const TextStyle()).copyWith(
        fontSize: 12,
      );

  Widget _bookmarkBarLabel(String title, Widget icon) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox.square(dimension: 16, child: Center(child: icon)),
      const SizedBox(width: 4),
      Flexible(
        child: Text(
          title,
          overflow: TextOverflow.ellipsis,
          maxLines: 1,
          style: _bookmarkBarTextStyle(context),
        ),
      ),
    ],
  );

  Future<String?> _createBookmarkFolder({
    String? oldFolder,
    String? parentFolder,
    bool selectInManager = true,
    int tabId = _bookmarksTab,
  }) {
    final oldParts = oldFolder?.split(bookmarkFolderSeparator);
    final parent = oldParts != null && oldParts.length > 1
        ? oldParts.take(oldParts.length - 1).join(bookmarkFolderSeparator)
        : parentFolder == _defaultFolder
        ? null
        : parentFolder;
    var name = oldParts?.last ?? '';
    String path(String name) =>
        parent == null ? name : '$parent$bookmarkFolderSeparator$name';
    String? error;
    return _showTabDialog<String>(
      tabId: tabId,
      allowNested: true,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) {
          void submit() {
            if (name.isEmpty) {
              refresh(() => error = '请输入文件夹名称');
              return;
            }
            if (name.contains(bookmarkFolderSeparator)) {
              refresh(() => error = '文件夹名称不能包含路径分隔符');
              return;
            }
            final target = path(name);
            if (_saveBookmark(
              null,
              null,
              newFolder: target,
              oldFolder: oldFolder,
            )) {
              if (selectInManager) {
                setState(() => _selectedBookmarkFolder = target);
              }
              Navigator.pop(dialogContext, target);
            } else if (_bookmarkFolders.contains(target)) {
              refresh(() => error = '已有同名文件夹');
            }
          }

          return WindowAlertDialog(
            title: Text(oldFolder == null ? '新建文件夹' : '重命名文件夹'),
            content: TextFormField(
              initialValue: name,
              autofocus: true,
              selectAllOnFocus: true,
              decoration: InputDecoration(
                labelText: '文件夹名称',
                helperText: oldFolder == null ? '位置：${_bookmarkPath(parent)}' : null,
                errorText: error,
              ),
              onFieldSubmitted: (_) => submit(),
              onChanged: (value) => refresh(() {
                name = value.trim();
                error = null;
              }),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: submit,
                child: Text(oldFolder == null ? '创建' : '保存'),
              ),
            ],
          );
        },
      ),
    );
  }

  List<String> _directBookmarkUrls(String folder) => _bookmarks.keys
      .where((url) => (_bookmarkLocations[url] ?? _defaultFolder) == folder)
      .toList();

  Future<void> _deleteBookmarkFolder(
    String folder, {
    int tabId = _bookmarksTab,
  }) async {
    final count = _bookmarks.keys
        .where((url) => _inBookmarkFolder(_bookmarkLocations[url], folder))
        .length;
    var deleteBookmarks = false;
    final confirmed = await _showTabDialog<bool>(
      tabId: tabId,
      builder: (dialogContext) => StatefulBuilder(
        builder: (_, refresh) => WindowAlertDialog(
          title: Text('删除「$folder」？'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('同时删除所有书签'),
                subtitle: const Text('包含子文件夹中的书签'),
                value: deleteBookmarks,
                onChanged: (value) =>
                    refresh(() => deleteBookmarks = value ?? false),
              ),
              Text(
                deleteBookmarks
                    ? '将删除此文件夹中的所有书签。'
                    : count == 0
                    ? '此文件夹没有书签。'
                    : '文件夹内的 $count 条书签将移到书签顶层。',
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除'),
            ),
          ],
        ),
      ),
    );
    if (mounted && confirmed == true) {
      _saveBookmark(
        null,
        null,
        oldFolder: folder,
        deleteFolderBookmarks: deleteBookmarks,
      );
    }
  }

  final _expandedBookmarkFolders = <String>{};

  Map<String?, List<String>> _bookmarkFolderTree() {
    final result = <String?, List<String>>{};
    for (final folder in _bookmarkFolders) {
      if (folder == _defaultFolder) continue;
      final split = folder.lastIndexOf(bookmarkFolderSeparator);
      final parent = split < 0 ? null : folder.substring(0, split);
      result
          .putIfAbsent(
            _bookmarkFolders.contains(parent) ? parent : null,
            () => [],
          )
          .add(folder);
    }
    if (_sortBookmarksByName) {
      for (final children in result.values) {
        children.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      }
    }
    return result;
  }

  _BookmarkRow? _selectedBookmarkRow;
  final _selectedBookmarkRows = <_BookmarkRow>{};
  String? _bookmarkToReveal;
  static const _bookmarkRowHeight = 44.0;
  final _selectedBookmarkTreeNode = GlobalKey();

  void _revealBookmarkInFolder(String url) {
    if (!_bookmarks.containsKey(url)) return;
    _bookmarkSearch.clear();
    final folder = _bookmarkLocations[url];
    _selectBookmarkFolder(folder == _defaultFolder ? null : folder);
    setState(() {
      _bookmarkQuery = '';
      final row = (url: url, folder: null);
      _selectedBookmarkRow = row;
      _selectedBookmarkRows.add(row);
      _bookmarkToReveal = url;
    });
  }

  final _bookmarkListFocus = FocusNode(debugLabel: 'Bookmark list');

  bool _bookmarkFolderSelectedFromTree = false;

  void _selectBookmarkFolder(String? folder, {bool fromTree = false}) {
    setState(() {
      _selectedBookmarkFolder = folder;
      _bookmarkFolderSelectedFromTree = fromTree;
      _selectedBookmarkRow = null;
      _selectedBookmarkRows.clear();
      if (folder != null) {
        final parts = folder.split(bookmarkFolderSeparator);
        for (var i = 1; i < parts.length; i++) {
          _expandedBookmarkFolders.add(
            parts.take(i).join(bookmarkFolderSeparator),
          );
        }
      }
    });
    if (_active == _bookmarksTab) _bookmarkListFocus.requestFocus();
  }

  void _cancelBookmarkCut() {
    if (_bookmarkClipboard?.cut != true) return;
    setState(() => _bookmarkClipboard = null);
    _bookmarkListFocus.requestFocus();
  }

  Widget _bookmarkListShortcuts(
    List<_BookmarkRow> rows,
    String? folder,
    Widget child,
  ) {
    List<_BookmarkRow> selection() =>
        rows.where(_selectedBookmarkRows.contains).toList();

    return CallbackShortcuts(
      bindings: {
        if (_bookmarkClipboard?.cut == true)
          const SingleActivator(LogicalKeyboardKey.escape): _cancelBookmarkCut,
        const SingleActivator(
          LogicalKeyboardKey.keyA,
          control: true,
          includeRepeats: false,
        ): () {
          if (rows.isEmpty) return;
          setState(() {
            _bookmarkFolderSelectedFromTree = false;
            _selectedBookmarkRows
              ..clear()
              ..addAll(rows);
            _selectedBookmarkRow = rows.first;
          });
        },
        const SingleActivator(
          LogicalKeyboardKey.keyC,
          control: true,
          includeRepeats: false,
        ): () {
          final selected = selection();
          if (selected.isEmpty &&
              _bookmarkFolderSelectedFromTree &&
              folder != null) {
            selected.add((url: null, folder: folder));
          }
          if (selected.isNotEmpty) {
            setState(() => _bookmarkClipboard = (rows: selected, cut: false));
          }
        },
        const SingleActivator(
          LogicalKeyboardKey.keyX,
          control: true,
          includeRepeats: false,
        ): () {
          final selected = selection();
          if (selected.isNotEmpty) {
            setState(() => _bookmarkClipboard = (rows: selected, cut: true));
          }
        },
        const SingleActivator(
          LogicalKeyboardKey.keyV,
          control: true,
          includeRepeats: false,
        ): () {
          final clipboard = _bookmarkClipboard;
          if (clipboard == null ||
              clipboard.rows.any(
                (row) =>
                    row.folder != null &&
                    _inBookmarkFolder(folder, row.folder!),
              )) {
            return;
          }
          unawaited(_pasteBookmark(folder));
        },
        const SingleActivator(
          LogicalKeyboardKey.delete,
          includeRepeats: false,
        ): () {
          final selected = selection();
          if (selected.isNotEmpty) {
            unawaited(_deleteBookmarkSelection(selected));
          }
        },
      },
      child: Focus(
        focusNode: _bookmarkListFocus,
        child: DefaultTextEditingShortcuts(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () {
              _bookmarkFolderSelectedFromTree = false;
              _bookmarkListFocus.requestFocus();
            },
            child: child,
          ),
        ),
      ),
    );
  }

  final _bookmarkTreeScroll = ScrollController();
  final _bookmarkTreeViewport = GlobalKey();
  final _bookmarkListViewport = GlobalKey();
  Timer? _bookmarkEdgeTimer;
  Timer? _bookmarkExpandTimer;
  Object? _bookmarkHoverTarget;
  Offset? _bookmarkDragPosition;
  Drag? _bookmarkDragClient;
  final _bookmarkDragHint =
      ValueNotifier<({BuildContext target, int mode, String text})?>(null);

  String _bookmarkRowKey(_BookmarkRow row) =>
      row.url == null ? 'folder:${row.folder}' : 'url:${row.url}';

  String _bookmarkFolderLabel(String folder) =>
      folder == _defaultFolder ? '书签顶层' : folder;

  String _bookmarkPath(String? folder) => _bookmarkFolderLabel(
    folder ?? _defaultFolder,
  ).replaceAll(bookmarkFolderSeparator, ' / ');

  void _applyBookmarkOrder(
    List<_BookmarkRow> rows,
    String? selected, {
    bool toolbar = false,
  }) {
    final order = _bookmarkOrder[selected ?? ''];
    if ((toolbar || !_sortBookmarksByName) && order != null) {
      final ranks = {for (var i = 0; i < order.length; i++) order[i]: i};
      final natural = {for (var i = 0; i < rows.length; i++) rows[i]: i};
      int rank(_BookmarkRow row) =>
          ranks[_bookmarkRowKey(row)] ?? order.length + natural[row]!;
      rows.sort((a, b) => rank(a).compareTo(rank(b)));
    }
  }

  void _reorderBookmarks(
    List<_BookmarkRow> displayed,
    List<_BookmarkRow> moving,
    _BookmarkRow anchor,
    bool after, {
    String? menuFolder,
  }) {
    try {
      _withBookmarkWriteLock(() {
        final bookmarks = _readBookmarks();
        final folder = menuFolder == ''
            ? null
            : menuFolder ?? _selectedBookmarkFolder;
        if (!_canReorderBookmarks(
              displayed,
              moving,
              anchor,
              toolbar: menuFolder != null,
            ) ||
            moving.any(
              (row) => row.url != null
                  ? !bookmarks.containsKey(row.url) ||
                        (_bookmarkLocations[row.url] ?? _defaultFolder) !=
                            (folder ?? _defaultFolder)
                  : !_bookmarkFolders.contains(row.folder) ||
                        _bookmarkParent(row.folder!) != folder,
            )) {
          return;
        }
        final result = displayed.where((row) => !moving.contains(row)).toList();
        result.insertAll(
          result.indexOf(anchor) + (after ? 1 : 0),
          displayed.where(moving.contains),
        );
        final order = {
          ..._bookmarkOrder,
          folder ?? '': result.map(_bookmarkRowKey).toList(),
        };
        _writeBookmarks(
          bookmarks,
          _bookmarkFolders,
          _bookmarkLocations,
          _sortBookmarksByName,
          order: order,
        );
        setState(() {
          _bookmarks = bookmarks;
          _bookmarkOrder = order;
        });
      });
    } on Exception {
      _bookmarkError();
    }
  }

  String? _bookmarkParent(String path) {
    final separator = path.lastIndexOf(bookmarkFolderSeparator);
    return separator < 0 ? null : path.substring(0, separator);
  }

  void _relocateBookmarkOrder(
    Map<String, List<String>> order,
    String source,
    String? destination,
  ) {
    const folderPrefix = 'folder:';
    String? relocate(String path) {
      if (!_inBookmarkFolder(path, source)) return path;
      return destination == null
          ? null
          : '$destination${path.substring(source.length)}';
    }

    final updated = <String, List<String>>{};
    for (final entry in order.entries) {
      final folder = relocate(entry.key);
      if (folder == null) continue;
      updated[folder] = [
        for (final key in entry.value)
          if (!key.startsWith(folderPrefix))
            key
          else if (relocate(key.substring(folderPrefix.length))
              case final path?)
            if ((_bookmarkParent(path) ?? '') == folder) '$folderPrefix$path',
      ];
    }
    order
      ..clear()
      ..addAll(updated);
  }

  bool _canReorderBookmarks(
    List<_BookmarkRow> displayed,
    List<_BookmarkRow> moving,
    _BookmarkRow anchor, {
    bool toolbar = false,
  }) =>
      (toolbar || (!_sortBookmarksByName && _bookmarkQuery.isEmpty)) &&
      !moving.contains(anchor) &&
      moving.every(displayed.contains);

  Rect? _bookmarkBounds(BuildContext? context) {
    final box = context?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  void _updateBookmarkDrag(DragUpdateDetails details) {
    _bookmarkDragPosition = details.globalPosition;
    _bookmarkEdgeTimer ??= Timer.periodic(const Duration(milliseconds: 16), (
      _,
    ) {
      final pointer = _bookmarkDragPosition;
      if (!mounted ||
          pointer == null ||
          (!_draggingOnBookmarkBar && _active != _bookmarksTab)) {
        _stopBookmarkDrag();
        return;
      }
      if (_draggingOnBookmarkBar) {
        _scrollBookmarkMenuAt(pointer);
        return;
      }
      for (final (key, controller) in [
        (_bookmarkTreeViewport, _bookmarkTreeScroll),
        (_bookmarkListViewport, _bookmarkScroll),
      ]) {
        final bounds = _bookmarkBounds(key.currentContext);
        if (bounds == null ||
            !bounds.contains(pointer) ||
            !controller.hasClients) {
          continue;
        }
        final edge = (bounds.height / 3).clamp(1.0, 36.0);
        final top = pointer.dy - bounds.top;
        final bottom = bounds.bottom - pointer.dy;
        final speed = top < edge
            ? -(1 - top / edge)
            : bottom < edge
            ? 1 - bottom / edge
            : 0.0;
        if (speed == 0) return;
        final position = controller.position;
        final offset = (position.pixels + speed * 12).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        );
        if (offset != position.pixels) controller.jumpTo(offset);
        return;
      }
    });
  }

  void _scrollBookmarkMenuAt(Offset pointer) {
    // The newest panel is the topmost submenu in an overlap.
    for (final panel in _bookmarkMenuPanels.toList().reversed) {
      if (!panel.mounted) continue;
      final scrollable = Scrollable.maybeOf(panel, axis: Axis.vertical);
      final bounds = _bookmarkBounds(scrollable?.context);
      if (scrollable == null || bounds == null || !bounds.contains(pointer)) {
        continue;
      }
      final position = scrollable.position;
      if (!position.hasContentDimensions) return;
      final edge = (bounds.height / 3).clamp(1.0, 32.0);
      final top = pointer.dy - bounds.top;
      final bottom = bounds.bottom - pointer.dy;
      final speed = top < edge
          ? -(1 - top / edge)
          : bottom < edge
          ? 1 - bottom / edge
          : 0.0;
      final offset = (position.pixels + speed * 10).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if (offset != position.pixels) {
        // Re-hit-test after layout has moved the menu rows under the pointer.
        _bookmarkDragHint.value = null;
        _clearBookmarkHover(_bookmarkHoverTarget);
        position.jumpTo(offset);
        final drag = _bookmarkDragClient;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || drag == null || _bookmarkDragClient != drag) return;
          if (_bookmarkDragPosition case final point?) {
            drag.update(
              DragUpdateDetails(delta: Offset.zero, globalPosition: point),
            );
          }
        });
      }
      return;
    }
  }

  void _stopBookmarkDrag() {
    if (_draggingOnBookmarkBar) {
      _draggingOnBookmarkBar = false;
      _bookmarkTooltipsVisible.value = true;
      _openBookmarkMenu?.close();
    }
    _bookmarkEdgeTimer?.cancel();
    _bookmarkEdgeTimer = null;
    _bookmarkDragPosition = null;
    _bookmarkDragClient = null;
    _bookmarkDragHint.value = null;
    _clearBookmarkHover(_bookmarkHoverTarget);
  }

  void _clearBookmarkHover(Object? target) {
    if (_bookmarkHoverTarget != target) return;
    _bookmarkExpandTimer?.cancel();
    _bookmarkExpandTimer = null;
    _bookmarkHoverTarget = null;
  }

  bool _canDropBookmarks(List<_BookmarkRow> rows, String? folder) {
    final destination = folder ?? _defaultFolder;
    if (rows.any(
      (source) =>
          source.folder != null && _inBookmarkFolder(folder, source.folder!),
    )) {
      return false;
    }
    return rows.any((source) {
      if (source.folder case final path?) {
        final separator = path.lastIndexOf(bookmarkFolderSeparator);
        final parent = separator < 0
            ? _defaultFolder
            : path.substring(0, separator);
        return parent != destination;
      }
      return (_bookmarkLocations[source.url] ?? _defaultFolder) != destination;
    });
  }

  Widget _bookmarkDropTarget(
    String? folder,
    Widget child, {
    _BookmarkRow? row,
    List<_BookmarkRow> displayed = const [],
    bool toolbar = false,
    MenuController? hoverMenu,
    String? menuFolder,
  }) {
    // The centre of a folder row moves items into it. Its edges reorder.
    return Builder(
      builder: (context) {
        final target = context;
        final horizontal = toolbar && menuFolder == null;
        final toolbarEnd = toolbar && row == null && folder == null;
        bool canMove(List<_BookmarkRow> items) =>
            !toolbarEnd &&
            (row == null || folder != null) &&
            _canDropBookmarks(items, folder);
        bool canReorder(List<_BookmarkRow> items) =>
            toolbarEnd ||
            (row != null &&
                (horizontal
                    ? !items.contains(row)
                    : _canReorderBookmarks(
                        displayed,
                        items,
                        row,
                        toolbar: menuFolder != null,
                      )));
        int placement(List<_BookmarkRow> items, Offset? pointer) {
          final bounds = _bookmarkBounds(context);
          if (bounds == null || pointer == null || !bounds.contains(pointer)) {
            return 0;
          }
          if (toolbarEnd) return 1;
          final fraction = horizontal
              ? (pointer.dx - bounds.left) / bounds.width
              : (pointer.dy - bounds.top) / bounds.height;
          if (canReorder(items)) {
            if (folder == null) return fraction < .5 ? -1 : 1;
            if (fraction < .25) return -1;
            if (fraction > .75) return 1;
          }
          return canMove(items) ? 2 : 0;
        }

        return DragTarget<List<_BookmarkRow>>(
          onWillAcceptWithDetails: (details) =>
              canMove(details.data) || canReorder(details.data),
          onMove: (details) {
            final mode = placement(details.data, details.offset);
            final hint = switch (mode) {
              2 => '移到：${_bookmarkPath(folder)}',
              -1 || 1 =>
                '调整顺序：${_bookmarkPath(menuFolder == '' ? null : menuFolder ?? (toolbar ? null : _selectedBookmarkFolder))}',
              _ => null,
            };
            _bookmarkDragHint.value = hint == null
                ? null
                : (target: target, mode: mode, text: hint);
            if (mode != 2 || folder == null || (toolbar && hoverMenu == null)) {
              _clearBookmarkHover(target);
              return;
            }
            if (_bookmarkHoverTarget == target) return;
            _clearBookmarkHover(_bookmarkHoverTarget);
            _bookmarkHoverTarget = target;
            _bookmarkExpandTimer = Timer(const Duration(milliseconds: 550), () {
              if (!mounted ||
                  !context.mounted ||
                  placement(
                        details.data,
                        toolbar ? details.offset : _bookmarkDragPosition,
                      ) !=
                      2) {
                _clearBookmarkHover(target);
                return;
              }
              if (hoverMenu != null) {
                if (!hoverMenu.isOpen) {
                  if (horizontal) {
                    _toggleBookmarkMenu(hoverMenu);
                  } else {
                    hoverMenu.open();
                  }
                }
                return;
              }
              final parts = folder.split(bookmarkFolderSeparator);
              setState(() {
                for (var i = 1; i <= parts.length; i++) {
                  _expandedBookmarkFolders.add(
                    parts.take(i).join(bookmarkFolderSeparator),
                  );
                }
              });
            });
          },
          onLeave: (_) {
            if (_bookmarkDragHint.value?.target == target) {
              _bookmarkDragHint.value = null;
            }
            _clearBookmarkHover(target);
          },
          onAcceptWithDetails: (details) async {
            if (toolbar && _bookmarkDragHint.value?.target != target) return;
            final mode = placement(details.data, details.offset);
            if (mode == -1 || mode == 1) {
              if (horizontal) {
                await _transferBookmarkRows(
                  details.data,
                  null,
                  move: true,
                  toolbarInsertion: (
                    rows: displayed,
                    anchor: row,
                    after: mode == 1,
                  ),
                );
              } else {
                _reorderBookmarks(
                  displayed,
                  details.data,
                  row!,
                  mode == 1,
                  menuFolder: menuFolder,
                );
              }
            } else if (mode == 2) {
              await _transferBookmarkRows(details.data, folder, move: true);
              if (mounted && !toolbar) _selectBookmarkFolder(folder);
            }
          },
          builder: (_, candidates, _) => ValueListenableBuilder(
            valueListenable: _bookmarkDragHint,
            child: child,
            builder: (_, hint, child) {
              final mode = hint?.target == target ? hint!.mode : 0;
              return DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: candidates.isEmpty || mode == 0
                    ? const BoxDecoration()
                    : BoxDecoration(
                        color: mode == 2 ? const Color(0x22a06ed4) : null,
                        border: mode == 2
                            ? Border.all(color: const Color(0xff8154a9))
                            : horizontal
                            ? Border(
                                left: mode == -1 || toolbarEnd
                                    ? const BorderSide(
                                        color: Color(0xff8154a9),
                                        width: 2,
                                      )
                                    : BorderSide.none,
                                right: mode == 1 && !toolbarEnd
                                    ? const BorderSide(
                                        color: Color(0xff8154a9),
                                        width: 2,
                                      )
                                    : BorderSide.none,
                              )
                            : Border(
                                top: mode == -1
                                    ? const BorderSide(
                                        color: Color(0xff8154a9),
                                        width: 2,
                                      )
                                    : BorderSide.none,
                                bottom: mode == 1
                                    ? const BorderSide(
                                        color: Color(0xff8154a9),
                                        width: 2,
                                      )
                                    : BorderSide.none,
                              ),
                      ),
                child: child,
              );
            },
          ),
        );
      },
    );
  }

  Widget _draggableBookmark(
    _BookmarkRow row,
    String label,
    Widget child, {
    List<_BookmarkRow> visibleRows = const [],
    bool toolbar = false,
  }) {
    final selected = _selectedBookmarkRows.contains(row)
        ? visibleRows.where(_selectedBookmarkRows.contains).toList()
        : <_BookmarkRow>[];
    final group = selected.length > 1 ? selected : [row];
    final moving = group
        .where(
          (source) => !group.any((parent) {
            final folder = parent.folder;
            if (folder == null || parent == source) return false;
            return _inBookmarkFolder(
              source.folder ?? _bookmarkLocations[source.url],
              folder,
            );
          }),
        )
        .toList();
    return _BookmarkDraggable(
      data: moving,
      onDragClient: (drag) => _bookmarkDragClient = drag,
      onDragStarted: toolbar
          ? () {
              _bookmarkMenuSwitchTimer?.cancel();
              _draggingOnBookmarkBar = true;
              Tooltip.dismissAllToolTips();
              _bookmarkTooltipsVisible.value = false;
            }
          : null,
      onDragUpdate: _updateBookmarkDrag,
      onDragCompleted: _stopBookmarkDrag,
      onDraggableCanceled: (_, _) => _stopBookmarkDrag(),
      feedback: Material(
        elevation: 4,
        borderRadius: BorderRadius.circular(6),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 300),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: ValueListenableBuilder(
              valueListenable: _bookmarkDragHint,
              builder: (_, hint, _) => Text(
                hint?.text ??
                    (group.length > 1 ? '${group.length} 个项目' : label),
                maxLines: hint == null ? 1 : null,
                overflow: hint == null ? TextOverflow.ellipsis : null,
              ),
            ),
          ),
        ),
      ),
      child: child,
    );
  }

  Widget _bookmarkTreeRow(
    String? folder,
    Map<String?, List<String>> folders, [
    int depth = 0,
  ]) {
    final children = folder == null
        ? const <String>[]
        : folders[folder] ?? const <String>[];
    final expanded = _expandedBookmarkFolders.contains(folder);
    final title = folder?.split(bookmarkFolderSeparator).last ?? '全部书签';
    final row = InkWell(
      key: folder == _selectedBookmarkFolder ? _selectedBookmarkTreeNode : null,
      onTap: () => _selectBookmarkFolder(folder, fromTree: true),
      onSecondaryTapUp: (event) {
        _selectBookmarkFolder(folder);
        unawaited(
          _bookmarkContextMenu(
            event.globalPosition,
            folder: folder,
            fromManager: true,
          ),
        );
      },
      child: Container(
        height: 34,
        color: folder == _selectedBookmarkFolder
            ? const Color(0xffefe6f7)
            : null,
        padding: EdgeInsets.only(left: (depth * 12.0).clamp(0, 36), right: 4),
        child: Row(
          children: [
            SizedBox(
              width: 25,
              child: children.isEmpty
                  ? null
                  : IconButton(
                      padding: EdgeInsets.zero,
                      tooltip: expanded ? '折叠 $title' : '展开 $title',
                      icon: Icon(
                        expanded ? Icons.expand_more : Icons.chevron_right,
                        size: 16,
                      ),
                      onPressed: () => setState(() {
                        if (!_expandedBookmarkFolders.remove(folder)) {
                          _expandedBookmarkFolders.add(folder!);
                        }
                      }),
                    ),
            ),
            Icon(
              folder == null ? Icons.bookmarks_outlined : Icons.folder_outlined,
              size: 16,
            ),
            const SizedBox(width: 5),
            Expanded(
              child: Tooltip(
                message: title,
                child: Text(title, overflow: TextOverflow.ellipsis),
              ),
            ),
          ],
        ),
      ),
    );
    return Column(
      children: [
        _bookmarkDropTarget(
          folder,
          folder == null
              ? row
              : _draggableBookmark((url: null, folder: folder), title, row),
        ),
        if (expanded)
          for (final child in children)
            _bookmarkTreeRow(child, folders, depth + 1),
      ],
    );
  }

  Widget _bookmarkManagerRow({
    String? folder,
    MapEntry<String, String>? entry,
    FocusNode? focus,
    required List<_BookmarkRow> rows,
  }) {
    final url = entry?.key;
    final row = (url: url, folder: folder);
    var shiftAtClick = false;
    var controlAtClick = false;
    void select({bool extend = false, bool toggle = false}) => setState(() {
      _bookmarkFolderSelectedFromTree = false;
      if (toggle) {
        if (!_selectedBookmarkRows.remove(row)) {
          _selectedBookmarkRows.add(row);
          _selectedBookmarkRow = row;
        } else if (_selectedBookmarkRow == row) {
          _selectedBookmarkRow = _selectedBookmarkRows.lastOrNull;
        }
        return;
      }
      final anchor = rows.indexOf(_selectedBookmarkRow ?? row);
      final index = rows.indexOf(row);
      _selectedBookmarkRows.clear();
      if (extend && anchor >= 0 && index >= 0) {
        final start = anchor < index ? anchor : index;
        final end = anchor > index ? anchor : index;
        _selectedBookmarkRows.addAll(rows.getRange(start, end + 1));
      } else {
        _selectedBookmarkRow = row;
        _selectedBookmarkRows.add(row);
      }
    });
    void open() {
      if (folder != null) {
        _selectBookmarkFolder(folder);
      } else if (url != null) {
        _openBookmark(url);
      }
    }

    final shortcuts = CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.enter): open},
      child: GestureDetector(
        onDoubleTap: () {
          if (controlAtClick || shiftAtClick) {
            select(extend: shiftAtClick, toggle: !shiftAtClick);
          } else {
            open();
          }
        },
        onSecondaryTapUp: (event) {
          if (!_selectedBookmarkRows.contains(row)) select();
          unawaited(
            _bookmarkContextMenu(
              event.globalPosition,
              folder: folder,
              url: url,
              fromManager: true,
              selection: rows.where(_selectedBookmarkRows.contains).toList(),
            ),
          );
        },
        onTertiaryTapUp: url == null ? null : (_) => _openBookmarkInNewTab(url),
        child: ListTile(
          dense: true,
          visualDensity: VisualDensity.compact,
          focusNode: focus,
          selected: _selectedBookmarkRows.contains(row),
          selectedTileColor: const Color(0xffe4d7f4),
          onTap: () {
            if (!_bookmarkListFocus.hasFocus) _bookmarkListFocus.requestFocus();
            select(
              extend: shiftAtClick,
              toggle: controlAtClick && !shiftAtClick,
            );
          },
          title: Row(
            children: [
              folder != null
                  ? const Icon(Icons.folder_outlined, size: 16)
                  : _bookmarkIcon(url!),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  entry?.value ?? folder!.split(bookmarkFolderSeparator).last,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  url == null ? '' : _bookmarkUrl(url),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (url != null && _bookmarkQuery.isNotEmpty) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: Tooltip(
                    message: _bookmarkPath(_bookmarkLocations[url]),
                    child: Text(
                      _bookmarkPath(_bookmarkLocations[url]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    // A double-tap recognizer can defer onTap until after the key is released.
    final child = Listener(
      onPointerDown: (event) {
        if (event.buttons != kPrimaryMouseButton) return;
        final keyboard = HardwareKeyboard.instance;
        shiftAtClick = keyboard.isShiftPressed;
        controlAtClick = keyboard.isControlPressed;
      },
      child: shortcuts,
    );
    final draggable = _draggableBookmark(
      row,
      entry?.value ?? folder!.split(bookmarkFolderSeparator).last,
      child,
      visibleRows: rows,
    );
    final clipboard = _bookmarkClipboard;
    final cut =
        clipboard != null && clipboard.cut && clipboard.rows.contains(row);
    return _bookmarkDropTarget(
      folder,
      Opacity(opacity: cut ? .55 : 1, child: draggable),
      row: row,
      displayed: rows,
    );
  }

  Widget _bookmarkBreadcrumb(String? folder) {
    final parts = folder?.split(bookmarkFolderSeparator) ?? const <String>[];
    return LayoutBuilder(
      builder: (_, constraints) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        reverse: true,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: constraints.maxWidth),
          child: Row(
            children: [
              for (var depth = 0; depth <= parts.length; depth++) ...[
                if (depth > 0) const Icon(Icons.chevron_right, size: 14),
                Tooltip(
                  message: depth == 0 ? '全部书签' : parts.take(depth).join(' / '),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 150),
                    child: depth == parts.length
                        ? Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Text(
                              depth == 0 ? '全部书签' : parts[depth - 1],
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          )
                        : TextButton(
                            onPressed: () {
                              final path = parts
                                  .take(depth)
                                  .join(bookmarkFolderSeparator);
                              _selectBookmarkFolder(
                                _bookmarkFolders.contains(path) ? path : null,
                              );
                            },
                            style: TextButton.styleFrom(
                              minimumSize: const Size(0, 34),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                            ),
                            child: Text(
                              depth == 0 ? '全部书签' : parts[depth - 1],
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBookmarks() {
    final folders = _bookmarkFolderTree();
    final terms = browserSearchTerms(_bookmarkQuery);
    final selected = _selectedBookmarkFolder;
    final selectedUrl = _selectedBookmarkRow?.url;
    final selectedRowFolder = _selectedBookmarkRow?.folder;
    final selectedName = selectedUrl == null
        ? selectedRowFolder?.split(bookmarkFolderSeparator).last
        : _bookmarks[selectedUrl];
    final visibleFolders = _bookmarkQuery.isEmpty
        ? folders[selected] ?? const <String>[]
        : const <String>[];
    final entries = _bookmarks.entries
        .where(
          (entry) =>
              ((selected == null &&
                      (_bookmarkQuery.isNotEmpty ||
                          (_bookmarkLocations[entry.key] ?? _defaultFolder) ==
                              _defaultFolder)) ||
                  (_bookmarkLocations[entry.key] ?? _defaultFolder) ==
                      _selectedBookmarkFolder) &&
              matchesBrowserSearch(
                terms,
                '${entry.value} ${_bookmarkPath(_bookmarkLocations[entry.key])}',
                _bookmarkUrl(entry.key),
              ),
        )
        .toList();
    if (_sortBookmarksByName) {
      entries.sort((left, right) {
        final order = left.value.toLowerCase().compareTo(
          right.value.toLowerCase(),
        );
        return order == 0 ? left.key.compareTo(right.key) : order;
      });
    }
    final rows = <_BookmarkRow>[
      for (final folder in visibleFolders) (url: null, folder: folder),
      for (final entry in entries) (url: entry.key, folder: null),
    ];
    if (_bookmarkQuery.isEmpty) _applyBookmarkOrder(rows, selected);
    final firstBookmark = rows.indexWhere((row) => row.url != null);
    if (_bookmarkToReveal case final url?) {
      _bookmarkToReveal = null;
      final index = rows.indexWhere((row) => row.url == url);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            _active != _bookmarksTab ||
            index < 0 ||
            _selectedBookmarkFolder != selected ||
            _selectedBookmarkRow?.url != url ||
            _bookmarkQuery.isNotEmpty ||
            !_bookmarkScroll.hasClients) {
          return;
        }
        final position = _bookmarkScroll.position;
        final offset =
            index * _bookmarkRowHeight -
            (position.viewportDimension - _bookmarkRowHeight) / 2;
        _bookmarkScroll.jumpTo(offset.clamp(0.0, position.maxScrollExtent));
        if (_selectedBookmarkTreeNode.currentContext case final node?) {
          Scrollable.ensureVisible(node);
        }
      });
    }
    final selectionCount = rows.where(_selectedBookmarkRows.contains).length;
    final clipboard = _bookmarkClipboard;
    final cutCount = clipboard != null && clipboard.cut
        ? clipboard.rows.length
        : 0;
    final copyCount = clipboard != null && !clipboard.cut
        ? clipboard.rows.length
        : 0;
    return LayoutBuilder(
      builder: (context, constraints) {
        final treeWidth = (constraints.maxWidth * .27).clamp(115.0, 248.0);
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              key: _bookmarkTreeViewport,
              width: treeWidth,
              child: SingleChildScrollView(
                controller: _bookmarkTreeScroll,
                padding: const EdgeInsets.symmetric(
                  vertical: 12,
                  horizontal: 4,
                ),
                child: Column(
                  children: [
                    _bookmarkTreeRow(null, folders),
                    for (final folder in folders[null] ?? const <String>[])
                      _bookmarkTreeRow(folder, folders),
                  ],
                ),
              ),
            ),
            const VerticalDivider(width: 1),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 16,
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Expanded(child: _bookmarkBreadcrumb(selected)),
                        TextButton.icon(
                          onPressed: () =>
                              _createBookmarkFolder(parentFolder: selected),
                          icon: const Icon(Icons.create_new_folder_outlined),
                          label: const Text('新建文件夹'),
                        ),
                        if (Platform.isWindows ||
                            widget.chooseBookmarkHtmlFile != null)
                          PopupMenuButton<bool>(
                            tooltip: '导入或导出书签',
                            icon: const Icon(Icons.more_horiz),
                            enabled: !_bookmarkTransferInProgress,
                            onSelected: (export) =>
                                _transferBookmarks(export: export),
                            itemBuilder: (_) => const [
                              PopupMenuItem(
                                value: false,
                                child: Text('导入书签 HTML…'),
                              ),
                              PopupMenuItem(
                                value: true,
                                child: Text('导出书签 HTML…'),
                              ),
                            ],
                          ),
                        PopupMenuButton<String>(
                          tooltip: '书签设置',
                          icon: const Icon(Icons.settings_outlined),
                          onSelected: (value) {
                            if (value == 'newTab') {
                              _saveBookmark(
                                null,
                                null,
                                openInNewTab: !_openBookmarksInNewTab,
                              );
                            } else {
                              _saveBookmark(
                                null,
                                null,
                                sortByName: value == 'name',
                              );
                            }
                          },
                          itemBuilder: (_) => [
                            CheckedPopupMenuItem(
                              value: 'natural',
                              checked: !_sortBookmarksByName,
                              child: const Text('按收藏顺序'),
                            ),
                            CheckedPopupMenuItem(
                              value: 'name',
                              checked: _sortBookmarksByName,
                              child: const Text('按名称'),
                            ),
                            const PopupMenuDivider(),
                            CheckedPopupMenuItem(
                              value: 'newTab',
                              checked: _openBookmarksInNewTab,
                              child: const Text('在新标签页打开书签'),
                            ),
                          ],
                        ),
                        if (selected != null)
                          PopupMenuButton<bool>(
                            tooltip: '文件夹操作',
                            onSelected: (rename) => rename
                                ? _createBookmarkFolder(oldFolder: selected)
                                : _deleteBookmarkFolder(selected),
                            itemBuilder: (_) => const [
                              PopupMenuItem(value: true, child: Text('重命名')),
                              PopupMenuItem(value: false, child: Text('删除文件夹')),
                            ],
                          ),
                      ],
                    ),
                    BrowserListSearch(
                      controller: _bookmarkSearch,
                      focusNode: _bookmarkSearchFocus,
                      onOpenFirst: () {
                        if (firstBookmark >= 0) {
                          _openBookmark(rows[firstBookmark].url!);
                        }
                      },
                      onMove: (direction) {
                        if (direction < 0 || !_bookmarkScroll.hasClients) {
                          return;
                        }
                        if (_bookmarkScroll.offset == 0 &&
                            _firstBookmarkFocus.context != null) {
                          _firstBookmarkFocus.requestFocus();
                          return;
                        }
                        _bookmarkScroll.jumpTo(0);
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted &&
                              _active == _bookmarksTab &&
                              _firstBookmarkFocus.context != null) {
                            _firstBookmarkFocus.requestFocus();
                          }
                        });
                        WidgetsBinding.instance.ensureVisualUpdate();
                      },
                      hint: '搜索名称、网址或文件夹',
                      onChanged: (value) => setState(() {
                        _bookmarkQuery = value.trim().toLowerCase();
                        _selectedBookmarkRow = null;
                        _selectedBookmarkRows.clear();
                      }),
                    ),
                    if (_bookmarkQuery.isNotEmpty)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Semantics(
                          liveRegion: true,
                          child: Text('找到 ${entries.length} 条书签'),
                        ),
                      ),
                    const Divider(height: 12),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(
                        children: [
                          const SizedBox(width: 24),
                          const Expanded(child: Text('名称')),
                          const SizedBox(width: 12),
                          const Expanded(child: Text('网址')),
                          if (_bookmarkQuery.isNotEmpty) ...[
                            const SizedBox(width: 12),
                            const Expanded(child: Text('所在文件夹')),
                          ],
                        ],
                      ),
                    ),
                    Expanded(
                      child: _bookmarkListShortcuts(
                        rows,
                        selected,
                        entries.isEmpty && visibleFolders.isEmpty
                            ? Center(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      _bookmarkQuery.isNotEmpty
                                          ? '没有匹配的书签'
                                          : selected == null
                                          ? '还没有书签'
                                          : '此文件夹没有书签',
                                    ),
                                    if (selected != null)
                                      TextButton(
                                        onPressed: () => setState(
                                          () => _selectedBookmarkFolder = null,
                                        ),
                                        child: Text(
                                          _bookmarkQuery.isEmpty
                                              ? '查看全部书签'
                                              : '在全部书签中搜索',
                                        ),
                                      ),
                                  ],
                                ),
                              )
                            : ScrollConfiguration(
                                behavior: ScrollConfiguration.of(
                                  context,
                                ).copyWith(scrollbars: false),
                                child: Scrollbar(
                                  key: _bookmarkListViewport,
                                  controller: _bookmarkScroll,
                                  thumbVisibility: true,
                                  child: ListView.builder(
                                    key: ValueKey((selected, _bookmarkQuery)),
                                    controller: _bookmarkScroll,
                                    itemExtent: _bookmarkRowHeight,
                                    itemCount: rows.length,
                                    itemBuilder: (context, index) {
                                      final row = rows[index];
                                      final url = row.url;
                                      return KeyedSubtree(
                                        key: ValueKey(row),
                                        child: _bookmarkManagerRow(
                                          folder: row.folder,
                                          entry: url == null
                                              ? null
                                              : MapEntry(url, _bookmarks[url]!),
                                          rows: rows,
                                          focus: index == firstBookmark
                                              ? _firstBookmarkFocus
                                              : null,
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                      ),
                    ),
                    if (cutCount > 0)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(
                          children: [
                            Expanded(
                              child: Semantics(
                                liveRegion: true,
                                child: Text(
                                  '已剪切 $cutCount 个项目，选择目标文件夹后按 Ctrl+V',
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: _cancelBookmarkCut,
                              child: const Text('取消剪切'),
                            ),
                          ],
                        ),
                      ),
                    if (copyCount > 0)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Semantics(
                          liveRegion: true,
                          child: Text('已复制 $copyCount 个项目，选择目标文件夹后按 Ctrl+V'),
                        ),
                      ),
                    if (selectionCount > 1)
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text('已选中 $selectionCount 个项目'),
                      )
                    else if (selectionCount == 1 && selectedName != null) ...[
                      const Divider(),
                      ListTile(
                        dense: true,
                        title: Text(
                          selectedName,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: selectedUrl == null
                            ? null
                            : Text(
                                _bookmarkUrl(selectedUrl),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                        trailing: IconButton(
                          tooltip: selectedUrl == null ? '重命名文件夹' : '编辑书签',
                          icon: const Icon(Icons.edit_outlined, size: 18),
                          onPressed: () {
                            if (selectedUrl != null) {
                              _editBookmark(
                                selectedUrl,
                                selectedName,
                                fromManager: true,
                              );
                            } else {
                              _createBookmarkFolder(
                                oldFolder: selectedRowFolder,
                              );
                            }
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  static const _channel = MethodChannel('clear_download/browser');
  final _pageTranslation = PageTranslation(_channel);
  final _bergamotTranslation = BergamotTranslation(_channel);
  final _translationWatches = <_BrowserTab, String>{};
  Set<String> _autoTranslateHosts = {};
  PageTranslationOptions? _translationOptions;
  static const _downloads = browserDownloadsTab;
  static const _historyTab = -3;
  static const _bookmarksTab = -4;
  static const _settingsTab = -5;
  static const _playerTab = -6;
  static const _castRemoteTab = -7;
  static final _videoPlayerTheme = ThemeData(
    useMaterial3: true,
    colorScheme: ColorScheme.fromSeed(
      seedColor: const Color(0xffb92330),
      brightness: Brightness.dark,
    ),
    fontFamily: 'Segoe UI',
    fontFamilyFallback: const ['Microsoft YaHei UI'],
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size(32, 32),
        padding: EdgeInsets.zero,
        iconSize: 20,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 8),
      ),
    ),
  );

  DesktopVideoTab? _videoTab;
  Object? _videoOpenRequest;
  Timer? _videoFullscreenPoll;
  Timer? _videoEndPoll;
  Timer? _videoRecordPoll;
  VideoPlaybackRecording? _videoRecording;
  VideoPlaylist? _videoPlaylist;
  Object? _playlistScan;
  DesktopVideoTab? _switchingVideo;
  VideoPlaybackHistory? Function(String path)? _historyForPlaylistFile;
  bool _handledVideoEnd = false;
  int _videoFullscreenFlags = 0;
  bool get _playerFullscreen =>
      _active == _playerTab && (_videoFullscreenFlags & 1) != 0;
  bool get _playerDetached => _detachedTabs.containsKey(_playerTab);
  bool get _playerVisible => _isSelectedTab(_playerTab);
  bool get _playerDockVisible => (_videoFullscreenFlags & 2) != 0;

  bool get _showsVideoPlaybackRecords =>
      !widget.privateBrowser && (Platform.isWindows || Platform.isLinux);

  late final _videoPlaybackRecords = VideoPlaybackRecords(
    backgroundCheckpoints: true,
    file: switch (_bookmarkFile?.parent.uri) {
      final directory? => File.fromUri(directory.resolve('video-playback-records.json')),
      null => null,
    },
  );

  VideoPlaybackRecording? _playbackRecording(
    String media, {
    String? id,
    String? downloadId,
  }) {
    if (!_showsVideoPlaybackRecords ||
        (id == null && downloadId == null && !File(media).isAbsolute)) {
      return null;
    }
    return VideoPlaybackRecording(
      _videoPlaybackRecords,
      media,
      id: id,
      downloadId: downloadId,
    );
  }

  int? _sourceDurationMs(Map<String, dynamic>? timeline) {
    final seconds = timeline?['duration'];
    if (seconds is! num || !seconds.isFinite || seconds <= 0) return null;
    return (seconds * 1000).round();
  }

  String? _knownVideoIdentity(String path) =>
      (_showsVideoPlaybackRecords ? _videoPlaybackRecords.identityForPath(path) : null) ??
      widget.downloadPlaybackIdentity?.call(path);

  Future<bool> _verifyPlaylistMedia(String path) async {
    if (!File(path).isAbsolute) return true;
    return matchesPlaybackFile(path, _knownVideoIdentity(path));
  }

  void _watchVideoPlayback(
    DesktopVideoTab video,
    VideoPlaybackRecording? recording,
    int startPosition, {
    bool includePaused = false,
    int? castResumeSeekRevision,
  }) {
    _videoRecordPoll?.cancel();
    if (recording == null) return;
    _videoRecordPoll = Timer.periodic(const Duration(milliseconds: 200), (timer) {
      if (!mounted || !identical(video, _videoTab)) {
        timer.cancel();
        return;
      }
      final state = video.timelineData;
      final phase = state?['phase'];
      if (phase == 'error') {
        timer.cancel();
        return;
      }
      final playing = phase == 'playing' &&
          (state?['paused'] == false || includePaused);
      final playingUnseekable = phase == 'unseekable' &&
          state?['paused'] != true &&
          (video.currentPosition ?? Duration.zero) > Duration.zero;
      if (!playing && !playingUnseekable && state?['ended'] != true) return;
      final position = video.currentPosition?.inMilliseconds;
      if (castResumeSeekRevision != null) {
        final revision = state?['seekRevision'];
        final laterSeek = revision is int && revision > castResumeSeekRevision;
        if (!laterSeek &&
            (position == null || (position - startPosition).abs() > 3000)) {
          return;
        }
      }

      timer.cancel();
      recording.start(
        video.media,
        video.title,
        durationMs: _sourceDurationMs(state),
        positionMs: state?['ended'] == true
            ? 0
            : position ?? startPosition,
      );
    });
  }

  void _watchVideoFullscreen(DesktopVideoTab tab) {
    _videoFullscreenPoll?.cancel();
    _videoFullscreenFlags = tab.fullscreenFlags;
    _videoFullscreenPoll = Timer.periodic(const Duration(milliseconds: 60), (_) {
      final flags = tab.fullscreenFlags;
      if (mounted && identical(tab, _videoTab) && flags != _videoFullscreenFlags) {
        setState(() {
          _videoFullscreenFlags = flags;
          if ((flags & 1) != 0 &&
              !_playerDockVisible &&
              _videoControls != _VideoControls.playlist) {
            _videoControls = null;
          }
        });
      }
    });
  }

  Future<void> _scanVideoPlaylist(DesktopVideoTab video) async {
    final scan = _playlistScan = Object();
    final playlist = await VideoPlaylist.load(video.media);
    if (!mounted || !identical(video, _videoTab) || scan != _playlistScan) {
      return;
    }
    setState(() {
      _playlistScan = null;
      if (listEquals(playlist?.items, _videoPlaylist?.items)) return;
      playlist?.setMode(_videoPlaylist?.mode ?? VideoPlaylistMode.sequential);
      _videoPlaylist = playlist;
    });
  }

  void _watchVideoEnd(DesktopVideoTab video) {
    _videoEndPoll?.cancel();
    _handledVideoEnd = false;
    if (!File(video.media).isAbsolute) return;
    _videoEndPoll = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final playlist = _videoPlaylist;
      if (playlist == null || identical(_switchingVideo, video) ||
          identical(_castingLocalVideo, video)) {
        return;
      }
      if (video.timelineData?['ended'] != true) {
        _handledVideoEnd = false;
        return;
      }
      if (_handledVideoEnd) return;
      _handledVideoEnd = true;
      final next = playlist.nextOnEnd;
      if (next == null) return;
      if (next == playlist.currentIndex) {
        video.togglePause();
      } else {
        unawaited(_playPlaylistItem(video, next));
      }
    });
  }

  VoidCallback? _episodeAction(DesktopVideoTab video, {required bool forward}) {
    final index = _videoPlaylist?.adjacent(forward: forward);
    return index == null ? null : () => unawaited(_playPlaylistItem(video, index));
  }

  Future<void> Function(bool startOver)? _retryVideo;
  bool _videoStartedFromSavedPosition = false;
  final _videoFocus = FocusNode(debugLabel: "Video tab");
  bool _videoMenuOpen = false;
  _VideoControls? _videoControls;
  double _videoPopupRight = 8;

  void _toggleVideoControls(_VideoControls controls, BuildContext anchor) {
    if (_videoControls == controls) {
      _closeVideoControls();
    } else {
      final viewportWidth = MediaQuery.sizeOf(anchor).width;
      final box = anchor.findRenderObject();
      final right = box is RenderBox && box.hasSize
          ? viewportWidth - box.localToGlobal(box.size.topRight(Offset.zero)).dx
          : 8.0;
      setState(() {
        _videoControls = controls;
        _videoPopupRight = right.clamp(
          8.0,
          (viewportWidth - 248).clamp(8.0, viewportWidth),
        );
      });
      if (controls == _VideoControls.playlist) {
        unawaited(_scanVideoPlaylist(_videoTab!));
      }
    }
  }

  void _closeVideoControls() {
    setState(() => _videoControls = null);
    _videoFocus.requestFocus();
  }

  Widget _videoActions(DesktopVideoTab video) => LayoutBuilder(
    builder: (context, constraints) {
      final compact = constraints.maxWidth < 700;

      Widget action(
        IconData icon,
        String label,
        void Function(BuildContext) onPressed, {
        bool? selected,
      }) => Builder(builder: (anchor) => Semantics(
        selected: selected,
        child: compact
            ? IconButton(
                tooltip: label,
                isSelected: selected,
                style: selected == true
                    ? IconButton.styleFrom(backgroundColor: Colors.white12)
                    : null,
                onPressed: () => onPressed(anchor),
                icon: Icon(icon),
              )
            : TextButton.icon(
                style: selected == true
                    ? TextButton.styleFrom(backgroundColor: Colors.white12)
                    : null,
                onPressed: () => onPressed(anchor),
                icon: Icon(icon),
                label: selected == null
                    ? Text(label)
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [Text(label), const Icon(Icons.arrow_drop_down, size: 16)],
                      ),
              ),
      ));

      return Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          action(
            Icons.speed,
            '倍速 ${WindowsVideoTab.speedLabels[video.speedIndex]}',
            (anchor) => _toggleVideoControls(_VideoControls.speed, anchor),
            selected: _videoControls == _VideoControls.speed,
          ),
          action(
            Icons.subtitles_outlined,
            '字幕',
            (anchor) => _toggleVideoControls(_VideoControls.subtitles, anchor),
            selected: _videoControls == _VideoControls.subtitles,
          ),
          action(
            Icons.audiotrack_outlined,
            '音轨',
            (anchor) => _toggleVideoControls(_VideoControls.audio, anchor),
            selected: _videoControls == _VideoControls.audio,
          ),
          if (video is WindowsVideoTab)
            IconButton(
              tooltip: '画面设置 (P)',
              onPressed: () {
                if (_videoControls != null) _closeVideoControls();
                video.showPictureSettings();
              },
              icon: const Icon(Icons.tune_rounded),
            ),
          action(
            Icons.cast,
            '投屏',
            (anchor) => _toggleVideoControls(_VideoControls.cast, anchor),
            selected: _videoControls == _VideoControls.cast,
          ),
          Builder(
            builder: (anchor) => IconButton(
              tooltip: '视频信息',
              isSelected: _videoControls == _VideoControls.info,
              style: _videoControls == _VideoControls.info
                  ? IconButton.styleFrom(backgroundColor: Colors.white12)
                  : null,
              onPressed: () => _toggleVideoControls(_VideoControls.info, anchor),
              icon: const Icon(Icons.error_outline_rounded),
            ),
          ),
          action(
            _playerFullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
            _playerFullscreen ? '退出全屏' : '全屏',
            (_) => video.toggleFullscreen(),
          ),
          Builder(
            builder: (anchor) => IconButton(
              tooltip: '播放列表',
              isSelected: _videoControls == _VideoControls.playlist,
              style: _videoControls == _VideoControls.playlist
                  ? IconButton.styleFrom(backgroundColor: Colors.white12)
                  : null,
              onPressed: File(video.media).isAbsolute
                  ? () => _toggleVideoControls(_VideoControls.playlist, anchor)
                  : null,
              icon: const Icon(Icons.playlist_play_rounded),
            ),
          ),
        ],
      );
    },
  );

  Future<({DesktopVideoTab video, VideoPlaybackRecording? recording})?> _createVideoTab(
    String media,
    String title,
    int position,
    VideoPlaybackHistory history, {
    String? playbackRecordId,
    String? playbackDownloadId,
  }) async {
    if (_videoTabTransfer case final transfer?) await transfer.future;
    if (!mounted || Platform.isMacOS) return null;
    final recording = _playbackRecording(
      media,
      id: playbackRecordId,
      downloadId: playbackDownloadId,
    );
    void onProgress(int position) {
      recording?.savePosition(media, position,
          durationMs: identical(recording, _videoRecording)
              ? _sourceDurationMs(_videoTab?.timelineData)
              : null);
      history.onProgress(position);
    }
    final tracks = history.savedTracks();
    final video = Platform.isLinux
        ? await LinuxVideoTab.open(
            media,
            title,
            resumeMs: position,
            savedTracks: tracks,
            history: (
              resumePosition: history.resumePosition,
              savedTracks: history.savedTracks,
              onProgress: onProgress,
              onTracks: history.onTracks,
            ),
          )
        : WindowsVideoPlayer.openTab(
            media,
            title,
            resumeMs: position,
            savedTracks: tracks,
            onProgress: onProgress,
            onTracks: history.onTracks,
          );
    return video == null ? null : (video: video, recording: recording);
  }

  Future<bool> _openVideoTab(
    String media,
    String title, {
    required VideoPlaybackHistory history,
    required Future<void> Function(bool Function(), bool) onRetry,
    VideoPlaybackHistory? Function(String path)? historyForFile,
    bool Function()? stillRequested,
    _DetachedBrowserWindow? window,
    String? playbackRecordId,
    String? playbackDownloadId,
  }) async {
    final request = _videoOpenRequest = Object();
    _videoTab?.saveProgress();
    final position = history.resumePosition();
    final opened = await _createVideoTab(
      media, title, position, history,
      playbackRecordId: playbackRecordId,
      playbackDownloadId: playbackDownloadId,
    );
    if (!mounted || !identical(request, _videoOpenRequest) || stillRequested?.call() == false) {
      opened?.video.dispose();
      return true;
    }
    if (opened == null) return false;
    final (:video, :recording) = opened;
    _videoPlaylist = null;
    _playlistScan = null;
    _historyForPlaylistFile = historyForFile;
    _installVideoTab(video, position, recording);
    _retryVideo = (startOver) =>
        onRetry(() => mounted && identical(_videoTab, video), startOver);
    _videoControls = null;
    _openTabInWindow(_playerTab, window);
    if (File(media).isAbsolute) unawaited(_scanVideoPlaylist(video));
    return true;
  }

  void _installVideoTab(
    DesktopVideoTab tab,
    int startPosition,
    VideoPlaybackRecording? recording,
  ) {
    _videoTab?.hide();
    _videoTab?.dispose();
    _videoTab = tab;
    _videoRecording = recording;
    if (_detachedTabs[_playerTab] case final detached?) {
      if (tab is WindowsVideoTab) {
        unawaited(tab.moveToWindow(detached.window).then((_) {
          if (mounted && identical(_videoTab, tab)) setState(() {});
        }));
      }
    }
    _videoStartedFromSavedPosition = startPosition > 0;
    _watchVideoFullscreen(tab);
    _watchVideoEnd(tab);
    _watchVideoPlayback(tab, recording, startPosition);
  }

  int _recordedPosition(String path) {
    if (!_showsVideoPlaybackRecords) return 0;
    final key = videoPathKey(path);
    return _videoPlaybackRecords.records.where((entry) =>
        entry.id == key || (entry.path != null && videoPathKey(entry.path!) == key)
    ).firstOrNull?.positionMs ?? 0;
  }

  VideoPlaybackHistory _localVideoHistory({int resumeMs = 0}) => (
    resumePosition: () => resumeMs,
    savedTracks: () => null,
    onProgress: (_) {},
    onTracks: (_) {},
  );

  Future<void> _playPlaylistItem(
    DesktopVideoTab video,
    int index, {
    bool retry = false,
    bool startOver = false,
    int? resumeMs,
    bool? paused,
  }) async {
    final playlist = _videoPlaylist;
    bool isCurrent() => mounted && identical(_videoTab, video);
    if (!isCurrent() ||
        playlist == null ||
        identical(_switchingVideo, video) ||
        (!retry && index == playlist.currentIndex)) {
      return;
    }
    _switchingVideo = video;
    try {
      final item = playlist.items[index];
      if (!await File(item.path).exists()) {
        throw const FileSystemException('视频文件不存在');
      }
      if (!await _verifyPlaylistMedia(item.path)) {
        if (mounted && isCurrent()) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('视频文件已变更，请从播放记录重新确认')),
          );
        }
        return;
      }
      if (!isCurrent() || !identical(playlist, _videoPlaylist)) return;
      final fullscreen = (video.fullscreenFlags & 1) != 0;
      if (fullscreen) {
        video.exitFullscreen();
        // Only one native video window can own the runner's fullscreen state.
        for (var attempt = 0; attempt < 20; attempt++) {
          if (!isCurrent() || (video.fullscreenFlags & 1) == 0) break;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        if (!isCurrent() || !identical(playlist, _videoPlaylist)) return;
        if ((video.fullscreenFlags & 1) != 0) {
          throw StateError('无法切换全屏视频');
        }
      }
      video.saveProgress();
      final timeline = video.timelineData;
      final history = _historyForPlaylistFile?.call(item.path) ?? _localVideoHistory(resumeMs: _recordedPosition(item.path));
      final position = startOver ? 0 : resumeMs ?? history.resumePosition();
      final opened = await _createVideoTab(item.path, item.name, position, history);
      if (!isCurrent() || !identical(playlist, _videoPlaylist)) {
        opened?.video.dispose();
        return;
      }
      if (opened == null) throw StateError('无法打开内置播放器');
      final (video: next, :recording) = opened;
      setState(() {
        playlist.currentIndex = index;
        if (_videoControls != _VideoControls.playlist) _videoControls = null;
        _installVideoTab(next, position, recording);
        _retryVideo = (fromStart) =>
            _playPlaylistItem(next, index, retry: true, startOver: fromStart);
      });
      unawaited(_restoreEpisodePresentation(
        next,
        fullscreen: fullscreen,
        muted: timeline?['muted'] == true,
        paused: paused,
      ));
    } catch (_) {
      if (mounted && identical(_videoTab, video)) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法打开播放列表中的视频')),
        );
      }
    } finally {
      if (identical(_switchingVideo, video)) _switchingVideo = null;
    }
  }

  Future<void> _restoreEpisodePresentation(
    DesktopVideoTab video, {
    required bool fullscreen,
    required bool muted,
    bool? paused,
  }) async {
    var enterFullscreen = fullscreen;
    for (var attempt = 0; attempt < 50; attempt++) {
      if (!mounted || !identical(_videoTab, video)) return;
      final timeline = video.timelineData;
      if (timeline != null) {
        if (enterFullscreen && _active == _playerTab) {
          if ((video.fullscreenFlags & 1) == 0) video.toggleFullscreen();
          enterFullscreen = false;
        }
        if (timeline['phase'] == 'error') return;
        if (timeline['volume'] != null) {
          if (muted != (timeline['muted'] == true)) video.toggleMute();
          if (paused != null) video.setPaused(paused);
          return;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<void> _openLocalVideo(
    String path, {
    _DetachedBrowserWindow? window,
    int resumeMs = 0,
    bool alreadyChecked = false,
  }) async {
    final file = File(path);
    try {
      if (await file.exists() && mounted) {
        if (!alreadyChecked && _showsVideoPlaybackRecords) {
          final prior = _videoPlaybackRecords.recordForPath(path);
          final stamp = _knownVideoIdentity(path);
          if (stamp != null) {
            final approved = await checkPlaybackFile(
              _tabNavigators[_active]?.currentContext ?? context,
              path, stamp, casting: false,
            );
            if (approved == null || !mounted) return;
            if (approved.replaced) {
              if (prior != null) _videoPlaybackRecords.acceptFileIdentity(prior, approved.identity!);
              resumeMs = 0;
            }
          }
        }
        if (Platform.isMacOS) {
          await const MethodChannel('clear_download/linux_files')
              .invokeMethod<int>('playMedia', {
                'source': file.absolute.path,
                'title': file.uri.pathSegments.last,
              });
          return;
        }
        if (await _openVideoTab(
          file.absolute.path,
          file.uri.pathSegments.last,
          history: _localVideoHistory(resumeMs: resumeMs),
          onRetry: (stillCurrent, startOver) async {
            if (stillCurrent()) {
              await _openLocalVideo(
                path,
                window: window,
                resumeMs: startOver ? 0 : resumeMs,
              );
            }
          },
          window: window,
        )) {
          return;
        }
      }
    } on Exception {
      // The window or the video file may have become unavailable.
    } on StateError {
      // Failure to start playback is shown below.
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('无法打开该视频文件')),
    );
  }
  static const _browserMenuShadowInset = 2.0;
  static const _ink = BrowserChrome.ink;
  final _tabs = <_BrowserTab>[_BrowserTab(0)];
  final _closedTabs = <({String url, String title})>[];
  static const _pinnedTabWidth = 44.0;
  static const _detachedTabWidth = 160.0;
  Iterable<_BrowserTab> get _attachedWebTabs =>
      _tabs.where((tab) => !_detachedTabs.containsKey(tab.id));
  int get _pinnedTabCount => _attachedWebTabs.where((tab) => tab.pinned).length;
  String? _startupHome;
  bool _startupBrowserReady = false;
  Future<void> _startupTraceWrite = Future.value();
  final _address = TextEditingController();
  final _addressFocus = FocusNode();
  final _historySearchFocus = FocusNode();
  final _historySearch = TextEditingController();
  final _bookmarkSearchFocus = FocusNode();
  final _firstBookmarkFocus = FocusNode();
  final _bookmarkScroll = ScrollController(keepScrollOffset: false);
  final _bookmarkSearch = TextEditingController();
  final _tabScroll = ScrollController();
  final _tabStripKey = GlobalKey();
  final _tabListKey = GlobalKey();
  Rect? _reportedTabStrip;
  bool _tabStripReportPending = false;
  ({int id, bool pinned, _DetachedBrowserWindow? window})? _draggedTab;
  final _detachedTabs = <int, _DetachedBrowserWindow>{};
  final _detachedWindows = <int, _DetachedBrowserWindow>{};
  final _tabThumbnailKeys = <int, GlobalKey>{};
  final _tabThumbnails = <int, Uint8List>{};
  Completer<void>? _tabDrop;
  Completer<void>? _videoTabTransfer;
  bool get _droppingTab => _tabDrop != null;
  ({double x, bool pinned})? _tabDropHover;
  double? _tabDropLine;
  Timer? _tabDragScroll;
  final _tabPickerSearch = TextEditingController();
  final _tabPickerFocus = FocusNode();
  final _tabPickerAnchor = GlobalKey();
  bool _tabPickerOpen = false;
  final _tabPickerScroll = ScrollController(keepScrollOffset: false);
  Timer? _previewDelay;
  Timer? _tabSync;
  bool _syncingTab = false;
  bool _readingDownloads = false;
  Future<void> _browserFileUpdates = Future<void>.value();
  bool _browserFileTaskViewReady = false;
  final _browserFileDownloads = <int, int>{};
  final _closedDownloadingTabs = <int>{};
  ({int tab, String message, String? path})? _browserFileNotice;
  Timer? _browserFileNoticeTimer;
  OverlayEntry? _tabPreview;
  int? _hoveredTab;
  double _tabWidth = 0;
  double _tabViewport = 0;
  final _navigation = BrowserNavigation();
  int get _active => _navigation.active;
  int _nextId = 1;
  bool get _downloadsOpen =>
      _navigation.downloadsOpen || _detachedTabs.containsKey(_downloads);
  bool _historyOpen = false;
  bool _bookmarksOpen = false;
  bool _settingsOpen = false;
  final _openSitePanels = <int>{};
  int _passwordPageRequest = 0;
  String? _passwordPageSite;
  BrowserPreferences _preferences = const BrowserPreferences();
  String? _profileResetRevision;

  void _checkLocalProfileReset() {
    if (_cloudSync == null || _bookmarkFile == null) return;
    try {
      final marker = File('${_bookmarkFile!.parent.path}/browser-data-reset');
      if (!marker.existsSync()) return;
      final revision = marker.readAsStringSync();
      if (revision.isNotEmpty && revision != _profileResetRevision) {
        browserProfileResets.value = (
          directory: _bookmarkFile!.parent.path,
          revision: revision,
        );
      }
    } on FileSystemException {
      /* Retry on the next UI housekeeping tick. */
    }
  }

  void _onLocalProfileReset() {
    final notice = browserProfileResets.value;
    if (!mounted ||
        notice == null ||
        _bookmarkFile == null ||
        !sameProfileDirectory(notice.directory, _bookmarkFile!.parent.path)) {
      return;
    }
    _profileResetRevision = notice.revision;
    if (Platform.isWindows) _casting.reset();
    setState(() {
      _bookmarksModified = null;
      _startupHome = null;
      _preferences = BrowserPreferences.load(_preferencesFile);
      if (!widget.privateBrowser) {
        _autoTranslateHosts = _preferences.autoTranslateHosts;
      }
      _passwordPageSite = null;
      _visitedBookmarkIcons.clear();
      _decodedBookmarkIcons.clear();
      _dismissedLogins.clear();
    });
    _syncBookmarks();
    _history.refresh();
    _historySearch.clear();
    unawaited(_restoreBookmarksBar());
    if (_cloudSync?.clearingLocalData != true) {
      _cloudSync?.notifyLocalDataReset();
    }
  }

  BrowserSync? _cloudSync;

  File? get _preferencesFile {
    final directory = _bookmarkFile?.parent;
    return directory == null
        ? null
        : File('${directory.path}/browser-settings.json');
  }

  bool _savePreferences(BrowserPreferences preferences) {
    try {
      preferences.save(_preferencesFile);
      setState(() => _preferences = preferences);
      return true;
    } on FileSystemException {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('无法保存浏览器设置，请重试')));
      return false;
    }
  }

  bool _bookmarksBarVisible = false;
  bool _changingBookmarksBar = false;
  DateTime? _bookmarksBarModified;
  String _bookmarkQuery = '';
  bool _sortBookmarksByName = false;
  bool _downloadsMounted = false;
  bool _maximized = false;
  int? _devToolsTab;
  ({int id, Rect bounds, bool horizontal, bool active})? _devToolsSplitter;
  bool _linuxDevToolsSplitterHovered = false;
  final _mobilePreviews = <int, ({int width, int height})>{};
  final _mobilePreviewBounds = <int, ({double left, double width})>{};
  final _mobilePreviewOptions = <int, _DevicePreviewOptions>{};
  final _linuxPageKey = GlobalKey();
  int? _reportedLinuxPageTop;
  late final _quickTransfer = QuickTransferController(
    privateWindow: widget.privateBrowser,
    onPartialsReceived: _promptForReceivedPartial,
  );
  final _quickTransferWidth = ValueNotifier<double?>(null);
  late final _quickTransferLayoutChanges = Listenable.merge([
    _quickTransfer,
    _quickTransferWidth,
  ]);
  ({int right, int top, bool drop})? _reportedQuickTransfer;
  String? _error;
  final _downloadDialogs = <int, Future<void>>{};
  final _pendingWebLinks =
      <int, ({String url, int sourceId, bool background, Timer timeout})>{};

  _BrowserTab? get _current =>
      _active < 0 ? null : _tabs.firstWhere((tab) => tab.id == _active);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _casting.initialize();
    unawaited(_restoreBookmarksBar());
    try {
      _bookmarks = _readBookmarks();
    } on Exception {
      // Show the storage error when the user opens bookmarks.
    }
    Future<void> handleBrowserEvent(MethodCall call) async {
      if (call.method == 'quickTransferDrop' && mounted) {
        final paths = call.arguments;
        if (_quickTransfer.visible && paths is List) {
          await _quickTransfer.addPaths(paths.whereType<String>().toList());
        }
        return;
      }
      if (call.method == 'castWindowCommand' && mounted && call.arguments is String) {
        await _casting.command(call.arguments as String);
        return;
      }
      if (call.method == 'prepareWindowClose' && mounted) {
        await _prepareWindowClose();
        return;
      }
      if (call.method == 'tabDocumentChanged' && mounted) {
        final data = call.arguments;
        final id = data is Map ? data['id'] as int : data as int;
        if (data is Map && _pageOrigin(data['url'] as String) != null) {
          unawaited(_revealPendingWebLink(id));
        }
        final tab = _tabs.where((tab) => tab.id == id).firstOrNull;
        if (tab != null &&
            (tab.autoTranslationAttempted ||
                tab.translation != null ||
                tab.translating != null)) {
          setState(() => tab.resetTranslation(keepRequestedTranslation: true));
        }
        return;
      }
      if (call.method == 'showTranslationComparison' && mounted) {
        final tab = _tabs.where((tab) => tab.id == call.arguments).firstOrNull;
        if (tab != null) await _showTranslationComparison(tab);
        return;
      }
      if (call.method == 'tabClosed' && mounted) {
        _browserFileDownloads.remove(call.arguments);
        _closedDownloadingTabs.remove(call.arguments);
        final tab = _tabs.where((tab) => tab.id == call.arguments).firstOrNull;
        if (tab == null || !tab.requestedPage) return;
        if (_active == tab.id) _clearTabPreview();
        setState(() {
          tab.url = tab.pendingUrl ?? tab.url;
          tab.pendingUrl = null;
          tab.loading = false;
          tab.loadingProgress = null;
          tab.pageClosed = true;
          tab.resetTranslation();
          tab.connectionFailure = (
            code: null,
            httpsUpgrade: false,
            certificateRequest: null,
          );
          tab.back = false;
          tab.forward = false;
        });
        return;
      }
      if (call.method == 'tabDragHover' && mounted) {
        final args = call.arguments as Map?;
        _setTabDropHover(
          (args?['x'] as num?)?.toDouble(),
          args?['pinned'] == true,
        );
        return;
      }
      if (call.method == 'tabReceived' && mounted) {
        _receiveTab(call.arguments as Map);
        return;
      }
      if (call.method == 'detachedWindowCloseRequested' && mounted) {
        final window = _detachedWindows[call.arguments];
        if (window != null) await _closeDetachedWindow(window);
        return;
      }
      if (call.method == 'startupBrowserReady' && mounted) {
        _startupBrowserReady = call.arguments != false;
        final home = _startupHome;
        _startupHome = null;
        if (home != null && _active == 0 && _current?.requestedPage == false) {
          unawaited(_navigate(home, startupHome: true));
        }
        return;
      }
      if (call.method == 'startupTrace') {
        final tracePath = Platform.environment['CLEAR_DOWNLOAD_STARTUP_TRACE'];
        if (tracePath != null && tracePath.isNotEmpty) {
          final line = jsonEncode(call.arguments);
          _startupTraceWrite = _startupTraceWrite.then((_) async {
            try {
              await File(
                tracePath,
              ).writeAsString('$line\n', mode: FileMode.append);
            } on FileSystemException {
              // Diagnostics must never interfere with navigation.
            }
          });
        }
        return;
      }
      if (call.method == 'openPasswords' && mounted) {
        final window = _detachedTabs[call.arguments];
        _openPasswords(site: _webTabIn(window)?.url, window: window);
        return;
      }
      if (call.method == 'loginCaptured' && mounted) {
        final data = Map<Object?, Object?>.from(call.arguments as Map);
        unawaited(
          _offerLoginSave(
            data['id'] as int,
            data['site'] as String? ?? '',
            data['username'] as String? ?? '',
            data['password'] as String? ?? '',
          ),
        );
        return;
      }
      if (call.method == 'dismissBookmarkMenus' && mounted) {
        final viewId = call.arguments is int ? call.arguments : View.of(context).viewId;
        final panels = _bookmarkMenuPanels.where(
          (panel) => panel.mounted && View.of(panel).viewId == viewId,
        ).toList();
        for (final panel in panels) {
          final route = ModalRoute.of(panel);
          if (route is PopupRoute && route.isCurrent) {
            route.navigator?.pop();
            break;
          }
        }
        final menus = panels
            .map(MenuController.maybeOf)
            .whereType<MenuController>()
            .toSet();
        for (final menu in menus) {
          menu.close();
        }
        return;
      }
      if (call.method == 'viewSource' && mounted) {
        final data = call.arguments;
        final address = data is Map ? data['url'] : data;
        final window = data is Map ? _detachedTabs[data['id']] : null;
        if (address is String) {
          if (window == null) {
            _newTab(openHome: false);
            unawaited(_navigate(address));
          } else {
            unawaited(_newDetachedWebTab(window, url: address));
          }
        }
        return;
      }
      if (call.method == 'openWebLink' && mounted) {
        final data = call.arguments;
        if (data is Map && data['url'] is String) {
          unawaited(_openWebLink(
            data['url'] as String,
            background: data['background'] == true,
            sourceId: data['id'] as int?,
          ));
        }
        return;
      }
      if (call.method == 'downloadsPending' && mounted) {
        if (widget.downloads != null) unawaited(_takeDownloads());
        return;
      }
      if (call.method == 'browserFileDownload' && mounted) {
        if (call.arguments case {
          'id': final int id,
          'status': final String status,
          'path': final String path,
        }) {
          _handleBrowserFileDownload(id, status, path);
        }
        return;
      }
      if (call.method == 'browserFileTransfer' && mounted) {
        if (call.arguments case {
          'id': final int id,
          'status': final String status,
          'path': final String path,
          'url': final String url,
          'name': final String name,
          'received': final int received,
          'total': final int total,
          'speed': final int speed,
        }) {
          _queueBrowserFileTransfer((
            id: id,
            status: status,
            path: path,
            url: url,
            name: name,
            received: received,
            total: total,
            speed: speed,
          ));
        }
        return;
      }
      if (call.method == 'openDroppedPartials' && mounted) {
        final data = call.arguments;
        if (data is Map && data['paths'] is List) {
          unawaited(_showPartials(
            (data['paths'] as List).whereType<String>(),
            window: _detachedWindows[data['viewId']],
          ));
        }
        return;
      }
      if (call.method == 'openPartial' && call.arguments is String) {
        _showPartial(call.arguments as String);
        return;
      }
      if (call.method == 'openExternalUrl' && call.arguments is String) {
        _openExternalUrl(call.arguments as String);
        return;
      }
      if (call.method == 'openLocalVideo' && mounted) {
        final data = call.arguments;
        final path = data is Map ? data['path'] : data;
        if (path is String) {
          unawaited(_openLocalVideo(path,
            window: data is Map ? _detachedWindows[data['viewId']] : null,
          ));
        }
        return;
      }
      if ((call.method == 'openDroppedPdf' || call.method == 'openDroppedHtml') && mounted) {
        final data = call.arguments;
        final window = data is Map ? _detachedTabs[data['id']] : null;
        final tab = _webTabIn(window);
        if (data is Map &&
            tab != null &&
            data['id'] == tab.id &&
            !tab.requestedPage &&
            data['path'] is String) {
          final path = data['path'] as String;
          final html = call.method == 'openDroppedHtml';
          if (html && browserLocalHtmlAddress(path) == null) return;
          final file = Uri.file(path, windows: true);
          unawaited(_navigate(file.toString(),
              allowLocalHtml: html, droppedPdf: html ? null : file,
              detachedTab: window == null ? null : tab));
        }
        return;
      }
      if (call.method == 'detachedFullscreen' && mounted) {
        final data = call.arguments as Map;
        if (_detachedWindows[data['viewId']] case final window?) {
          setState(() => window.fullscreen = data['enabled'] == true);
        }
        return;
      }
      if (call.method == 'shortcut' && mounted) {
        final args = call.arguments;
        final window = args is Map ? _detachedWindows[args['viewId']] : null;
        final key = args is Map ? args['key'] : args;
        switch (key) {
          case 65:
            window == null ? _openTabPicker() : _findDetachedTab(window);
          case 66:
            unawaited(_toggleBookmarksBar());
          case 68:
            _bookmarkCurrentPage(window: window);
          case 72:
            unawaited(_openHistory(window: window));
          case 78:
            unawaited(_send('newWindow', window?.active ?? _active));
          case 79:
            _manageBookmarks(window: window);
          case 84:
            if (args is Map && args['newTab'] == true) {
              _newTab(window: window);
            } else {
              _restoreClosedTab(window: window);
            }
          case 74:
            _openDownloads(window: window);
          case 76:
            if (window == null || _webTabIn(window) != null) {
              (window?.addressFocus ?? _addressFocus).requestFocus();
            }
          case 87:
            _close(window?.active ?? _active);
          case 123:
            unawaited(_runBrowserTool('devtoolsToggle', window: window));
        }
        return;
      }
      if (call.method == 'showDownloads' && mounted) {
        _openDownloads();
        return;
      }
      if (call.method == 'windowState' && mounted) {
        setState(() => _maximized = call.arguments == true);
        return;
      }
      if (call.method == 'devtoolsState' && mounted) {
        final state = call.arguments as Map;
        setState(() {
          _devToolsTab = state['id'] as int?;
        });
        return;
      }
      if (call.method == 'devtoolsSplitter' && mounted) {
        final state = call.arguments as Map;
        final id = state['id'] as int;
        final splitter = id < 0
            ? null
            : (
                id: id,
                bounds: Rect.fromLTWH(
                  (state['left'] as num).toDouble(),
                  (state['top'] as num).toDouble(),
                  (state['width'] as num).toDouble(),
                  (state['height'] as num).toDouble(),
                ),
                horizontal: state['horizontal'] == true,
                active: state['active'] == true,
              );
        if (splitter != _devToolsSplitter) {
          setState(() {
            _devToolsSplitter = splitter;
            if (splitter == null) _linuxDevToolsSplitterHovered = false;
          });
        }
        return;
      }
      if (call.method == 'mobilePreviewBounds' && mounted) {
        final state = call.arguments as Map;
        final id = state['id'] as int;
        if (!_tabs.any((tab) => tab.id == id)) return;
        final bounds = (
          left: (state['left'] as num).toDouble(),
          width: (state['width'] as num).toDouble(),
        );
        if (bounds != _mobilePreviewBounds[id]) {
          setState(() => _mobilePreviewBounds[id] = bounds);
        }
        return;
      }
      if (call.method == 'mobilePreviewState' && mounted) {
        final state = call.arguments as Map;
        final id = state['id'] as int;
        if (!_tabs.any((tab) => tab.id == id)) return;
        setState(() {
          if (state['enabled'] == true) {
            _mobilePreviews[id] = (
              width: state['width'] as int,
              height: state['height'] as int,
            );
          } else {
            _mobilePreviews.remove(id);
            _mobilePreviewBounds.remove(id);
            _mobilePreviewOptions.remove(id);
          }
        });
        if (_detachedTabs[id] case final window? when window.active == id) {
          _syncDetachedSelection(window);
        }
        return;
      }
      if (call.method == 'tabAudio' && mounted) {
        final state = call.arguments as Map;
        final tab = _tabs.where((tab) => tab.id == state['id']).firstOrNull;
        final playing = state['playing'] == true;
        if (tab != null && tab.playingAudio != playing) {
          setState(() => tab.playingAudio = playing);
        }
        return;
      }
      if (call.method == 'castCommand' && mounted) {
        unawaited(
          _handleCastCommand(Map<Object?, Object?>.from(call.arguments as Map)),
        );
        return;
      }
      if (call.method != 'state' || !mounted) return;
      _applyTabState(Map<Object?, Object?>.from(call.arguments as Map));
    }

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'httpAuthentication') {
        final data = call.arguments;
        if (!mounted || data is! Map || data['id'] is! int || data['origin'] is! String) {
          return null;
        }
        return _requestHttpCredentials(data['id'] as int, data['origin'] as String);
      }
      await handleBrowserEvent(call);
      return null;
    });
    _tabSync = Timer.periodic(const Duration(seconds: 1), (_) {
      _checkLocalProfileReset();
      if (_casting.background) return;
      _syncBookmarks();
      final latestPreferences = BrowserPreferences.load(_preferencesFile);
      if (latestPreferences.homeUrl != _preferences.homeUrl ||
          latestPreferences.openHomeInNewTabs !=
              _preferences.openHomeInNewTabs ||
          latestPreferences.recordHistory != _preferences.recordHistory) {
        setState(() => _preferences = latestPreferences);
      }
      if (!widget.privateBrowser &&
          _preferencesFile != null &&
          !setEquals(latestPreferences.autoTranslateHosts, _autoTranslateHosts)) {
        setState(() => _autoTranslateHosts = latestPreferences.autoTranslateHosts);
      }
      if (_isSelectedTab(_historyTab)) {
        unawaited(_history.refreshIfChanged().catchError((Object _) {
          // Keep the current list if a refresh cannot read the file.
        }));
      }
      unawaited(_restoreBookmarksBar());
      unawaited(_syncActiveTab());
      if (Platform.isWindows) {
        _refreshPageTranslation(_current);
        for (final window in _detachedWindows.values) {
          _refreshPageTranslation(_webTabIn(window));
        }
      }
      if (widget.downloads != null) unawaited(_takeDownloads());
    });
    unawaited(_readWindowState());
    _preferences = BrowserPreferences.load(_preferencesFile);
    if (!widget.privateBrowser) {
      _autoTranslateHosts = _preferences.autoTranslateHosts;
    }
    final initialUrl = widget.initialUrl;
    final initialVideo = widget.initialVideo;
    _startupHome = initialUrl == null &&
            initialVideo == null &&
            _preferences.openHomeInNewTabs
        ? _preferences.homeUrl
        : null;
    if (widget.initialPartial != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showPartial(widget.initialPartial!);
      });
    } else if (initialVideo != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_openLocalVideo(initialVideo));
      });
    } else if (initialUrl != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (Platform.isWindows) {
          _openExternalUrl(initialUrl);
        } else {
          unawaited(_navigate(initialUrl));
        }
      });
    }
    if (!widget.privateBrowser && widget.bookmarksFile == null && _bookmarkFile != null) {
      final profile = _bookmarkFile!.parent;
      _cloudSync = BrowserSync(
        profile,
        quarkSessions: LocalQuarkSessionStore(profile),
      );
      try {
        final marker = File('${_bookmarkFile!.parent.path}/browser-data-reset');
        if (marker.existsSync()) {
          _profileResetRevision = marker.readAsStringSync();
        }
      } on FileSystemException {
        /* A later housekeeping tick retries. */
      }
      browserProfileResets.addListener(_onLocalProfileReset);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_cloudSync!.initialize());
      });
    }
  }

  late final _casting = _DesktopCasting(this);

  void _updateCastUi() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Platform.isWindows && state == AppLifecycleState.resumed) {
      _casting.preferences.reload();
    }
  }

  StreamSubscription<CastDevice>? _castDiscovery;
  (int, String, String)? _castPanel;
  (int, String, String)? _castOwner;
  final _castDevices = <CastDevice>[];
  bool _castBusy = false;
  bool _castRemoteOpen = false;
  CastSession? _ownedCastSession;
  DesktopVideoTab? _castingLocalVideo;
  Future<void> Function()? _stopCastFromRemote;

  void _openCastRemote({_DetachedBrowserWindow? window}) {
    if (_casting.background) {
      unawaited(_casting.showRemote());
      return;
    }
    if (_castRemoteOpen || _casting.mini != null) {
      _select(_castRemoteTab);
      return;
    }
    _castRemoteOpen = true;
    _openTabInWindow(_castRemoteTab, window);
  }

  void _clearCastRemote({bool keepRecovery = false}) {
    _casting.unbind(keepRecovery: keepRecovery);
    _releaseLocalCast();
    _castOwner = null;
    _ownedCastSession = null;
    _stopCastFromRemote = null;
    if (_castRemoteOpen) {
      if (_active == _castRemoteTab && _tabCount == 1) _newTab(openHome: false);
      _close(_castRemoteTab);
    }
  }

  void _releaseLocalCast() {
    _castingLocalVideo?.reportPlaybackProgress = true;
    _castingLocalVideo = null;
  }

  Future<void> _publishWebCastState(
    (int, String, String) panel,
    Map<String, Object?> state,
  ) async {
    final (tabId, frame, request) = panel;
    if (!mounted || !_tabs.any((tab) => tab.id == tabId)) return;
    try {
      await _channel.invokeMethod<void>('castState', {
        'id': tabId,
        'frameId': frame,
        'json': jsonEncode({'requestId': request, ...state}),
      });
    } on MissingPluginException {
      // An older runner may not support updating the webpage.
    } on PlatformException {
      // The source frame may have closed.
    }
  }

  Future<String?> _castLocalVideo(
    DesktopVideoTab video,
    CastDevice device, {
    bool openRemote = true,
    Duration? startPosition,
    VideoPlaybackRecord? resumeRecord,
    CastPreparation? preparation,
  }) async {
    if (_castBusy) return '正在处理另一项投屏操作，请稍后重试';
    final manager = CastManager.instance;
    final previous = manager.session;
    final previousOwner = _castOwner;
    _castBusy = true;
    var resumeOnFailure = false;
    try {
      final playlist = await VideoPlaylist.load(video.media);
      if (!await _verifyPlaylistMedia(video.media)) {
        return '视频文件已变更，请重新打开视频再投屏';
      }
      playlist?.verifyMedia = _verifyPlaylistMedia;
      if (!mounted || !identical(_videoTab, video)) return '视频已关闭';
      final recovery = _casting.resuming;
      if (recovery != null && recovery.recordId == resumeRecord?.id) {
        playlist?.setMode(recovery.mode);
      } else if (_videoPlaylist case final local?) {
        playlist?.setMode(local.mode);
      }
      final historyForFile = _historyForPlaylistFile;
      final recording = _playbackRecording(
        video.media,
        id: resumeRecord?.id ?? _videoRecording?.id,
        downloadId: resumeRecord?.downloadId ?? _videoRecording?.downloadId,
      );
      final storedSettings = resumeRecord?.castSettings ??
          (Platform.isWindows && _showsVideoPlaybackRecords &&
              File(video.media).isAbsolute
              ? _videoPlaybackRecords.recordForPath(video.media)?.castSettings
              : null);
      final position = resumeRecord == null
          ? startPosition ?? video.currentPosition
          : video.currentPosition ?? startPosition;
      final wasPlaying = video.isPlaying;
      if (wasPlaying) {
        video.setPaused(true);
        resumeOnFailure = true;
      }
      video.saveProgress();
      CastSession? activeCast;
      final session = await manager.start(
        device: device,
        media: video.media,
        page: '',
        title: video.title,
        position: position,
        playlist: playlist,
        preparation: preparation,
        initialSettings: storedSettings,
        initialResolution: recovery?.recordId == resumeRecord?.id ? recovery?.resolution : null,
        resumeActiveMedia: resumeRecord != null,
        onPlaybackStarted: recording?.start,
        resumePosition: (path) =>
            historyForFile?.call(path)?.resumePosition() ?? _recordedPosition(path),
        savePlayback: (path, position, settings) {
          if (position != null) historyForFile?.call(path)?.onProgress(position);
          recording?.savePlayback(path, position, settings,
              durationMs: activeCast?.cachedSourceDuration?.inMilliseconds);
        },
      );
      activeCast = session;
      if (!mounted || !identical(_videoTab, video)) {
        await manager.stop(expected: session);
        if (mounted && previous != null) {
          _clearCastRemote();
          if (previousOwner != null) {
            await _publishWebCastState(previousOwner, {'casting': false});
          }
        }
        return '视频已关闭';
      }
      resumeOnFailure = false;
      if (!identical(_castingLocalVideo, video)) {
        _releaseLocalCast();
      }
      video.reportPlaybackProgress = false;
      _videoRecordPoll?.cancel();
      _castingLocalVideo = video;
      video.setPaused(true);
      _castOwner = null;
      _casting.bind(session, recordId: recording?.id);
      _stopCastFromRemote = () async {
        if (_castBusy) return;
        _castBusy = true;
        try {
          final position = await manager.stop(expected: session);
          if (mounted && identical(_videoTab, video)) {
            await _resumeLocalCast(session, video, position, wasPlaying);
            if (mounted && _isSelectedTab(_castRemoteTab)) _select(_playerTab);
          }
        } finally {
          _castBusy = false;
          if (mounted) _clearCastRemote();
        }
      };
      if (_videoControls == _VideoControls.cast) _closeVideoControls();
      if (openRemote && (!Platform.isWindows || _casting.preferences.autoOpenRemote)) {
        _openCastRemote(window: _detachedTabs[_playerTab]);
      }
      if (previousOwner != null) {
        await _publishWebCastState(previousOwner, {'casting': false});
      }
      return null;
    } catch (error) {
      if (mounted && previous != null && manager.session == null) {
        _clearCastRemote();
        if (previousOwner != null) {
          await _publishWebCastState(previousOwner, {'casting': false});
        }
      }
      if (error is CastPreparationException) return error.message;
      return error is CastTranscodeFailed
          ? error.message.toString()
          : '投屏连接失败，请重试';
    } finally {
      if (resumeOnFailure && mounted && identical(_videoTab, video)) {
        video.setPaused(false);
      }
      _castBusy = false;
    }
  }

  Future<void> _resumeLocalCast(
    CastSession session,
    DesktopVideoTab video,
    Duration? position,
    bool wasPlaying,
  ) async {
    final playlist = session.playlist;
    if (playlist != null &&
        videoPathKey(session.media) != videoPathKey(video.media)) {
      final previous = _videoPlaylist;
      _videoPlaylist = playlist;
      await _playPlaylistItem(
        video,
        playlist.currentIndex,
        retry: true,
        resumeMs: position?.inMilliseconds,
        paused: !wasPlaying,
      );
      if (!mounted || !identical(_videoTab, video)) return;
      _videoPlaylist = previous;
    } else {
      if (playlist != null) _videoPlaylist = playlist;
      int? seekRevision;
      if (position != null) {
        final previousRevision = video.timelineData?['seekRevision'];
        if (previousRevision is int) seekRevision = previousRevision + 1;
        video.seekTo(position.inMilliseconds / 1000);
      }
      _watchVideoPlayback(
        video,
        _videoRecording,
        position?.inMilliseconds ?? 0,
        includePaused: true,
        castResumeSeekRevision: seekRevision,
      );
    }
    video.setPaused(!wasPlaying);
  }

  Future<String?> _openWindowsCast() async {
    try {
      await _channel.invokeMethod<void>('windowsCast', {'id': _playerTab});
      return null;
    } on PlatformException {
      return '无法打开 Windows 无线显示';
    } on MissingPluginException {
      return '无法打开 Windows 无线显示';
    }
  }

  Future<void> _handleCastCommand(Map<Object?, Object?> event) async {
    final id = event['id'];
    final frameId = event['frameId'];
    final pageUrl = event['pageUrl'];
    final json = event['json'];
    if (id is! int || frameId is! String || pageUrl is! String || json is! String) {
      return;
    }
    final tab = _tabs.where((tab) => tab.id == id).firstOrNull;
    if (tab == null) return;
    final Object? data;
    try {
      data = jsonDecode(json);
    } on FormatException {
      return;
    }
    if (data is! Map || data['requestId'] is! String) return;
    final requestId = data['requestId'] as String;
    final panel = (id, frameId, requestId);
    final manager = CastManager.instance;

    Future<void> publish(
      Map<String, Object?> state, {
      (int, String, String)? target,
    }) => _publishWebCastState(target ?? panel, state);

    final action = data['action'];
    if (action == 'close' && _castPanel == panel) {
      _castPanel = null;
      unawaited(_castDiscovery?.cancel());
      _castDiscovery = null;
      return;
    }
    if (_castBusy) {
      if (action == 'discover' || action == 'start') {
        await publish({'message': '正在处理另一项投屏操作，请稍后重试'});
      }
      return;
    }
    final session = manager.session;

    if (action == 'remote' && session != null) {
      _openCastRemote(window: _detachedTabs[id]);
      return;
    }

    if (action == 'discover') {
      _castPanel = panel;
      unawaited(_castDiscovery?.cancel());
      _castDiscovery = null;
      _castDevices.clear();
      final recent = session?.device ?? manager.lastDevice;
      String? emptyResult;
      late final StreamSubscription<CastDevice> search;

      bool isCurrentSearch() =>
          _castPanel == panel &&
          identical(_castDiscovery, search);

      void updateDevices() {
        if (!isCurrentSearch()) return;
        final message = emptyResult != null
            ? (_castDevices.isEmpty ? emptyResult : '请选择投屏设备')
            : '正在搜索附近设备…';
        unawaited(publish({
          'activeCast': session != null,
          'message': message,
          'devices': [
            for (final (index, device) in _castDevices.indexed)
              {'index': index, 'name': device.name, 'recent': device == recent},
          ],
        }));
      }

      search = DlnaDiscovery().discover(recent: recent).listen(
        (device) {
          if (!isCurrentSearch() || _castDevices.contains(device)) return;
          _castDevices.add(device);
          updateDevices();
        },
        onError: (Object _) {
          emptyResult = '搜索失败，请重试';
          updateDevices();
        },
        onDone: () {
          emptyResult ??= '暂未找到在线设备';
          updateDevices();
        },
      );
      _castDiscovery = search;
      updateDevices();
      return;
    }

    if (action == 'start') {
      final index = data['device'];
      final media = data['url'];
      final url = media is String ? Uri.tryParse(media) : null;
      final workId = data['workId'];
      final page = Uri.tryParse(pageUrl);
      final chooseQuality = data['chooseQuality'] == true;
      final douyinLink =
          chooseQuality &&
              page?.scheme == 'https' && page?.host == 'www.douyin.com' &&
              page?.port == 443 &&
              workId is String && RegExp(r'^\d{8,30}$').hasMatch(workId)
          ? DouyinLink.parse('https://www.douyin.com/video/$workId')
          : null;
      final bilibiliLink = chooseQuality ? BilibiliLink.parse(pageUrl) : null;
      final youtubeLink = Platform.isWindows && data['youtube'] == true
          ? youtubeVideoUrl(pageUrl)
          : null;
      if (_castPanel != panel || index is! int ||
          index < 0 || index >= _castDevices.length ||
          (douyinLink == null && bilibiliLink == null && youtubeLink == null &&
              (url == null || !url.hasAuthority ||
                  (url.scheme != 'http' && url.scheme != 'https')))) {
        await publish({'message': '设备列表或视频地址已失效，请重新搜索后重试'});
        return;
      }
      _castBusy = true;
      final previousOwner = _castOwner;
      final device = _castDevices[index];
      unawaited(_castDiscovery?.cancel());
      _castDiscovery = null;
      final seconds = data['position'];
      final title = data['title'];
      final navigation = tab.navigation;
      final tabUrl = tab.url;
      bool isCurrentCast() =>
          mounted &&
          _castPanel == panel &&
          _tabs.contains(tab) &&
          tab.navigation == navigation &&
          tab.url == tabUrl;
      Future<void> Function()? releasePreparedMedia;
      try {
        VideoSelection? selection;
        YoutubeCastMedia? youtubeMedia;
        if (douyinLink != null || bilibiliLink != null) {
          selection = await _showTabDialog<VideoSelection>(
            tabId: id,
            builder: (_) => douyinLink != null
                ? DouyinVideoDialog(link: douyinLink, forCasting: true)
                : BilibiliVideoDialog(
                    link: bilibiliLink!,
                    engine: widget.downloadEngine?.call(),
                    useBrowserSession: true,
                    forCasting: true,
                  ),
          );
          if (!isCurrentCast()) return;
          if (selection == null) {
            await publish({'message': '请选择投屏设备'});
            return;
          }
        } else if (youtubeLink != null) {
          final castSelection = await _showTabDialog<YoutubeCastSelection>(
            tabId: id,
            builder: (_) => YoutubeCastDialog(
              loadQualities: (control) => loadYoutubeCastQualities(youtubeLink, control),
            ),
          );
          if (!isCurrentCast()) return;
          if (castSelection == null) {
            await publish({'message': '请选择投屏设备'});
            return;
          }
          await publish({
            'message': '正在准备 YouTube ${castSelection.height}p 投屏…',
            'preparing': true,
          });
          if (!isCurrentCast()) return;
          final control = HlsDownloadControl();
          final monitor = Timer.periodic(const Duration(milliseconds: 300), (_) {
            if (!isCurrentCast()) control.cancel();
          });
          try {
            youtubeMedia = await prepareYoutubeCast(youtubeLink, castSelection, control, () {
              if (isCurrentCast()) {
                unawaited(publish({
                  'message': '正在准备带声音的 YouTube 视频…',
                  'preparing': true,
                }));
              }
            });
            releasePreparedMedia = youtubeMedia.dispose;
          } finally {
            monitor.cancel();
          }
        }
        if (selection != null || youtubeMedia != null) {
          if (!isCurrentCast()) return;
          await publish({
            'message': session == null
                ? '正在连接 ${device.name}…'
                : '正在切换投屏视频…',
            if (youtubeMedia != null) 'preparing': true,
          });
          if (!isCurrentCast()) return;
        }
        final started = await manager.start(
          device: device,
          media: youtubeMedia?.media ?? (selection?.url ?? url!).toString(),
          page: bilibiliLink != null ? 'https://www.bilibili.com/' : pageUrl,
          title: youtubeMedia?.title ?? selection?.title ??
              (title is String && title.trim().isNotEmpty ? title : '当前视频'),
          mime: youtubeMedia != null ? 'video/mp4' : null,
          upstreamHeaders: youtubeMedia?.headers ?? const {},
          upstreamProxy: youtubeMedia?.proxy,
          disposeMedia: releasePreparedMedia,
          webVideo: Platform.isWindows,
          position: bilibiliLink == null && seconds is num && seconds.isFinite &&
                  seconds > 0 && seconds < 315360000
              ? Duration(milliseconds: (seconds * 1000).round())
              : null,
        );
        releasePreparedMedia = null;
        if (!isCurrentCast()) {
          await manager.stop(expected: started);
          if (session != null && mounted) {
            _clearCastRemote();
            if (previousOwner != null) {
              await publish({'casting': false}, target: previousOwner);
            }
          }
          return;
        }
        _releaseLocalCast();
        _castOwner = panel;
        _casting.bind(started, page: (douyinLink?.uri ?? bilibiliLink?.uri)?.toString());
        _stopCastFromRemote = () async {
          if (_castBusy) return;
          _castBusy = true;
          try {
            final position = await manager.stop(expected: started);
            await publish({
              'casting': false,
              'resume': true,
              'resumeMs': position?.inMilliseconds,
            });
          } finally {
            _castBusy = false;
            if (mounted) {
              final wasRemote = _isSelectedTab(_castRemoteTab);
              if (wasRemote && _tabs.contains(tab)) _select(id);
              _clearCastRemote();
            }
          }
        };
        if (!Platform.isWindows || _casting.preferences.autoOpenRemote) {
          _openCastRemote(window: _detachedTabs[id]);
        }
        if (previousOwner != null && previousOwner != panel) {
          await publish({'casting': false}, target: previousOwner);
        }
        await publish({
          'casting': true,
          'device': device.name,
          'message': '正在投屏到 ${device.name}',
        });
      } catch (error) {
        if (session != null && manager.session == null && mounted) {
          _clearCastRemote();
          if (previousOwner != null) {
            await publish({'casting': false}, target: previousOwner);
          }
        }
        if (isCurrentCast()) {
          await publish({
            'message': youtubeLink != null && error is FormatException
                ? error.message
                : '投屏连接失败，请重试',
          });
        }
      } finally {
        _castBusy = false;
        await releasePreparedMedia?.call();
      }
      return;
    }

  }

  Future<void> _takeDownloads() async {
    if (_readingDownloads) return;
    _readingDownloads = true;
    try {
      final items = await _channel.invokeListMethod<Map<Object?, Object?>>(
        'takeDownloads',
        {'id': _active},
      );
      if (!mounted || items == null || items.isEmpty) return;
      for (final item in items) {
        final id = item['id'] as int? ?? _active;
        final link = _pendingWebLinks.remove(id);
        if (link != null) {
          link.timeout.cancel();
          unawaited(_send('close', id));
        }
        unawaited(_queueBrowserDownload(
          link?.sourceId ?? id,
          item['url'] as String,
          item['name'] as String,
        ));
      }
    } on MissingPluginException {
      // Older runners do not expose the download queue.
    } on PlatformException {
      // Retry on the next tick.
    } finally {
      _readingDownloads = false;
    }
  }

  void _handleBrowserFileDownload(int id, String status, String path) {
    final pending = _pendingWebLinks[id];
    final downloads = _browserFileDownloads[id] ?? 0;
    if (status == 'started') {
      _browserFileDownloads[id] = downloads + 1;
      pending?.timeout.cancel();
      return;
    }
    if (downloads > 1) {
      _browserFileDownloads[id] = downloads - 1;
    } else {
      _browserFileDownloads.remove(id);
      _pendingWebLinks.remove(id)?.timeout.cancel();
      final wasClosed = _closedDownloadingTabs.remove(id);
      if (wasClosed || pending != null) unawaited(_send('close', id));
    }
    if (status != 'canceled' && (status != 'complete' || path.isEmpty)) {
      _showBrowserFileNotice(
        pending?.sourceId ?? id,
        '浏览器下载中断，请在网页中重试',
      );
    }
  }

  void _queueBrowserFileTransfer(BrowserFileTransfer transfer) {
    final apply = widget.onBrowserFileTransfer;
    if (widget.privateBrowser || widget.downloads == null || apply == null) return;
    _browserFileUpdates = _browserFileUpdates.then((_) async {
      if (!mounted) return;
      if (!_browserFileTaskViewReady) {
        if (!_downloadsMounted) setState(() => _downloadsMounted = true);
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted) return;
        _browserFileTaskViewReady = true;
      }
      final saved = await apply(transfer);
      if (!saved && mounted && transfer.status == 'complete') {
        _showBrowserFileNotice(
          _active,
          '文件已保存，下载记录写入失败',
          path: transfer.path,
        );
      }
    }).catchError((Object error, StackTrace stack) {
      FlutterError.reportError(FlutterErrorDetails(exception: error, stack: stack));
    });
  }

  void _showBrowserFileNotice(int tab, String message, {String? path}) {
    _browserFileNoticeTimer?.cancel();
    setState(() => _browserFileNotice = (tab: tab, message: message, path: path));
    _browserFileNoticeTimer = Timer(
      const Duration(seconds: 8),
      _dismissBrowserFileNotice,
    );
  }

  void _dismissBrowserFileNotice() {
    _browserFileNoticeTimer?.cancel();
    if (mounted) setState(() => _browserFileNotice = null);
  }

  Future<void> _revealBrowserDownload(int tab, String path) async {
    _dismissBrowserFileNotice();
    try {
      await revealTaskInExplorer(
        downloadDirectory: File(path).parent.path,
        outputPath: path,
      );
    } catch (_) {
      if (mounted) _showBrowserFileNotice(tab, '无法打开下载文件夹');
    }
  }

  Future<void> _queueBrowserDownload(int id, String url, String name) {
    late final Future<void> queued;
    queued = (_downloadDialogs[id] ?? Future<void>.value())
        .then((_) => _confirmBrowserDownload(id, url, name))
        .catchError((Object error, StackTrace stack) {
          FlutterError.reportError(
            FlutterErrorDetails(exception: error, stack: stack),
          );
        }).whenComplete(() {
          if (identical(_downloadDialogs[id], queued)) {
            _downloadDialogs.remove(id);
          }
        });
    return _downloadDialogs[id] = queued;
  }

  Future<void> _confirmBrowserDownload(int id, String url, String name) async {
    if (!mounted || _tabNavigators[id]?.currentState == null) return;
    final handleDownload = widget.onBrowserDownload;
    if (handleDownload == null || widget.downloads == null) return;
    if (!_downloadsMounted) setState(() => _downloadsMounted = true);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || _tabNavigators[id]?.currentState == null) return;

    var downloadsOpened = false;
    await handleDownload(
      url,
      name,
      BrowserDownloadFlow(
        showDialog: <T>(
          WidgetBuilder builder, {
          required bool barrierDismissible,
        }) async {
          // A delayed attachment can arrive while a bookmark or another
          // prompt is open. Keep it queued instead of treating it as canceled.
          while (!downloadsOpened && mounted && _pageDialogHosts.containsKey(id)) {
            await _pageDialogHosts[id]!.closed.future;
          }
          if (!mounted) return null;
          return _showTabDialog<T>(
            tabId: downloadsOpened ? _downloads : id,
            barrierDismissible: barrierDismissible,
            builder: builder,
          );
        },
        openDownloads: () async {
          if (!mounted) return false;
          if (!downloadsOpened) {
            downloadsOpened = true;
            _openDownloads(window: _detachedTabs[id]);
            await WidgetsBinding.instance.endOfFrame;
          }
          return mounted;
        },
      ),
    );
  }

  void _applyTabState(Map<Object?, Object?> data) {
    final id = data['id'];
    if (id is int && data['failed'] == true) {
      unawaited(_revealPendingWebLink(id));
    }
    for (final tab in _tabs.where((tab) => tab.id == id)) {
      if (!tab.requestedPage || tab.pageClosed) continue;
      final url = data['url'] as String;
      final failed = data['failed'] == true;
      final pending = tab.pendingUrl;
      if (failed && pending != null && url == tab.url && url != pending) {
        continue;
      }
      if (data['loading'] case final bool loading) {
        final isLoading = loading && !failed;
        final progress = isLoading
            ? (data['progress'] as num?)?.toDouble().clamp(0.0, 1.0) ??
                  tab.loadingProgress
            : null;
        if (tab.loading != isLoading || tab.loadingProgress != progress) {
          setState(() {
            if (!Platform.isWindows && isLoading && !tab.loading) {
              tab.resetTranslation();
            }
            tab.loading = isLoading;
            tab.loadingProgress = progress;
          });
        }
      }
      if (url.isEmpty ||
          url == 'about:blank' ||
          url.startsWith('chrome-error:')) {
        continue;
      }
      if (pending != null && url == tab.url && url != pending) continue;
      final failure = failed
          ? (
              code: data['errorCode'] as int?,
              httpsUpgrade: data['httpsUpgradeFailed'] == true,
              certificateRequest: data['certificateRequest'] as int?,
            )
          : null;
      if (tab.connectionFailure != failure) {
        if (failed && id == _active) _clearTabPreview();
        setState(() {
          tab.connectionFailure = failure;
          if (failed) tab.resetTranslation();
        });
      }
      final rawTitle = data['title'] as String;
      final title = rawTitle.isEmpty
          ? browserLocalHtmlAddress(url)?.pathSegments.last ??
              Uri.tryParse(url)?.host ?? '新标签页'
          : rawTitle;
      final back = data['back'] == true;
      final forward = data['forward'] == true;
      if (!failed &&
          data['loading'] == false &&
          _pageOrigin(url) != null &&
          tab.lastVisit?.url != url) {
        final visit = (url: url, title: title, time: DateTime.now());
        tab.lastVisit = visit;
        unawaited(_recordVisit(visit));
      } else if (tab.lastVisit case final visit?
          when !failed &&
              data['loading'] == false &&
              visit.url == url &&
              rawTitle.isNotEmpty &&
              visit.title != title) {
        tab.lastVisit = (url: url, title: title, time: visit.time);
        unawaited(_recordVisit(visit, updatedTitle: title));
      }
      if (pending != null ||
          tab.url != url ||
          tab.title != title ||
          tab.back != back ||
          tab.forward != forward) {
        setState(() {
          tab.pendingUrl = null;
          if (Platform.isWindows &&
              _localTranslationUrl(tab.url) != _localTranslationUrl(url)) {
            tab.resetTranslation(keepRequestedTranslation: true);
          }
          if (_pageOrigin(tab.url) != _pageOrigin(url)) {
            tab.favicon = null;
            tab.faviconData = null;
            tab.fallbackIcon = null;
            tab.attemptedIconOrigin = null;
          }
          tab.url = url;
          tab.title = title;
          tab.back = back;
          tab.forward = forward;
        });
      }
      if (id == _active &&
          !_addressFocus.hasFocus &&
          _address.text != tab.url) {
        _address.text = tab.url;
      }
      if (_detachedTabs[id] case final window?
          when window.active == id && !window.addressFocus.hasFocus &&
              window.address.text != tab.url) {
        window.address.text = tab.url;
      }
      final encoded = data['favicon'];
      if (encoded is String && tab.faviconData != encoded) {
        Uint8List? icon;
        try {
          if (encoded.isNotEmpty) icon = base64Decode(encoded);
        } on FormatException {
          // Use the site's fallback icon when the native payload is invalid.
        }
        setState(() {
          tab.faviconData = encoded;
          tab.favicon = icon;
        });
        final origin = _pageOrigin(tab.url);
        if (icon != null && origin != null) _rememberBookmarkIcon(origin, icon);
      }
      if (!failed && tab.favicon == null) unawaited(_loadFallbackIcon(tab));
      _refreshPageTranslation(tab);
    }
  }

  String? _pageOrigin(String url) {
    final page = Uri.tryParse(url);
    if (page == null ||
        page.host.isEmpty ||
        (page.scheme != 'http' && page.scheme != 'https')) {
      return null;
    }
    return page.origin;
  }

  void _rememberBookmarkIcon(String origin, Uint8List icon) {
    setState(() => _visitedBookmarkIcons[origin] = icon);
    if (!_bookmarks.keys.any(
      (key) => _pageOrigin(_bookmarkUrl(key)) == origin,
    )) {
      return;
    }
    final encoded = base64Encode(icon);
    if (_bookmarkIcons[origin] == encoded) return;
    try {
      _withBookmarkWriteLock(() {
        final bookmarks = _readBookmarks();
        if (_bookmarkIcons[origin] == encoded ||
            !bookmarks.keys.any(
              (key) => _pageOrigin(_bookmarkUrl(key)) == origin,
            )) {
          return;
        }
        final icons = {..._bookmarkIcons, origin: encoded};
        _writeBookmarks(
          bookmarks,
          _bookmarkFolders,
          _bookmarkLocations,
          _sortBookmarksByName,
          icons: icons,
        );
        _bookmarkIcons = icons;
      });
    } on Exception {
      // Keep the icon available for the current session if the write fails.
    }
  }

  Future<void> _loadFallbackIcon(_BrowserTab tab) async {
    final page = Uri.tryParse(tab.url);
    if (page == null ||
        !page.hasAuthority ||
        (page.scheme != 'http' && page.scheme != 'https')) {
      return;
    }
    final origin = page.origin;
    if (tab.attemptedIconOrigin == origin) return;
    tab.attemptedIconOrigin = origin;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final uri = Uri.parse(origin).resolve('/favicon.ico');
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 5));
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      if (response.statusCode != HttpStatus.ok ||
          response.contentLength > 262144) {
        return;
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 5))) {
        if (bytes.length + chunk.length > 262144) return;
        bytes.add(chunk);
      }
      if (!mounted ||
          !tab.requestedPage ||
          tab.attemptedIconOrigin != origin ||
          _pageOrigin(tab.url) != origin ||
          bytes.length == 0) {
        return;
      }
      final icon = await _decodeIcon(bytes.takeBytes());
      if (!mounted ||
          !_tabs.contains(tab) ||
          !tab.requestedPage ||
          tab.attemptedIconOrigin != origin ||
          _pageOrigin(tab.url) != origin ||
          tab.favicon != null) {
        return;
      }
      setState(() => tab.fallbackIcon = icon);
      if (!_visitedBookmarkIcons.containsKey(origin) &&
          !_bookmarkIcons.containsKey(origin)) {
        _rememberBookmarkIcon(origin, icon);
      }
    } on Exception {
      // A site without an accessible icon keeps the application icon.
    } finally {
      client.close(force: true);
    }
  }

  Future<Uint8List> _decodeIcon(Uint8List bytes) async {
    final data = ByteData.sublistView(bytes);
    if (bytes.length < 22 || data.getUint32(0, Endian.little) != 0x10000) {
      return bytes;
    }
    final width = bytes[6] == 0 ? 256 : bytes[6];
    final height = bytes[7] == 0 ? 256 : bytes[7];
    final size = data.getUint32(14, Endian.little);
    final start = data.getUint32(18, Endian.little);
    if (size < 8 || start + size > bytes.length) return bytes;
    if (data.getUint32(start) == 0x89504e47) {
      return Uint8List.sublistView(bytes, start, start + size);
    }
    if (size < 40 ||
        data.getUint32(start, Endian.little) != 40 ||
        data.getUint16(start + 14, Endian.little) != 32 ||
        data.getUint32(start + 16, Endian.little) != 0 ||
        40 + width * height * 4 > size) {
      return bytes;
    }
    final stride = width * 4;
    final pixels = Uint8List(stride * height);
    for (var row = 0; row < height; row++) {
      final offset = start + 40 + (height - row - 1) * stride;
      pixels.setRange(row * stride, (row + 1) * stride, bytes, offset);
    }
    final decoded = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      pixels,
      width,
      height,
      ui.PixelFormat.bgra8888,
      decoded.complete,
    );
    final image = await decoded.future;
    try {
      return (await image.toByteData(
            format: ui.ImageByteFormat.png,
          ))?.buffer.asUint8List() ??
          bytes;
    } finally {
      image.dispose();
    }
  }

  Future<void> _syncActiveTab() async {
    final id = _active;
    if (_syncingTab || !_tabs.any((tab) => tab.id == id && tab.requestedPage)) {
      return;
    }
    _syncingTab = true;
    try {
      final state = await _channel.invokeMapMethod<Object?, Object?>(
        'tabState',
        {'id': id},
      );
      final url = state?['url'] as String?;
      if (mounted && state != null && url != null &&
          (url.startsWith('http') || browserLocalHtmlAddress(url) != null)) {
        _applyTabState(state);
      }
    } on PlatformException {
      // The next tick can retry while a page is open.
    } on MissingPluginException {
      _tabSync?.cancel();
    } finally {
      _syncingTab = false;
    }
  }

  Future<void> _readWindowState() async {
    try {
      final maximized = await _channel.invokeMethod<bool>('windowState', {
        'id': _active,
      });
      if (mounted) setState(() => _maximized = maximized == true);
    } on MissingPluginException {
      // The window state channel is provided by the Windows runner.
    } on PlatformException {
      // Subsequent window size notifications can still update the button.
    }
  }

  @override
  void dispose() {
    _saveMediaProgress();
    WidgetsBinding.instance.removeObserver(this);
    for (final link in _pendingWebLinks.values) {
      link.timeout.cancel();
    }
    for (final window in _detachedWindows.values) {
      window.dispose();
    }
    _quickTransfer.dispose();
    _quickTransferWidth.dispose();
    unawaited(_castDiscovery?.cancel());
    for (final image in _pageDialogBackgrounds.values) {
      unawaited(image.evict());
    }
    _pageDialogBackgrounds.clear();
    _casting.dispose();
    if (_ownedCastSession case final session?) {
      unawaited(CastManager.instance.stop(expected: session));
    }
    browserProfileResets.removeListener(_onLocalProfileReset);
    _videoFullscreenPoll?.cancel();
    _videoEndPoll?.cancel();
    _videoRecordPoll?.cancel();
    _videoTab?.dispose();
    _videoPlaybackRecords.dispose();
    _videoFocus.dispose();
    _cloudSync?.dispose();
    _tabSync?.cancel();
    _browserFileNoticeTimer?.cancel();
    _bookmarkMenuRegionTimer?.cancel();
    _bookmarkMenuSwitchTimer?.cancel();
    _clearTabPreview();
    _channel.setMethodCallHandler(null);
    _address.dispose();
    _addressFocus.dispose();
    _historySearchFocus.dispose();
    _historySearch.dispose();
    _bookmarkSearchFocus.dispose();
    _bookmarkListFocus.dispose();
    _firstBookmarkFocus.dispose();
    _stopBookmarkDrag();
    _bookmarkDragHint.dispose();
    _bookmarkTooltipsVisible.dispose();
    _bookmarkTreeScroll.dispose();
    _bookmarkScroll.dispose();
    _bookmarkSearch.dispose();
    _tabDragScroll?.cancel();
    _tabScroll.dispose();
    _tabPickerSearch.dispose();
    _tabPickerFocus.dispose();
    _tabPickerScroll.dispose();
    super.dispose();
  }

  Future<void> _send(
    String method,
    int id, [
    String? url,
    String? source,
  ]) async {
    try {
      if (method == 'exit' && Platform.isLinux) {
        await _prepareWindowClose();
      }
      await _channel.invokeMethod<void>(method, {
        'id': id,
        'url': url,
        if (Platform.isMacOS) 'private': widget.privateBrowser,
        if (source != null) 'source': source,
      });
    } on PlatformException catch (e) {
      if (mounted && e.code == 'invalid_local_html') {
        final tab = _tabs.where((t) => t.id == id).firstOrNull;
        if (tab != null) {
          setState(() => tab.pendingUrl = null);
          _showBrowserMessage(tab, '无法打开本地网页，请确认文件位于本机磁盘。');
        }
        return;
      }
      if (mounted && id == _active) setState(() => _error = '无法打开网页，请重试。');
    } on MissingPluginException {
      if (mounted && id == _active && (!Platform.isMacOS || method == 'navigate')) {
        setState(() => _error = Platform.isMacOS
            ? '浏览器组件不可用，请重新安装。'
            : '请使用包含 CEF 的 Windows 版本。');
      }
    }
  }

  void _saveMediaProgress() {
    _videoTab?.saveProgress();
    CastManager.instance.session?.savePlaybackProgress();
  }

  Future<void> _flushHistory() async {
    _saveMediaProgress();
    await _history.flush();
    try {
      await _videoPlaybackRecords.flush();
    } on FileSystemException catch (error) {
      debugPrint('关闭时无法保存播放进度：$error');
    }
  }

  @override
  Future<ui.AppExitResponse> didRequestAppExit() async {
    await _flushHistory();
    return ui.AppExitResponse.exit;
  }

  Future<void> _prepareWindowClose() async {
    await _flushHistory();
    await widget.onWindowClose?.call();
  }

  int get _lastBrowserTab => _navigation.lastWebTab;
  final _tabNavigators = <int, GlobalKey<NavigatorState>>{};
  final _parkedPageTabs = <int>{};
  final _pageDialogBackgrounds = <int, MemoryImage>{};
  // Reserve the tab before asking Windows to create a view. A child dialog
  // (e.g. New folder) must use the same Navigator as its parent.
  final _pageDialogHosts = <int, _PageDialogHost>{};

  Widget _buildVideoSurface(DesktopVideoTab video, Widget dock) {
    final fullscreen = _playerVisible && (_videoFullscreenFlags & 1) != 0;
    final visible = _playerVisible && (_playerDetached || !_tabPickerOpen) &&
        !_videoMenuOpen && !_casting.hidingPlayer;
    final controls = _playerVisible ? _videoControls : null;
    final playlist = controls == _VideoControls.playlist
        ? _buildVideoPlaylist(video)
        : null;
    final popup = controls != null &&
            playlist == null &&
            (!fullscreen || _playerDockVisible)
        ? Builder(builder: (context) => _buildVideoPopup(context, video, controls))
        : null;
    if (fullscreen) {
      return WindowsVideoSurface(
        tab: video,
        visible: visible,
        fullscreen: true,
        overlay: dock,
        overlayVisible: _playerDockVisible,
        popup: popup,
        playlist: playlist,
        popupRight: _videoPopupRight,
        onFullscreenDockProximity:
            video is LinuxVideoTab ? video.showFullscreenDock : null,
      );
    }
    return ColoredBox(
      color: Colors.black,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: WindowsVideoSurface(
              tab: video,
              visible: visible,
              popup: popup,
              playlist: playlist,
              popupRight: _videoPopupRight,
            ),
          ),
          if (_playerVisible) dock,
        ],
      ),
    );
  }

  Widget _buildVideoPopup(
    BuildContext context,
    DesktopVideoTab video,
    _VideoControls controls,
  ) {
    final manager = CastManager.instance;
    final session = manager.session;
    return Theme(
      data: _videoPlayerTheme,
      child: Material(
        color: _videoPlayerTheme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(controls == _VideoControls.info ? 12 : 8),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 240,
            maxHeight: controls == _VideoControls.info
                ? 220
                : (MediaQuery.sizeOf(context).height * 0.45).clamp(0.0, 220.0),
          ),
          child: controls == _VideoControls.cast
              ? CastDevicePicker(
                  key: ObjectKey(video),
                  recent: session?.device ?? manager.lastDevice,
                  onDevice: (device, preparation) => _castLocalVideo(video, device, preparation: preparation),
                  onWirelessDisplay: Platform.isWindows ? _openWindowsCast : null,
                  onRemote: session == null ? null : _openCastRemote,
                )
              : controls == _VideoControls.speed
              ? ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  children: [
                    for (final (index, label) in WindowsVideoTab.speedLabels.indexed)
                      VideoMenuOption(
                        label: label,
                        selected: index == video.speedIndex,
                        onTap: () {
                          video.selectSpeed(index);
                          _closeVideoControls();
                        },
                      ),
                  ],
                )
              : controls == _VideoControls.info
              ? VideoPlaybackInfoPanel(
                  key: ObjectKey(video),
                  tab: video,
                  onClose: _closeVideoControls,
                )
              : WindowsVideoTrackPanel(
                  key: ValueKey((video, controls)),
                  tab: video,
                  subtitles: controls == _VideoControls.subtitles,
                  onSelected: _closeVideoControls,
                ),
        ),
      ),
    );
  }

  Widget _buildVideoPlaylist(DesktopVideoTab video) {
    final playlist = _videoPlaylist;
    final colors = _videoPlayerTheme.colorScheme;
    const modes = [
      (VideoPlaylistMode.sequential, Icons.format_list_numbered, '顺序播放'),
      (VideoPlaylistMode.repeat, Icons.repeat, '循环播放'),
      (VideoPlaylistMode.shuffle, Icons.shuffle, '随机播放'),
    ];
    return Theme(
      data: _videoPlayerTheme,
      child: SizedBox(
        width: 320,
        child: Material(
          color: colors.surfaceContainer,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 12, right: 4),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '播放列表',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭播放列表',
                      visualDensity: VisualDensity.compact,
                      onPressed: _closeVideoControls,
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  ],
                ),
              ),
              if (playlist != null)
                Wrap(
                  alignment: WrapAlignment.center,
                  children: [
                    for (final (mode, icon, label) in modes)
                      Semantics(
                        selected: playlist.mode == mode,
                        child: TextButton.icon(
                          style: TextButton.styleFrom(
                            minimumSize: const Size(0, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 9),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            backgroundColor: playlist.mode == mode
                                ? colors.primaryContainer
                                : null,
                            foregroundColor: playlist.mode == mode
                                ? colors.onPrimaryContainer
                                : null,
                          ),
                          onPressed: () => setState(() => playlist.setMode(mode)),
                          icon: Icon(icon, size: 17),
                          label: Text(label),
                        ),
                      ),
                  ],
                ),
              const Divider(height: 1),
              Expanded(
                child: playlist == null
                    ? Center(
                        child: Text(
                          _playlistScan != null
                              ? '正在读取视频目录…'
                              : '此目录中没有可播放的视频',
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        itemCount: playlist.items.length,
                        itemBuilder: (context, index) {
                          final item = playlist.items[index];
                          return VideoMenuOption(
                            label: item.name,
                            selected: index == playlist.currentIndex,
                            onTap: () => unawaited(_playPlaylistItem(video, index)),
                            onOpenFolder: () =>
                                unawaited(_revealPlaylistFile(item.path)),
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

  Future<void> _revealPlaylistFile(String path) async {
    try {
      await revealTaskInExplorer(
        downloadDirectory: File(path).parent.path,
        outputPath: path,
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法打开视频所在文件夹')),
        );
      }
    }
  }

  Map<int, Widget> _tabPages() => <int, Widget>{
      for (final tab in _tabs)
        tab.id: ColoredBox(
          color: _mobilePreviews.containsKey(tab.id)
              ? const Color(0xffeaf0f8)
              : Colors.transparent,
          child: switch (_pageDialogBackgrounds[tab.id]) {
            final image? => Image(
              key: ValueKey('dialog-page-background-${tab.id}'),
              image: image,
              fit: _mobilePreviews.containsKey(tab.id) ? BoxFit.contain : BoxFit.fill,
              excludeFromSemantics: true,
            ),
            null when tab.connectionFailure != null => _connectionErrorPage(tab),
            null => Center(
              child: _active == tab.id && _error != null ? Text(_error!) : null,
            ),
          },
        ),
      if (_downloadsMounted && widget.downloads != null)
        _downloads: widget.downloads!,
      if (_videoTab case final video?)
        _playerTab: CallbackShortcuts(
          bindings: {
            if (_videoControls != null || (_videoFullscreenFlags & 1) != 0)
              const SingleActivator(
                LogicalKeyboardKey.escape,
                includeRepeats: false,
              ): _videoControls != null ? _closeVideoControls : video.exitFullscreen,
            const SingleActivator(
              LogicalKeyboardKey.f11,
              includeRepeats: false,
            ): video.toggleFullscreen,
            const SingleActivator(
              LogicalKeyboardKey.space,
              includeRepeats: false,
            ): video.togglePause,
            const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
                video.skip(forward: false),
            const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
                video.skip(forward: true),
            const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                video.adjustVolume(louder: true),
            const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                video.adjustVolume(louder: false),
            const SingleActivator(LogicalKeyboardKey.keyM, includeRepeats: false):
                video.toggleMute,
            if (video is WindowsVideoTab)
              const SingleActivator(LogicalKeyboardKey.keyP, includeRepeats: false):
                  video.showPictureSettings,
          },
          child: Focus(
            focusNode: _videoFocus,
            child: _buildVideoSurface(
              video,
              Theme(
                data: _videoPlayerTheme,
                child: Material(
                  type: MaterialType.transparency,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_playerVisible)
                        WindowsVideoTimeline(
                          key: ValueKey((video, 'timeline')),
                          tab: video,
                          onRetry: _retryVideo,
                          canStartOver: _videoStartedFromSavedPosition,
                          actions: _videoActions(video),
                          showEpisodeControls: (_videoPlaylist?.items.length ?? 0) > 1,
                          onPrevious: _episodeAction(video, forward: false),
                          onNext: _episodeAction(video, forward: true),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      if (CastManager.instance.session case final session? when _castRemoteOpen)
        _castRemoteTab: CastRemotePage(
          key: ObjectKey(session),
          session: session,
          isSelected: !_casting.background && _isSelectedTab(_castRemoteTab),
          onMini: Platform.isWindows && _casting.mini == null ? _casting.openMini : null,
          diagnostics: Platform.isWindows ? () => session.diagnostics : null,
          onStop: (identical(session, _ownedCastSession) ? _stopCastFromRemote : null) ??
              () async {
                await CastManager.instance.stop(expected: session);
                if (mounted) _clearCastRemote();
              },
        ),
      if (_historyOpen)
        _historyTab: BrowserHistoryPage(
          searchFocus: _historySearchFocus,
          searchController: _historySearch,
          history: _history,
          onOpen: (url) => unawaited(
            _openUrlInTab(
              url,
              window: _detachedTabs[_historyTab],
              reuseBlank: Platform.isWindows,
            ),
          ),
        ),
      if (_bookmarksOpen) _bookmarksTab: _buildBookmarks(),
      if (_settingsOpen)
        _settingsTab: BrowserSettingsPage(
          castPreferences: widget.castPreferences,
          sync: _cloudSync,
          passwordPageRequest: _passwordPageRequest,
          passwordPageSite: _passwordPageSite,
          preferences: _preferences,
          onSave: _savePreferences,
          onOpenHistory: () => _openHistory(window: _detachedTabs[_settingsTab]),
          onOpenPrivacyPage: _openPrivacyPage,
        ),
    };

  Widget _buildTabContent(Map<int, Widget> pages, {int? active}) {
    if (pages.isEmpty) return const SizedBox.shrink();
    return IndexedStack(
      index: pages.keys.toList().indexOf(active ?? _active).clamp(0, pages.length - 1),
      sizing: StackFit.expand,
      children: [
        for (final entry in pages.entries) _tabContent(entry.key, entry.value),
      ],
    );
  }

  Future<void> _selectNativeTab(int id) {
    if (_parkedPageTabs.contains(id)) {
      return _send('select', -2, null, 'tab_dialog');
    }
    return _send('select', id);
  }

  Future<MemoryImage?> _capturePageDialogBackground(
    int id,
    NavigatorState navigator,
  ) async {
    final tab = _tabs.where((tab) => tab.id == id).firstOrNull;
    if (tab == null || tab.connectionFailure != null) return null;
    final url = tab.url;
    final navigation = tab.navigation;
    bool isCurrentPage() =>
        mounted &&
        _tabs.contains(tab) &&
        tab.url == url &&
        tab.navigation == navigation;

    try {
      final data = await _channel
          .invokeMethod<String>('captureBookmarkBackground', {'id': id})
          .timeout(const Duration(milliseconds: 600));
      if (data == null || data.isEmpty || !isCurrentPage() || !navigator.mounted) {
        return null;
      }
      final image = MemoryImage(base64Decode(data));
      var failed = false;
      await precacheImage(
        image,
        navigator.context,
        onError: (_, _) => failed = true,
      );
      if (failed || !isCurrentPage() || !navigator.mounted) {
        unawaited(image.evict());
        return null;
      }
      return image;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on FormatException {
      return null;
    } on TimeoutException {
      return null;
    }
  }

  final _httpAuthTabs = <int>{};

  Future<List<String>?> _requestHttpCredentials(int id, String origin) async {
    if (!_httpAuthTabs.add(id)) return null;
    var username = '';
    var password = '';
    try {
      return await _showTabDialog<List<String>>(
        tabId: id,
        allowNested: true,
        snapshotOnFallback: false,
        builder: (context) {
          void submit() => Navigator.pop(context, [username, password]);
          final theme = Theme.of(context);
          final colors = theme.colorScheme;
          final border = OutlineInputBorder(
            borderRadius: BorderRadius.circular(6),
            borderSide: BorderSide(color: colors.outlineVariant),
          );
          return WindowAlertDialog(
            title: const Text('网站需要登录'),
            constraints: const BoxConstraints.tightFor(width: 400),
            scrollable: true,
            content: Theme(
              data: theme.copyWith(
                inputDecorationTheme: InputDecorationThemeData(
                  filled: false,
                  border: border,
                  enabledBorder: border,
                  focusedBorder: border.copyWith(
                    borderSide: BorderSide(color: colors.primary),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    origin,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    autofocus: true,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(labelText: '用户名'),
                    onChanged: (value) => username = value,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    obscureText: true,
                    enableSuggestions: false,
                    autocorrect: false,
                    decoration: const InputDecoration(labelText: '密码'),
                    onChanged: (value) => password = value,
                    onSubmitted: (_) => submit(),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              FilledButton(onPressed: submit, child: const Text('登录')),
            ],
          );
        },
      );
    } finally {
      _httpAuthTabs.remove(id);
    }
  }

  void _clearPageDialogBackground(int id) {
    final image = _pageDialogBackgrounds.remove(id);
    if (image == null) return;
    if (mounted) setState(() {});
    unawaited(image.evict());
  }

  Future<T?> _showTabDialog<T>({
    required int tabId,
    bool hideNativePage = true,
    Future<void> Function()? onFallback,
    bool snapshotOnFallback = true,
    bool allowNested = false,
    bool barrierDismissible = true,
    required WidgetBuilder builder,
  }) async {
    final id = tabId;
    final navigator = _tabNavigators[id]?.currentState;
    if (navigator == null || !navigator.mounted) return null;
    if (_pageDialogHosts[id] case final existing?) {
      if (!allowNested) return null;
      final host = await existing.ready.future;
      if (host == null || !host.mounted || _pageDialogHosts[id] != existing) {
        return null;
      }
      return host.push<T>(DialogRoute<T>(
        context: host.context,
        barrierDismissible: barrierDismissible,
        builder: (_) => FloatingDialogPresentation(child: Builder(builder: builder)),
      ));
    }
    final host = id >= 0 ? _PageDialogHost() : null;
    if (host != null) _pageDialogHosts[id] = host;
    final hidePage = id >= 0 && hideNativePage;
    final capturePage = hidePage && snapshotOnFallback &&
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    var showingBackground = false;
    var hidingPage = false;
    try {
      // CEF is a child HWND. Put the dialog in its own tab-owned view so the
      // page keeps painting. Internal Flutter tabs never need a native view.
      if (host != null && Platform.isWindows) {
        final native = await openWindowsDialog<T>(
          context: navigator.context,
          builder: builder,
          barrierDismissible: barrierDismissible,
          tabId: id,
        );
        if (native != null) {
          host.ready.complete(native.navigator.currentState);
          return await native.result;
        }
        if (!mounted || !navigator.mounted) return null;
      }
      if (onFallback != null) {
        await onFallback();
        if (!mounted || !navigator.mounted) return null;
      }
      if (capturePage && _isSelectedTab(id)) {
        final firstImage = await _capturePageDialogBackground(id, navigator);
        // Submitting a login can replace the page during the first capture.
        final image = firstImage ??
            (mounted && navigator.mounted && _isSelectedTab(id)
                ? await _capturePageDialogBackground(id, navigator)
                : null);
        if (!mounted || !navigator.mounted) return null;
        if (image != null) {
          showingBackground = true;
          setState(() => _pageDialogBackgrounds[id] = image);
          // Paint the captured page before parking the native browser window.
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted || !navigator.mounted) return null;
        }
      }
      final route = DialogRoute<T>(
        context: navigator.context,
        barrierDismissible: barrierDismissible,
        builder: (_) => FloatingDialogPresentation(
          child: hidePage
              ? MouseRegion(
                  cursor: SystemMouseCursors.basic,
                  child: Builder(builder: builder),
                )
              : Builder(builder: builder),
        ),
        barrierColor: _pageDialogBackgrounds.containsKey(id)
            ? const Color(0x3D000000)
            : const Color(0x38251C22),
      );
      if (hidePage) {
        _parkedPageTabs.add(id);
        hidingPage = true;
        if (_detachedTabs.containsKey(id) && _isSelectedTab(id)) {
          unawaited(_sendTabDrag('setDetachedPageVisible', {'id': id, 'visible': false}));
        } else if (_active == id) {
          unawaited(_selectNativeTab(id));
        }
      }
      final pending = navigator.push(route);
      host?.ready.complete(navigator);
      final result = await pending;
      if (hidingPage) await route.completed;
      return result;
    } finally {
      if (host != null) {
        _pageDialogHosts.remove(id);
        if (!host.ready.isCompleted) host.ready.complete(null);
        host.closed.complete();
      }
      if (hidingPage) {
        _parkedPageTabs.remove(id);
        _clearPageDialogBackground(id);
        if (_detachedTabs[id] case final window? when mounted) {
          _syncDetachedSelection(window);
        } else if (mounted && _active == id) {
          unawaited(_selectNativeTab(id));
        }
      } else if (showingBackground) {
        _clearPageDialogBackground(id);
      }
    }
  }

  Widget _tabContent(int id, Widget child) {
    final navigator = Navigator(
      key: _tabNavigators.putIfAbsent(id, () => GlobalKey<NavigatorState>()),
      pages: [MaterialPage<void>(key: ValueKey(id), child: child)],
      onDidRemovePage: (_) {},
    );
    return ExcludeFocus(
      key: ValueKey('tab-content-$id'),
      excluding: !_isSelectedTab(id),
      child: RepaintBoundary(
        key: _tabThumbnailKeys.putIfAbsent(id, GlobalKey.new),
        child: id >= 0 && Platform.isWindows
            ? WebTabDialogScope(tabId: id, show: _showTabDialog, child: navigator)
            : navigator,
      ),
    );
  }

  void _select(int id, {bool showPage = true}) {
    if (_detachedTabs[id] case final window?) {
      _selectDetachedTab(window, id);
      unawaited(_sendTabDrag('focusDetachedTab', {'id': id}));
      return;
    }
    if (id != _active) _saveTabThumbnail(_active);
    _clearTabPreview();
    if (id != _playerTab) {
      if (_videoTab case final LinuxVideoTab video) video.exitFullscreen();
      if (!_detachedTabs.containsKey(_playerTab)) _videoTab?.hide();
    }
    setState(() {
      _navigation.select(id);
      if (id != _playerTab) _videoControls = null;
      _error = null;
      _address.text = _current?.pendingUrl ?? _current?.url ?? '';
    });
    if (showPage) unawaited(_selectNativeTab(id));
    _refreshPageTranslation(_current);
    if (id == _playerTab) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _active == _playerTab) _videoFocus.requestFocus();
      });
    }
    _revealActiveTab();
  }

  void _revealActiveTab() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_tabScroll.hasClients) return;
      final index = _visibleTabIds.indexOf(_active);
      if (index < 0) return;
      final pinned = _pinnedTabCount;
      final precedingPinned = index < pinned ? index : pinned;
      final start =
          precedingPinned * _pinnedTabWidth + (index - precedingPinned) * _tabWidth;
      final end = start + (index < pinned ? _pinnedTabWidth : _tabWidth);
      final offset = _tabScroll.offset;
      final target = start < offset
          ? start
          : end > offset + _tabViewport
          ? end - _tabViewport
          : offset;
      if (target != offset) {
        _tabScroll.jumpTo(
          target.clamp(0.0, _tabScroll.position.maxScrollExtent),
        );
      }
    });
  }

  void _scrollTabs(double delta) {
    _clearTabPreview();
    if (!_tabScroll.hasClients) return;
    _tabScroll.jumpTo(
      (_tabScroll.offset + delta).clamp(
        0.0,
        _tabScroll.position.maxScrollExtent,
      ),
    );
  }

  Rect? _tabBounds(GlobalKey key) {
    final box = key.currentContext?.findRenderObject();
    return box is RenderBox && box.attached && box.hasSize
        ? box.localToGlobal(Offset.zero) & box.size
        : null;
  }

  Widget _linuxBrowserPane(Widget child) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final bounds = _tabBounds(_linuxPageKey);
      if (bounds == null) return;
      final toolbarHeight = _mobilePreviews.containsKey(_active) ? 36 : 0;
      final top = bounds.top.round() - toolbarHeight;
      if (top == _reportedLinuxPageTop) return;
      _reportedLinuxPageTop = top;
      unawaited(_sendTabDrag('setPageBounds', {'top': top}));
    });
    return SizedBox.expand(key: _linuxPageKey, child: child);
  }

  Widget _quickTransferButton() => ListenableBuilder(
    listenable: _quickTransfer,
    builder: (context, _) => IconButton(
      tooltip: '文件快传',
      visualDensity: VisualDensity.compact,
      color: _ink,
      isSelected: _quickTransfer.visible,
      style: _quickTransfer.visible
          ? IconButton.styleFrom(backgroundColor: const Color(0xffd4c6ef))
          : null,
      onPressed: () => _quickTransfer.setVisible(!_quickTransfer.visible),
      icon: Badge(
        isLabelVisible: _quickTransfer.active,
        child: const Icon(Icons.bolt_rounded, size: 20),
      ),
    ),
  );

  Future<void> _openVideoPlaybackRecords(int tabId) async {
    _saveMediaProgress();
    try {
      await _videoPlaybackRecords.flush();
      if (!mounted) return;
      _videoPlaybackRecords.refresh();
    } on Exception {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法读取播放记录')),
      );
      return;
    }
    final selection = await _showTabDialog<VideoPlaybackSelection>(
      tabId: tabId,
      builder: (_) => VideoPlaybackRecordsDialog(history: _videoPlaybackRecords),
    );
    if (selection != null && mounted) await _playSelectedRecording(tabId, selection);
  }

  Future<void> _playSelectedRecording(int tabId, VideoPlaybackSelection selection) async {
    final playbackContext = _tabNavigators[tabId]?.currentContext;
    if (!mounted ||
        playbackContext == null ||
        !playbackContext.mounted) {
      return;
    }
    var record = selection.record;
    final castDirectly = selection.castDirectly;
    final path = record.path;
    final playing = _videoTab;
    final liveVideo = castDirectly &&
            path != null &&
            playing != null &&
            File(playing.media).isAbsolute &&
            videoPathKey(path) == videoPathKey(playing.media)
        ? playing
        : null;
    final playDownload = widget.onPlayRecordedDownload;
    try {
      if (playDownload != null &&
          (castDirectly
              ? liveVideo == null
              : record.positionMs == null ||
                  record.downloadId != null || path == null || !await File(path).exists())) {
        if (!_downloadsMounted && widget.downloads != null && mounted) {
          setState(() => _downloadsMounted = true);
          await WidgetsBinding.instance.endOfFrame;
        }
        if (!mounted || !playbackContext.mounted) return;
        if (await playDownload(
          record,
          playbackContext,
          showCastPicker: castDirectly
              ? (picker) => _showRecordedCastPicker(tabId, picker)
              : null,
        )) {
          return;
        }
      }
    } on FileSystemException {
      // The local file flow handles unavailable paths.
    }
    if (!mounted || !playbackContext.mounted) return;
    PlaybackFileCheck? checked;
    if (path != null) {
      final identity = _videoPlaybackRecords.fileIdentity(record) ?? _knownVideoIdentity(path);
      checked = await checkPlaybackFile(playbackContext, path, identity, casting: castDirectly);
      if (checked == null || !mounted || !playbackContext.mounted) return;
      if (checked.replaced) {
        try {
          _videoPlaybackRecords.acceptFileIdentity(record, checked.identity!);
        } on FileSystemException {
          ScaffoldMessenger.of(playbackContext).showSnackBar(
            const SnackBar(content: Text('无法更新播放记录，请稍后重试')),
          );
          return;
        }
        final updated = _videoPlaybackRecords.records.where((item) => item.id == record.id).firstOrNull;
        if (updated == null || _videoPlaybackRecords.fileIdentity(updated) != checked.identity) return;
        record = updated;
      }
    }
    if (castDirectly && path != null) {
      await _castRecordedFile(
        tabId,
        playbackContext,
        path,
        record,
        checked!.replaced ? null : liveVideo,
        checked,
      );
    } else if (path != null) {
      await _openLocalVideo(
        path,
        window: _detachedTabs[tabId],
        resumeMs: record.positionMs ?? 0,
        alreadyChecked: true,
      );
    } else {
      ScaffoldMessenger.of(playbackContext).showSnackBar(
        const SnackBar(content: Text('找不到该视频对应的下载任务')),
      );
    }
  }

  Future<void> _showRecordedCastPicker(int tabId, CastStartDialog picker, {String? page}) async {
    final previous = CastManager.instance.session;
    final session = await _showTabDialog<CastSession>(
      tabId: tabId,
      barrierDismissible: false,
      builder: (_) => picker,
    );
    if (!mounted) return;
    if (session == null || !identical(session, CastManager.instance.session)) {
      if (previous != null && identical(previous, _ownedCastSession) &&
          !previous.active && CastManager.instance.session == null) {
        final owner = _castOwner;
        _clearCastRemote();
        if (owner != null) unawaited(_publishWebCastState(owner, {'casting': false}));
      }
      return;
    }
    if (!identical(session, _ownedCastSession)) {
      final previousOwner = _castOwner;
      _releaseLocalCast();
      _castOwner = null;
      _casting.bind(session, page: page, recordId: picker.recordId);
      _stopCastFromRemote = null;
      if (previousOwner != null) {
        unawaited(_publishWebCastState(previousOwner, {'casting': false}));
      }
    }
    if (identical(previous, session) || !Platform.isWindows || _casting.preferences.autoOpenRemote) {
      _openCastRemote(window: _detachedTabs[tabId]);
    }
  }

  Future<void> _castRecordedFile(
    int tabId,
    BuildContext playbackContext,
    String path,
    VideoPlaybackRecord record,
    DesktopVideoTab? liveVideo,
    PlaybackFileCheck checked,
  ) async {
    final file = File(path);
    final exists = await file.exists().onError<FileSystemException>((_, _) => false);
    if (!mounted || !playbackContext.mounted) return;
    if (!exists) {
      ScaffoldMessenger.of(playbackContext).showSnackBar(
        const SnackBar(content: Text('找不到该视频文件')),
      );
      return;
    }
    final manager = CastManager.instance;
    await _showRecordedCastPicker(
      tabId,
      CastStartDialog(
        onDevice: (dialogContext, device, preparation) async {
          final position = record.positionMs == null
              ? null
              : Duration(milliseconds: record.positionMs!);
          if (liveVideo != null && identical(_videoTab, liveVideo)) {
            final error = await _castLocalVideo(
              liveVideo,
              device,
              openRemote: false,
              startPosition: position,
              resumeRecord: record,
              preparation: preparation,
            );
            if (error != null) return error;
            if (dialogContext.mounted) Navigator.pop(dialogContext, manager.session);
            return null;
          }
          if (_castBusy) return '正在处理另一项投屏操作，请稍后重试';
          _castBusy = true;
          final previousOwner = _castOwner;
          try {
            if (!await file.exists()) return '找不到该视频文件';
            final playlist = await VideoPlaylist.load(path);
            final recovery = checked.replaced ? null : _casting.resuming;
            if (recovery != null) playlist?.setMode(recovery.mode);
            if (!await matchesPlaybackFile(path, checked.identity)) {
              return '视频文件已变更，请关闭后重新确认';
            }
            playlist?.verifyMedia = _verifyPlaylistMedia;
            if (!dialogContext.mounted) return null;
            final recording = _playbackRecording(
              path,
              id: record.id,
              downloadId: record.downloadId,
            );
            CastSession? activeCast;
            final started = await manager.start(
              device: device,
              media: path,
              page: '',
              title: record.title,
              position: position,
              playlist: playlist,
              preparation: preparation,
              resumePosition: _recordedPosition,
              initialSettings: record.castSettings,
              initialResolution: recovery?.resolution,
              resumeActiveMedia: !checked.replaced,
              onPlaybackStarted: recording?.start,
              savePlayback: recording == null ? null : (media, position, settings) {
                recording.savePlayback(media, position, settings,
                    durationMs: activeCast?.cachedSourceDuration?.inMilliseconds);
              },
            );
            activeCast = started;
            if (dialogContext.mounted) {
              Navigator.pop(dialogContext, started);
            } else {
              await manager.stop(expected: started);
            }
            return null;
          } finally {
            _castBusy = false;
            if (mounted && _ownedCastSession != null && manager.session == null) {
              _clearCastRemote();
              if (previousOwner != null) {
                unawaited(_publishWebCastState(previousOwner, {'casting': false}));
              }
            }
          }
        },
      ),
    );
  }

  Widget _withQuickTransfer(Widget content, {_DetachedBrowserWindow? window}) =>
      ListenableBuilder(
        listenable: _quickTransferLayoutChanges,
        child: content,
        builder: (context, child) => LayoutBuilder(
          builder: (context, constraints) {
            final fullscreen = window == null
                ? _playerFullscreen
                : window.fullscreen ||
                      (window.active == _playerTab &&
                          (_videoFullscreenFlags & 1) != 0);
            final show = _quickTransfer.visible && !fullscreen;
            final narrow = constraints.maxWidth < 640;
            final minWidth = constraints.maxWidth.clamp(0.0, 280.0);
            final maxWidth = narrow
                ? constraints.maxWidth
                : (constraints.maxWidth - 260).clamp(minWidth, 680.0);
            final initialWidth = narrow ? maxWidth : 370.0;
            final width = (_quickTransferWidth.value ?? initialWidth).clamp(
              minWidth,
              maxWidth,
            );
            final reduceMotion =
                fullscreen || MediaQuery.disableAnimationsOf(context);
            return TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: show ? 1 : 0),
              duration: reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 210),
              curve: Curves.easeInOutCubic,
              child: child,
              builder: (_, openness, page) {
                final inset = width * openness;
                final drop =
                    show && inset > 0 && _quickTransfer.canSelectSources;
                if (window == null) {
                  _reportQuickTransferLayout(context, inset.ceil(), drop);
                } else if (window.pageInset != inset.ceil() ||
                    window.acceptsTransferDrop != drop) {
                  window.pageInset = inset.ceil();
                  window.acceptsTransferDrop = drop;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted && _detachedWindows[window.viewId] == window) {
                      _syncDetachedSelection(window);
                    }
                  });
                }
                return Stack(
                  children: [
                    Positioned.fill(
                      right: narrow ? 0 : inset,
                      child: Offstage(
                        offstage: narrow && inset >= constraints.maxWidth,
                        child: page,
                      ),
                    ),
                    if (show || openness > 0)
                      Positioned(
                        top: 0,
                        right: inset - width,
                        bottom: 0,
                        width: width,
                        child: IgnorePointer(
                          ignoring: !show,
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: QuickTransferPanel(
                                  controller: _quickTransfer,
                                  onOpenPartial: widget.onOpenPartial == null
                                      ? null
                                      : _showPartial,
                                  readClipboardFiles: () async =>
                                      await _channel.invokeListMethod<String>(
                                        'quickTransferClipboardFiles',
                                        {'id': window?.active ?? _active},
                                      ) ??
                                      const [],
                                ),
                              ),
                              if (maxWidth > minWidth && show && openness == 1)
                                Positioned(
                                  top: 0,
                                  left: 0,
                                  bottom: 0,
                                  child: QuickTransferResizeHandle(
                                    key: const ValueKey(
                                      'quick-transfer-resize-handle',
                                    ),
                                    width: width,
                                    minWidth: minWidth,
                                    maxWidth: maxWidth,
                                    onResize: (width) =>
                                        _quickTransferWidth.value = width,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                  ],
                );
              },
            );
          },
        ),
      );

  void _reportQuickTransferLayout(BuildContext context, int inset, bool drop) {
    if (inset == 0 && _reportedQuickTransfer == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !context.mounted) return;
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.attached) return;
      final next = (
        right: inset,
        top: box.localToGlobal(Offset.zero).dy.round(),
        drop: drop,
      );
      if (next == _reportedQuickTransfer) return;
      _reportedQuickTransfer = next;
      unawaited(
        _sendTabDrag('setQuickTransferLayout', {
          'id': _active,
          'right': next.right,
          'top': next.top,
          'drop': next.drop,
        }),
      );
    });
  }

  Future<bool> _sendTabDrag(String method, Map<String, Object?> args) async {
    try {
      return await _channel.invokeMethod<bool>(method, args) == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  void _reportTabStripAfterLayout() {
    if (_tabStripReportPending) return;
    _tabStripReportPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _tabStripReportPending = false;
      if (!mounted) return;
      final bounds = _tabBounds(_tabStripKey) ?? Rect.zero;
      if (bounds == _reportedTabStrip) return;
      _reportedTabStrip = bounds;
      unawaited(
        _sendTabDrag('tabStripBounds', {
          'id': _active,
          'left': bounds.left,
          'top': bounds.top,
          'right': bounds.right,
          'bottom': bounds.bottom,
        }),
      );
    });
  }

  double _tabSlotOffset(int slot) {
    final pinned = _pinnedTabCount;
    return slot <= pinned
        ? slot * _pinnedTabWidth
        : pinned * _pinnedTabWidth + (slot - pinned) * _tabWidth;
  }

  int _tabInsertionSlot(double x, bool pinned) {
    final first = pinned ? 0 : _pinnedTabCount;
    final last = pinned ? _pinnedTabCount : _attachedWebTabs.length;
    final viewport = _tabBounds(_tabListKey);
    final width = pinned ? _pinnedTabWidth : _tabWidth;
    if (viewport == null || width <= 0 || !_tabScroll.hasClients) return last;
    final contentX = x - viewport.left + _tabScroll.offset;
    final slot = first + ((contentX - _tabSlotOffset(first)) / width).round();
    return slot.clamp(first, last);
  }

  void _setTabDropHover(double? x, bool pinned) {
    final previous = _tabDropHover;
    final hover = x == null ? null : (x: x, pinned: pinned);
    if (previous == hover) return;
    if (previous == null && hover != null) _clearTabPreview();
    setState(() {
      _tabDropHover = hover;
      _updateTabDropLine();
    });
    if (hover == null) {
      _tabDragScroll?.cancel();
      _tabDragScroll = null;
    } else if (_tabDragScroll == null &&
        _tabScroll.hasClients &&
        _tabScroll.position.maxScrollExtent > 0) {
      _tabDragScroll = Timer.periodic(const Duration(milliseconds: 24), (_) {
        final x = _tabDropHover?.x;
        final viewport = _tabBounds(_tabListKey);
        if (x == null || viewport == null || !_tabScroll.hasClients) return;
        final offset = _tabScroll.offset;
        final delta = x < viewport.left + 24
            ? -12.0
            : x > viewport.right - 24
            ? 12.0
            : 0.0;
        if (delta == 0) return;
        _scrollTabs(delta);
        if (_tabScroll.offset != offset) setState(_updateTabDropLine);
      });
    }
  }

  void _updateTabDropLine() {
    final hover = _tabDropHover;
    final viewport = _tabBounds(_tabListKey);
    final strip = _tabBounds(_tabStripKey);
    if (hover == null ||
        viewport == null ||
        strip == null ||
        !_tabScroll.hasClients) {
      _tabDropLine = null;
      return;
    }
    final slot = _tabInsertionSlot(hover.x, hover.pinned);
    _tabDropLine =
        (viewport.left - strip.left + _tabSlotOffset(slot) - _tabScroll.offset)
            .clamp(viewport.left - strip.left, viewport.right - strip.left);
  }

  void _updateTabDrag(Offset position) {
    final tab = _draggedTab;
    if (tab == null || _droppingTab) return;
    final overStrip = _tabBounds(tab.window?.stripKey ?? _tabStripKey)?.contains(position) ?? false;
    _setTabDropHover(overStrip && tab.window == null && tab.id >= 0 ? position.dx : null, tab.pinned);
    if (Platform.isWindows || (!widget.privateBrowser && tab.id >= 0)) {
      unawaited(
        _sendTabDrag('tabDragUpdate', {
          'id': tab.id,
          'x': position.dx,
          'y': position.dy,
          'pinned': tab.pinned,
          if (tab.window != null) 'viewId': tab.window!.viewId,
        }),
      );
    }
  }

  void _cancelTabDrag() {
    final tab = _draggedTab;
    if (tab == null || _droppingTab) return;
    setState(() => _draggedTab = null);
    _setTabDropHover(null, false);
    if (Platform.isWindows || !widget.privateBrowser) {
      unawaited(_sendTabDrag('tabDragCancel', {'id': tab.id}));
    }
  }

  Future<void> _dropTab(Offset position) async {
    final tab = _draggedTab;
    if (tab == null || _droppingTab) return;
    final sourceTabs = tab.window?.tabs ?? _visibleTabIds;
    if (!sourceTabs.contains(tab.id)) {
      _cancelTabDrag();
      return;
    }
    final strip = _tabBounds(tab.window?.stripKey ?? _tabStripKey);
    if (strip?.contains(position) == true) {
      if (tab.window case final window?) {
        final positionInStrip = position.dx - strip!.left +
            (window.scroll.hasClients ? window.scroll.offset : 0);
        var offset = 0.0;
        var slot = 0;
        while (slot < window.tabs.length) {
          final width = _isPinned(window.tabs[slot]) ? _pinnedTabWidth : _detachedTabWidth;
          if (positionInStrip < offset + width / 2) break;
          offset += width;
          slot++;
        }
        final original = window.tabs.indexOf(tab.id);
        final pinned = window.tabs.where(_isPinned).length;
        slot = tab.pinned ? slot.clamp(0, pinned) : slot.clamp(pinned, window.tabs.length);
        setState(() {
          window.tabs.removeAt(original);
          window.tabs.insert(slot > original ? slot - 1 : slot, tab.id);
        });
      } else if (tab.id >= 0) {
        final attached = _attachedWebTabs.toList();
        final old = attached.indexWhere((item) => item.id == tab.id);
        final slot = _tabInsertionSlot(position.dx, tab.pinned);
        if (slot != old && slot != old + 1) {
          final dragged = attached[old];
          setState(() {
            _tabs.remove(dragged);
            _tabs.insert(slot == attached.length ? _tabs.length : _tabs.indexOf(attached[slot]), dragged);
          });
        }
      }
      _cancelTabDrag();
      return;
    }
    if (widget.privateBrowser && !Platform.isWindows) {
      _cancelTabDrag();
      return;
    }
    final drop = _tabDrop = Completer<void>();
    try {
      _setTabDropHover(null, false);
      final web = _tabs.where((item) => item.id == tab.id).firstOrNull;
      final moved = await _dropNativeTab({
        'id': tab.id,
        'x': position.dx,
        'y': position.dy,
        'pinned': tab.pinned,
        if (tab.window != null) 'viewId': tab.window!.viewId,
        if (Platform.isWindows) 'engineId': ui.PlatformDispatcher.instance.engineId,
        if (web != null) ...{
          'requestedPage': web.requestedPage,
          'url': web.url,
          'pendingUrl': web.pendingUrl,
          'title': web.title,
          'loading': web.loading,
          'progress': web.loadingProgress,
          'failed': web.connectionFailure != null,
          'errorCode': web.connectionFailure?.code,
          'httpsUpgradeFailed': web.connectionFailure?.httpsUpgrade,
          'certificateRequest': web.connectionFailure?.certificateRequest,
          'favicon': web.favicon ?? web.fallbackIcon,
          'playingAudio': web.playingAudio,
          'audioMuted': web.audioMuted,
          'back': web.back,
          'forward': web.forward,
          if (web.translation case final token?) 'translation': token,
          if (web.watchTranslation) 'watchTranslation': true,
          if (web.canCompareTranslation) 'canCompareTranslation': true,
          if (web.autoTranslationAttempted) 'autoTranslationAttempted': true,
          if (web.requestedTranslationHost case final host?)
            'requestedTranslationHost': host,
          if (web.lastVisit?.url == web.url)
            'lastVisitTime': web.lastVisit?.time.millisecondsSinceEpoch,
        },
        if (_mobilePreviews[tab.id] case final size?) ...{
          'previewWidth': size.width,
          'previewHeight': size.height,
        },
      });
      if (!mounted) return;
      if (moved is Map && moved['targetViewId'] is int) {
        final view = moved['targetViewId'] as int;
        if (view == 0 || _detachedWindows.containsKey(view)) {
          await _moveTabToWindow(tab.id, _detachedWindows[view]);
        }
        return;
      }
      if (moved is Map &&
          moved['viewId'] is int && moved['window'] is int) {
        if (!sourceTabs.contains(tab.id)) {
          await _sendTabDrag('closeDetachedWindow', {'id': tab.id, 'viewId': moved['viewId']});
          return;
        }
        await _detachTab(tab.id, viewId: moved['viewId'] as int, window: moved['window'] as int);
        return;
      }
      if (moved != true || web == null || !_tabs.contains(web)) return;
      final selected = _active == tab.id;
      final old = _attachedWebTabs.toList().indexOf(web);
      _tabs.remove(web);
      if (_detachedTabs.remove(tab.id) case final window?) {
        window.tabs.remove(tab.id);
        if (window.tabs.isEmpty) {
          unawaited(_closeDetachedWindow(window));
        } else if (window.active == tab.id) {
          _selectDetachedTab(window, window.tabs.first);
        }
      }
      _tabNavigators.remove(tab.id);
      _mobilePreviews.remove(tab.id);
      _mobilePreviewBounds.remove(tab.id);
      _mobilePreviewOptions.remove(tab.id);
      if (_castPanel?.$1 == tab.id) {
        _castPanel = null;
        unawaited(_castDiscovery?.cancel());
        _castDiscovery = null;
      }
      if (_attachedWebTabs.isEmpty) _tabs.add(_BrowserTab(_nextId++));
      final attached = _attachedWebTabs.toList();
      final next = attached[old.clamp(0, attached.length - 1)].id;
      _navigation.replaceWebTab(tab.id, next);
      if (selected) {
        _select(next);
      } else {
        setState(() {});
      }
    } finally {
      _tabDrop = null;
      if (mounted) _cancelTabDrag();
      drop.complete();
    }
  }

  Future<Object?> _dropNativeTab(Map<String, Object?> args) async {
    try {
      return await _channel.invokeMethod<Object?>('tabDragDrop', args);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<void> _detachTab(int id, {required int viewId, required int window}) async {
    final destination = _DetachedBrowserWindow(viewId, window, id);
    if (await _moveTabToWindow(id, destination)) return;
    destination.dispose();
    if (!mounted) return;
    await _sendTabDrag('closeDetachedWindow', {'id': id, 'viewId': viewId});
  }

  _BrowserTab? _webTabIn(_DetachedBrowserWindow? window) => window == null
      ? _current
      : _tabs.where((tab) => tab.id == window.active).firstOrNull;

  bool _isSelectedTab(int id) => (_detachedTabs[id]?.active ?? _active) == id;

  void _syncDetachedSelection(_DetachedBrowserWindow window) {
    final id = window.active;
    final toolbarBottom = _webTabIn(window) == null
        ? 42
        : _bookmarksBarVisible
        ? 120
        : 88;
    unawaited(
      _sendTabDrag('selectDetachedTab', {
        'id': _parkedPageTabs.contains(id) ? -2 : id,
        'viewId': window.viewId,
        'top': toolbarBottom + (_mobilePreviews.containsKey(id) ? 36 : 0),
        'right': window.pageInset,
        'drop': window.acceptsTransferDrop,
      }),
    );
  }

  void _selectDetachedTab(_DetachedBrowserWindow window, int id) {
    if (!window.tabs.contains(id)) return;
    if (window.active != id) {
      _saveTabThumbnail(window.active);
      if (window.active == _playerTab) _videoTab?.hide();
    }
    final tab = _tabs.where((item) => item.id == id).firstOrNull;
    setState(() {
      window.active = id;
      window.address.text = tab?.pendingUrl ?? tab?.url ?? '';
    });
    _syncDetachedSelection(window);
    _refreshPageTranslation(tab);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _detachedWindows[window.viewId] != window ||
          window.active != id ||
          !window.scroll.hasClients) {
        return;
      }
      double left = 0;
      for (final preceding in window.tabs.takeWhile((item) => item != id)) {
        left += _isPinned(preceding) ? _pinnedTabWidth : _detachedTabWidth;
      }
      final scroll = window.scroll.position;
      final right =
          left + (_isPinned(id) ? _pinnedTabWidth : _detachedTabWidth);
      if (left < scroll.pixels ||
          right > scroll.pixels + scroll.viewportDimension) {
        final target = left < scroll.pixels
            ? left
            : right - scroll.viewportDimension;
        scroll.jumpTo(
          target.clamp(scroll.minScrollExtent, scroll.maxScrollExtent),
        );
      }
    });
  }

  void _openTabInWindow(int id, _DetachedBrowserWindow? window) {
    if (window == null) {
      _select(id);
    } else if (_detachedTabs[id] == window) {
      _selectDetachedTab(window, id);
    } else {
      unawaited(_assignTabToWindow(id, window));
    }
  }

  Future<void> _assignTabToWindow(
    int id,
    _DetachedBrowserWindow window, {
    bool activate = true,
  }) async {
    if (id == _playerTab && (_videoTabTransfer != null || _draggedTab?.id == id)) return;
    final assigned = await _sendTabDrag('assignDetachedTab', {
      'id': id,
      'viewId': window.viewId,
    });
    if (assigned && mounted && _detachedWindows.containsKey(window.viewId)) {
      await _moveTabToWindow(id, window, activate: activate);
    }
  }

  Future<bool> _moveTabToWindow(
    int id,
    _DetachedBrowserWindow? destination, {
    bool activate = true,
  }) async {
    final previous = _detachedTabs[id];
    final video = _videoTab;
    if (id == _playerTab && video is WindowsVideoTab && previous != destination) {
      final transfer = _videoTabTransfer = Completer<void>();
      try {
        final handle = destination?.window ??
            await _channel.invokeMethod<int>('windowHandle', {'id': id});
        final moved = handle != null && await video.moveToWindow(handle);
        if (!mounted) return false;
        if (!moved || !identical(_videoTab, video)) {
          await _sendTabDrag('assignDetachedTab', {'id': id, 'viewId': previous?.viewId ?? 0});
          if (mounted) setState(() {});
          return false;
        }
        _commitTabMove(id, destination, activate: activate);
        return true;
      } on PlatformException {
        await _sendTabDrag('assignDetachedTab', {'id': id, 'viewId': previous?.viewId ?? 0});
        return false;
      } on MissingPluginException {
        return false;
      } finally {
        _videoTabTransfer = null;
        transfer.complete();
      }
    }
    _commitTabMove(id, destination, activate: activate);
    return true;
  }

  void _commitTabMove(int id, _DetachedBrowserWindow? destination, {required bool activate}) {
    final previous = _detachedTabs[id];
    final selectedInMain = previous == null && _active == id;
    previous?.tabs.remove(id);
    if (destination == null) {
      _detachedTabs.remove(id);
    } else {
      _detachedWindows[destination.viewId] = destination;
      _detachedTabs[id] = destination;
      if (!destination.tabs.contains(id)) {
        final index = _isPinned(id)
            ? destination.tabs.where(_isPinned).length
            : destination.tabs.length;
        destination.tabs.insert(index, id);
      }
    }
    if (_visibleTabIds.isEmpty) _tabs.add(_BrowserTab(_nextId++));
    if (id >= 0 && destination != null && _attachedWebTabs.isNotEmpty) {
      _navigation.replaceWebTab(id, _attachedWebTabs.last.id);
    }
    if (selectedInMain && destination != null) _select(_visibleTabIds.first);
    if (previous != null && previous != destination && previous.active == id) {
      if (previous.tabs.isEmpty) {
        unawaited(_closeDetachedWindow(previous));
      } else {
        _selectDetachedTab(previous, previous.tabs.first);
      }
    }
    if (destination == null) {
      _select(id);
    } else if (activate) {
      _selectDetachedTab(destination, id);
    } else {
      setState(() {});
    }
  }

  Future<void> _closeDetachedTab(int id) async {
    if (id == _playerTab) {
      if (_videoTabTransfer case final transfer?) await transfer.future;
      if (!mounted) return;
    }
    final window = _detachedTabs[id];
    if (window == null) return;
    if (window.tabs.length == 1) {
      await _closeDetachedWindow(window);
      return;
    }
    setState(() {
      _detachedTabs.remove(id);
      window.tabs.remove(id);
    });
    _close(id, detached: true);
    if (window.active == id) _selectDetachedTab(window, window.tabs.first);
    await _sendTabDrag('assignDetachedTab', {'id': id, 'viewId': 0});
  }

  Future<void> _closeDetachedWindow(_DetachedBrowserWindow window) async {
    if (_tabDrop case final drop?) await drop.future;
    if (_videoTabTransfer case final transfer?) await transfer.future;
    if (!mounted || _detachedWindows.remove(window.viewId) == null) return;
    if (_casting.mini == window) _casting.mini = null;
    final tabs = window.tabs.toList();
    _bookmarkFolderMenus.removeWhere((key, _) => key.$1 == window.viewId);
    setState(() {
      for (final id in tabs) {
        _detachedTabs.remove(id);
      }
    });
    for (final id in tabs) {
      _close(id, detached: true);
    }
    // Remove the Flutter view from the widget tree before destroying its HWND.
    await WidgetsBinding.instance.endOfFrame;
    window.dispose();
    if (!mounted) return;
    await _sendTabDrag('closeDetachedWindow', {
      'id': window.active,
      'viewId': window.viewId,
    });
  }

  void _saveTabThumbnail(int id) {
    if (!Platform.isWindows) return;
    final boundary = _tabThumbnailKeys[id]?.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary ||
        !boundary.hasSize ||
        boundary.debugNeedsPaint ||
        boundary.size.isEmpty) {
      return;
    }
    final tab = _tabs.where((item) => item.id == id).firstOrNull;
    if (tab?.requestedPage == true && tab?.connectionFailure == null) return;
    final ratio = (480 / boundary.size.width).clamp(0.05, 1.0);
    unawaited(
      () async {
        ui.Image? image;
        try {
          image = await boundary.toImage(pixelRatio: ratio);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          if (!mounted || bytes == null) return;
          final thumbnail = bytes.buffer.asUint8List();
          _tabThumbnails[id] = thumbnail;
          if (_draggedTab?.id == id) {
            await _sendTabDrag('tabDragImage', {'id': id, 'image': thumbnail});
          }
        } finally {
          image?.dispose();
        }
      }().catchError((Object _) {}),
    );
  }

  @override
  void didChangeMetrics() {
    if (_detachedTabs.isNotEmpty) setState(() {});
  }

  void _receiveTab(Map data) {
    final pinned = data['pinned'] == true;
    final slot = _tabInsertionSlot((data['x'] as num).toDouble(), pinned);
    final tab = _BrowserTab(data['id'] as int)
      ..pinned = pinned
      ..requestedPage = data['requestedPage'] == true
      ..url = data['url'] as String
      ..pendingUrl = data['pendingUrl'] as String?
      ..title = data['title'] as String
      ..loading = data['loading'] == true
      ..loadingProgress = (data['progress'] as num?)?.toDouble()
      ..connectionFailure = data['failed'] == true
          ? (
              code: data['errorCode'] as int?,
              httpsUpgrade: data['httpsUpgradeFailed'] == true,
              certificateRequest: data['certificateRequest'] as int?,
            )
          : null
      ..favicon = data['favicon'] as Uint8List?
      ..playingAudio = data['playingAudio'] == true
      ..audioMuted = data['audioMuted'] == true
      ..back = data['back'] == true
      ..forward = data['forward'] == true
      ..translation = data['translation'] as String?
      ..watchTranslation = data['watchTranslation'] == true
      ..canCompareTranslation = data['canCompareTranslation'] == true
      ..autoTranslationAttempted = data['autoTranslationAttempted'] == true
      ..requestedTranslationHost = data['requestedTranslationHost'] as String?;
    if (data['lastVisitTime'] case final int time) {
      tab.lastVisit = (
        url: tab.url,
        title: tab.title,
        time: DateTime.fromMillisecondsSinceEpoch(time),
      );
    }
    if (data['previewWidth'] case final int width) {
      _mobilePreviews[tab.id] = (
        width: width,
        height: data['previewHeight'] as int,
      );
    }
    final attached = _attachedWebTabs.toList();
    _tabs.insert(slot == attached.length ? _tabs.length : _tabs.indexOf(attached[slot]), tab);
    _setTabDropHover(null, false);
    _addressFocus.unfocus();
    _select(tab.id);
    if (tab.requestedPage) unawaited(_syncActiveTab());
  }

  Widget _tabStrip(Widget row) {
    _reportTabStripAfterLayout();
    return Stack(
      key: _tabStripKey,
      fit: StackFit.expand,
      children: [
        row,
        if (_tabDropLine case final line?)
          Positioned(
            key: const ValueKey('tab-drop-indicator'),
            top: 3,
            bottom: 3,
            left: line,
            child: IgnorePointer(
              child: Container(
                width: 3,
                decoration: BoxDecoration(
                  color: const Color(0xff8650a2),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
      ],
    );
  }

  void _openTabPicker() {
    final anchor = _tabPickerAnchor.currentContext;
    if (anchor != null && !_tabPickerOpen) unawaited(_showTabPicker(anchor));
  }

  Future<void> _showTabPicker(BuildContext anchor) async {
    _clearTabPreview();
    final overlay = Overlay.of(anchor).context.findRenderObject()! as RenderBox;
    final button = anchor.findRenderObject()! as RenderBox;
    final bottom = button.localToGlobal(
      Offset(0, button.size.height),
      ancestor: overlay,
    );
    _tabPickerSearch.clear();
    var closeLastFromPicker = false;
    var query = '';
    var highlighted = -1;
    const rowHeight = 30.0;
    var initialSelectionPending = true;
    void revealHighlighted() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_tabPickerScroll.hasClients || highlighted < 0) {
          return;
        }
        final scroll = _tabPickerScroll.position;
        final top = highlighted * rowHeight;
        final bottom = top + rowHeight;
        final offset = scroll.pixels;
        final target = top < offset
            ? top
            : bottom > offset + scroll.viewportDimension
            ? bottom - scroll.viewportDimension
            : offset;
        _tabPickerScroll.jumpTo(target.clamp(0.0, scroll.maxScrollExtent));
      });
    }

    unawaited(_send('select', -2));
    _tabPickerOpen = true;
    if (!_playerDetached) _videoTab?.hide();
    final selected = await showMenu<int>(
      context: anchor,
      position: RelativeRect.fromLTRB(
        bottom.dx - 238,
        bottom.dy,
        overlay.size.width - bottom.dx - 32,
        0,
      ),
      constraints: const BoxConstraints.tightFor(width: 270),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: Color(0xffdfdae5)),
      ),
      color: Colors.white,
      surfaceTintColor: Colors.transparent,
      elevation: 5,
      menuPadding: EdgeInsets.zero,
      items: [
        PopupMenuItem<int>(
          enabled: false,
          padding: EdgeInsets.zero,
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(
                LogicalKeyboardKey.keyA,
                control: true,
                shift: true,
                includeRepeats: false,
              ): () {
                final menuContext = _tabPickerFocus.context;
                if (menuContext != null) Navigator.of(menuContext).pop();
              },
            },
            child: StatefulBuilder(
              builder: (context, refresh) {
                final terms = browserSearchTerms(query);
                final entries =
                    [
                          for (final tab in _tabs)
                            (tab.id, tab.title, tab.url, Icons.language),
                          if (_downloadsOpen)
                            (_downloads, '下载', '', Icons.download_outlined),
                          if (_videoTab case final video?)
                            (_playerTab, video.title, '', Icons.play_circle_outline),
                          if (_castRemoteOpen)
                            (_castRemoteTab, '投屏遥控', '', Icons.cast_connected),
                          if (_historyOpen)
                            (_historyTab, '浏览历史', '', Icons.history),
                          if (_bookmarksOpen)
                            (
                              _bookmarksTab,
                              '书签管理',
                              '',
                              Icons.bookmarks_outlined,
                            ),
                          if (_settingsOpen)
                            (_settingsTab, '设置', '', Icons.settings_outlined),
                        ]
                        .where(
                          (tab) => !_detachedTabs.containsKey(tab.$1) &&
                              matchesBrowserSearch(terms, tab.$2, tab.$3),
                        )
                        .toList();
                if (initialSelectionPending) {
                  initialSelectionPending = false;
                  highlighted = entries.indexWhere((tab) => tab.$1 == _active);
                  revealHighlighted();
                }
                return Material(
                  type: MaterialType.transparency,
                  child: Padding(
                    padding: const EdgeInsets.all(5),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        BrowserListSearch(
                          controller: _tabPickerSearch,
                          focusNode: _tabPickerFocus,
                          autofocus: true,
                          hint: '搜索所有标签页',
                          onEmptyEscape: () => Navigator.pop(context),
                          onChanged: (value) {
                            if (_tabPickerScroll.hasClients) {
                              _tabPickerScroll.jumpTo(0);
                            }
                            refresh(() {
                              query = value;
                              highlighted = -1;
                            });
                          },
                          onMove: (step) {
                            if (entries.isEmpty) return;
                            refresh(() {
                              highlighted = highlighted == -1
                                  ? (step > 0 ? 0 : entries.length - 1)
                                  : (highlighted + step) % entries.length;
                            });
                            revealHighlighted();
                          },
                          onMoveToEdge: (last) {
                            if (entries.isEmpty) return;
                            refresh(
                              () => highlighted = last ? entries.length - 1 : 0,
                            );
                            revealHighlighted();
                          },
                          onPageMove: (direction) {
                            if (entries.isEmpty) return;
                            final visibleRows = _tabPickerScroll.hasClients
                                ? (_tabPickerScroll
                                              .position
                                              .viewportDimension ~/
                                          rowHeight)
                                      .clamp(1, entries.length)
                                : 1;
                            refresh(() {
                              highlighted =
                                  (highlighted.clamp(0, entries.length - 1) +
                                          direction * visibleRows)
                                      .clamp(0, entries.length - 1);
                            });
                            revealHighlighted();
                          },
                          onOpenFirst: () {
                            if (entries.isNotEmpty) {
                              Navigator.pop(
                                context,
                                entries[highlighted < 0 ? 0 : highlighted].$1,
                              );
                            }
                          },
                        ),
                        const Divider(height: 12),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(8, 0, 8, 5),
                          child: Semantics(
                            liveRegion: terms.isNotEmpty,
                            child: Text(
                              terms.isEmpty
                                  ? '当前窗口'
                                  : '找到 ${entries.length} 个标签页',
                              style: const TextStyle(fontSize: 12, color: _ink),
                            ),
                          ),
                        ),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 240),
                          child: entries.isEmpty
                              ? const Padding(
                                  padding: EdgeInsets.all(8),
                                  child: Text(
                                    '没有匹配的标签页',
                                    style: TextStyle(fontSize: 13),
                                  ),
                                )
                              : Scrollbar(
                                  controller: _tabPickerScroll,
                                  thumbVisibility:
                                      entries.length * rowHeight > 240,
                                  interactive: true,
                                  child: ScrollConfiguration(
                                    behavior: ScrollConfiguration.of(
                                      context,
                                    ).copyWith(scrollbars: false),
                                    child: ListView(
                                      controller: _tabPickerScroll,
                                      padding: EdgeInsets.zero,
                                      itemExtent: rowHeight,
                                      shrinkWrap: true,
                                      children: [
                                        for (final (index, tab)
                                            in entries.indexed)
                                          Semantics(
                                            selected:
                                                index == highlighted ||
                                                (highlighted < 0 &&
                                                    tab.$1 == _active),
                                            container: true,
                                            child: Material(
                                              color:
                                                  index == highlighted ||
                                                      (highlighted < 0 &&
                                                          tab.$1 == _active)
                                                  ? const Color(0xfff3edf9)
                                                  : Colors.transparent,
                                              borderRadius:
                                                  BorderRadius.circular(7),
                                              child: SizedBox(
                                                height: 30,
                                                child: Row(
                                                  children: [
                                                    Expanded(
                                                      child: InkWell(
                                                        onTap: () =>
                                                            Navigator.pop(
                                                              context,
                                                              tab.$1,
                                                            ),
                                                        child: Padding(
                                                          padding:
                                                              const EdgeInsets.only(
                                                                left: 8,
                                                              ),
                                                          child: Row(
                                                            children: [
                                                              _tabIcon(
                                                                tab.$1,
                                                                tab.$4,
                                                              ),
                                                              const SizedBox(
                                                                width: 7,
                                                              ),
                                                              Expanded(
                                                                child: Tooltip(
                                                                  message:
                                                                      tab
                                                                          .$3
                                                                          .isEmpty
                                                                      ? tab.$2
                                                                      : tab.$3,
                                                                  child: Text(
                                                                    (Uri.tryParse(tab.$3)?.host ??
                                                                                '')
                                                                            .isEmpty
                                                                        ? tab.$2
                                                                        : '${tab.$2} · ${Uri.parse(tab.$3).host}',
                                                                    maxLines: 1,
                                                                    overflow:
                                                                        TextOverflow
                                                                            .ellipsis,
                                                                    style: const TextStyle(
                                                                      fontSize:
                                                                          13,
                                                                    ),
                                                                  ),
                                                                ),
                                                              ),
                                                            ],
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                    if (!_isPinned(tab.$1))
                                                    IconButton(
                                                      tooltip: '关闭标签页',
                                                      padding: EdgeInsets.zero,
                                                      constraints:
                                                          const BoxConstraints.tightFor(
                                                            width: 30,
                                                            height: 30,
                                                          ),
                                                      icon: const Icon(
                                                        Icons.close,
                                                        size: 15,
                                                        color: _ink,
                                                      ),
                                                      onPressed: () {
                                                        if (_tabCount == 1) {
                                                          closeLastFromPicker =
                                                              true;
                                                          Navigator.pop(
                                                            context,
                                                            tab.$1,
                                                          );
                                                          return;
                                                        }
                                                        _close(
                                                          tab.$1,
                                                          showPage: false,
                                                        );
                                                        refresh(
                                                          () =>
                                                              highlighted = -1,
                                                        );
                                                      },
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                        ),
                        if (entries.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
                            child: Text(
                              '↑ ↓ 选择 · Enter 切换 · Esc ${query.isEmpty ? '关闭' : '清除'}',
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
    _tabPickerOpen = false;
    if (mounted && _active == _playerTab) setState(() {});
    if (mounted) {
      if (selected != null && closeLastFromPicker) {
        _close(selected);
      } else {
        _select(selected ?? _active);
      }
    }
  }

  void _bookmarkCurrentPage({_DetachedBrowserWindow? window}) {
    final tab = _webTabIn(window);
    if (tab != null && tab.url.isNotEmpty && !tab.url.startsWith('file:')) {
      unawaited(_editBookmark(tab.url, tab.title, tabId: tab.id));
    }
  }

  void _newTab({bool openHome = true, _DetachedBrowserWindow? window}) {
    final home = openHome && _preferences.openHomeInNewTabs ? _preferences.homeUrl : null;
    if (window != null) {
      unawaited(_newDetachedWebTab(window, url: home));
      return;
    }
    final tab = _BrowserTab(_nextId++);
    _tabs.add(tab);
    _select(tab.id);
    if (openHome && _preferences.openHomeInNewTabs) {
      if (_preferences.homeUrl case final url?) {
        unawaited(_navigate(url));
        return;
      }
    }
    _addressFocus.requestFocus();
  }

  Future<void> _newDetachedWebTab(
    _DetachedBrowserWindow window, {
    String? url,
    String? title,
    bool background = false,
    bool allowLocalHtml = false,
  }) async {
    if (!_detachedWindows.containsKey(window.viewId)) return;
    final tab = _BrowserTab(_nextId++);
    if (title != null) tab.title = title;
    _tabs.add(tab);
    await _assignTabToWindow(tab.id, window, activate: !background);
    if (!mounted) return;
    if (_detachedTabs[tab.id] != window) {
      setState(() => _tabs.remove(tab));
      return;
    }
    if (url == null || url.isEmpty) {
      window.addressFocus.requestFocus();
    } else {
      await _navigate(url, detachedTab: tab, allowLocalHtml: allowLocalHtml);
    }
  }

  Future<void> _openWebLink(
    String url, {
    required bool background,
    int? sourceId,
    bool useBrowser = false,
  }) async {
    if (_pageOrigin(url) == null) return;
    final origin = sourceId ?? _active;
    final window = _detachedTabs[origin];
    if (widget.downloads != null) {
      final uri = Uri.parse(url);
      final filename = useBrowser || (Platform.isWindows && isLocalBrowserDownload(uri))
          ? null
          : downloadLinkFilename(uri);
      if (filename != null) {
        await _queueBrowserDownload(origin, url, filename);
        return;
      }
      if (Platform.isWindows && sourceId != null) {
        // CEF can identify an attachment after following redirects. Keep the
        // pending browser off the tab strip until a document actually loads.
        final id = _nextId++;
        _pendingWebLinks[id] = (
          url: url,
          sourceId: sourceId,
          background: background,
          timeout: Timer(const Duration(seconds: 30), () {
            unawaited(_revealPendingWebLink(id));
          }),
        );
        await _send('navigate', id, url, 'link_background');
        return;
      }
    }
    if (window != null) {
      await _newDetachedWebTab(window, url: url, background: background);
      return;
    }
    if (!background) {
      _newTab(openHome: false);
      await _navigate(url);
      return;
    }
    final tab = _BrowserTab(_nextId++)
      ..requestedPage = true
      ..pendingUrl = url
      ..navigation = 1;
    setState(() => _tabs.add(tab));
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || !_tabs.contains(tab) || tab.navigation != 1) return;
    await _send('navigate', tab.id, url, 'link_background');
  }

  Future<void> _revealPendingWebLink(int id) async {
    final link = _pendingWebLinks.remove(id);
    if (link == null) return;
    link.timeout.cancel();
    if (!mounted) return;
    final tab = _BrowserTab(id)
      ..requestedPage = true
      ..pendingUrl = link.url
      ..navigation = 1;
    _tabs.add(tab);
    if (_detachedTabs[link.sourceId] case final window?) {
      await _assignTabToWindow(
        id,
        window,
        activate: !link.background && _isSelectedTab(link.sourceId),
      );
      if (_detachedTabs.containsKey(id)) return;
    }
    if (!mounted) return;
    if (!link.background && _isSelectedTab(link.sourceId)) {
      _select(id);
    } else {
      setState(() {});
    }
  }

  bool get _supportsBrowserExtensions =>
      (Platform.isWindows || Platform.isLinux) && !widget.privateBrowser;

  void _openSettings({_DetachedBrowserWindow? window}) {
    _addressFocus.unfocus();
    _settingsOpen = true;
    _openTabInWindow(_settingsTab, window);
  }

  void _openPasswords({String? site, _DetachedBrowserWindow? window}) {
    _addressFocus.unfocus();
    _passwordPageSite = site;
    _passwordPageRequest++;
    _openSettings(window: window);
  }

  final _dismissedLogins = <(String, String)>{};
  final _offeringLoginSave = <int>{};

  Future<void> _offerLoginSave(
    int id,
    String site,
    String username,
    String password,
  ) async {
    final user = username.trim();
    if (_offeringLoginSave.contains(id) ||
        site.isEmpty ||
        password.isEmpty ||
        utf8.encode(password).length > 2560 ||
        !_isSelectedTab(id)) {
      return;
    }
    final account = user.length > 513 ? user.substring(0, 513) : user;
    final key = (site, account);
    if (_dismissedLogins.contains(key)) return;
    _offeringLoginSave.add(id);
    try {
      final existing = await loadBrowserLogins();
      if (!mounted ||
          !_isSelectedTab(id) ||
          existing.any(
            (login) => login.site == site && login.username == account,
          )) {
        return;
      }
      final save = await _showTabDialog<bool>(
        tabId: id,
        builder: (context) => WindowAlertDialog(
          title: const Text('保存此站点的密码？'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(site, style: const TextStyle(fontWeight: FontWeight.w600)),
              if (account.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text('账号：$account'),
                ),
              const SizedBox(height: 10),
              const Text('密码只保存在本机的 Windows 凭据管理器中，可在“设置 → 密码管理”里查看或删除。'),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('不保存'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      if (save != true) {
        if (save == false) _dismissedLogins.add(key);
        return;
      }
      await saveBrowserLogin(site: site, username: account, password: password);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已保存密码，可在“设置 → 密码管理”中查看')));
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法保存密码，请到“设置 → 密码管理”手动添加')),
        );
      }
    } on MissingPluginException {
      // Older builds have no credential store; keep the page working.
    } finally {
      _offeringLoginSave.remove(id);
    }
  }

  bool _clearingBrowsingData = false;

  Future<void> _clearBrowsingData() async {
    if (_clearingBrowsingData) return;
    _clearingBrowsingData = true;
    try {
      var history = true;
      var cookies = false;
      var cache = false;
      var hours = 0;
      final action = await _showTabDialog<String>(
        tabId: _settingsTab,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, update) => WindowAlertDialog(
            title: const Text('删除浏览数据'),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('浏览历史'),
                      value: history,
                      onChanged: (value) => update(() => history = value!),
                    ),
                    if (history)
                      InputDecorator(
                        decoration: const InputDecoration(
                          labelText: '历史记录时间范围',
                        ),
                        child: DropdownButtonHideUnderline(
                          child: DropdownButton<int>(
                            value: hours,
                            isExpanded: true,
                            items: const [
                              DropdownMenuItem(value: 1, child: Text('最近 1 小时')),
                              DropdownMenuItem(value: 24, child: Text('最近 24 小时')),
                              DropdownMenuItem(value: 168, child: Text('最近 7 天')),
                              DropdownMenuItem(value: 0, child: Text('全部时间')),
                            ],
                            onChanged: (value) => update(() => hours = value!),
                          ),
                        ),
                      ),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Cookie'),
                      subtitle: const Text('清除全部 Cookie，可能会退出网站登录'),
                      value: cookies,
                      onChanged: (value) => update(() => cookies = value!),
                    ),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('网页缓存'),
                      subtitle: const Text('清除全部网页 HTTP 缓存'),
                      value: cache,
                      onChanged: (value) => update(() => cache = value!),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, 'site'),
                child: const Text('指定网站'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: history || cookies || cache
                    ? () => Navigator.pop(dialogContext, 'all')
                    : null,
                child: const Text('删除数据'),
              ),
            ],
          ),
        ),
      );
      if (!mounted || action == null) return;
      if (action == 'site') {
        await _openSiteData(clearOnly: true);
        return;
      }
      final failed = <String>[];
      if (history) {
        try {
          await _history.clear(range: hours == 0 ? null : Duration(hours: hours));
        } on FileSystemException {
          failed.add('浏览历史');
        }
      }
      for (final (selected, type, label) in [
        (cookies, 'cookies', 'Cookie'),
        (cache, 'cache', '网页缓存'),
      ]) {
        if (!selected || !mounted) continue;
        try {
          await _channel.invokeMethod<void>('clearBrowsingData', {
            'id': _settingsTab,
            'type': type,
          });
        } on PlatformException {
          failed.add(label);
        } on MissingPluginException {
          failed.add(label);
        }
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            failed.isEmpty ? '已删除所选浏览数据' : '未能清除：${failed.join('、')}',
          ),
        ),
      );
    } finally {
      _clearingBrowsingData = false;
    }
  }

  Future<void> _openCurrentSitePanel(_BrowserTab tab) async {
    final origin = siteDataOrigin(tab.url);
    if (origin == null || !_openSitePanels.add(tab.id)) return;
    bool? openAdvanced;
    try {
      String? connection;
      try {
        connection = await _channel.invokeMethod<String>('openCurrentSitePanel', {
          'id': tab.id,
          'origin': origin.origin,
        });
      } on PlatformException {
        // Display the unknown connection state when the backend is unavailable.
      } on MissingPluginException {
        // The local dialog can still display the current website address.
      }
      if (!mounted || !_isSelectedTab(tab.id) || siteDataOrigin(tab.url) != origin) return;
      openAdvanced = await _showTabDialog<bool>(
        tabId: tab.id,
        hideNativePage: !Platform.isWindows && _detachedTabs.containsKey(tab.id),
        snapshotOnFallback: false,
        onFallback: Platform.isWindows
            ? () => _send('parkCurrentSitePanel', tab.id)
            : null,
        builder: (dialogContext) => BrowserSiteDataDialog(
          channel: _channel,
          tabId: tab.id,
          visitedUrls: const [],
          currentOrigin: origin,
          connection: connection,
          onOpenAdvanced: () => Navigator.pop(dialogContext, true),
        ),
      );
    } finally {
      if (mounted) await _send('closeCurrentSitePanel', tab.id);
      _openSitePanels.remove(tab.id);
    }
    if (mounted && openAdvanced == true) {
      _openSettings(window: _detachedTabs[tab.id]);
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) await _openPrivacyPage(BrowserPrivacyPage.siteSettings);
    }
  }

  Future<void> _openSiteData({bool clearOnly = false}) => _showTabDialog<void>(
    tabId: _settingsTab,
    builder: (_) => BrowserSiteDataDialog(
      channel: _channel,
      tabId: _settingsTab,
      clearOnly: clearOnly,
      visitedUrls: [
        for (final visit in _history.visits) visit.url,
        for (final tab in _tabs) tab.url,
      ],
    ),
  );

  Future<void> _openPrivacyPage(BrowserPrivacyPage page) async {
    switch (page) {
      case BrowserPrivacyPage.clearBrowsingData:
        await _clearBrowsingData();
      case BrowserPrivacyPage.siteSettings:
        await _openSiteData();
      case BrowserPrivacyPage.thirdPartyCookies:
      case BrowserPrivacyPage.security:
        await _showTabDialog<void>(
          tabId: _settingsTab,
          builder: (_) => BrowserPrivacySettingsDialog(
            channel: _channel,
            tabId: _settingsTab,
            cookies: page == BrowserPrivacyPage.thirdPartyCookies,
          ),
        );
      case BrowserPrivacyPage.privacyGuide:
        final next = await _showTabDialog<BrowserPrivacyPage>(
          tabId: _settingsTab,
          builder: (dialogContext) {
            const title = Text('隐私保护指南');
            final options = [
              for (final (label, description, destination) in const [
                ('清理浏览数据', '按需删除历史、Cookie 和网页缓存', BrowserPrivacyPage.clearBrowsingData),
                ('检查跨站 Cookie', '查看拦截状态和网站例外', BrowserPrivacyPage.thirdPartyCookies),
                ('检查安全连接', '查看 HTTPS 优先设置', BrowserPrivacyPage.security),
                ('检查网站权限', '查看哪些权限适用于特定网站', BrowserPrivacyPage.siteSettings),
              ])
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(dialogContext, destination),
                  child: ListTile(title: Text(label), subtitle: Text(description)),
                ),
            ];
            return FloatingDialogFrame(
              title: title,
              constraints: const BoxConstraints.tightFor(width: 420),
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: options,
                ),
              ),
            );
          },
        );
        if (mounted && next != null) await _openPrivacyPage(next);
    }
  }

  void _restoreClosedTab({_DetachedBrowserWindow? window}) {
    if (_closedTabs.isEmpty) return;
    final closed = _closedTabs.removeLast();
    if (window != null) {
      unawaited(_newDetachedWebTab(window, url: closed.url, title: closed.title, allowLocalHtml: true));
      return;
    }
    final tab = _BrowserTab(_nextId++)..title = closed.title;
    _tabs.add(tab);
    _select(tab.id);
    _addressFocus.unfocus();
    unawaited(_navigate(closed.url, allowLocalHtml: true));
  }

  void _togglePinned(_BrowserTab tab) {
    _clearTabPreview();
    setState(() {
      tab.pinned = !tab.pinned;
      if (_detachedTabs[tab.id] case final window?) {
        window.tabs.remove(tab.id);
        window.tabs.insert(window.tabs.where(_isPinned).length, tab.id);
      } else {
        _tabs.remove(tab);
        _tabs.insert(_pinnedTabCount, tab);
      }
    });
    _revealActiveTab();
  }

  bool _isPinned(int id) => _tabs.any((tab) => tab.id == id && tab.pinned);

  void _cloneTab(int id, {_DetachedBrowserWindow? window}) {
    final index = _tabs.indexWhere((tab) => tab.id == id);
    if (index < 0) return;
    final source = _tabs[index];
    final url = source.pendingUrl ?? source.url;
    if (window != null) {
      unawaited(_newDetachedWebTab(window, url: url, allowLocalHtml: true));
      return;
    }
    final clone = _BrowserTab(_nextId++);
    _tabs.insert(source.pinned ? _pinnedTabCount : index + 1, clone);
    _select(clone.id);
    if (url.isEmpty) {
      _addressFocus.requestFocus();
    } else {
      unawaited(_navigate(url, allowLocalHtml: true));
    }
  }

  List<int> get _visibleTabIds => <int>[
    for (final tab in _tabs) tab.id,
    if (_downloadsOpen) _downloads,
    if (_videoTab != null) _playerTab,
    if (_castRemoteOpen) _castRemoteTab,
    if (_historyOpen) _historyTab,
    if (_bookmarksOpen) _bookmarksTab,
    if (_settingsOpen) _settingsTab,
  ].where((id) => !_detachedTabs.containsKey(id)).toList();

  void _closeTabGroup(int keep, Iterable<int> ids, {_DetachedBrowserWindow? window}) {
    final visible = window?.tabs ?? _visibleTabIds;
    if (!visible.contains(keep)) return;
    final closing = ids
        .where((id) => visible.contains(id) && !_isPinned(id))
        .toList();
    if (closing.contains(window?.active ?? _active)) _openTabInWindow(keep, window);
    for (final id in closing) {
      _close(id);
    }
  }

  int get _tabCount => _visibleTabIds.length;

  void _close(int id, {bool showPage = true, bool detached = false}) {
    if ((!detached && _isPinned(id)) || (_droppingTab && _draggedTab?.id == id)) return;
    if (_detachedTabs.containsKey(id)) {
      unawaited(_closeDetachedTab(id));
      return;
    }
    _clearTabPreview();
    if (!detached && _tabCount == 1) {
      if (_browserFileDownloads.containsKey(id)) {
        _newTab(openHome: false);
      } else {
        unawaited(_send('exit', id));
        return;
      }
    }
    _tabNavigators[id]?.currentState?.popUntil((route) => route.isFirst);
    if (id != _downloads) {
      _tabNavigators.remove(id);
      _tabThumbnailKeys.remove(id);
      _tabThumbnails.remove(id);
    }
    int? previousWebTab;
    if (id == _downloads) {
      previousWebTab = _navigation.closeDownloads(_attachedWebTabs.map((tab) => tab.id));
    } else if (id == _playerTab) {
      _videoOpenRequest = null;
      _videoTab?.hide();
      _videoTab?.dispose();
      _videoTab = null;
      _videoRecording = null;
      _videoFullscreenPoll?.cancel();
      _videoEndPoll?.cancel();
      _videoRecordPoll?.cancel();
      _videoPlaylist = null;
      _playlistScan = null;
      _historyForPlaylistFile = null;
      _videoFullscreenFlags = 0;
      _retryVideo = null;
    } else if (id == _castRemoteTab) {
      CastManager.instance.session?.savePlaybackProgress();
      _castRemoteOpen = false;
    } else if (id == _settingsTab) {
      _settingsOpen = false;
      _passwordPageRequest = 0;
      _passwordPageSite = null;
    } else if (id == _bookmarksTab) {
      _bookmarksOpen = false;
      _bookmarkQuery = '';
      _bookmarkSearch.clear();
    } else if (id == _historyTab) {
      _historySearch.clear();
      setState(() => _historyOpen = false);
    } else {
      final tab = _tabs.where((tab) => tab.id == id).firstOrNull;
      if (tab != null) {
        final url = tab.pendingUrl ?? tab.url;
        if (_pageOrigin(url) != null || browserLocalHtmlAddress(url) != null) {
          _closedTabs.add((url: url, title: tab.title));
          if (_closedTabs.length > 32) _closedTabs.removeAt(0);
        }
        if (_castPanel?.$1 == id) {
          _castPanel = null;
          unawaited(_castDiscovery?.cancel());
          _castDiscovery = null;
        }
        _tabs.remove(tab);
      }
      _mobilePreviews.remove(id);
      _mobilePreviewBounds.remove(id);
      _mobilePreviewOptions.remove(id);
      if (_browserFileDownloads.containsKey(id)) {
        // CEF stops reporting progress when the originating browser is destroyed.
        _closedDownloadingTabs.add(id);
      } else {
        unawaited(_send('close', id));
      }
    }
    if (_active == id) {
      _select(
        previousWebTab ??
            (id == _playerTab && _visibleTabIds.contains(_downloads)
                ? _downloads
                : _attachedWebTabs.lastOrNull?.id ?? _visibleTabIds.first),
        showPage: showPage,
      );
    } else {
      setState(() {});
    }
  }

  Future<void> _promptForReceivedPartial(List<String> paths) async {
    final binding = WidgetsBinding.instance;
    if (!mounted ||
        paths.length != 1 ||
        !_quickTransfer.visible ||
        binding.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    // The peer's final acknowledgement can arrive after the receipt frame.
    // Schedule a frame even if the transfer UI is already idle.
    await binding.endOfFrame;
    if (mounted &&
        _quickTransfer.visible &&
        _quickTransfer.stage == QuickTransferStage.received &&
        identical(paths, _quickTransfer.receivedPartials) &&
        binding.lifecycleState == AppLifecycleState.resumed) {
      _showPartial(paths.single);
    }
  }

  void _showPartial(String path) => unawaited(_showPartials([path]));

  Future<void> _showPartials(
    Iterable<String> paths, {
    _DetachedBrowserWindow? window,
  }) async {
    final open = widget.onOpenPartial;
    if (!mounted || widget.downloads == null || open == null) return;
    final files = paths.where((p) => p.toLowerCase().endsWith('.clear-part')).toSet();
    if (files.isEmpty) return;
    if (window != null && _detachedTabs[_downloads] != window) {
      _downloadsMounted = true;
      await _assignTabToWindow(_downloads, window);
      if (!mounted) return;
      if (_detachedTabs[_downloads] != window) _openDownloads();
    } else {
      _openDownloads(window: window);
    }
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    for (final path in files) {
      open(path);
    }
  }

  void _openDownloads({_DetachedBrowserWindow? window}) {
    if (widget.downloads == null) {
      unawaited(_send('showDownloads', _active));
      return;
    }
    _downloadsMounted = true;
    _openTabInWindow(_downloads, window);
  }

  Future<void> _navigate(
    String input, {
    bool startupHome = false,
    bool allowLocalHtml = false,
    Uri? droppedPdf,
    _BrowserTab? detachedTab,
  }) async {
    final value = input.trim();
    if (value.isEmpty) return;
    _startupHome = null;
    final explicit = Uri.tryParse(value);
    if (explicit != null &&
        explicit.scheme == 'chrome' &&
        explicit.host == 'password-manager' &&
        explicit.userInfo.isEmpty &&
        !explicit.hasPort) {
      _openPasswords(window: _detachedTabs[detachedTab?.id]);
      return;
    }
    final tab = detachedTab ?? _current;
    if (tab == null) return;
    const viewSourcePrefix = 'view-source:';
    final source = value.startsWith(viewSourcePrefix)
        ? browserWebAddress(value.substring(viewSourcePrefix.length))
        : null;
    final viewSource = source != null;
    final extensions = _supportsBrowserExtensions
        ? browserExtensionsPage(value)
        : null;
    final uri = droppedPdf ?? extensions ?? resolveBrowserInput(value);
    final localHtml = droppedPdf == null && uri?.scheme == 'file';
    if (uri == null || (localHtml && (!allowLocalHtml || !Platform.isWindows))) {
      _showBrowserMessage(tab, '请使用本机磁盘上 .html 或 .htm 文件的完整路径。');
      return;
    }
    final target = viewSource ? '$viewSourcePrefix$source' : uri.toString();
    final navigation = ++tab.navigation;
    setState(() {
      tab.requestedPage = true;
      tab.pendingUrl = target;
      tab.connectionFailure = null;
      tab.pageClosed = false;
      tab.resetTranslation();
      tab.loadingProgress = null;
      _error = null;
      if (tab == _current) _address.text = target;
      if (_detachedTabs[tab.id] case final window? when window.active == tab.id) {
        window.address.text = target;
      }
    });
    _addressFocus.unfocus();
    _detachedTabs[tab.id]?.addressFocus.unfocus();
    if (!_startupBrowserReady) await WidgetsBinding.instance.endOfFrame;
    if (!mounted || !_tabs.contains(tab) || tab.navigation != navigation) {
      return;
    }
    final attachment = uri.scheme == 'file' ||
            (Platform.isWindows && isLocalBrowserDownload(uri))
        ? null
        : downloadLinkFilename(uri);
    if (attachment != null &&
        !viewSource &&
        widget.downloads != null &&
        await isDirectAttachment(uri)) {
      if (!mounted || !_tabs.contains(tab) || tab.navigation != navigation) {
        return;
      }
      setState(() => tab.pendingUrl = null);
      await _queueBrowserDownload(tab.id, uri.toString(), attachment);
      return;
    }
    if (!mounted || !_tabs.contains(tab) || tab.navigation != navigation) {
      return;
    }
    if (_current != tab && !_detachedTabs.containsKey(tab.id)) {
      setState(() => tab.pendingUrl = null);
      return;
    }
    await _send(
      'navigate',
      tab.id,
      target,
      localHtml ? 'local_html' : startupHome ? 'startup_home' : null,
    );
    if (mounted &&
        _current == tab &&
        tab.navigation == navigation &&
        _error != null) {
      setState(() => tab.pendingUrl = null);
    }
  }

  Widget _tool(BrowserCommand command, VoidCallback? action) =>
      BrowserActionButton(command: command, onPressed: action, compact: true);

  Widget _downloadsButton(_DetachedBrowserWindow? window) {
    void open() => _openDownloads(window: window);
    final count = widget.downloadTaskCount;
    if (count == null) return _tool(BrowserCommand.downloads, open);
    return ValueListenableBuilder<int>(
      valueListenable: count,
      builder: (context, count, _) => BrowserActionButton(
        command: BrowserCommand.downloads,
        onPressed: open,
        compact: true,
        badgeCount: count,
      ),
    );
  }

  Future<void> _runBrowserTool(
    String method, {
    Map<String, int> parameters = const {},
    _DetachedBrowserWindow? window,
  }) async {
    final tab = _webTabIn(window);
    if (tab == null || tab.url.isEmpty) return;
    try {
      await _channel.invokeMethod<void>(method, {'id': tab.id, ...parameters});
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法切换开发者工具或手机预览')));
      }
    } on MissingPluginException {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('当前版本不支持开发者工具或手机预览')));
      }
    }
  }

  Widget _devToolsSplitterInput(bool horizontal, Widget child) {
    if (!Platform.isLinux) return IgnorePointer(child: child);
    void resize(DragUpdateDetails event) {
      final position = horizontal
          ? event.globalPosition.dy
          : event.globalPosition.dx;
      unawaited(
        _runBrowserTool('devtoolsResize', parameters: {
          'position': position.round(),
        }),
      );
    }

    return MouseRegion(
      cursor: horizontal
          ? SystemMouseCursors.resizeUpDown
          : SystemMouseCursors.resizeLeftRight,
      onEnter: (_) => setState(() => _linuxDevToolsSplitterHovered = true),
      onExit: (_) => setState(() => _linuxDevToolsSplitterHovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: horizontal ? null : resize,
        onVerticalDragUpdate: horizontal ? resize : null,
        child: child,
      ),
    );
  }

  void _showBrowserMessage(_BrowserTab tab, String message) {
    if (!mounted || !_isSelectedTab(tab.id)) return;
    final chrome = _detachedTabs[tab.id]?.chromeContext ?? context;
    if (!chrome.mounted) return;
    ScaffoldMessenger.maybeOf(chrome)?.showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  void _setTranslationComparison(_BrowserTab tab, bool enabled) {
    if (tab.canCompareTranslation == enabled) return;
    tab.canCompareTranslation = enabled;
    unawaited(_channel.invokeMethod<void>('setTranslationComparison', {
      'id': tab.id,
      'enabled': enabled,
      'url': _localTranslationUrl(tab.url),
    }).catchError((Object _) {
      // The native tab can close or move while a translation batch completes.
    }));
  }

  Future<void> _showTranslationComparison(_BrowserTab tab) async {
    final token = tab.translation;
    if (!Platform.isWindows || token == null || !tab.canCompareTranslation) return;
    bool isCurrent() =>
        mounted && _tabs.contains(tab) && _isSelectedTab(tab.id) &&
        tab.translation == token && tab.canCompareTranslation;
    if (!isCurrent()) return;
    PageTranslationComparison? comparison;
    try {
      comparison = await _pageTranslation.compareParagraph(tab.id, token);
    } on Exception {
      // The target may disappear when the document updates or navigates.
    }
    if (!isCurrent()) return;
    if (comparison == null) {
      _showBrowserMessage(tab, '请在已翻译的段落上右键查看原文。');
      return;
    }
    final content = comparison;
    await _showTabDialog<void>(
      tabId: tab.id,
      builder: (_) => PageTranslationComparisonDialog(comparison: content),
    );
  }

  String _localTranslationUrl(String url) => url.split('#').first;

  String? _translationHost(_BrowserTab? tab) =>
      tab == null ? null : pageTranslationHost(tab.pendingUrl ?? tab.url);

  void _setAutoTranslateHost(_BrowserTab tab, String host, bool enabled) {
    if (_autoTranslateHosts.contains(host) == enabled) return;
    setState(() {
      _autoTranslateHosts = {..._autoTranslateHosts};
      if (enabled) {
        _autoTranslateHosts.add(host);
      } else {
        _autoTranslateHosts.remove(host);
      }
    });
    if (widget.privateBrowser) return;
    try {
      BrowserPreferences.setAutoTranslateHost(_preferencesFile, host, enabled);
    } on FileSystemException {
      _showBrowserMessage(tab, '无法保存此域名的翻译设置，请重试。');
    }
  }

  Future<void> _requestPageTranslation(_BrowserTab tab) async {
    if (!_canTranslate(tab) || tab.translating != null) return;
    if (Platform.isWindows && tab.translation == null) {
      final host = _translationHost(tab)!;
      _setAutoTranslateHost(tab, host, true);
      tab.requestedTranslationHost = host;
      if (tab.pendingUrl != null) {
        _showBrowserMessage(tab, '已开启此域名自动翻译，网页内容出现后开始翻译。');
        return;
      }
    }
    await _translatePage(tab);
  }

  void _refreshPageTranslation(_BrowserTab? tab) {
    if (!Platform.isWindows ||
        tab == null ||
        !_isSelectedTab(tab.id) ||
        !_canTranslate(tab) ||
        tab.pendingUrl != null ||
        tab.translating != null) {
      return;
    }
    if (tab.translation != null) {
      _watchTranslatedTab(tab);
      return;
    }
    if (tab.autoTranslationAttempted) return;
    final host = _translationHost(tab);
    if (tab.requestedTranslationHost != null &&
        tab.requestedTranslationHost == host) {
      unawaited(_translatePage(tab));
      return;
    }
    tab.requestedTranslationHost = null;
    if (_autoTranslateHosts.contains(host)) {
      unawaited(_checkAutomaticTranslationLanguage(tab));
    }
  }

  Future<void> _checkAutomaticTranslationLanguage(_BrowserTab tab) async {
    final now = DateTime.now();
    final lastCheck = tab.translationLanguageCheckedAt;
    if (tab.translationLanguageCheck != null ||
        (lastCheck != null && now.difference(lastCheck) < const Duration(seconds: 1))) {
      return;
    }
    final check = Object();
    final url = _localTranslationUrl(tab.url);
    final host = _translationHost(tab);
    tab.translationLanguageCheck = check;
    tab.translationLanguageCheckedAt = now;
    bool isCurrent() =>
        mounted &&
        _tabs.contains(tab) &&
        _isSelectedTab(tab.id) &&
        tab.translationLanguageCheck == check &&
        tab.pendingUrl == null &&
        _localTranslationUrl(tab.url) == url &&
        _autoTranslateHosts.contains(host) &&
        _canTranslate(tab) &&
        !tab.autoTranslationAttempted;
    try {
      final language = await _pageTranslation.detectLocalLanguage(
        tab.id,
        url,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      if (language == 'english') {
        unawaited(_translatePage(tab, automatic: true));
      } else if (language == 'other') {
        tab.autoTranslationAttempted = true;
      }
    } on Exception {
      // The next tab refresh can sample the document once its renderer is ready.
    } finally {
      if (tab.translationLanguageCheck == check) {
        tab.translationLanguageCheck = null;
      }
    }
  }

  void _watchTranslatedTab(_BrowserTab? tab) {
    if (!Platform.isWindows ||
        tab == null ||
        !tab.watchTranslation ||
        tab.translating != null ||
        !_canTranslate(tab)) {
      return;
    }
    final token = tab.translation;
    if (token == null || _translationWatches[tab] == token) return;
    _translationWatches[tab] = token;
    unawaited(_translatePageChanges(tab, token));
  }

  Future<void> _translatePageChanges(_BrowserTab tab, String token) async {
    final navigation = tab.navigation;
    bool hasSession() =>
        mounted &&
        _tabs.contains(tab) &&
        tab.navigation == navigation &&
        tab.translation == token &&
        tab.watchTranslation &&
        tab.translating == null &&
        tab.requestedPage &&
        !tab.pageClosed &&
        tab.connectionFailure == null;
    try {
      while (hasSession() && _isSelectedTab(tab.id)) {
        final ready = await _pageTranslation.waitForLocalChange(tab.id, token);
        if (!hasSession()) return;
        if (ready == null) {
          tab.watchTranslation = false;
          return;
        }
        if (!ready || !_isSelectedTab(tab.id)) continue;
        final watching = await _pageTranslation.translateLocally(
          tab.id,
          token,
          resume: true,
          translateBatch: (batch) => _bergamotTranslation.translate(
            batch,
            isCurrent: hasSession,
            onDownload: () {
              if (hasSession()) {
                _showBrowserMessage(tab, '首次使用，正在下载离线英译中模型…');
              }
            },
          ),
          onApplied: () {
            if (hasSession()) _setTranslationComparison(tab, true);
          },
          isCurrent: hasSession,
          hasPage: hasSession,
        );
        if (!watching && hasSession()) tab.watchTranslation = false;
      }
    } on Exception {
      // The selected-tab refresh can retry a wait interrupted by a view change.
    } finally {
      if (_translationWatches[tab] == token) _translationWatches.remove(tab);
    }
  }

  Future<void> _translatePage(_BrowserTab tab, {bool automatic = false}) async {
    final local = Platform.isWindows;
    String pageUrl() => local ? _localTranslationUrl(tab.url) : tab.url;
    final url = pageUrl();
    final navigation = tab.navigation;
    final original = tab.translation;
    final previous = _translationOptions;
    final options = original == null && !local
        ? await _showTabDialog<PageTranslationOptions>(
            tabId: tab.id,
            builder: (_) => PageTranslationDialog(previous: previous),
          )
        : null;
    bool hasPage() =>
        mounted &&
        _tabs.contains(tab) &&
        tab.navigation == navigation &&
        pageUrl() == url &&
        tab.pendingUrl == null &&
        _canTranslate(tab);
    if (!hasPage() ||
        tab.translating != null ||
        (original == null && !local && options == null)) {
      return;
    }
    if (options != null) _translationOptions = options;

    final random = Random.secure();
    final token = List.generate(
      4,
      (_) => random.nextInt(1 << 30).toRadixString(16),
    ).join('-');
    setState(() {
      tab.translating = token;
      if (local) tab.autoTranslationAttempted = true;
    });
    bool hasOperation() => hasPage() && tab.translating == token;
    bool isCurrent() => hasOperation() && !tab.stoppingTranslation;

    void showMessage(String message) {
      if (isCurrent()) _showBrowserMessage(tab, message);
    }

    try {
      if (original != null) {
        await _pageTranslation.restore(tab.id, original);
        if (isCurrent()) {
          setState(() {
            tab.translation = null;
            tab.watchTranslation = false;
          });
          if (local) _setTranslationComparison(tab, false);
        }
      } else if (local) {
        final watching = await _pageTranslation.translateLocally(
          tab.id,
          token,
          expectedUrl: url,
          translateBatch: (batch) => _bergamotTranslation.translate(
            batch,
            isCurrent: isCurrent,
            onDownload: () => showMessage('首次使用，正在下载离线英译中模型…'),
          ),
          onApplied: () {
            if (hasOperation()) {
              if (tab.translation != token) setState(() => tab.translation = token);
              _setTranslationComparison(tab, true);
            }
          },
          isCurrent: isCurrent,
          hasPage: hasOperation,
        );
        if (watching && isCurrent()) {
          setState(() {
            tab.translation = token;
            tab.watchTranslation = true;
          });
        }
        if (!automatic && tab.translation != token) {
          showMessage('当前页面没有需要替换的文字。');
        }
      } else {
        final texts = await _pageTranslation.collect(tab.id, token);
        if (!isCurrent()) return;
        final translations = await _pageTranslation.translate(
          texts,
          options!,
          isCurrent: isCurrent,
        );
        if (!isCurrent()) return;
        final changed = await _pageTranslation.apply(tab.id, token, translations);
        if (!isCurrent()) return;
        if (changed) {
          setState(() => tab.translation = token);
        } else {
          showMessage('当前页面没有需要替换的文字。');
        }
      }
    } on PageTranslationDocumentUnavailable catch (error) {
      if (local && original == null && isCurrent() && tab.loading) {
        tab.autoTranslationAttempted = false;
        tab.translationLanguageCheckedAt = null;
      } else {
        showMessage(error.message);
      }
    } on PageTranslationException catch (error) {
      if (!automatic) showMessage(error.message);
    } on SocketException {
      showMessage(
        local ? '无法读取离线翻译模型。' : '无法连接翻译服务，请检查地址和网络。',
      );
    } on TimeoutException {
      showMessage('翻译超时，请重试。');
    } on Exception {
      showMessage('翻译失败，请重试。');
    } finally {
      if (mounted && tab.translating == token) {
        setState(() {
          tab.translating = null;
          tab.stoppingTranslation = false;
          if (tab.autoTranslationAttempted) tab.requestedTranslationHost = null;
        });
        _watchTranslatedTab(tab);
      }
    }
  }

  bool _canTranslate(_BrowserTab tab) =>
      tab.requestedPage &&
      !tab.pageClosed &&
      tab.connectionFailure == null &&
      (Platform.isWindows
          ? _translationHost(tab) != null
          : !tab.loading && tab.pendingUrl == null && _pageOrigin(tab.url) != null);

  List<Widget> _titleBarTools(
    BuildContext context, {
    _DetachedBrowserWindow? window,
  }) {
    // Internal pages have a tab navigator and an ID, but no web tab.
    final active = window?.active ?? _active;
    final width = MediaQuery.sizeOf(context).width < 640 ? 32.0 : 36.0;
    return [
      for (final tool in [
        if (Platform.isWindows) _casting.button(active),
        _downloadsButton(window),
        _quickTransferButton(),
        if (_showsVideoPlaybackRecords)
          IconButton(
            tooltip: '播放记录',
            visualDensity: VisualDensity.compact,
            color: _ink,
            onPressed: () => unawaited(_openVideoPlaybackRecords(active)),
            icon: const Icon(Icons.history, size: 20),
          ),
        _buildBrowserMenu(window: window),
      ])
        SizedBox(width: width, height: 32, child: tool),
    ];
  }

  Widget _buildBrowserToolbar(
    BuildContext context,
    _BrowserTab tab, {
    _DetachedBrowserWindow? window,
  }) {
    final address = window?.address ?? _address;
    final rightInset = ((MediaQuery.sizeOf(context).width - 500) * .3)
        .clamp(8.0, 256.0);
    final canStopTranslation = Platform.isWindows &&
        tab.translating != null &&
        !tab.stoppingTranslation &&
        (tab.translation == null || tab.translation == tab.translating);
    return Stack(
      children: [
        Container(
          height: 46,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            color: BrowserChrome.surface,
            border: _bookmarksBarVisible
                ? null
                : const Border(
                    bottom: BorderSide(color: BrowserChrome.outline),
                  ),
          ),
          child: Row(
            children: [
              _tool(
                BrowserCommand.back,
                tab.back ? () => _send('back', tab.id) : null,
              ),
              _tool(
                BrowserCommand.forward,
                tab.forward ? () => _send('forward', tab.id) : null,
              ),
              _tool(
                BrowserCommand.reload,
                tab.url.isEmpty ? null : () => _reloadWebTab(tab),
              ),
              _tool(BrowserCommand.home, () {
                if (_preferences.homeUrl case final url?) {
                  unawaited(
                    _navigate(url, detachedTab: window == null ? null : tab),
                  );
                  return;
                }
                if (_browserFileDownloads.containsKey(tab.id)) {
                  _newTab(openHome: false, window: window);
                  if (!_isPinned(tab.id)) _close(tab.id);
                  return;
                }
                address.clear();
                setState(() {
                  tab.url = '';
                  tab.lastVisit = null;
                  tab.requestedPage = false;
                  tab.pendingUrl = null;
                  tab.loading = false;
                  tab.connectionFailure = null;
                  tab.loadingProgress = null;
                  tab.navigation++;
                  tab.resetTranslation();
                  tab.faviconData = null;
                  tab.attemptedIconOrigin = null;
                  tab.fallbackIcon = null;
                  tab.favicon = null;
                  tab.title = '新标签页';
                  tab.back = false;
                  tab.forward = false;
                  _mobilePreviews.remove(tab.id);
                  _mobilePreviewBounds.remove(tab.id);
                  _mobilePreviewOptions.remove(tab.id);
                  _error = null;
                });
                unawaited(_send('close', tab.id));
              }),
              // Center the address field when there is room for the four
              // navigation buttons on the left, keeping small windows usable.
              SizedBox(width: (rightInset - 4 * 32).clamp(8.0, 128.0)),
              Expanded(
                child: SizedBox(
                  height: 32,
                  child: BrowserAddressField(
                    controller: address,
                    focusNode: window?.addressFocus ?? _addressFocus,
                    onSubmitted: (value) => unawaited(
                      _navigate(
                        value,
                        allowLocalHtml: true,
                        detachedTab: window == null ? null : tab,
                      ),
                    ),
                    compact: true,
                    trailingWidth: 68,
                    trailing: Row(
                      children: [
                        Expanded(
                          child: IconButton(
                            tooltip: canStopTranslation
                                ? '停止翻译'
                                : tab.stoppingTranslation
                                ? '正在停止翻译'
                                : tab.translating != null
                                ? '正在处理翻译'
                                : tab.translation == null
                                ? '翻译此页'
                                : '显示原文',
                            padding: EdgeInsets.zero,
                            color: tab.translation == null
                                ? _ink
                                : BrowserChrome.accent,
                            icon: canStopTranslation
                                ? const Icon(Icons.stop_circle_outlined, size: 17)
                                : tab.translating == null
                                ? const Icon(Icons.translate, size: 17)
                                : const SizedBox.square(
                                    dimension: 15,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  ),
                            onPressed: canStopTranslation
                                ? () => setState(() => tab.stoppingTranslation = true)
                                : _canTranslate(tab) && tab.translating == null
                                ? () => unawaited(_requestPageTranslation(tab))
                                : null,
                          ),
                        ),
                        Expanded(
                          child: IconButton(
                            padding: EdgeInsets.zero,
                            color: _ink,
                            disabledColor: const Color(0xff887a98),
                            tooltip: tab.url.startsWith('file:')
                                ? '本地文件不加入同步书签'
                                : tab.url.isEmpty
                                ? '打开网页后即可收藏'
                                : _bookmarkKeyForUrl(tab.url) != null
                                ? '编辑书签 (Ctrl+D)'
                                : '收藏此页 (Ctrl+D)',
                            icon: Icon(
                              _bookmarkKeyForUrl(tab.url) != null
                                  ? Icons.star
                                  : Icons.star_border,
                              size: 18,
                            ),
                            onPressed: tab.url.isEmpty || tab.url.startsWith('file:')
                                ? null
                                : () => _editBookmark(
                                    tab.url,
                                    tab.title,
                                    tabId: tab.id,
                                  ),
                          ),
                        ),
                      ],
                    ),
                    leading: Align(
                      alignment: Alignment.centerLeft,
                      widthFactor: 1,
                      child: Container(
                        width: 30,
                        height: 22,
                        margin: const EdgeInsets.only(left: 4, right: 7),
                        decoration: BoxDecoration(
                          color: const Color(0xffebe4f4),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: tab.url.startsWith('file:')
                            ? const Tooltip(
                                message: '本地文件',
                                child: Icon(Icons.description_outlined, size: 15, color: Color(0xff6b5294)),
                              )
                            : _pageOrigin(tab.url) == null
                            ? const Icon(
                                Icons.search,
                                size: 15,
                                color: Color(0xff6b5294),
                              )
                            : IconButton(
                                tooltip: '当前网站信息',
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(),
                                iconSize: 15,
                                color: const Color(0xff6b5294),
                                icon: const Icon(Icons.tune),
                                onPressed: () =>
                                    unawaited(_openCurrentSitePanel(tab)),
                              ),
                      ),
                    ),
                  ),
                ),
              ),
              SizedBox(width: rightInset),
            ],
          ),
        ),
        if (tab.pendingUrl != null || tab.loading)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: LinearProgressIndicator(
              minHeight: 2,
              value: tab.loadingProgress ?? 0.02,
              backgroundColor: Colors.transparent,
              color: Theme.of(context).colorScheme.primary,
              semanticsLabel: '网页加载进度',
            ),
          ),
      ],
    );
  }

  Widget _buildBrowserMenu({_DetachedBrowserWindow? window}) {
    final active = window?.active ?? _active;
    final tab = _webTabIn(window);
    final translationHost = Platform.isWindows ? _translationHost(tab) : null;
    const width = 300.0;
    final itemStyle = _bookmarkMenuItemStyle.copyWith(
      minimumSize: const WidgetStatePropertyAll(Size(0, 34)),
    );
    Widget toolItem(String label, String method) => MenuItemButton(
      style: itemStyle,
      onPressed: () => unawaited(_runBrowserTool(method, window: window)),
      child: Text(label),
    );
    return MenuAnchor(
      style: _bookmarkMenuStyle.copyWith(
        alignment: AlignmentDirectional.bottomEnd,
        elevation: const WidgetStatePropertyAll(2),
        shadowColor: const WidgetStatePropertyAll(Color(0x40000000)),
        side: const WidgetStatePropertyAll(
          BorderSide(color: Color(0xffd4cdd9)),
        ),
      ),
      alignmentOffset: const Offset(-width, 4),
      onOpen: _refreshBookmarkMenuHighlight,
      onClose: _refreshBookmarkMenuHighlight,
      menuChildren: [
        _BookmarkMenuPanelProbe(
          onMount: (context) {
            if (window == null) _browserMenuPanel = context;
            _mountBookmarkMenuPanel(context);
          },
          onUnmount: (context) {
            if (identical(context, _browserMenuPanel)) _browserMenuPanel = null;
            _unmountBookmarkMenuPanel(context);
          },
          child: SizedBox(
            width: width - 16,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                BrowserMenuItem(
                  command: BrowserCommand.newTab,
                  desktopStyle: itemStyle,
                  onPressed: () => _newTab(window: window),
                ),
                MenuItemButton(
                  style: itemStyle,
                  onPressed: () => unawaited(_send('newWindow', active)),
                  child: const BrowserMenuLabel('新建窗口', 'Ctrl+N'),
                ),
                BrowserMenuItem(
                  command: BrowserCommand.history,
                  desktopStyle: itemStyle,
                  onPressed: () => _openHistory(window: window),
                ),
                BrowserMenuItem(
                  command: BrowserCommand.bookmarks,
                  desktopStyle: itemStyle,
                  onPressed: () => _manageBookmarks(window: window),
                ),
                if (tab != null &&
                    translationHost != null &&
                    _autoTranslateHosts.contains(translationHost))
                  MenuItemButton(
                    style: itemStyle,
                    leadingIcon: const Icon(Icons.translate, size: 16),
                    onPressed: () =>
                        _setAutoTranslateHost(tab, translationHost, false),
                    child: const Text('关闭此域名的自动翻译'),
                  ),
                const Divider(height: 9, color: Color(0xffdcd5e4)),
                BrowserMenuItem(
                  command: _bookmarksBarVisible
                      ? BrowserCommand.hideBookmarksBar
                      : BrowserCommand.showBookmarksBar,
                  desktopStyle: itemStyle,
                  onPressed: _toggleBookmarksBar,
                ),
                const Divider(height: 9, color: Color(0xffdcd5e4)),
                BrowserMenuItem(
                  command: BrowserCommand.settings,
                  desktopStyle: itemStyle,
                  onPressed: () => _openSettings(window: window),
                ),
                BrowserMenuItem(
                  command: BrowserCommand.about,
                  desktopStyle: itemStyle,
                  onPressed: () => unawaited(_showTabDialog<void>(
                    tabId: active,
                    builder: (_) => const BrowserAboutDialog(),
                  )),
                ),
                if (tab?.url.isNotEmpty == true)
                  SubmenuButton(
                    style: itemStyle,
                    menuStyle: _bookmarkMenuStyle,
                    menuChildren: [
                      _BookmarkMenuPanelProbe(
                        onMount: _mountBookmarkMenuPanel,
                        onUnmount: _unmountBookmarkMenuPanel,
                        child: _devToolsTab == active
                            ? toolItem('关闭开发者工具', 'devtoolsClose')
                            : toolItem('打开开发者工具', 'devtoolsToggle'),
                      ),
                      const Divider(height: 9, color: Color(0xffdcd5e4)),
                      toolItem('手机预览 · 竖屏', 'mobilePortrait'),
                      toolItem('手机预览 · 横屏', 'mobileLandscape'),
                      toolItem('恢复桌面预览', 'mobileDesktop'),
                    ],
                    child: const BrowserMenuLabel('开发者工具', 'F12'),
                  ),
              ],
            ),
          ),
        ),
      ],
      builder: (_, menu, _) => BrowserMenuButton(
        controller: menu,
        onOpening: _clearTabPreview,
        compact: true,
      ),
    );
  }

  bool _tabPreviewRegionRequested = false;
  int _tabPreviewGeneration = 0;

  void _clearTabPreview() {
    _tabPreviewGeneration++;
    _previewDelay?.cancel();
    _tabPreview?.remove();
    _tabPreview?.dispose();
    _tabPreview = null;
    if (_tabPreviewRegionRequested) {
      _tabPreviewRegionRequested = false;
      unawaited(_send('clearTabPreviewRegion', _active));
    }
  }

  Future<void> _showTabPreview(
    BuildContext anchor,
    int id,
    String title,
  ) async {
    if (!anchor.mounted || _hoveredTab != id || _tabMenuPanels.isNotEmpty ||
        _openingBookmarkBatches > 0) {
      return;
    }
    final generation = _tabPreviewGeneration;
    bool current() =>
        mounted &&
        anchor.mounted &&
        _hoveredTab == id &&
        _tabPreviewGeneration == generation;
    final previewTab = _tabs.where((tab) => tab.id == id).firstOrNull;
    if (_current?.connectionFailure != null || previewTab?.connectionFailure != null) return;
    final address = previewTab?.url ?? '';
    final subtitle = switch (id) {
      _downloads => '下载任务',
      _playerTab => '视频播放',
      _castRemoteTab => '投屏遥控',
      _historyTab => '浏览历史',
      _bookmarksTab => '书签管理',
      _settingsTab => '设置',
      _ =>
        address.isEmpty
            ? 'about:newtab'
            : Uri.tryParse(address)?.host ?? address,
    };

    Uint8List? thumbnail;
    if (address.isNotEmpty) {
      try {
        for (var attempt = 0; attempt < 5 && current(); attempt++) {
          final image = await _channel.invokeMethod<String>('tabPreviewImage', {
            'id': id,
          });
          if (!current()) return;
          if (image != null && image.isNotEmpty) {
            thumbnail = base64Decode(image);
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 90));
        }
      } on PlatformException {
        // Keep the tab title available if the native capture fails.
      } on MissingPluginException {
        // Other platforms show the title without a thumbnail.
      } on FormatException {
        // Ignore invalid image data.
      }
    }
    if (!anchor.mounted || !current()) return;
    final overlay = Overlay.of(anchor);
    if (!overlay.mounted) return;
    final surface = overlay.context.findRenderObject()! as RenderBox;
    final tab = anchor.findRenderObject()! as RenderBox;
    final position = tab.localToGlobal(Offset.zero, ancestor: surface);
    final rightLimit = (surface.size.width - 286).clamp(6.0, double.infinity);
    final left = position.dx.clamp(6.0, rightLimit).round();
    const top = 44;
    const width = 280;
    const expandedHeight = 196;
    if (thumbnail != null) {
      _tabPreviewRegionRequested = true;
      try {
        final applied = await _channel
            .invokeMethod<bool>('setTabPreviewRegion', {
              'id': id,
              'left': left,
              'top': top,
              'right': left + width,
              'bottom': top + expandedHeight,
            });
        if (applied != true) thumbnail = null;
      } on PlatformException {
        thumbnail = null;
      } on MissingPluginException {
        thumbnail = null;
      }
      if (!current()) return;
    }

    final image = thumbnail;
    _tabPreview = OverlayEntry(
      builder: (_) => Positioned(
        left: left.toDouble(),
        top: top.toDouble(),
        width: width.toDouble(),
        height: image == null ? 38 : expandedHeight.toDouble(),
        child: IgnorePointer(
          child: Material(
            color: Colors.white,
            elevation: image == null ? 2 : 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: const BorderSide(color: Color(0xffd5d0dc)),
            ),
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    title,
                    maxLines: image == null ? 1 : 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: _ink),
                  ),
                  if (image != null) ...[
                    const SizedBox(height: 6),
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(9),
                        child: Image.memory(
                          image,
                          width: double.infinity,
                          fit: BoxFit.contain,
                          cacheWidth: 520,
                          errorBuilder: (_, _, _) =>
                              const Center(child: Text('预览暂不可用')),
                        ),
                      ),
                    ),
                    const SizedBox(height: 5),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
    overlay.insert(_tabPreview!);
  }

  static const _tabMenuRadius = 10.0;
  static const _tabMenuStyle = MenuStyle(
    backgroundColor: WidgetStatePropertyAll(Color(0xfff7f7f9)),
    surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
    shadowColor: WidgetStatePropertyAll(Color(0x30000000)),
    elevation: WidgetStatePropertyAll(2),
    padding: WidgetStatePropertyAll(EdgeInsets.all(5)),
    side: WidgetStatePropertyAll(BorderSide(color: Color(0xffd0d0d6))),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(_tabMenuRadius)),
      ),
    ),
  );

  static final _tabMenuItemStyle = ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(142, 34)),
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
    textStyle: WidgetStatePropertyAll(
      TextStyle(
        fontFamily: Platform.isWindows ? 'Microsoft YaHei UI' : null,
        fontFamilyFallback: const ['Microsoft YaHei', 'Segoe UI'],
        fontSize: 14,
        fontWeight: FontWeight.w400,
        height: 1.4,
        letterSpacing: 0,
      ),
    ),
    foregroundColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.disabled)
          ? const Color(0xff77777d)
          : const Color(0xff202024),
    ),
    overlayColor: const WidgetStatePropertyAll(Color(0x10000000)),
    shape: const WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(6)),
      ),
    ),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  Widget _trackTabMenuPanel(Widget child) => _BookmarkMenuPanelProbe(
    onMount: (context) {
      _tabMenuPanels.add(context);
      _mountBookmarkMenuPanel(context);
    },
    onUnmount: (context) {
      _tabMenuPanels.remove(context);
      _unmountBookmarkMenuPanel(context);
    },
    child: child,
  );

  Widget _tab(
    int id,
    String label,
    IconData icon,
    double width,
    double height, {
    _DetachedBrowserWindow? window,
  }
  ) {
    final ids = window?.tabs ?? _visibleTabIds;
    final index = ids.indexOf(id);
    final tab = _tabs.where((tab) => tab.id == id).firstOrNull;
    final left = ids.take(index).where((id) => !_isPinned(id)).toList();
    final right = ids.skip(index + 1).where((id) => !_isPinned(id)).toList();
    Widget closeItem(String label, List<int> closing) => MenuItemButton(
      style: _tabMenuItemStyle,
      onPressed: closing.isEmpty ? null : () => _closeTabGroup(id, closing, window: window),
      child: Text(label),
    );
    return MenuAnchor(
      key: ValueKey(id),
      style: _tabMenuStyle,
      clipBehavior: Clip.antiAlias,
      menuChildren: [
        _trackTabMenuPanel(
          MenuItemButton(
            style: _tabMenuItemStyle,
            onPressed: id < 0 ? null : () => _cloneTab(id, window: window),
            child: const Text('克隆标签页'),
          ),
        ),
        if (tab != null) ...[
          MenuItemButton(
            style: _tabMenuItemStyle,
            onPressed: () => _togglePinned(tab),
            child: Text(tab.pinned ? '取消固定标签页' : '固定标签页'),
          ),
          MenuItemButton(
            style: _tabMenuItemStyle,
            onPressed: tab.requestedPage
                ? () => unawaited(_toggleTabMute(tab))
                : null,
            child: Text(tab.audioMuted ? '取消标签页静音' : '将标签页静音'),
          ),
        ],
        MenuItemButton(
          style: _tabMenuItemStyle,
          onPressed: _closedTabs.isEmpty ? null : () => _restoreClosedTab(window: window),
          child: const Text('恢复刚关闭的标签页'),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 8),
          child: Divider(height: 9, color: Color(0xffc3c3c8)),
        ),
        SubmenuButton(
          style: _tabMenuItemStyle,
          menuStyle: _tabMenuStyle,
          clipBehavior: Clip.antiAlias,
          menuChildren: ids.length == 1
              ? const []
              : [
                  _trackTabMenuPanel(closeItem('关闭左侧标签页', left)),
                  closeItem('关闭右侧标签页', right),
                  closeItem('关闭其他标签页', [...left, ...right]),
                ],
          child: const Text('批量关闭标签页'),
        ),
      ],
      builder: (anchor, menu, _) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapUp: (event) {
          _clearTabPreview();
          menu.open(position: event.localPosition);
        },
        child: MouseRegion(
          onEnter: (_) {
            if (_draggedTab != null || _tabDropHover != null) return;
            _clearTabPreview();
            setState(() => _hoveredTab = id);
            if (window == null) {
              _previewDelay = Timer(
                const Duration(milliseconds: 450),
                () => unawaited(_showTabPreview(anchor, id, label)),
              );
            }
          },
          onExit: (_) {
            if (!mounted || _hoveredTab != id) return;
            _clearTabPreview();
            setState(() => _hoveredTab = null);
          },
          child: Center(
            child: SizedBox(
              height: height,
              child: tab == null && !Platform.isWindows
                  ? _tabBody(id, label, icon, width)
                  : GestureDetector(
                      supportedDevices: const {PointerDeviceKind.mouse},
                      onPanStart: (details) {
                        if (_draggedTab != null || _droppingTab ||
                            (id == _playerTab && _videoTabTransfer != null)) {
                          return;
                        }
                        menu.close();
                        _clearTabPreview();
                        setState(() => _draggedTab = (
                          id: id,
                          pinned: tab?.pinned ?? false,
                          window: window,
                        ));
                        if (Platform.isWindows) {
                          unawaited(_sendTabDrag('tabDragStart', {
                            'id': id,
                            'title': label,
                            if (id == _playerTab && _playerVisible && _videoTab is WindowsVideoTab)
                              'liveVideo': true,
                            if (window != null) 'viewId': window.viewId,
                          }));
                          if (_tabThumbnails[id] case final bytes?) {
                            unawaited(_sendTabDrag('tabDragImage', {'id': id, 'image': bytes}));
                          }
                          _saveTabThumbnail(id);
                        }
                        _updateTabDrag(details.globalPosition);
                      },
                      onPanUpdate: (details) =>
                          _updateTabDrag(details.globalPosition),
                      onPanEnd: (details) =>
                          unawaited(_dropTab(details.globalPosition)),
                      onPanCancel: _cancelTabDrag,
                      child: _tabBody(id, label, icon, width, window: window),
                    ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _tabIcon(int id, IconData icon) {
    if (id < 0) return Icon(icon, size: 15, color: _ink);
    final tab = _tabs.firstWhere((tab) => tab.id == id);
    final favicon = tab.favicon ?? tab.fallbackIcon;
    Widget appIcon() => Image.asset(
      'assets/red-pony-swallow.png',
      width: 16,
      height: 16,
      cacheWidth: 48,
      excludeFromSemantics: true,
    );
    if (favicon == null || favicon.isEmpty) return appIcon();
    return Image.memory(
      favicon,
      key: ValueKey(favicon),
      width: 16,
      height: 16,
      fit: BoxFit.contain,
      cacheWidth: 48,
      excludeFromSemantics: true,
      frameBuilder: (_, child, frame, synchronous) =>
          synchronous || frame != null ? child : appIcon(),
      errorBuilder: (_, error, stackTrace) => appIcon(),
    );
  }

  Future<void> _toggleTabMute(_BrowserTab tab) async {
    if (tab.changingMute) return;
    tab.changingMute = true;
    try {
      final muted = await _channel.invokeMethod<bool>('toggleTabMute', {
        'id': tab.id,
      });
      if (mounted && muted != null && _tabs.contains(tab)) {
        setState(() => tab.audioMuted = muted);
      }
    } on PlatformException {
      // The tab may have closed while the request was in flight.
    } on MissingPluginException {
      // Older browser runners have no native tab mute command.
    } finally {
      tab.changingMute = false;
    }
  }

  Widget _tabBody(int id, String label, IconData icon, double width, {
    _DetachedBrowserWindow? window,
  }) {
    final selected = id == (window?.active ?? _active);
    final tab = _tabs.where((tab) => tab.id == id).firstOrNull;
    final audio = tab != null && (tab.playingAudio || tab.audioMuted);
    const tabButtonStyle = ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap);
    return Container(
      width: width - 4,
      margin: const EdgeInsets.only(right: 4),
      decoration: BoxDecoration(
        color: _draggedTab?.id == id
            ? const Color(0xffe2d2ec)
            : selected
            ? const Color(0xfffefcfe)
            : _hoveredTab == id
            ? const Color(0xffd8cde7)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: selected ? const Color(0xffc7a5da) : Colors.transparent,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => _openTabInWindow(id, window),
        child: tab?.pinned == true
            ? Tooltip(
                message: label,
                child: Center(child: _tabIcon(id, icon)),
              )
            : Row(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 9),
                      child: Row(
                        children: [
                          if (!audio || width >= 110) _tabIcon(id, icon),
                          if (audio)
                            IconButton(
                              style: tabButtonStyle,
                              tooltip: tab.audioMuted ? '取消标签页静音' : '将标签页静音',
                              constraints: const BoxConstraints.tightFor(
                                width: 22,
                                height: 26,
                              ),
                              padding: EdgeInsets.zero,
                              onPressed: () => unawaited(_toggleTabMute(tab)),
                              icon: Icon(
                                tab.audioMuted ? Icons.volume_off : Icons.volume_up,
                                size: 14,
                                color: _ink,
                              ),
                            ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (selected || width >= 150)
                    IconButton(
                      tooltip: '关闭标签页',
                      style: tabButtonStyle,
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                      padding: EdgeInsets.zero,
                      onPressed: () => _close(id),
                      icon: const Icon(Icons.close, size: 14, color: _ink),
                    ),
                  if (selected || width >= 150) const SizedBox(width: 5),
                ],
              ),
      ),
    );
  }

  Future<void> _reloadWebTab(_BrowserTab tab) =>
      tab.pageClosed
          ? _navigate(tab.url, allowLocalHtml: true, detachedTab: _detachedTabs.containsKey(tab.id) ? tab : null)
          : _send('reload', tab.id);

  Future<void> _continueCertificateRequest(_BrowserTab tab, int request) async {
    try {
      final accepted = await _channel.invokeMethod<bool>('continueCertificateRequest', {
        'id': tab.id,
        'request': request,
      });
      if (accepted == true) return;
    } on PlatformException {
      // The native tab may have navigated or closed before the click arrived.
    } on MissingPluginException {
      // Older browser runners may not support certificate confirmation.
    }
    if (!mounted || tab.connectionFailure?.certificateRequest != request) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('证书确认请求已失效，请重试。')),
    );
  }

  Widget _connectionErrorPage(_BrowserTab tab) {
    final failure = tab.connectionFailure!;
    final code = failure.code;
    final local = browserLocalHtmlAddress(tab.url);
    final (title, message) = tab.pageClosed
        ? ('网页已关闭', '可以重新打开当前网址。')
        : local != null
        ? switch (code) {
            -6 => ('找不到本地网页', '文件可能已移动或删除，请核对路径。'),
            -10 => ('无法读取本地网页', '请检查文件的读取权限。'),
            _ => ('无法打开本地网页', '请检查文件路径和读取权限后重试。'),
          }
        : failure.httpsUpgrade
        ? ('无法建立 HTTPS 连接', '内核拦截了对此 HTTP 地址的访问，可能是 HTTPS 优先升级失败。')
        : switch (code) {
            -200 => ('证书与网站地址不匹配', '网站出示的证书适用于其他域名，请核对地址。'),
            -201 => ('证书日期无效', '证书可能已过期或尚未生效，也可以检查电脑日期和时间。'),
            -202 => ('证书不受信任', '内核无法验证签发此证书的机构。'),
            -107 || -113 => ('无法建立 HTTPS 连接', '网站的加密协议或加密配置无法与浏览器建立连接。'),
            -105 => ('找不到网站', '无法解析此域名，请核对地址或检查 DNS 连接。'),
            -7 || -118 => ('连接超时', '网站在规定时间内没有响应，请稍后重试。'),
            -106 => ('网络已断开', '请检查网络连接后重试。'),
            -102 => ('网站拒绝连接', '网站暂时无法接受连接，请稍后重试。'),
            502 => ('网站网关错误（HTTP 502）', '网关没有从上游服务器收到有效响应。请稍后重试。'),
            503 => ('网站暂时不可用（HTTP 503）', '服务器现在无法处理请求，请稍后重试。'),
            504 => ('网站网关超时（HTTP 504）', '网关等待上游服务器响应超时，请稍后重试。'),
            final int status when status >= 500 && status <= 599 =>
              ('网站服务器错误（HTTP $status）', '服务器无法处理此请求，请稍后重试。'),
            final int code when code <= -203 && code > -219 =>
              ('无法验证网站证书', '证书校验未通过，浏览器已停止打开此网页。'),
            _ => ('无法打开网页', '请检查网址和网络连接后重试。'),
          };
    final showSecurity = failure.httpsUpgrade ||
        code == -107 || code == -113 ||
        (code != null && code <= -200 && code > -219);
    final certificateRequest = failure.certificateRequest ?? 0;
    final canContinue = certificateRequest > 0 && !tab.pageClosed;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(showSecurity ? Icons.gpp_bad_outlined : Icons.cloud_off_outlined, size: 32),
              const SizedBox(height: 12),
              Text(title, style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 8),
              Text(message),
              if (canContinue)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text('浏览器无法验证网站身份。确认你信任此网站后再继续。'),
                ),
              if (Uri.tryParse(tab.url) case final uri?)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(local?.pathSegments.join(r'\') ?? (canContinue ? uri.authority : uri.host)),
                ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: () => unawaited(_reloadWebTab(tab)),
                    icon: const Icon(Icons.refresh),
                    label: Text(tab.pageClosed ? '重新打开' : '重试'),
                  ),
                  if (canContinue)
                    TextButton(
                      onPressed: () => unawaited(
                        _continueCertificateRequest(tab, certificateRequest),
                      ),
                      child: const Text('继续访问'),
                    ),
                  if (showSecurity)
                    TextButton(
                      onPressed: () async {
                        _openSettings();
                        await WidgetsBinding.instance.endOfFrame;
                        if (mounted) await _openPrivacyPage(BrowserPrivacyPage.security);
                      },
                      child: const Text('打开安全设置'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tab = _current;
    final pages = _tabPages();
    final windows = Map.of(_detachedWindows);
    final detachedViews = {
      for (final view in WidgetsBinding.instance.platformDispatcher.views)
        if (windows.containsKey(view.viewId)) view.viewId: view,
    };
    final attachedPages = {
      for (final entry in pages.entries)
        if (!detachedViews.containsKey(_detachedTabs[entry.key]?.viewId))
          entry.key: entry.value,
    };
    _reportTabStripAfterLayout();
    final surface = CallbackShortcuts(
      bindings: {
        if ((Platform.isLinux || Platform.isMacOS) && tab?.requestedPage == true)
          for (final (key, method) in const [
            (LogicalKeyboardKey.keyR, 'reload'),
            (LogicalKeyboardKey.keyS, 'pageSave'),
            (LogicalKeyboardKey.keyP, 'pagePrint'),
            (LogicalKeyboardKey.keyU, 'pageSource'),
          ])
            SingleActivator(key, control: Platform.isLinux, meta: Platform.isMacOS, includeRepeats: false): () =>
                unawaited(_send(method, _active)),
        if (Platform.isLinux && tab?.requestedPage == true)
          for (final (key, method) in const [
            (LogicalKeyboardKey.arrowLeft, 'back'),
            (LogicalKeyboardKey.arrowRight, 'forward'),
          ])
            SingleActivator(key, alt: true, includeRepeats: false): () =>
                unawaited(_send(method, _active)),
        if (_draggedTab != null)
          const SingleActivator(LogicalKeyboardKey.escape): _cancelTabDrag,
        const SingleActivator(
          LogicalKeyboardKey.f12,
          includeRepeats: false,
        ): () =>
            unawaited(_runBrowserTool('devtoolsToggle')),
        const SingleActivator(
          LogicalKeyboardKey.keyA,
          control: true,
          shift: true,
          includeRepeats: false,
        ): _openTabPicker,
        const SingleActivator(
          LogicalKeyboardKey.keyT,
          control: true,
          shift: true,
          includeRepeats: false,
        ): _restoreClosedTab,
        if (_active == _historyTab || _active == _bookmarksTab)
          const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
            final history = _active == _historyTab;
            final search = history ? _historySearch : _bookmarkSearch;
            (history ? _historySearchFocus : _bookmarkSearchFocus)
                .requestFocus();
            search.selection = TextSelection(
              baseOffset: 0,
              extentOffset: search.text.length,
            );
          },
        const SingleActivator(
          LogicalKeyboardKey.keyB,
          control: true,
          shift: true,
          includeRepeats: false,
        ): () =>
            unawaited(_toggleBookmarksBar()),
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): () =>
            unawaited(_send('newWindow', _active)),
        const SingleActivator(
          LogicalKeyboardKey.keyD,
          control: true,
          includeRepeats: false,
        ): _bookmarkCurrentPage,
        const SingleActivator(
          LogicalKeyboardKey.keyH,
          control: true,
          includeRepeats: false,
        ): () =>
            unawaited(_openHistory()),
        const SingleActivator(
          LogicalKeyboardKey.keyO,
          control: true,
          shift: true,
          includeRepeats: false,
        ): () =>
            _manageBookmarks(),
      },
      child: Focus(
        autofocus: true,
        child: Material(
          color: const Color(0xfffdfdfd),
          child: Column(
            children: [
              // The native CEF child starts below these two fixed-height rows.
              if (!_playerFullscreen)
                Container(
                height: 42,
                color: const Color(0xfff2ecfa),
                // AppKit draws the native window buttons over this row on Mac.
                padding: Platform.isMacOS
                    ? const EdgeInsets.fromLTRB(80, 1, 0, 9)
                    : const EdgeInsets.fromLTRB(8, 5, 0, 5),
                child: Row(
                  children: [
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final pinned = _pinnedTabCount;
                          final pinnedWidth = pinned * _pinnedTabWidth;
                          final count = _tabCount - pinned;
                          // Keep the new-tab button and a draggable gap, leaving
                          // room for a full 80 px tab and two scroll arrows.
                          final reserved = (constraints.maxWidth - 128).clamp(52.0, 72.0);
                          final stripWidth = (constraints.maxWidth - reserved).clamp(
                            0.0,
                            pinnedWidth + count * 229.0,
                          );
                          const minTabExtent = 80.0; // 76 px tab plus 4 px gap.
                          final overflow =
                              pinnedWidth + count * minTabExtent > stripWidth;
                          final available = overflow
                              ? (stripWidth - 48).clamp(0.0, stripWidth)
                              : stripWidth;
                          final tabWidth = count == 0
                              ? minTabExtent
                              : ((available - pinnedWidth) / count).clamp(
                                  minTabExtent,
                                  229.0,
                                );
                          final tabHeight =
                              MediaQuery.sizeOf(context).width < 760
                              ? 28.0
                              : 32.0;
                          if (_tabWidth != tabWidth ||
                              _tabViewport != available) {
                            _tabWidth = tabWidth;
                            _tabViewport = available;
                            _revealActiveTab();
                          }
                          final row = Row(
                            children: [
                              if (overflow) _tabScrollButton(false),
                              SizedBox(
                                width: available,
                                child: Listener(
                                  onPointerSignal: (event) {
                                    if (event is PointerScrollEvent &&
                                        event.scrollDelta.dy != 0) {
                                      GestureBinding
                                          .instance
                                          .pointerSignalResolver
                                          .register(
                                            event,
                                            (_) => _scrollTabs(
                                              event.scrollDelta.dy,
                                            ),
                                          );
                                    }
                                  },
                                  child: ListView(
                                    key: _tabListKey,
                                    controller: _tabScroll,
                                    scrollDirection: Axis.horizontal,
                                    children: [
                                      for (final item in _attachedWebTabs)
                                        _tab(
                                          item.id,
                                          item.title,
                                          Icons.language,
                                          item.pinned ? _pinnedTabWidth : tabWidth,
                                          tabHeight,
                                        ),
                                      if (_visibleTabIds.contains(_downloads))
                                        _tab(
                                          _downloads,
                                          '下载',
                                          Icons.download_outlined,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_videoTab case final video? when !_playerDetached)
                                        _tab(
                                          _playerTab,
                                          video.title,
                                          Icons.play_circle_outline,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_visibleTabIds.contains(_castRemoteTab))
                                        _tab(
                                          _castRemoteTab,
                                          '投屏遥控',
                                          Icons.cast_connected,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_visibleTabIds.contains(_historyTab))
                                        _tab(
                                          _historyTab,
                                          '浏览历史',
                                          Icons.history,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_visibleTabIds.contains(_bookmarksTab))
                                        _tab(
                                          _bookmarksTab,
                                          '书签管理',
                                          Icons.bookmarks_outlined,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_visibleTabIds.contains(_settingsTab))
                                        _tab(
                                          _settingsTab,
                                          '设置',
                                          Icons.settings_outlined,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                              if (overflow) _tabScrollButton(true),
                              _tool(BrowserCommand.newTab, _newTab),
                              Expanded(
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onPanStart: (_) =>
                                      unawaited(_send('dragWindow', _active)),
                                  onDoubleTap: () =>
                                      unawaited(_send('maximize', _active)),
                                  child: const SizedBox.expand(),
                                ),
                              ),
                            ],
                          );
                          return _tabStrip(row);
                        },
                      ),
                    ),
                    ..._titleBarTools(context),
                    SizedBox(
                      width: 36,
                      child: KeyedSubtree(
                        key: _tabPickerAnchor,
                        child: _tool(
                          BrowserCommand.tabSearch,
                          _openTabPicker,
                        ),
                      ),
                    ),
                    if (!Platform.isMacOS) ...[
                      _captionButton('最小化', Icons.remove, 'minimize', size: 14),
                      _captionButton(
                        _maximized ? '还原窗口' : '最大化',
                        _maximized ? Icons.filter_none : Icons.crop_square,
                        'maximize',
                        size: 12,
                      ),
                      _captionButton('关闭窗口', Icons.close, 'exit', size: 14),
                    ],
                  ],
                ),
              ),
              if (tab != null) _buildBrowserToolbar(context, tab),
              if (tab != null && _bookmarksBarVisible) _buildBookmarksBar(),
              if (_mobilePreviews[_active] case final size?)
                LayoutBuilder(
                  builder: (context, constraints) {
                    final bounds = _mobilePreviewBounds[_active];
                    final left = (bounds?.left ?? 0.0).clamp(
                      0.0,
                      constraints.maxWidth,
                    );
                    final width = (bounds?.width ?? constraints.maxWidth).clamp(
                      0.0,
                      constraints.maxWidth - left,
                    );
                    return SizedBox(
                      height: 36,
                      child: Stack(
                        children: [
                          Positioned(
                            left: left,
                            width: width,
                            top: 0,
                            bottom: 0,
                            child: _DevicePreviewToolbar(
                              key: ValueKey(_active),
                              width: size.width,
                              height: size.height,
                              options: _mobilePreviewOptions.putIfAbsent(
                                _active,
                                _DevicePreviewOptions.new,
                              ),
                              trackMenu: _trackTabMenuPanel,
                              onCommand: (method, parameters) => unawaited(
                                _runBrowserTool(method, parameters: parameters),
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              Expanded(
                child: _withQuickTransfer(
                  Platform.isLinux || Platform.isMacOS
                      ? _linuxBrowserPane(_buildTabContent(attachedPages))
                      : _buildTabContent(attachedPages),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final splitter = _devToolsSplitter;
    final splitterActive =
        splitter?.active == true || _linuxDevToolsSplitterHovered;
    final pixel = 1 / MediaQuery.devicePixelRatioOf(context);
    final mainView = Stack(
      fit: StackFit.expand,
      children: [
        surface,
        if (_buildBrowserFileNotice(context) case final notice?)
          notice
        else if (_casting.notice case final message?)
          _chromeNotice(context, message, _casting.dismissNotice),
        if (splitter != null && splitter.id == _active)
          Positioned.fromRect(
            rect: splitter.bounds,
            child: _devToolsSplitterInput(
              splitter.horizontal,
              ColoredBox(
                color: splitterActive
                    ? const Color(0xfffbe0e5)
                    : const Color(0xfff7f4f8),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox(
                      width: splitter.horizontal ? double.infinity : pixel,
                      height: splitter.horizontal ? pixel : double.infinity,
                      child: const ColoredBox(color: Color(0xffc11f31)),
                    ),
                    if (splitterActive)
                      SizedBox(
                        width: splitter.horizontal ? 28 : 3 * pixel,
                        height: splitter.horizontal ? 3 * pixel : 28,
                        child: const ColoredBox(color: Color(0xffc11f31)),
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
    if (!Platform.isWindows) return mainView;
    return ViewAnchor(
      view: ViewCollection(views: [
        for (final entry in detachedViews.entries)
          View(
            key: ValueKey(entry.value.viewId),
            view: entry.value,
            child: DefaultTextEditingShortcuts(
              child: Navigator(
                onDidRemovePage: (_) {},
                pages: [
                  MaterialPage<void>(
                    key: ValueKey(entry.key),
                    child: Builder(
                      builder: (context) => _buildDetachedWindow(
                        context, windows[entry.key]!, pages,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ]),
      child: mainView,
    );
  }

  Widget? _buildBrowserFileNotice(
    BuildContext context, {
    _DetachedBrowserWindow? window,
  }) {
    final notice = _browserFileNotice;
    if (notice == null || _detachedTabs[notice.tab] != window) return null;
    final path = notice.path;
    return _chromeNotice(
      context,
      notice.message,
      path == null
          ? _dismissBrowserFileNotice
          : () => unawaited(_revealBrowserDownload(notice.tab, path)),
      action: path == null ? null : '打开文件夹',
    );
  }

  Widget _chromeNotice(
    BuildContext context,
    String message,
    VoidCallback onTap, {
    String? action,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Positioned(
      top: 3,
      left: 32,
      right: 152,
      child: Center(
        child: Semantics(
          liveRegion: true,
          child: Material(
            color: colors.inverseSurface,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                child: DefaultTextStyle.merge(
                  style: TextStyle(color: colors.onInverseSurface),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(message, maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                      if (action != null) ...[
                        const SizedBox(width: 12),
                        Text(action),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  (String, IconData) _detachedTabLabel(int id) => switch (id) {
    _downloads => ('下载', Icons.download_outlined),
    _playerTab => (_videoTab?.title ?? '视频播放', Icons.play_circle_outline),
    _castRemoteTab => ('投屏遥控', Icons.cast_connected),
    _historyTab => ('浏览历史', Icons.history),
    _bookmarksTab => ('书签管理', Icons.bookmarks_outlined),
    _settingsTab => ('设置', Icons.settings_outlined),
    _ => (
      _tabs.where((tab) => tab.id == id).firstOrNull?.title ?? '新标签页',
      Icons.language,
    ),
  };

  void _detachedWindowCommand(_DetachedBrowserWindow window, String command) {
    unawaited(
      _sendTabDrag('detachedWindowCommand', {
        'id': window.active,
        'viewId': window.viewId,
        'command': command,
      }),
    );
  }

  void _findDetachedTab(_DetachedBrowserWindow window) {
    unawaited(
      _showTabDialog<int>(
        tabId: window.active,
        builder: (context) {
          var query = '';
          return StatefulBuilder(
            builder: (context, refresh) => WindowAlertDialog(
              title: TextField(
                autofocus: true,
                decoration: const InputDecoration(hintText: '搜索标签页'),
                onChanged: (value) =>
                    refresh(() => query = value.toLowerCase()),
              ),
              content: SizedBox(
                width: 350,
                height: MediaQuery.sizeOf(context).height * .45,
                child: ListView(
                  children: [
                    for (final id in window.tabs)
                      if (_detachedTabLabel(
                            id,
                          ).$1.toLowerCase().contains(query) ||
                          _tabs.any(
                            (tab) =>
                                tab.id == id &&
                                tab.url.toLowerCase().contains(query),
                          ))
                        ListTile(
                          leading: Icon(_detachedTabLabel(id).$2),
                          title: Text(_detachedTabLabel(id).$1),
                          selected: id == window.active,
                          onTap: () => Navigator.pop(context, id),
                        ),
                  ],
                ),
              ),
            ),
          );
        },
      ).then((id) {
        if (mounted && id != null) _selectDetachedTab(window, id);
      }),
    );
  }

  Widget _buildDetachedWindow(
    BuildContext context,
    _DetachedBrowserWindow window,
    Map<int, Widget> pages,
  ) {
    window.chromeContext = context;
    final active = window.active;
    final tab = _webTabIn(window);
    final playerFullscreen =
        active == _playerTab && (_videoFullscreenFlags & 1) != 0;
    if (!window.shown) {
      window.shown = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _detachedWindows[window.viewId] != window) return;
        _syncDetachedSelection(window);
        unawaited(
          _sendTabDrag('focusDetachedTab', {
            'id': active,
            'viewId': window.viewId,
            'title': '轻',
          }),
        );
      });
    }
    final content = _buildTabContent({
      for (final id in window.tabs)
        if (pages[id] case final page?) id: page,
    }, active: active);
    if (_casting.mini == window) return _casting.miniWindow(window, content);
    Widget caption(String label, IconData icon, String command) => SizedBox(
      width: 46,
      child: IconButton(
        tooltip: label,
        color: _ink,
        onPressed: () => _detachedWindowCommand(window, command),
        icon: Icon(icon, size: 14),
      ),
    );
    final surface = ScaffoldMessenger(
      child: Scaffold(
        body: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyT, control: true): () =>
                _newTab(window: window),
            const SingleActivator(LogicalKeyboardKey.keyW, control: true): () =>
                _close(window.active),
            if (tab != null && !window.fullscreen)
              const SingleActivator(LogicalKeyboardKey.keyL, control: true):
                  window.addressFocus.requestFocus,
            const SingleActivator(
              LogicalKeyboardKey.keyT,
              control: true,
              shift: true,
            ): () =>
                _restoreClosedTab(window: window),
            const SingleActivator(LogicalKeyboardKey.keyJ, control: true): () =>
                _openDownloads(window: window),
            const SingleActivator(LogicalKeyboardKey.keyH, control: true): () =>
                unawaited(_openHistory(window: window)),
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!playerFullscreen && !window.fullscreen) ...[
                DetachedBrowserTitleBar(
                  tabStrip: SingleChildScrollView(
                    key: window.stripKey,
                    controller: window.scroll,
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final id in window.tabs)
                          _tab(
                            id,
                            _detachedTabLabel(id).$1,
                            _detachedTabLabel(id).$2,
                            _isPinned(id) ? _pinnedTabWidth : _detachedTabWidth,
                            32,
                            window: window,
                          ),
                      ],
                    ),
                  ),
                  onNewTab: () => _newTab(window: window),
                  onDrag: () => _detachedWindowCommand(window, 'drag'),
                  onToggleMaximized: () =>
                      _detachedWindowCommand(window, 'maximize'),
                  actions: [
                    ..._titleBarTools(context, window: window),
                    _tool(
                      BrowserCommand.tabSearch,
                      () => _findDetachedTab(window),
                    ),
                    caption('最小化', Icons.remove, 'minimize'),
                    caption('最大化或还原', Icons.crop_square, 'maximize'),
                    caption('关闭窗口', Icons.close, 'exit'),
                  ],
                ),
                if (tab != null)
                  _buildBrowserToolbar(context, tab, window: window),
                if (_bookmarksBarVisible && tab != null)
                  _buildBookmarksBar(window: window),
                if (_mobilePreviews[active] case final size?)
                  SizedBox(
                    height: 36,
                    child: _DevicePreviewToolbar(
                      key: ValueKey(active),
                      width: size.width,
                      height: size.height,
                      options: _mobilePreviewOptions.putIfAbsent(
                        active,
                        _DevicePreviewOptions.new,
                      ),
                      trackMenu: _trackTabMenuPanel,
                      onCommand: (method, parameters) => unawaited(
                        _runBrowserTool(
                          method,
                          window: window,
                          parameters: parameters,
                        ),
                      ),
                    ),
                  ),
              ],
              Expanded(child: _withQuickTransfer(content, window: window)),
            ],
          ),
        ),
      ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        surface,
        if (_buildBrowserFileNotice(context, window: window) case final notice?)
          notice,
      ],
    );
  }

  Widget _tabScrollButton(bool forward) => SizedBox(
    width: 24,
    child: IconButton(
      tooltip: forward ? '向右滚动标签' : '向左滚动标签',
      padding: EdgeInsets.zero,
      onPressed: () => _scrollTabs(forward ? _tabWidth : -_tabWidth),
      icon: Icon(
        forward ? Icons.chevron_right : Icons.chevron_left,
        size: 16,
        color: _ink,
      ),
    ),
  );

  Widget _captionButton(
    String label,
    IconData icon,
    String command, {
    required double size,
  }) => SizedBox(
    width: MediaQuery.sizeOf(context).width < 540 ? 38 : 46,
    height: 32,
    child: IconButton(
      tooltip: label,
      padding: EdgeInsets.zero,
      color: _ink,
      onPressed: () => unawaited(_send(command, _active)),
      icon: Icon(icon, size: size),
    ),
  );
}

class _DevicePreviewOptions {
  String device = '自适应';
  (int, int) responsiveSize = (390, 844);
  int zoom = 0;
  String network = '已停用节流模式';
  int saveData = 0;
  ({int download, int upload, int latency})? customNetwork;
}

class _DevicePreviewToolbar extends StatefulWidget {
  const _DevicePreviewToolbar({
    super.key,
    required this.width,
    required this.height,
    required this.options,
    required this.trackMenu,
    required this.onCommand,
  });

  final int width;
  final int height;
  final _DevicePreviewOptions options;
  final Widget Function(Widget) trackMenu;
  final void Function(String, Map<String, int>) onCommand;

  @override
  State<_DevicePreviewToolbar> createState() => _DevicePreviewToolbarState();
}

class _DevicePreviewToolbarState extends State<_DevicePreviewToolbar> {
  static const _devices = {
    '移动设备': {
      'iPhone SE': (375, 667, 200),
      'iPhone 16': (393, 852, 300),
      'iPhone 16 Pro Max': (440, 956, 300),
      'Pixel 9': (412, 915, 263),
      'Pixel 9 Pro': (412, 915, 300),
      'Pixel 10': (412, 915, 263),
      'Samsung Galaxy A55': (384, 854, 281),
    },
    '可折叠设备': {
      'Pixel 9 Pro Fold': (600, 648, 300),
      'Galaxy Z Fold 6': (690, 829, 220),
    },
    '平板电脑和桌面设备': {
      'iPad Mini': (744, 1133, 200),
      'iPad Pro 13': (1032, 1376, 200),
      'Surface Pro 10': (960, 640, 300),
    },
    '智能显示屏': {'Nest Hub Max': (1280, 800, 100)},
  };
  static const _networks = {
    '已停用节流模式': (-1, -1, 0, false),
    '高速 4G': (9000, 1500, 60, false),
    '低速 4G': (1600, 750, 150, false),
    '3G': (500, 500, 400, false),
    '离线': (0, 0, 0, true),
  };
  static const _zoomOptions = [0, 50, 75, 100, 125, 150, 200];
  static const _saveDataOptions = ['默认', '已开启', '已关闭'];

  late final _width = TextEditingController(text: '${widget.width}');
  late final _height = TextEditingController(text: '${widget.height}');
  final _widthFocus = FocusNode();
  final _download = TextEditingController();
  final _upload = TextEditingController();
  final _latency = TextEditingController();
  bool _editingNetwork = false;

  _DevicePreviewOptions get _options => widget.options;

  @override
  void didUpdateWidget(covariant _DevicePreviewToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.width != widget.width || oldWidget.height != widget.height) {
      _width.text = '${widget.width}';
      _height.text = '${widget.height}';
    }
  }

  @override
  void dispose() {
    _width.dispose();
    _height.dispose();
    _widthFocus.dispose();
    _download.dispose();
    _upload.dispose();
    _latency.dispose();
    super.dispose();
  }

  void _send(String method, [Map<String, int> values = const {}]) =>
      widget.onCommand(method, values);

  void _inputError(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));

  void _setDevice(String name, int width, int height, int dpr) {
    setState(() => _options.device = name);
    _send('mobileResize', {'width': width, 'height': height, 'dpr': dpr});
  }

  void _apply() {
    final width = int.tryParse(_width.text);
    final height = int.tryParse(_height.text);
    if (width == null ||
        height == null ||
        width < 1 ||
        height < 1 ||
        width > 4000 ||
        height > 4000) {
      _inputError('宽度和高度需介于 1 和 4000 像素之间');
      return;
    }
    _options.responsiveSize = (width, height);
    _setDevice('自适应', width, height, 300);
  }

  void _setZoom(int zoom) {
    setState(() => _options.zoom = zoom);
    _send('mobileZoom', {'zoom': zoom});
  }

  void _setNetwork(String label, (int, int, int, bool) profile) {
    setState(() => _options.network = label);
    _send('mobileNetwork', {
      'download': profile.$1,
      'upload': profile.$2,
      'latency': profile.$3,
      'offline': profile.$4 ? 1 : 0,
    });
  }

  void _editNetwork() {
    final profile = _options.customNetwork;
    _download.text = '${profile?.download ?? 1000}';
    _upload.text = '${profile?.upload ?? 500}';
    _latency.text = '${profile?.latency ?? 100}';
    setState(() => _editingNetwork = true);
  }

  void _applyNetwork() {
    final download = int.tryParse(_download.text);
    final upload = int.tryParse(_upload.text);
    final latency = int.tryParse(_latency.text);
    if (download == null ||
        upload == null ||
        latency == null ||
        download < 1 ||
        upload < 1 ||
        download > 1000000 ||
        upload > 1000000 ||
        latency > 60000) {
      _inputError('请输入有效的下载速率、上传速率和延迟');
      return;
    }
    _options.customNetwork = (
      download: download,
      upload: upload,
      latency: latency,
    );
    setState(() => _editingNetwork = false);
    _setNetwork('自定义节流', (download, upload, latency, false));
  }

  void _setSaveData(int mode) {
    setState(() => _options.saveData = mode);
    _send('mobileSaveData', {'mode': mode});
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    FocusNode? focus,
    required VoidCallback submit,
  }) => SizedBox(
    width: 49,
    height: 24,
    child: Semantics(
      label: label,
      child: TextField(
        controller: controller,
        focusNode: focus,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 12),
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        onSubmitted: (_) => submit(),
        decoration: const InputDecoration(
          isDense: true,
          filled: false,
          contentPadding: EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          enabledBorder: UnderlineInputBorder(
            borderSide: BorderSide(color: Color(0xffbbcbe2)),
          ),
        ),
      ),
    ),
  );

  static const _itemStyle = ButtonStyle(
    minimumSize: WidgetStatePropertyAll(Size(0, 26)),
    padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
    textStyle: WidgetStatePropertyAll(TextStyle(fontSize: 12)),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  Widget _item(String label, VoidCallback action, {bool selected = false}) =>
      MenuItemButton(
        style: selected
            ? _itemStyle.copyWith(
                backgroundColor: const WidgetStatePropertyAll(
                  Color(0xffdceaff),
                ),
              )
            : _itemStyle,
        onPressed: action,
        child: Text(label),
      );

  Widget _group(String label) => Padding(
    padding: const EdgeInsets.fromLTRB(8, 5, 8, 2),
    child: Text(
      label,
      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
    ),
  );

  List<Widget> _deviceItems() => [
    _item(
      '自适应',
      () => _setDevice(
        '自适应',
        _options.responsiveSize.$1,
        _options.responsiveSize.$2,
        300,
      ),
      selected: _options.device == '自适应',
    ),
    for (final group in _devices.entries) ...[
      _group(group.key),
      for (final entry in group.value.entries)
        _item(
          entry.key,
          () => _setDevice(
            entry.key,
            entry.value.$1,
            entry.value.$2,
            entry.value.$3,
          ),
          selected: _options.device == entry.key,
        ),
    ],
    _item('修改…', () {
      _widthFocus.requestFocus();
      _width.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _width.text.length,
      );
    }),
  ];

  String _zoomLabel(int zoom) => zoom == 0 ? '适合窗口大小' : '$zoom%';

  List<Widget> _zoomItems() => [
    for (final zoom in _zoomOptions)
      _item(
        _zoomLabel(zoom),
        () => _setZoom(zoom),
        selected: _options.zoom == zoom,
      ),
  ];

  List<Widget> _networkItems() => [
    _group('预设'),
    for (final entry in _networks.entries)
      _item(
        entry.key,
        () => _setNetwork(entry.key, entry.value),
        selected: _options.network == entry.key,
      ),
    _group('自定义'),
    if (_options.customNetwork case final profile?)
      _item(
        '自定义节流',
        () => _setNetwork('自定义节流', (
          profile.download,
          profile.upload,
          profile.latency,
          false,
        )),
        selected: _options.network == '自定义节流',
      ),
    _item('添加…', _editNetwork),
  ];

  List<Widget> _saveDataItems() => [
    for (final (index, label) in _saveDataOptions.indexed)
      _item(
        'Save-Data · $label',
        () => _setSaveData(index),
        selected: _options.saveData == index,
      ),
  ];

  MenuStyle get _menuStyle => const MenuStyle(
    backgroundColor: WidgetStatePropertyAll(Colors.white),
    maximumSize: WidgetStatePropertyAll(Size(280, 456)),
    padding: WidgetStatePropertyAll(EdgeInsets.all(3)),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(10)),
      ),
    ),
    side: WidgetStatePropertyAll(BorderSide(color: Color(0xffb9c9e0))),
    elevation: WidgetStatePropertyAll(3),
  );

  List<Widget> _tracked(List<Widget> items) => [
    widget.trackMenu(items.first),
    ...items.skip(1),
  ];

  Widget _dropdown(String label, List<Widget> items, {bool more = false}) =>
      MenuAnchor(
        style: _menuStyle,
        menuChildren: _tracked(items),
        builder: (_, menu, _) {
          void toggle() => menu.isOpen ? menu.close() : menu.open();
          if (more) {
            return IconButton(
              tooltip: label,
              visualDensity: VisualDensity.compact,
              onPressed: toggle,
              icon: const Icon(Icons.more_vert, size: 17),
            );
          }
          return TextButton(
            style: _itemStyle,
            onPressed: toggle,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(label),
                const Icon(Icons.arrow_drop_down, size: 15),
              ],
            ),
          );
        },
      );

  Widget _submenu(String label, List<Widget> items) => SubmenuButton(
    style: _itemStyle,
    menuStyle: _menuStyle,
    menuChildren: _tracked(items),
    child: Text(label),
  );

  Widget _action(String label, VoidCallback action) =>
      TextButton(style: _itemStyle, onPressed: action, child: Text(label));

  Widget _networkEditor() => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      const Text('下载 / 上传 kbps · 延迟 ms', style: TextStyle(fontSize: 12)),
      _field('下载速率 kbps', _download, submit: _applyNetwork),
      _field('上传速率 kbps', _upload, submit: _applyNetwork),
      _field('延迟 ms', _latency, submit: _applyNetwork),
      _action('保存', _applyNetwork),
      _action('取消', () => setState(() => _editingNetwork = false)),
    ],
  );

  @override
  Widget build(BuildContext context) => Container(
    decoration: const BoxDecoration(
      color: Color(0xffedf2fa),
      border: Border(bottom: BorderSide(color: Color(0xffc9d9ef))),
    ),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 630;
        final content = _editingNetwork
            ? _networkEditor()
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('尺寸', style: TextStyle(fontSize: 12)),
                  _dropdown(_options.device, _deviceItems()),
                  _field('预览宽度', _width, focus: _widthFocus, submit: _apply),
                  const Text(' × '),
                  _field('预览高度', _height, submit: _apply),
                  _action('应用', _apply),
                  if (!compact) ...[
                    _dropdown(_zoomLabel(_options.zoom), _zoomItems()),
                    _dropdown(_options.network, _networkItems()),
                    _dropdown(
                      'Save-Data · ${_saveDataOptions[_options.saveData]}',
                      _saveDataItems(),
                    ),
                  ],
                  IconButton(
                    tooltip: '切换横竖屏',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _send('mobileRotate'),
                    icon: const Icon(Icons.screen_rotation_outlined, size: 16),
                  ),
                ],
              );
        return Row(
          children: [
            Expanded(
              child: Center(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: content,
                ),
              ),
            ),
            _dropdown('更多设备预览选项', [
              if (compact) ...[
                _submenu('缩放', _zoomItems()),
                _submenu('网络节流', _networkItems()),
                _submenu('Save-Data', _saveDataItems()),
              ],
              _item('重置预览设置', () {
                _options.responsiveSize = (390, 844);
                _setDevice('自适应', 390, 844, 300);
                _setZoom(0);
                _setNetwork(_networks.keys.first, _networks.values.first);
                _setSaveData(0);
              }),
              _item('退出设备预览', () => _send('mobileDesktop')),
            ], more: true),
          ],
        );
      },
    ),
  );
}
