import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data' show BytesBuilder, Endian;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import 'bookmark_html.dart';
import 'bookmark_store.dart';
import 'browser_history.dart';
import 'browser_list_search.dart';
import 'browser_passwords.dart';
import 'browser_privacy_settings.dart';
import 'browser_settings.dart';
import 'cast_dialog.dart';
import 'dlna_cast.dart';
import 'windows_video_player.dart';
import 'browser_site_data.dart';
import 'browser_sync.dart';
import 'browser_profile_reset.dart';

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

enum _VideoControls { speed, subtitles, audio }

class BrowserHome extends StatefulWidget {
  const BrowserHome({
    super.key,
    required this.downloads,
    this.onBrowserDownload,
    this.bookmarksFile,
    this.chooseBookmarkHtmlFile,
  });

  static bool openVideoTab(
    BuildContext context,
    String media,
    String title, {
    required int Function() resumePosition,
    required VideoTrackPreference? Function() savedTracks,
    required ValueChanged<int> onProgress,
    required ValueChanged<VideoTrackPreference> onTracks,
    required Future<void> Function(bool Function(), bool) onRetry,
  }) {
    return context.findAncestorStateOfType<_BrowserHomeState>()?._openVideoTab(
      media, title, resumePosition, savedTracks, onProgress, onTracks, onRetry,
    ) ?? false;
  }

  static void saveVideoProgress(BuildContext context) {
    context.findAncestorStateOfType<_BrowserHomeState>()?._videoTab?.saveProgress();
  }

  final Widget? downloads;
  final File? bookmarksFile;
  final Future<File?> Function(bool export)? chooseBookmarkHtmlFile;
  final Future<void> Function(String url, String name)? onBrowserDownload;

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
  ({int? code, bool httpsUpgrade})? connectionFailure;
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
}

class _BrowserHomeState extends State<BrowserHome> {
  final _history = BrowserHistory.shared;

  Future<void> _openHistory() async {
    try {
      _history.refresh();
    } catch (_) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('无法读取浏览历史')));
      return;
    }
    _historyOpen = true;
    _select(_historyTab);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _active == _historyTab) _historySearchFocus.requestFocus();
    });
  }

  Future<void> _recordVisit(BrowserVisit visit, {String? updatedTitle}) async {
    if (_cloudSync?.clearingLocalData == true || !_preferences.recordHistory)
      return;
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
    final local = Platform.environment['LOCALAPPDATA'];
    return local == null ? null : File('$local/ClearDownload/bookmarks.json');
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
        final next = _readBookmarks();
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
        if (bookmarkKey != null && createCopy)
          bookmarkKey = _newBookmarkKey(bookmarkKey);
        if (requireExisting && !next.containsKey(bookmarkKey)) {
          setState(() => _bookmarks = next);
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('此书签已删除，请重新收藏')));
          return false;
        }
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
          if (newFolder != null && _bookmarkFolders.contains(newFolder))
            return false;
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
  }) async {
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
    final originalFolder = _bookmarkLocations[url] ?? _defaultFolder;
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
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refreshTree) {
          void submit() {
            if (_saveBookmark(
              url,
              name.trim().isEmpty ? title : name.trim(),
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

          return AlertDialog(
            title: Text(existing == null ? '已添加书签' : '编辑书签'),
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

  void _manageBookmarks() {
    try {
      _bookmarks = _readBookmarks();
    } on Exception {
      _bookmarkError();
      return;
    }
    _bookmarksOpen = true;
    _select(_bookmarksTab);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _active == _bookmarksTab) {
        _bookmarkSearchFocus.requestFocus();
      }
    });
  }

  Future<void> _openBookmarkInNewTab(String url) {
    bool isBlank(_BrowserTab tab) =>
        tab.url.isEmpty &&
        tab.pendingUrl == null &&
        !tab.loading &&
        !tab.requestedPage;
    final active = _current;
    final blank = active != null && isBlank(active)
        ? active
        : _tabs.where(isBlank).firstOrNull;
    if (blank == null) {
      _newTab(openHome: false);
    } else if (blank.id != _active) {
      _select(blank.id);
    }
    return _navigate(_bookmarkUrl(url));
  }

  int _openingBookmarkBatches = 0;

  Future<void> _openBookmarksInNewTabs(List<String> urls) async {
    final targets = urls.map(_bookmarkUrl).where((url) => _pageOrigin(url) != null).toList();
    if (targets.isEmpty || !mounted) return;
    if (targets.length == 1) {
      await _openBookmarkInNewTab(urls.firstWhere((url) => _bookmarkUrl(url) == targets.single));
      return;
    }
    _openingBookmarkBatches++;
    try {
      final blank = _tabs.where((tab) =>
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

  Future<void> _setNativeBookmarksBar(bool visible) =>
      _channel.invokeMethod<void>(
        visible ? 'showBookmarksBar' : 'hideBookmarksBar',
        {'id': _active},
      );

  Future<void> _restoreBookmarksBar() async {
    if (_changingBookmarksBar) return;
    final preference = _bookmarksBarPreference;
    if (preference == null) return;
    _changingBookmarksBar = true;
    try {
      final stat = await preference.stat();
      if (!mounted ||
          stat.type != FileSystemEntityType.file ||
          stat.modified == _bookmarksBarModified)
        return;
      final visible = jsonDecode(await preference.readAsString()) == true;
      if (!mounted) return;
      if (visible != _bookmarksBarVisible) {
        await _setNativeBookmarksBar(visible);
        if (!mounted) return;
        setState(() => _bookmarksBarVisible = visible);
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

  void _openBookmark(String url) {
    if (_openBookmarksInNewTab ||
        HardwareKeyboard.instance.isControlPressed ||
        _tabs.isEmpty) {
      _openBookmarkInNewTab(url);
      return;
    }
    if (_active < 0) {
      _select(
        _tabs
            .firstWhere(
              (tab) => tab.id == _lastBrowserTab,
              orElse: () => _tabs.last,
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
  final _bookmarkFolderMenus = <(String, bool), MenuController>{};

  MenuController _bookmarkFolderMenu(String folder, {required bool root}) =>
      _bookmarkFolderMenus.putIfAbsent((folder, root), MenuController.new);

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
  Size? _lastBookmarkMenuWindowSize;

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
    final regions = <({Rect bounds, int? diameter})>[];
    for (final context in _bookmarkMenuPanels) {
      if (!context.mounted) continue;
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
    final videoMenuOpen = regions.isNotEmpty;
    if (_videoMenuOpen != videoMenuOpen) {
      _videoMenuOpen = videoMenuOpen;
      if (_active == _playerTab) {
        if (videoMenuOpen) _videoTab?.hide();
        setState(() {});
      }
    }
    final size = MediaQuery.sizeOf(context);
    if (listEquals(_lastBookmarkMenuRegions, regions) &&
        (regions.isEmpty || size == _lastBookmarkMenuWindowSize))
      return;
    _lastBookmarkMenuRegions = regions;
    _lastBookmarkMenuWindowSize = size;
    unawaited(_applyBookmarkMenuRegions(regions));
  }

  Future<void> _applyBookmarkMenuRegions(
    List<({Rect bounds, int? diameter})> regions,
  ) async {
    try {
      await _channel.invokeMethod<bool>('setBookmarkMenuRegions', {
        'id': _active,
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
                ),
              );
            },
            child: SubmenuButton(
              controller: _bookmarkFolderMenu(child, root: false),
              onOpen: _refreshBookmarkMenuHighlight,
              onClose: _refreshBookmarkMenuHighlight,
              hoverOpenDelay: const Duration(milliseconds: 180),
              style: _bookmarkFolderStyle(
                _bookmarkMenuItemStyle,
                _bookmarkFolderMenu(child, root: false),
              ),
              menuStyle: _bookmarkMenuStyle,
              submenuIcon: const WidgetStatePropertyAll(
                Icon(Icons.chevron_right, size: 17),
              ),
              leadingIcon: const Icon(Icons.folder_outlined, size: 16),
              menuChildren: _bookmarkFolderItems(child, children, entries),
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
      hoverMenu: _bookmarkFolderMenu(child, root: false),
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
                ),
              );
            },
            onTertiaryTapUp: (_) {
              MenuController.maybeOf(context)?.close();
              _openBookmarkInNewTab(link.key);
            },
            child: MenuItemButton(
              style: _bookmarkMenuItemStyle,
              leadingIcon: _bookmarkIcon(link.key),
              onPressed: () => _openBookmark(link.key),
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
          onPressed: () => _openBookmarksInNewTabs(folderUrls),
          child: const Text('全部打开'),
        ),
      ],
      if (showManager) ...[
        if (rows.isNotEmpty) const Divider(height: 8),
        MenuItemButton(
          style: _bookmarkMenuItemStyle,
          leadingIcon: const Icon(Icons.bookmarks_outlined, size: 16),
          onPressed: _manageBookmarks,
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

  Widget _buildBookmarksBar() {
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
        onSecondaryTapUp: (event) => _bookmarkContextMenu(event.globalPosition),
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
                        ),
                        child: MenuAnchor(
                          controller: _bookmarkFolderMenu(folder, root: true),
                          onOpen: _refreshBookmarkMenuHighlight,
                          onClose: _refreshBookmarkMenuHighlight,
                          style: _bookmarkBarMenuStyle,
                          alignmentOffset: const Offset(0, 6),
                          menuChildren: _bookmarkFolderItems(
                            folder,
                            children,
                            entries,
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
                          ),
                          onTertiaryTapUp: (_) =>
                              _openBookmarkInNewTab(entry.key),
                          child: TextButton(
                            style: _bookmarkButtonStyle,
                            onPressed: () => _openBookmark(entry.key),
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
                      : _bookmarkFolderMenu(folder, root: true),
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
                        onPressed: _manageBookmarks,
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
  }) async {
    final batch = selection.length > 1;
    final folderUrls = folder == null
        ? const <String>[]
        : _directBookmarkUrls(folder);
    final page = !fromManager && url == null ? _current : null;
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
        Overlay.of(context).context.findRenderObject()! as RenderBox;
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
      context: context,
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
        if (url != null) _openBookmark(url);
      case 'open':
        final urls = url == null ? folderUrls : [url];
        await _openBookmarksInNewTabs(urls);
      case 'edit':
        if (folder != null) {
          await _createBookmarkFolder(oldFolder: folder);
        } else if (_bookmarks[url] case final title?) {
          await _editBookmark(url!, title, fromManager: true);
        }
      case 'delete':
        if (folder != null) {
          await _deleteBookmarkFolder(folder);
        } else if (url != null) {
          _saveBookmark(url, null);
        }
      case 'sort':
        _saveBookmark(null, null, sortByName: true);
      case 'batchDelete':
        await _deleteBookmarkSelection(selection);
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
        await _newBookmark(target);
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
        await _createBookmarkFolder(parentFolder: target);
      case 'hide':
        await _toggleBookmarksBar();
      case 'manage':
        _manageBookmarks();
    }
  }

  Future<void> _deleteBookmarkSelection(List<_BookmarkRow> rows) async {
    final confirmed = await _showTabDialog<bool>(
      builder: (dialogContext) => AlertDialog(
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
                    !bookmarks.containsKey(entry.key))
                  continue;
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
          if (!folders.contains(_selectedBookmarkFolder))
            _selectedBookmarkFolder = null;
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
    String? initialUrl,
    String? initialTitle,
  }) async {
    var url = initialUrl ?? _current?.url ?? '';
    var title = initialTitle ?? (url.isEmpty ? '' : _current?.title ?? '');
    final saved = await _showTabDialog<bool>(
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) {
          final uri = Uri.tryParse(url.trim());
          return AlertDialog(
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

          return AlertDialog(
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

  Future<void> _deleteBookmarkFolder(String folder) async {
    final count = _bookmarks.keys
        .where((url) => _inBookmarkFolder(_bookmarkLocations[url], folder))
        .length;
    var deleteBookmarks = false;
    final confirmed = await _showTabDialog<bool>(
      builder: (dialogContext) => StatefulBuilder(
        builder: (_, refresh) => AlertDialog(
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
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () {
            _bookmarkFolderSelectedFromTree = false;
            _bookmarkListFocus.requestFocus();
          },
          child: child,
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
            ))
          return;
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
          if (bounds == null || pointer == null || !bounds.contains(pointer))
            return 0;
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
                        if (direction < 0 || !_bookmarkScroll.hasClients)
                          return;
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
  static const _downloads = -1;
  static const _historyTab = -3;
  static const _bookmarksTab = -4;
  static const _settingsTab = -5;
  static const _playerTab = -6;
  static const _castRemoteTab = -7;
  WindowsVideoTab? _videoTab;
  Timer? _videoFullscreenPoll;
  int _videoFullscreenFlags = 0;
  bool get _playerFullscreen =>
      _active == _playerTab && (_videoFullscreenFlags & 1) != 0;
  bool get _playerDockVisible => (_videoFullscreenFlags & 2) != 0;

  void _watchVideoFullscreen(WindowsVideoTab tab) {
    _videoFullscreenPoll?.cancel();
    _videoFullscreenFlags = tab.fullscreenFlags;
    _videoFullscreenPoll = Timer.periodic(const Duration(milliseconds: 120), (_) {
      final flags = tab.fullscreenFlags;
      if (mounted && identical(tab, _videoTab) && flags != _videoFullscreenFlags) {
        setState(() => _videoFullscreenFlags = flags);
      }
    });
  }
  Future<void> Function(bool startOver)? _retryVideo;
  bool _videoStartedFromSavedPosition = false;
  final _videoFocus = FocusNode(debugLabel: "Video tab");
  bool _videoMenuOpen = false;
  _VideoControls? _videoControls;

  void _toggleVideoControls(_VideoControls controls) {
    setState(() => _videoControls = _videoControls == controls ? null : controls);
  }

  bool _openVideoTab(
    String media,
    String title,
    int Function() resumePosition,
    VideoTrackPreference? Function() savedTracks,
    ValueChanged<int> onProgress,
    ValueChanged<VideoTrackPreference> onTracks,
    Future<void> Function(bool Function(), bool) onRetry,
  ) {
    _videoTab?.saveProgress();
    final position = resumePosition();
    final tab = WindowsVideoPlayer.openTab(
      media,
      title,
      resumeMs: position,
      savedTracks: savedTracks(),
      onProgress: onProgress,
      onTracks: onTracks,
    );
    if (tab == null) return false;
    _videoTab?.hide();
    _videoTab?.dispose();
    _videoTab = tab;
    _watchVideoFullscreen(tab);
    _retryVideo = (startOver) =>
        onRetry(() => mounted && identical(_videoTab, tab), startOver);
    _videoStartedFromSavedPosition = position > 0;
    _videoControls = null;
    _select(_playerTab);
    return true;
  }
  static const _browserMenuShadowInset = 2.0;
  static const _ink = Color(0xff514365);
  final _tabs = <_BrowserTab>[_BrowserTab(0)];
  final _closedTabs = <({String url, String title})>[];
  static const _pinnedTabWidth = 44.0;
  int get _pinnedTabCount => _tabs.where((tab) => tab.pinned).length;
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
  final _tabPickerSearch = TextEditingController();
  final _tabPickerFocus = FocusNode();
  final _tabPickerAnchor = GlobalKey();
  bool _tabPickerOpen = false;
  final _tabPickerScroll = ScrollController(keepScrollOffset: false);
  Timer? _previewDelay;
  Timer? _tabSync;
  bool _syncingTab = false;
  bool _readingDownloads = false;
  OverlayEntry? _tabPreview;
  int? _hoveredTab;
  double _tabWidth = 0;
  double _tabViewport = 0;
  int _active = 0;
  int _nextId = 1;
  bool _downloadsOpen = false;
  bool _historyOpen = false;
  bool _bookmarksOpen = false;
  bool _settingsOpen = false;
  bool _currentSitePanelOpen = false;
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
    setState(() {
      _bookmarksModified = null;
      _startupHome = null;
      _preferences = BrowserPreferences.load(_preferencesFile);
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
  final _mobilePreviews = <int, ({int width, int height})>{};
  final _mobilePreviewBounds = <int, ({double left, double width})>{};
  final _mobilePreviewOptions = <int, _DevicePreviewOptions>{};
  String? _error;
  Future<void> _downloadDialogs = Future.value();

  _BrowserTab? get _current =>
      _active < 0 ? null : _tabs.firstWhere((tab) => tab.id == _active);

  @override
  void initState() {
    super.initState();
    unawaited(_restoreBookmarksBar());
    try {
      _bookmarks = _readBookmarks();
    } on Exception {
      // Show the storage error when the user opens bookmarks.
    }
    _channel.setMethodCallHandler((call) async {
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
        _openPasswords(site: _current?.url);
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
        final panels = _bookmarkMenuPanels.where((panel) => panel.mounted);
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
        final address = call.arguments;
        if (address is String) {
          _newTab(openHome: false);
          unawaited(_navigate(address));
        }
        return;
      }
      if (call.method == 'shortcut' && mounted) {
        switch (call.arguments) {
          case 65:
            _openTabPicker();
          case 66:
            unawaited(_toggleBookmarksBar());
          case 68:
            _bookmarkCurrentPage();
          case 72:
            unawaited(_openHistory());
          case 79:
            _manageBookmarks();
          case 84:
            _restoreClosedTab();
          case 123:
            unawaited(_runBrowserTool('devtoolsToggle'));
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
          setState(() => _devToolsSplitter = splitter);
        }
        return;
      }
      if (call.method == 'mobilePreviewBounds' && mounted) {
        final state = call.arguments as Map;
        final id = state['id'] as int;
        if (!_tabs.any((tab) => tab.id == id)) return;
        setState(
          () => _mobilePreviewBounds[id] = (
            left: (state['left'] as num).toDouble(),
            width: (state['width'] as num).toDouble(),
          ),
        );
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
    });
    _tabSync = Timer.periodic(const Duration(seconds: 1), (_) {
      _checkLocalProfileReset();
      _syncBookmarks();
      final latestPreferences = BrowserPreferences.load(_preferencesFile);
      if (latestPreferences.homeUrl != _preferences.homeUrl ||
          latestPreferences.openHomeInNewTabs !=
              _preferences.openHomeInNewTabs ||
          latestPreferences.recordHistory != _preferences.recordHistory) {
        setState(() => _preferences = latestPreferences);
      }
      if (_active == _historyTab) {
        try {
          _history.refresh();
        } catch (_) {
          // Keep the current list if a refresh cannot read the file.
        }
      }
      unawaited(_restoreBookmarksBar());
      unawaited(_syncActiveTab());
      if (widget.downloads != null) unawaited(_takeDownloads());
    });
    unawaited(_readWindowState());
    _preferences = BrowserPreferences.load(_preferencesFile);
    _startupHome = _preferences.openHomeInNewTabs
        ? _preferences.homeUrl
        : null;
    if (widget.bookmarksFile == null && _bookmarkFile != null) {
      _cloudSync = BrowserSync(_bookmarkFile!.parent);
      try {
        final marker = File('${_bookmarkFile!.parent.path}/browser-data-reset');
        if (marker.existsSync())
          _profileResetRevision = marker.readAsStringSync();
      } on FileSystemException {
        /* A later housekeeping tick retries. */
      }
      browserProfileResets.addListener(_onLocalProfileReset);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_cloudSync!.initialize());
      });
    }
  }

  StreamSubscription<CastDevice>? _castDiscovery;
  (int, String, String)? _castPanel;
  (int, String, String)? _castOwner;
  final _castDevices = <CastDevice>[];
  bool _castBusy = false;
  bool _castRemoteOpen = false;
  Future<void> Function()? _stopCastFromRemote;

  void _openCastRemote() {
    _castRemoteOpen = true;
    _select(_castRemoteTab);
  }

  void _clearCastRemote() {
    _castOwner = null;
    _stopCastFromRemote = null;
    if (_castRemoteOpen) _close(_castRemoteTab);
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

    Future<void> publish(Map<String, Object?> state) async {
      if (!mounted || !_tabs.contains(tab)) return;
      try {
        await _channel.invokeMethod<void>('castState', {
          'id': id,
          'frameId': frameId,
          'json': jsonEncode({'requestId': requestId, ...state}),
        });
      } on MissingPluginException {
        // An older runner may not support updating the webpage.
      } on PlatformException {
        // The tab may have closed while the request was in flight.
      }
    }

    final action = data['action'];
    if (action == 'close' && _castPanel == panel) {
      _castPanel = null;
      unawaited(_castDiscovery?.cancel());
      _castDiscovery = null;
      return;
    }
    if (_castBusy) return;
    final session = manager.session;

    if ((action == 'remote' || action == 'discover') &&
        _castOwner?.$1 == id && session != null) {
      _openCastRemote();
      return;
    }

    if (action == 'discover') {
      _castPanel = panel;
      unawaited(_castDiscovery?.cancel());
      _castDiscovery = null;
      _castDevices.clear();
      final recent = manager.lastDevice;
      if (recent != null) _castDevices.add(recent);

      void updateDevices(String message) {
        if (_castPanel != panel || _castOwner == panel) return;
        unawaited(publish({
          'casting': false,
          'message': message,
          'devices': [
            for (final (index, device) in _castDevices.indexed)
              {'index': index, 'name': device.name, 'recent': device == recent},
          ],
        }));
      }

      updateDevices('正在搜索附近设备…');
      _castDiscovery = DlnaDiscovery().discover().listen(
        (device) {
          if (_castPanel != panel || _castDevices.contains(device)) return;
          _castDevices.add(device);
          updateDevices('正在搜索附近设备…');
        },
        onError: (Object _) => updateDevices('搜索失败，请重试'),
        onDone: () => updateDevices(
          _castDevices.isEmpty ? '暂未找到设备' : '请选择投屏设备',
        ),
      );
      return;
    }

    if (action == 'start') {
      final index = data['device'];
      final media = data['url'];
      final url = media is String ? Uri.tryParse(media) : null;
      if (_castPanel != panel || index is! int ||
          index < 0 || index >= _castDevices.length ||
          url == null || !url.hasAuthority ||
          (url.scheme != 'http' && url.scheme != 'https')) {
        return;
      }
      if (session != null) {
        await publish({'message': '请先在原视频中停止投屏'});
        return;
      }
      _castBusy = true;
      final device = _castDevices[index];
      unawaited(_castDiscovery?.cancel());
      _castDiscovery = null;
      final seconds = data['position'];
      final title = data['title'];
      try {
        await manager.start(
          device: device,
          media: url.toString(),
          page: pageUrl,
          title: title is String && title.trim().isNotEmpty ? title : '当前视频',
          position: seconds is num && seconds.isFinite &&
                  seconds > 0 && seconds < 315360000
              ? Duration(milliseconds: (seconds * 1000).round())
              : null,
        );
        if (!mounted || !_tabs.contains(tab)) {
          await manager.stop();
          return;
        }
        _castOwner = panel;
        _stopCastFromRemote = () async {
          _castBusy = true;
          try {
            final position = await manager.stop();
            await publish({
              'casting': false,
              'resume': true,
              'resumeMs': position?.inMilliseconds,
            });
          } finally {
            _castBusy = false;
            if (mounted) {
              final wasRemote = _active == _castRemoteTab;
              if (wasRemote && _tabs.contains(tab)) _select(id);
              _clearCastRemote();
            }
          }
        };
        _openCastRemote();
        await publish({
          'casting': true,
          'device': device.name,
          'message': '正在投屏到 ${device.name}',
        });
      } catch (_) {
        await publish({'message': '投屏连接失败，请重试'});
      } finally {
        _castBusy = false;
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
      _downloadDialogs = _downloadDialogs
          .then((_) async {
            for (final item in items) {
              if (!mounted) return;
              _openDownloads();
              await WidgetsBinding.instance.endOfFrame;
              if (mounted) {
                await widget.onBrowserDownload?.call(
                  item['url'] as String,
                  item['name'] as String,
                );
              }
            }
          })
          .catchError((Object error, StackTrace stack) {
            FlutterError.reportError(
              FlutterErrorDetails(exception: error, stack: stack),
            );
          });
    } on MissingPluginException {
      // Older runners do not expose the download queue.
    } on PlatformException {
      // Retry on the next tick.
    } finally {
      _readingDownloads = false;
    }
  }

  void _applyTabState(Map<Object?, Object?> data) {
    final id = data['id'];
    for (final tab in _tabs.where((tab) => tab.id == id)) {
      if (!tab.requestedPage) continue;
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
          ? (code: data['errorCode'] as int?, httpsUpgrade: data['httpsUpgradeFailed'] == true)
          : null;
      if (tab.connectionFailure != failure) {
        if (failed && id == _active) _clearTabPreview();
        setState(() => tab.connectionFailure = failure);
      }
      final rawTitle = data['title'] as String;
      final title = rawTitle.isEmpty
          ? Uri.tryParse(url)?.host ?? '新标签页'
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
      if (mounted &&
          state != null &&
          (state['url'] as String).startsWith('http')) {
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
    unawaited(_castDiscovery?.cancel());
    if (_castOwner != null) unawaited(CastManager.instance.stop());
    browserProfileResets.removeListener(_onLocalProfileReset);
    _videoFullscreenPoll?.cancel();
    _videoTab?.dispose();
    _videoFocus.dispose();
    _cloudSync?.dispose();
    _tabSync?.cancel();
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
      await _channel.invokeMethod<void>(method, {
        'id': id,
        'url': url,
        if (source != null) 'source': source,
      });
    } on PlatformException {
      if (mounted && id == _active) setState(() => _error = '无法打开网页，请重试。');
    } on MissingPluginException {
      if (mounted && id == _active) {
        setState(() => _error = '请使用包含 CEF 的 Windows 版本。');
      }
    }
  }

  int _lastBrowserTab = 0;
  final _tabNavigators = <int, GlobalKey<NavigatorState>>{};
  final _nativePageDialogs = <int, int>{};

  Widget _buildVideoSurface(WindowsVideoTab video, Widget dock) {
    final visible = _active == _playerTab && !_tabPickerOpen && !_videoMenuOpen;
    if (_playerFullscreen) {
      return WindowsVideoSurface(
        tab: video,
        visible: visible,
        fullscreen: true,
        overlay: _playerDockVisible || _videoControls != null ? dock : null,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: WindowsVideoSurface(tab: video, visible: visible),
        ),
        if (_active == _playerTab) dock,
      ],
    );
  }

  Widget _buildTabContent() {
    final pages = <int, Widget>{
      for (final tab in _tabs)
        tab.id: ColoredBox(
          color: _mobilePreviews.containsKey(tab.id)
              ? const Color(0xffeaf0f8)
              : Colors.transparent,
          child: tab.connectionFailure != null
              ? _connectionErrorPage(tab)
              : Center(
                  child: _active == tab.id && _error != null
                      ? Text(_error!)
                      : null,
                ),
        ),
      if (_downloadsMounted && widget.downloads != null)
        _downloads: widget.downloads!,
      if (_videoTab case final video?)
        _playerTab: CallbackShortcuts(
          bindings: {
            if (_playerFullscreen)
              const SingleActivator(LogicalKeyboardKey.escape):
                  video.exitFullscreen,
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
          },
          child: Focus(
            focusNode: _videoFocus,
            child: _buildVideoSurface(
              video,
              Theme(
                data: ThemeData(
                  useMaterial3: true,
                  colorScheme: ColorScheme.fromSeed(
                    seedColor: const Color(0xffb92330),
                    brightness: Brightness.dark,
                  ),
                  fontFamily: 'Segoe UI',
                  fontFamilyFallback: const ['Microsoft YaHei UI'],
                ),
                child: Material(
                  color: const Color(0xff18161b),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_videoControls == _VideoControls.speed)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                          child: Wrap(
                            alignment: WrapAlignment.end,
                            spacing: 8,
                            runSpacing: 4,
                            children: [
                              for (
                                var i = 0;
                                i < WindowsVideoTab.speedLabels.length;
                                i++
                              )
                                ChoiceChip(
                                  label: Text(WindowsVideoTab.speedLabels[i]),
                                  selected: i == video.speedIndex,
                                  onSelected: (_) {
                                    video.selectSpeed(i);
                                    setState(() => _videoControls = null);
                                  },
                                ),
                            ],
                          ),
                        ),
                      if (_videoControls == _VideoControls.subtitles ||
                          _videoControls == _VideoControls.audio)
                        WindowsVideoTrackPanel(
                          key: ObjectKey(video),
                          tab: video,
                          subtitles: _videoControls == _VideoControls.subtitles,
                        ),
                      if (_active == _playerTab)
                        WindowsVideoTimeline(
                          key: ValueKey((video, 'timeline')),
                          tab: video,
                          onRetry: _retryVideo,
                          canStartOver: _videoStartedFromSavedPosition,
                          actions: Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              TextButton.icon(
                                onPressed: () =>
                                    _toggleVideoControls(_VideoControls.speed),
                                icon: const Icon(Icons.speed),
                                label: const Text('倍速'),
                              ),
                              TextButton.icon(
                                onPressed: () => _toggleVideoControls(
                                  _VideoControls.subtitles,
                                ),
                                icon: const Icon(Icons.subtitles_outlined),
                                label: const Text('字幕'),
                              ),
                              TextButton.icon(
                                onPressed: () =>
                                    _toggleVideoControls(_VideoControls.audio),
                                icon: const Icon(Icons.audiotrack_outlined),
                                label: const Text('音轨'),
                              ),
                              TextButton.icon(
                                onPressed: video.toggleFullscreen,
                                icon: const Icon(Icons.fullscreen),
                                label: const Text('全屏'),
                              ),
                            ],
                          ),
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
          onStop: _stopCastFromRemote!,
        ),
      if (_historyOpen)
        _historyTab: BrowserHistoryPage(
          searchFocus: _historySearchFocus,
          searchController: _historySearch,
          history: _history,
          onOpen: (url) {
            _newTab(openHome: false);
            unawaited(_navigate(url));
          },
        ),
      if (_bookmarksOpen) _bookmarksTab: _buildBookmarks(),
      if (_settingsOpen)
        _settingsTab: BrowserSettingsPage(
          sync: _cloudSync,
          passwordPageRequest: _passwordPageRequest,
          passwordPageSite: _passwordPageSite,
          preferences: _preferences,
          onSave: _savePreferences,
          onOpenHistory: _openHistory,
          onOpenPrivacyPage: _openPrivacyPage,
        ),
    };
    if (pages.isEmpty) return const SizedBox.shrink();
    return IndexedStack(
      index: pages.keys.toList().indexOf(_active).clamp(0, pages.length - 1),
      sizing: StackFit.expand,
      children: [
        for (final entry in pages.entries) _tabContent(entry.key, entry.value),
      ],
    );
  }

  int _nativeSelection(int id) => _nativePageDialogs.containsKey(id) ? -2 : id;

  Future<T?> _showTabDialog<T>({
    int? tabId,
    bool hideNativePage = true,
    required WidgetBuilder builder,
  }) async {
    final id = tabId ?? _active;
    final navigator = _tabNavigators[id]?.currentState;
    if (navigator == null || !navigator.mounted) return null;
    final hidePage = id >= 0 && hideNativePage;
    final route = DialogRoute<T>(
      context: navigator.context,
      builder: builder,
    );
    if (hidePage) {
      _nativePageDialogs.update(id, (count) => count + 1, ifAbsent: () => 1);
      if (_active == id) unawaited(_send('select', -2));
    }
    try {
      final result = await navigator.push(route);
      if (hidePage) await route.completed;
      return result;
    } finally {
      if (hidePage) {
        final remaining = (_nativePageDialogs[id] ?? 1) - 1;
        if (remaining == 0) {
          _nativePageDialogs.remove(id);
          if (mounted && _active == id) unawaited(_send('select', id));
        } else {
          _nativePageDialogs[id] = remaining;
        }
      }
    }
  }

  Widget _tabContent(int id, Widget child) => ExcludeFocus(
    key: ValueKey('tab-content-$id'),
    excluding: id != _active,
    child: Navigator(
      key: _tabNavigators.putIfAbsent(id, () => GlobalKey<NavigatorState>()),
      pages: [MaterialPage<void>(key: ValueKey(id), child: child)],
      onDidRemovePage: (_) {},
    ),
  );

  void _select(int id, {bool showPage = true}) {
    _clearTabPreview();
    if (id != _playerTab) _videoTab?.hide();
    setState(() {
      _active = id;
      if (id != _playerTab) _videoControls = null;
      if (id >= 0) _lastBrowserTab = id;
      _error = null;
      _address.text = _current?.pendingUrl ?? _current?.url ?? '';
    });
    if (showPage) unawaited(_send('select', _nativeSelection(id)));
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
    _videoTab?.hide();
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
                          (tab) => matchesBrowserSearch(terms, tab.$2, tab.$3),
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

  void _bookmarkCurrentPage() {
    final tab = _current;
    if (tab != null && tab.url.isNotEmpty) {
      unawaited(_editBookmark(tab.url, tab.title));
    }
  }

  void _newTab({bool openHome = true}) {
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

  void _openSettings() {
    _addressFocus.unfocus();
    _settingsOpen = true;
    _select(_settingsTab);
  }

  void _openPasswords({String? site}) {
    _addressFocus.unfocus();
    _passwordPageSite = site;
    _passwordPageRequest++;
    _openSettings();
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
        _current?.id != id) {
      return;
    }
    final account = user.length > 513 ? user.substring(0, 513) : user;
    final key = (site, account);
    if (_dismissedLogins.contains(key)) return;
    _offeringLoginSave.add(id);
    try {
      final existing = await loadBrowserLogins();
      if (!mounted ||
          _current?.id != id ||
          existing.any(
            (login) => login.site == site && login.username == account,
          )) {
        return;
      }
      final save = await _showTabDialog<bool>(
        tabId: id,
        builder: (context) => AlertDialog(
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
          builder: (context, update) => AlertDialog(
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
    if (origin == null || _currentSitePanelOpen) return;
    _currentSitePanelOpen = true;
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
      if (!mounted || _current != tab || siteDataOrigin(tab.url) != origin) return;
      openAdvanced = await _showTabDialog<bool>(
        tabId: tab.id,
        hideNativePage: false,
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
      _currentSitePanelOpen = false;
    }
    if (mounted && openAdvanced == true) {
      _openSettings();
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
          builder: (dialogContext) => SimpleDialog(
            title: const Text('隐私保护指南'),
            children: [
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
            ],
          ),
        );
        if (mounted && next != null) await _openPrivacyPage(next);
    }
  }

  void _restoreClosedTab() {
    if (_closedTabs.isEmpty) return;
    final closed = _closedTabs.removeLast();
    final tab = _BrowserTab(_nextId++)..title = closed.title;
    _tabs.add(tab);
    _select(tab.id);
    _addressFocus.unfocus();
    unawaited(_navigate(closed.url));
  }

  void _togglePinned(_BrowserTab tab) {
    _clearTabPreview();
    setState(() {
      _tabs.remove(tab);
      tab.pinned = !tab.pinned;
      _tabs.insert(_pinnedTabCount, tab);
    });
    _revealActiveTab();
  }

  bool _isPinned(int id) => _tabs.any((tab) => tab.id == id && tab.pinned);

  void _cloneTab(int id) {
    final index = _tabs.indexWhere((tab) => tab.id == id);
    if (index < 0) return;
    final source = _tabs[index];
    final url = source.pendingUrl ?? source.url;
    final clone = _BrowserTab(_nextId++);
    _tabs.insert(source.pinned ? _pinnedTabCount : index + 1, clone);
    _select(clone.id);
    if (url.isEmpty) {
      _addressFocus.requestFocus();
    } else {
      unawaited(_navigate(url));
    }
  }

  List<int> get _visibleTabIds => [
    for (final tab in _tabs) tab.id,
    if (_downloadsOpen) _downloads,
    if (_videoTab != null) _playerTab,
    if (_castRemoteOpen) _castRemoteTab,
    if (_historyOpen) _historyTab,
    if (_bookmarksOpen) _bookmarksTab,
    if (_settingsOpen) _settingsTab,
  ];

  void _closeTabGroup(int keep, Iterable<int> ids) {
    final visible = _visibleTabIds;
    if (!visible.contains(keep)) return;
    final closing = ids
        .where((id) => visible.contains(id) && !_isPinned(id))
        .toList();
    if (closing.contains(_active)) _select(keep);
    for (final id in closing) {
      _close(id);
    }
  }

  int get _tabCount =>
      _tabs.length +
      (_downloadsOpen ? 1 : 0) +
      (_videoTab != null ? 1 : 0) +
      (_castRemoteOpen ? 1 : 0) +
      (_historyOpen ? 1 : 0) +
      (_bookmarksOpen ? 1 : 0) +
      (_settingsOpen ? 1 : 0);

  void _close(int id, {bool showPage = true}) {
    if (_isPinned(id)) return;
    _clearTabPreview();
    if (_tabCount == 1) {
      unawaited(_send('exit', id));
      return;
    }
    _tabNavigators[id]?.currentState?.popUntil((route) => route.isFirst);
    if (id != _downloads) _tabNavigators.remove(id);
    if (id == _downloads) {
      setState(() => _downloadsOpen = false);
    } else if (id == _playerTab) {
      _videoTab?.hide();
      _videoTab?.dispose();
      _videoTab = null;
      _videoFullscreenPoll?.cancel();
      _videoFullscreenFlags = 0;
      _retryVideo = null;
    } else if (id == _castRemoteTab) {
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
        if (_pageOrigin(url) != null) {
          _closedTabs.add((url: url, title: tab.title));
          if (_closedTabs.length > 32) _closedTabs.removeAt(0);
        }
        if (_castPanel?.$1 == id) {
          _castPanel = null;
          unawaited(_castDiscovery?.cancel());
          _castDiscovery = null;
        }
        if (_castOwner?.$1 == id) {
          _clearCastRemote();
          unawaited(CastManager.instance.stop());
        }
        _tabs.remove(tab);
      }
      _mobilePreviews.remove(id);
      _mobilePreviewBounds.remove(id);
      _mobilePreviewOptions.remove(id);
      unawaited(_send('close', id));
    }
    if (_active == id) {
      _select(
        id == _playerTab && _downloadsOpen
            ? _downloads
            : _tabs.isNotEmpty
            ? _tabs.last.id
            : _downloadsOpen
            ? _downloads
            : _videoTab != null
            ? _playerTab
            : _castRemoteOpen
            ? _castRemoteTab
            : _historyOpen
            ? _historyTab
            : _bookmarksOpen
            ? _bookmarksTab
            : _settingsTab,
        showPage: showPage,
      );
    } else {
      setState(() {});
    }
  }

  void _openDownloads() {
    if (widget.downloads == null) {
      unawaited(_send('showDownloads', _active));
      return;
    }
    _downloadsOpen = true;
    _downloadsMounted = true;
    _select(_downloads);
  }

  Future<void> _navigate(String input, {bool startupHome = false}) async {
    final value = input.trim();
    if (value.isEmpty) return;
    _startupHome = null;
    final explicit = Uri.tryParse(value);
    if (explicit != null &&
        explicit.scheme == 'chrome' &&
        explicit.host == 'password-manager' &&
        explicit.userInfo.isEmpty &&
        !explicit.hasPort) {
      _openPasswords();
      return;
    }
    final tab = _current;
    if (tab == null) return;
    const viewSourcePrefix = 'view-source:';
    final source = value.startsWith(viewSourcePrefix)
        ? Uri.tryParse(value.substring(viewSourcePrefix.length))
        : null;
    final viewSource = source != null &&
        (source.scheme == 'http' || source.scheme == 'https') &&
        source.host.isNotEmpty;
    final inferred = Uri.tryParse('https://$value');
    final uri =
        explicit != null &&
            (explicit.scheme == 'http' || explicit.scheme == 'https') &&
            explicit.host.isNotEmpty
        ? explicit
        : !value.contains(RegExp(r'\s')) &&
              inferred != null &&
              (inferred.host.contains('.') || inferred.host == 'localhost')
        ? inferred
        : Uri.https('www.bing.com', '/search', {'q': value});
    final target = viewSource ? '$viewSourcePrefix$source' : uri.toString();
    final navigation = ++tab.navigation;
    setState(() {
      tab.requestedPage = true;
      tab.pendingUrl = target;
      tab.connectionFailure = null;
      tab.loadingProgress = null;
      _error = null;
      _address.text = target;
    });
    _addressFocus.unfocus();
    if (!_startupBrowserReady) await WidgetsBinding.instance.endOfFrame;
    if (!mounted || !_tabs.contains(tab) || tab.navigation != navigation) {
      return;
    }
    if (!viewSource && widget.downloads != null && await _isDirectAttachment(uri)) {
      if (!mounted || !_tabs.contains(tab) || tab.navigation != navigation) {
        return;
      }
      setState(() => tab.pendingUrl = null);
      _openDownloads();
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) {
        await widget.onBrowserDownload?.call(
          uri.toString(),
          uri.pathSegments.last,
        );
      }
      return;
    }
    if (!mounted || !_tabs.contains(tab) || tab.navigation != navigation) {
      return;
    }
    if (_current != tab) {
      setState(() => tab.pendingUrl = null);
      return;
    }
    await _send(
      'navigate',
      tab.id,
      target,
      startupHome ? 'startup_home' : null,
    );
    if (mounted &&
        _current == tab &&
        tab.navigation == navigation &&
        _error != null) {
      setState(() => tab.pendingUrl = null);
    }
  }

  Future<bool> _isDirectAttachment(Uri uri) async {
    if (uri.pathSegments.isEmpty ||
        !RegExp(
          r'\.(zip|7z|rar|tar|gz|iso|exe|msi|apk)$',
          caseSensitive: false,
        ).hasMatch(uri.pathSegments.last)) {
      return false;
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final request = await client
          .headUrl(uri)
          .timeout(const Duration(seconds: 3));
      final response = await request.close().timeout(
        const Duration(seconds: 3),
      );
      return response.statusCode == HttpStatus.ok &&
          (response.headers.contentType?.mimeType ==
                  'application/octet-stream' ||
              response.headers
                      .value('content-disposition')
                      ?.toLowerCase()
                      .startsWith('attachment') ==
                  true);
    } on Exception {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Widget _tool(String label, IconData icon, VoidCallback? action) => IconButton(
    tooltip: label,
    visualDensity: VisualDensity.compact,
    onPressed: action,
    color: _ink,
    icon: Icon(icon, size: 18),
  );

  Future<void> _runBrowserTool(
    String method, {
    Map<String, int> parameters = const {},
  }) async {
    final tab = _current;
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

  Widget _buildBrowserMenu() {
    const width = 300.0;
    final itemStyle = _bookmarkMenuItemStyle.copyWith(
      minimumSize: const WidgetStatePropertyAll(Size(0, 34)),
    );
    Widget toolItem(String label, String method) => MenuItemButton(
      style: itemStyle,
      onPressed: () => unawaited(_runBrowserTool(method)),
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
            _browserMenuPanel = context;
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
                MenuItemButton(
                  style: itemStyle,
                  onPressed: _openHistory,
                  child: const _BrowserMenuLabel('浏览历史', 'Ctrl+H'),
                ),
                MenuItemButton(
                  style: itemStyle,
                  onPressed: _manageBookmarks,
                  child: const _BrowserMenuLabel('书签管理', 'Ctrl+Shift+O'),
                ),
                const Divider(height: 9, color: Color(0xffdcd5e4)),
                MenuItemButton(
                  style: itemStyle,
                  onPressed: _toggleBookmarksBar,
                  child: _BrowserMenuLabel(
                    _bookmarksBarVisible ? '隐藏书签栏' : '显示书签栏',
                    'Ctrl+Shift+B',
                  ),
                ),
                const Divider(height: 9, color: Color(0xffdcd5e4)),
                MenuItemButton(
                  style: itemStyle,
                  onPressed: _openSettings,
                  child: const _BrowserMenuLabel('设置', ''),
                ),
                if (_current?.url.isNotEmpty == true)
                  SubmenuButton(
                    style: itemStyle,
                    menuStyle: _bookmarkMenuStyle,
                    menuChildren: [
                      _BookmarkMenuPanelProbe(
                        onMount: _mountBookmarkMenuPanel,
                        onUnmount: _unmountBookmarkMenuPanel,
                        child: _devToolsTab == _active
                            ? toolItem('关闭开发者工具', 'devtoolsClose')
                            : toolItem('打开开发者工具', 'devtoolsToggle'),
                      ),
                      const Divider(height: 9, color: Color(0xffdcd5e4)),
                      toolItem('手机预览 · 竖屏', 'mobilePortrait'),
                      toolItem('手机预览 · 横屏', 'mobileLandscape'),
                      toolItem('恢复桌面预览', 'mobileDesktop'),
                    ],
                    child: const _BrowserMenuLabel('开发者工具', 'F12'),
                  ),
              ],
            ),
          ),
        ),
      ],
      builder: (_, menu, _) => IconButton(
        tooltip: '浏览器菜单',
        visualDensity: VisualDensity.compact,
        color: _ink,
        isSelected: menu.isOpen,
        style: IconButton.styleFrom(
          backgroundColor: menu.isOpen ? const Color(0xffd4c6ef) : null,
        ),
        onPressed: () {
          if (menu.isOpen) {
            menu.close();
          } else {
            _clearTabPreview();
            menu.open();
          }
        },
        icon: const Icon(Icons.menu, size: 18),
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
    double height,
  ) {
    final ids = _visibleTabIds;
    final index = ids.indexOf(id);
    final tab = _tabs.where((tab) => tab.id == id).firstOrNull;
    final left = ids.take(index).where((id) => !_isPinned(id)).toList();
    final right = ids.skip(index + 1).where((id) => !_isPinned(id)).toList();
    Widget closeItem(String label, List<int> closing) => MenuItemButton(
      style: _tabMenuItemStyle,
      onPressed: closing.isEmpty ? null : () => _closeTabGroup(id, closing),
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
            onPressed: id < 0 ? null : () => _cloneTab(id),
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
          onPressed: _closedTabs.isEmpty ? null : _restoreClosedTab,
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
            _clearTabPreview();
            setState(() => _hoveredTab = id);
            _previewDelay = Timer(
              const Duration(milliseconds: 450),
              () => unawaited(_showTabPreview(anchor, id, label)),
            );
          },
          onExit: (_) {
            if (!mounted || _hoveredTab != id) return;
            _clearTabPreview();
            setState(() => _hoveredTab = null);
          },
          child: Center(
            child: SizedBox(
              height: height,
              child: _tabBody(id, label, icon, width),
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
    } finally {
      tab.changingMute = false;
    }
  }

  Widget _tabBody(int id, String label, IconData icon, double width) {
    final selected = id == _active;
    final tab = _tabs.where((tab) => tab.id == id).firstOrNull;
    return Container(
      width: width - 4,
      margin: const EdgeInsets.only(right: 4),
      decoration: BoxDecoration(
        color: selected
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
        onTap: () => _select(id),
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
                          _tabIcon(id, icon),
                          if (tab != null && (tab.playingAudio || tab.audioMuted))
                            IconButton(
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

  Widget _connectionErrorPage(_BrowserTab tab) {
    final failure = tab.connectionFailure!;
    final code = failure.code;
    final (title, message) = failure.httpsUpgrade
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
              if (Uri.tryParse(tab.url) case final uri?)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(uri.host),
                ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: () => unawaited(_send('reload', tab.id)),
                    icon: const Icon(Icons.refresh),
                    label: const Text('重试'),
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
    final surface = CallbackShortcuts(
      bindings: {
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
                padding: const EdgeInsets.fromLTRB(8, 5, 0, 5),
                child: Row(
                  children: [
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final pinned = _pinnedTabCount;
                          final pinnedWidth = pinned * _pinnedTabWidth;
                          final count = _tabCount - pinned;
                          final stripWidth = (constraints.maxWidth - 72).clamp(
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
                          return Row(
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
                                    controller: _tabScroll,
                                    scrollDirection: Axis.horizontal,
                                    children: [
                                      for (final item in _tabs)
                                        _tab(
                                          item.id,
                                          item.title,
                                          Icons.language,
                                          item.pinned ? _pinnedTabWidth : tabWidth,
                                          tabHeight,
                                        ),
                                      if (_downloadsOpen)
                                        _tab(
                                          _downloads,
                                          '下载',
                                          Icons.download_outlined,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_videoTab case final video?)
                                        _tab(
                                          _playerTab,
                                          video.title,
                                          Icons.play_circle_outline,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_castRemoteOpen)
                                        _tab(
                                          _castRemoteTab,
                                          '投屏遥控',
                                          Icons.cast_connected,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_historyOpen)
                                        _tab(
                                          _historyTab,
                                          '浏览历史',
                                          Icons.history,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_bookmarksOpen)
                                        _tab(
                                          _bookmarksTab,
                                          '书签管理',
                                          Icons.bookmarks_outlined,
                                          tabWidth,
                                          tabHeight,
                                        ),
                                      if (_settingsOpen)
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
                              _tool('新建标签页', Icons.add, _newTab),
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
                        },
                      ),
                    ),
                    SizedBox(
                      width: 36,
                      child: KeyedSubtree(
                        key: _tabPickerAnchor,
                        child: _tool(
                          '搜索所有标签页 (Ctrl+Shift+A)',
                          Icons.manage_search,
                          _openTabPicker,
                        ),
                      ),
                    ),
                    _captionButton('最小化', Icons.remove, 'minimize', size: 14),
                    _captionButton(
                      _maximized ? '还原窗口' : '最大化',
                      _maximized ? Icons.filter_none : Icons.crop_square,
                      'maximize',
                      size: 12,
                    ),
                    _captionButton('关闭窗口', Icons.close, 'exit', size: 14),
                  ],
                ),
              ),
              if (tab != null)
                Stack(
                  children: [
                    Container(
                      height: 46,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      decoration: BoxDecoration(
                        color: const Color(0xfffaf4f7),
                        border: _bookmarksBarVisible
                            ? null
                            : const Border(
                                bottom: BorderSide(color: Color(0xffe5dceb)),
                              ),
                      ),
                      child: Row(
                        children: [
                          _tool(
                            '后退',
                            Icons.arrow_back,
                            tab.back ? () => _send('back', tab.id) : null,
                          ),
                          _tool(
                            '前进',
                            Icons.arrow_forward,
                            tab.forward ? () => _send('forward', tab.id) : null,
                          ),
                          _tool(
                            '刷新',
                            Icons.refresh,
                            tab.url.isEmpty
                                ? null
                                : () => _send('reload', tab.id),
                          ),
                          _tool('主页', Icons.home_outlined, () {
                            if (_preferences.homeUrl case final url?) {
                              unawaited(_navigate(url));
                              return;
                            }
                            _address.clear();
                            setState(() {
                              tab.url = '';
                              tab.lastVisit = null;
                              tab.requestedPage = false;
                              tab.pendingUrl = null;
                              tab.loading = false;
                              tab.connectionFailure = null;
                              tab.loadingProgress = null;
                              tab.navigation++;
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
                          SizedBox(
                            width: (MediaQuery.sizeOf(context).width * .07)
                                .clamp(12.0, 132.0),
                          ),
                          Expanded(
                            child: SizedBox(
                              height: 32,
                              child: TextField(
                                controller: _address,
                                focusNode: _addressFocus,

                                onSubmitted: _navigate,
                                textAlignVertical: TextAlignVertical.center,
                                cursorColor: const Color(0xff6448bd),
                                style: const TextStyle(fontSize: 13),
                                decoration: InputDecoration(
                                  hintText: '使用 Bing 搜索，或者输入网址',
                                  suffixIconConstraints:
                                      const BoxConstraints.tightFor(
                                        width: 34,
                                        height: 30,
                                      ),
                                  suffixIcon: IconButton(
                                    padding: EdgeInsets.zero,
                                    color: _ink,
                                    disabledColor: const Color(0xff887a98),
                                    tooltip: tab.url.isEmpty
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
                                    onPressed: tab.url.isEmpty
                                        ? null
                                        : () =>
                                              _editBookmark(tab.url, tab.title),
                                  ),
                                  hintStyle: const TextStyle(
                                    fontSize: 13,
                                    color: Color(0xff786d88),
                                  ),
                                  prefixIcon: Align(
                                    alignment: Alignment.centerLeft,
                                    widthFactor: 1,
                                    child: Container(
                                      width: 30,
                                      height: 22,
                                      margin: const EdgeInsets.only(
                                        left: 4,
                                        right: 7,
                                      ),
                                      decoration: BoxDecoration(
                                        color: const Color(0xffebe4f4),
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      child: _pageOrigin(tab.url) == null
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
                                              onPressed: () => unawaited(
                                                _openCurrentSitePanel(tab),
                                              ),
                                            ),
                                    ),
                                  ),
                                  prefixIconConstraints:
                                      const BoxConstraints.tightFor(width: 41),
                                  filled: true,
                                  fillColor: const Color(0xfff8f4fa),
                                  isDense: true,
                                  contentPadding: const EdgeInsets.only(
                                    right: 12,
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(16),
                                    borderSide: const BorderSide(
                                      color: Color(0xffd9d0e0),
                                    ),
                                  ),
                                  disabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(16),
                                    borderSide: const BorderSide(
                                      color: Color(0xffe5dce9),
                                    ),
                                  ),
                                  focusedBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(16),
                                    borderSide: const BorderSide(
                                      color: Color(0xff7951ca),
                                      width: 2,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          _tool(
                            '打开下载选项卡',
                            Icons.download_outlined,
                            _openDownloads,
                          ),
                          SizedBox(
                            width:
                                ((MediaQuery.sizeOf(context).width - 640) * .14)
                                    .clamp(0.0, 210.0),
                          ),
                          _buildBrowserMenu(),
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
                ),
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
                child: _buildTabContent(),
              ),
            ],
          ),
        ),
      ),
    );
    final splitter = _devToolsSplitter;
    final pixel = 1 / View.of(context).devicePixelRatio;
    return Stack(
      fit: StackFit.expand,
      children: [
        surface,
        if (splitter != null && splitter.id == _active)
          Positioned.fromRect(
            rect: splitter.bounds,
            child: IgnorePointer(
              child: ColoredBox(
                color: splitter.active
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
                    if (splitter.active)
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
    width: 46,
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

class _BrowserMenuLabel extends StatelessWidget {
  const _BrowserMenuLabel(this.label, this.shortcut);

  final String label;
  final String shortcut;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(child: Text(label, style: const TextStyle(fontSize: 13))),
      const SizedBox(width: 12),
      Text(
        shortcut,
        style: const TextStyle(fontSize: 12, color: Color(0xff665d72)),
      ),
    ],
  );
}
