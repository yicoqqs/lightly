import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_browser_profile.dart';
import 'android_storage.dart';
import 'browser_chrome.dart';
import 'browser_navigation.dart';
import 'browser_settings.dart';
import 'browser_sync.dart';
import 'quark_session_sync.dart';
import 'download_settings.dart';

const _viewType = 'clear_download/mobile_browser';
const _tabLimit = 12;

typedef _Page = AndroidBookmark;

class _Tab {
  _Tab(this.id, [this.url]);

  final int id;
  String? url;
  String? visitedUrl;
  String title = '';
  int progress = 100;
  bool back = false;
  bool forward = false;

  String get label => title.isNotEmpty ? title : url ?? '新标签页';
}

class AndroidBrowserHome extends StatefulWidget {
  const AndroidBrowserHome({
    super.key,
    required this.downloads,
    required this.onDownload,
    this.profileDirectory,
    this.onSyncedDownloadSettings,
    this.onSyncedQuarkSession,
  });

  final Widget downloads;
  final Future<void> Function(String url, String? filename) onDownload;
  final Directory? profileDirectory;
  final VoidCallback? onSyncedDownloadSettings;
  final Future<void> Function()? onSyncedQuarkSession;

  @override
  State<AndroidBrowserHome> createState() => _AndroidBrowserHomeState();
}

class _AndroidBrowserHomeState extends State<AndroidBrowserHome> {
  final _address = TextEditingController();
  final _addressFocus = FocusNode();
  final _tabs = [_Tab(0)];
  final _bookmarks = <_Page>[];
  final _history = <_Page>[];
  final _pending = Queue<({String url, String? filename})>();
  AndroidBrowserProfile? _profile;
  BrowserSync? _sync;
  BrowserPreferences _preferences = const BrowserPreferences();
  bool _bookmarkBar = false;
  bool _openBookmarksInNewTab = true;
  int _appliedSyncRevision = 0;
  int _resetSyncRevision = 0;
  MethodChannel? _web;
  int _nextId = 1;
  final _navigation = BrowserNavigation();
  bool get _downloadsOpen => _navigation.downloadsOpen;
  bool get _showDownloads => _navigation.showingDownloads;
  bool _webCreated = false;
  bool _restoreTabs = true;
  bool _reading = false;
  bool _readAgain = false;
  bool _handlingDownload = false;

  int get _selected =>
      _tabs.indexWhere((tab) => tab.id == _navigation.lastWebTab);
  _Tab get _current => _tabs[_selected];

  @override
  void initState() {
    super.initState();
    _addressFocus.addListener(_selectAddressOnFocus);
    if (widget.profileDirectory case final directory?) {
      _profile = AndroidBrowserProfile(directory);
      _sync = BrowserSync(
        directory,
        clearLocalPasswords: _clearBrowserProfile,
        quarkSessions: Platform.isAndroid
            ? LocalQuarkSessionStore(
                directory,
                onAndroidChanged: widget.onSyncedQuarkSession,
              )
            : null,
      )..addListener(_syncChanged);
    }
    unawaited(_initializeBrowserProfile());
    androidDownloads.setMethodCallHandler((call) async {
      if (call.method == 'linksAvailable' ||
          call.method == 'downloadsRequested') {
        unawaited(_readAndroidRequests());
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_readAndroidRequests());
    });
  }

  @override
  void dispose() {
    androidDownloads.setMethodCallHandler(null);
    _sync?.dispose();
    _web?.setMethodCallHandler(null);
    _address.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  List<Object?> _decodeList(Object? value) {
    if (value is! String) return const [];
    try {
      final list = jsonDecode(value);
      return list is List ? List<Object?>.from(list) : const [];
    } on FormatException {
      return const [];
    }
  }

  Iterable<_Page> _decodePages(Object? value) sync* {
    for (final row in _decodeList(value)) {
      if (row is! Map) continue;
      final url = row['url'];
      final title = row['title'];
      if (url is String && browserWebAddress(url) != null) {
        yield (
          title: title is String && title.isNotEmpty ? title : url,
          url: url,
          folder: null,
        );
      }
    }
  }

  Future<void> _initializeBrowserProfile() async {
    await _loadBrowserData();
    if (!mounted) return;
    final profile = _profile;
    if (profile == null) return;
    try {
      DownloadSettingsStore(
        File('${profile.directory.path}/settings.json'),
      ).migrateAndroidDirectory();
    } on Exception {
      // The settings page can repair a malformed local settings file.
    }
    _refreshProfile();
    if (_restoreTabs && !_showDownloads && _preferences.openHomeInNewTabs) {
      _navigate(_preferences.homeUrl!);
    }
    await _sync?.initialize();
  }

  Future<void> _clearBrowserProfile() async {
    await const MethodChannel(
      'clear_download/browser_passwords',
    ).invokeMethod<void>('clear');
    await androidDownloads.invokeMethod<void>('clearBrowserData', {
      'history': true,
    });
    if (mounted) setState(_history.clear);
  }

  void _syncChanged() {
    final sync = _sync!;
    if (!mounted ||
        (sync.appliedDataRevision == _appliedSyncRevision &&
            sync.localDataRevision == _resetSyncRevision)) {
      return;
    }
    _appliedSyncRevision = sync.appliedDataRevision;
    _resetSyncRevision = sync.localDataRevision;
    _refreshProfile();
    widget.onSyncedDownloadSettings?.call();
  }

  void _refreshProfile() {
    final profile = _profile!;
    try {
      final bookmarks = profile
          .readBookmarks()
          .where((page) => browserWebAddress(page.url) != null)
          .toList();
      final bar = profile.bookmarkBar;
      final openInNewTab = profile.openBookmarksInNewTab;
      setState(() {
        _bookmarks
          ..clear()
          ..addAll(bookmarks);
        _preferences = profile.preferences;
        _bookmarkBar = bar;
        _openBookmarksInNewTab = openInNewTab;
      });
    } on Exception {
      _message('无法读取本机书签或浏览器设置');
    }
  }

  Future<void> _loadBrowserData() async {
    try {
      final data = await androidDownloads.invokeMapMethod<String, Object?>(
        'readBrowserData',
      );
      if (!mounted || data == null) return;
      final legacyBookmarks = _decodePages(
        data['bookmarks'],
      ).take(500).toList();
      setState(() {
        if (_profile == null) _bookmarks.addAll(legacyBookmarks);
        _history.addAll(_decodePages(data['history']).take(200));
        final urls = _decodeList(
          data['tabs'],
        ).whereType<String>().map(browserWebAddress).whereType<Uri>().toList();
        if (_restoreTabs && urls.isNotEmpty) {
          _tabs.addAll(
            urls.take(_tabLimit - 1).map((value) {
              final url = value.toString();
              return _Tab(_nextId++, url)..visitedUrl = url;
            }),
          );
        }
      });
      if (_profile case final profile? when legacyBookmarks.isNotEmpty) {
        profile.importLegacyBookmarks(legacyBookmarks);
        await androidDownloads.invokeMethod<void>('clearBrowserData');
      }
    } on PlatformException {
      // Browser data is optional at startup.
    } on FileSystemException {
      _message('无法迁移本机书签，保留原记录');
    }
  }

  Future<void> _saveData(Map<String, Object> data) async {
    try {
      await androidDownloads.invokeMethod<void>('saveBrowserData', data);
    } on PlatformException {
      // Browsing can continue with the current session.
    }
  }

  void _saveTabs() => unawaited(
    _saveData({
      'tabs': jsonEncode(_tabs.map((tab) => tab.visitedUrl ?? '').toList()),
    }),
  );

  void _savePages(String key, List<_Page> pages) => unawaited(
    _saveData({
      key: jsonEncode(
        pages.map((page) => {'title': page.title, 'url': page.url}).toList(),
      ),
    }),
  );

  Future<void> _readAndroidRequests() async {
    if (!mounted) return;
    _readAgain = true;
    if (_reading) return;
    _reading = true;
    try {
      while (mounted && _readAgain) {
        _readAgain = false;
        final open = await androidDownloads.invokeMethod<bool>(
          'takeDownloadsRequest',
        );
        if (!mounted) return;
        if (open == true) _openDownloads();
        while (mounted) {
          final link = await androidDownloads.invokeMethod<String>(
            'takeIncomingLink',
          );
          if (!mounted || link == null) break;
          _queueDownload(link);
        }
      }
    } on PlatformException {
      _message('无法读取 Android 分享的下载链接');
    } finally {
      _reading = false;
    }
  }

  void _queueDownload(String url, [String? filename]) {
    _pending.add((url: url, filename: filename));
    if (!_handlingDownload) unawaited(_drainDownloads());
  }

  Future<void> _drainDownloads() async {
    _handlingDownload = true;
    try {
      while (mounted && _pending.isNotEmpty) {
        final request = _pending.removeFirst();
        _openDownloads();
        await WidgetsBinding.instance.endOfFrame;
        if (mounted) await widget.onDownload(request.url, request.filename);
      }
    } finally {
      _handlingDownload = false;
    }
  }

  void _message(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  void _connectWeb(int id) {
    if (!mounted) return;
    final channel = MethodChannel('$_viewType/$id');
    _web = channel;
    channel.setMethodCallHandler((call) async {
      if (!mounted || call.arguments is! Map) return;
      final data = Map<Object?, Object?>.of(call.arguments as Map);
      final index = _tabs.indexWhere((tab) => tab.id == data['id']);
      if (index < 0) return;
      final tab = _tabs[index];
      final url = data['url'] as String?;
      if (url == null) return;
      if (call.method == 'linkOptions') {
        if (!_showDownloads && index == _selected) unawaited(_linkOptions(url));
        return;
      }
      if (call.method == 'download') {
        setState(() {
          final page = browserWebAddress(data['page'] as String?)?.toString();
          tab.url = page != url ? page ?? tab.visitedUrl : tab.visitedUrl;
          tab.progress = 100;
          if (index == _selected) _updateAddress();
        });
        _queueDownload(url, data['filename'] as String?);
      } else if (call.method == 'page') {
        final visited = data['visited'] == true;
        setState(() {
          tab.url = url;
          tab.title = (data['title'] as String?)?.trim() ?? '';
          tab.progress = data['progress'] as int? ?? 100;
          tab.back = data['back'] == true;
          tab.forward = data['forward'] == true;
          if (visited) tab.visitedUrl = url;
          if (index == _selected && !_addressFocus.hasFocus) _updateAddress();
        });
        if (visited) {
          if (_preferences.recordHistory && _sync?.clearingLocalData != true) {
            _history.removeWhere((page) => page.url == url);
            _history.insert(0, (title: tab.label, url: url, folder: null));
            if (_history.length > 200) _history.removeLast();
            _savePages('history', _history);
          }
          _saveTabs();
        }
      }
    });
    _selectWeb();
  }

  Future<void> _command(String name, _Tab tab, [String? url]) async {
    try {
      await _web?.invokeMethod<void>(name, {'id': tab.id, 'url': url});
    } on PlatformException {
      _message('无法操作网页，请重试');
    }
  }

  void _selectWeb() {
    final tab = _current;
    unawaited(_command('select', tab, tab.url));
  }

  void _updateAddress() {
    final value = _current.url ?? '';
    if (_address.text != value) _address.text = value;
  }

  void _selectAddressOnFocus() {
    final value = _address.text;
    if (!_addressFocus.hasFocus || value.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _addressFocus.hasFocus && _address.text == value) {
        _address.selection = TextSelection(
          baseOffset: 0,
          extentOffset: value.length,
        );
      }
    });
  }

  void _navigate(String input) {
    final value = input.trim();
    if (value.isEmpty) return;
    if (Uri.tryParse(value)?.scheme == 'magnet') {
      _queueDownload(value);
      return;
    }
    final uri = resolveBrowserInput(value)!;
    final tab = _current;
    _addressFocus.unfocus();
    setState(() {
      _restoreTabs = false;
      _navigation.select(tab.id);
      _webCreated = true;
      tab.url = uri.toString();
      tab.progress = 0;
      _updateAddress();
    });
    unawaited(_command('navigate', tab, tab.url));
  }

  void _openDownloads() {
    _addressFocus.unfocus();
    if (_showDownloads) return;
    setState(() => _navigation.select(browserDownloadsTab));
  }

  void _showWebTab(int index) {
    _addressFocus.unfocus();
    setState(() {
      _restoreTabs = false;
      _navigation.select(_tabs[index].id);
      _webCreated |= _current.url != null;
      _updateAddress();
    });
    _selectWeb();
    _saveTabs();
  }

  void _openHome() {
    if (_preferences.homeUrl case final url?) {
      _navigate(url);
      return;
    }
    final index = _selected;
    final tab = _tabs[index];
    _tabs[index] = _Tab(_nextId++);
    unawaited(_command('close', tab));
    _showWebTab(index);
  }

  void _newTab({String? url}) {
    if (_tabs.length >= _tabLimit) {
      _message('最多可打开 $_tabLimit 个网页标签');
      return;
    }
    _tabs.add(_Tab(_nextId++));
    _showWebTab(_tabs.length - 1);
    final target =
        url ?? (_preferences.openHomeInNewTabs ? _preferences.homeUrl : null);
    if (target != null) _navigate(target);
  }

  Future<void> _linkOptions(String url) async {
    if (browserWebAddress(url) == null) return;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(url, maxLines: 1, overflow: TextOverflow.ellipsis),
              titleTextStyle: Theme.of(context).textTheme.bodySmall,
            ),
            ListTile(
              title: const Text('在新标签页打开'),
              leading: const Icon(Icons.open_in_new),
              onTap: () => Navigator.pop(context, 'open'),
            ),
            ListTile(
              title: const Text('复制链接'),
              leading: const Icon(Icons.link),
              onTap: () => Navigator.pop(context, 'copy'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'open') _newTab(url: url);
    if (action == 'copy') await Clipboard.setData(ClipboardData(text: url));
  }

  void _closeTab(int index) {
    _restoreTabs = false;
    final selected = _selected;
    final tab = _tabs.removeAt(index);
    unawaited(_command('close', tab));
    if (_tabs.isEmpty) _tabs.add(_Tab(_nextId++));
    final next = (index < selected ? selected - 1 : selected).clamp(
      0,
      _tabs.length - 1,
    );
    if (_showDownloads) {
      setState(() => _navigation.replaceWebTab(tab.id, _tabs[next].id));
      _saveTabs();
    } else {
      _showWebTab(next);
    }
  }

  void _closeDownloads() {
    final previous = _navigation.closeDownloads(_tabs.map((tab) => tab.id));
    if (previous == null) {
      setState(() {});
    } else {
      _showWebTab(_tabs.indexWhere((tab) => tab.id == previous));
    }
  }

  Future<void> _chooseTab() async {
    _addressFocus.unfocus();
    final action = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (context) => FractionallySizedBox(
        heightFactor: .65,
        child: StatefulBuilder(
          builder: (context, update) => Column(
            children: [
              ListTile(
                title: Text(
                  '标签页',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                trailing: BrowserActionButton(
                  command: BrowserCommand.newTab,
                  onPressed: () => Navigator.pop(context, -2),
                ),
              ),
              Expanded(
                child: ListView(
                  children: [
                    for (var index = 0; index < _tabs.length; index++)
                      ListTile(
                        leading: Icon(
                          _tabs[index].url == null
                              ? Icons.home_outlined
                              : Icons.public,
                        ),
                        selected: !_showDownloads && index == _selected,
                        title: Text(
                          _tabs[index].label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () => Navigator.pop(context, _tabs[index].id),
                        trailing: IconButton(
                          tooltip: '关闭标签页',
                          onPressed: () => update(() => _closeTab(index)),
                          icon: const Icon(Icons.close),
                        ),
                      ),
                    if (_downloadsOpen)
                      ListTile(
                        selected: _showDownloads,
                        leading: const Icon(Icons.download_outlined),
                        title: const Text('下载'),
                        onTap: () =>
                            Navigator.pop(context, browserDownloadsTab),
                        trailing: IconButton(
                          tooltip: '关闭下载标签页',
                          onPressed: () => update(_closeDownloads),
                          icon: const Icon(Icons.close),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == -2) {
      _newTab();
    } else if (action == browserDownloadsTab) {
      _openDownloads();
    } else {
      final index = _tabs.indexWhere((tab) => tab.id == action);
      if (index >= 0) _showWebTab(index);
    }
  }

  bool get _bookmarked => _bookmarks.any((page) => page.url == _current.url);

  void _toggleBookmark() {
    final url = _current.url;
    final profile = _profile;
    if (url == null || profile == null || _sync?.clearingLocalData == true) {
      return;
    }
    try {
      final added = profile.toggleBookmark(url, _current.label);
      _refreshProfile();
      _message(added ? '已添加书签' : '已移除书签');
    } on Exception {
      _message('无法保存书签');
    }
  }

  Future<void> _showPages(
    String title,
    List<_Page> pages, {
    bool bookmarks = false,
  }) async {
    final url = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => Column(
        children: [
          ListTile(
            title: Text(
              title,
              style: Theme.of(sheetContext).textTheme.titleLarge,
            ),
          ),
          Expanded(
            child: pages.isEmpty
                ? const Center(child: Text('暂无记录'))
                : ListView.builder(
                    itemCount: pages.length,
                    itemBuilder: (context, index) {
                      final page = pages[index];
                      return ListTile(
                        title: Text(
                          page.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          page.folder == null
                              ? page.url
                              : '${page.folder}\n${page.url}',
                          maxLines: page.folder == null ? 1 : 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () => Navigator.pop(sheetContext, page.url),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
    if (mounted && url != null) {
      if (bookmarks && _openBookmarksInNewTab) {
        _newTab(url: url);
      } else {
        _navigate(url);
      }
    }
  }

  void _openSettings() {
    final sync = _sync;
    final profile = _profile;
    if (sync == null || profile == null) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageContext) => Scaffold(
          appBar: AppBar(title: const Text('浏览器设置')),
          body: SafeArea(
            child: ListenableBuilder(
              listenable: sync,
              builder: (_, _) => StatefulBuilder(
                builder: (_, refreshSettings) => BrowserSettingsPage(
                  preferences: _preferences,
                  sync: sync,
                  onSave: (preferences) {
                    if (sync.clearingLocalData) return false;
                    try {
                      preferences.save(profile.preferencesFile);
                      refreshSettings(() => _preferences = preferences);
                      return true;
                    } on FileSystemException {
                      _message('无法保存浏览器设置');
                      return false;
                    }
                  },
                  onOpenHistory: () {
                    Navigator.pop(pageContext);
                    unawaited(_showPages('浏览历史', _history));
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _toggleBookmarkBar() {
    if (_sync?.clearingLocalData == true) return;
    try {
      _profile!.bookmarkBar = !_bookmarkBar;
      _refreshProfile();
    } on FileSystemException {
      _message('无法保存书签栏设置');
    }
  }

  Future<void> _pickMedia() async {
    try {
      await androidDownloads.invokeMethod<void>('pickMedia');
    } on PlatformException {
      _message('无法打开文件选择器');
    }
  }

  Future<void> _sharePage() async {
    try {
      await androidDownloads.invokeMethod<void>('sharePage', {
        'url': _current.url,
      });
    } on PlatformException {
      _message('无法分享当前网页');
    }
  }

  Widget _button(IconData icon, String label, VoidCallback? onPressed) =>
      IconButton(
        icon: Icon(icon),
        tooltip: label,
        color: BrowserChrome.ink,
        onPressed: onPressed,
      );

  Widget _tabsButton() => IconButton(
    tooltip: '标签页',
    onPressed: _chooseTab,
    icon: Container(
      width: 22,
      height: 22,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        border: Border.all(color: BrowserChrome.ink, width: 1.7),
        borderRadius: BorderRadius.circular(5),
      ),
      child: ExcludeSemantics(
        child: Text(
          '${_tabs.length + (_downloadsOpen ? 1 : 0)}',
          style: const TextStyle(fontSize: 12, color: BrowserChrome.ink),
        ),
      ),
    ),
  );

  Widget _addressBar() => Padding(
    padding: const EdgeInsets.fromLTRB(4, 6, 12, 6),
    child: Row(
      children: [
        BrowserActionButton(command: BrowserCommand.home, onPressed: _openHome),
        Expanded(
          child: BrowserAddressField(
            controller: _address,
            focusNode: _addressFocus,
            onSubmitted: _navigate,
            trailing: _current.url == null
                ? null
                : BrowserActionButton(
                    command: BrowserCommand.reload,
                    onPressed: () => unawaited(_command('reload', _current)),
                  ),
          ),
        ),
      ],
    ),
  );

  Widget _newTabPage() => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Image.asset(
            'assets/red-pony-swallow.png',
            width: 72,
            height: 72,
            cacheWidth: 192,
            excludeFromSemantics: true,
          ),
          const SizedBox(height: 8),
          Text(
            '轻',
            style: Theme.of(
              context,
            ).textTheme.headlineMedium?.copyWith(color: BrowserChrome.ink),
          ),
          const SizedBox(height: 18),
          OutlinedButton.icon(
            onPressed: _addressFocus.requestFocus,
            style: OutlinedButton.styleFrom(
              foregroundColor: BrowserChrome.ink,
              side: const BorderSide(color: BrowserChrome.outline),
            ),
            icon: const Icon(Icons.search),
            label: const Text('搜索或输入网址'),
          ),
        ],
      ),
    ),
  );

  Widget _browserMenu() => MenuAnchor(
    menuChildren: [
      BrowserMenuItem(command: BrowserCommand.newTab, onPressed: _newTab),
      BrowserMenuItem(
        command: BrowserCommand.history,
        onPressed: () => _showPages('浏览历史', _history),
      ),
      BrowserMenuItem(
        command: BrowserCommand.bookmarks,
        onPressed: () => _showPages('书签管理', _bookmarks, bookmarks: true),
      ),
      if (_profile != null) ...[
        BrowserMenuItem(
          command: _bookmarkBar
              ? BrowserCommand.hideBookmarksBar
              : BrowserCommand.showBookmarksBar,
          onPressed: _toggleBookmarkBar,
        ),
        BrowserMenuItem(
          command: BrowserCommand.settings,
          onPressed: _openSettings,
        ),
      ],
      MenuItemButton(
        leadingIcon: const Icon(Icons.folder_open_outlined),
        onPressed: _pickMedia,
        child: const Text('打开本地 PDF 或视频'),
      ),
      MenuItemButton(
        leadingIcon: const Icon(Icons.share_outlined),
        onPressed: _current.url == null ? null : _sharePage,
        child: const Text('分享网页'),
      ),
    ],
    builder: (_, menu, _) =>
        BrowserMenuButton(controller: menu, onOpening: _addressFocus.unfocus),
  );

  Widget _browser() {
    final tab = _current;
    return Column(
      children: [
        _addressBar(),
        if (_bookmarkBar && _bookmarks.isNotEmpty)
          SizedBox(
            height: 40,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: _bookmarks.length,
              itemBuilder: (_, index) {
                final bookmark = _bookmarks[index];
                return TextButton(
                  onPressed: () => _openBookmarksInNewTab
                      ? _newTab(url: bookmark.url)
                      : _navigate(bookmark.url),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 140),
                    child: Text(
                      bookmark.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                );
              },
            ),
          ),
        SizedBox(
          height: 2,
          child: tab.progress < 100 && tab.url != null
              ? LinearProgressIndicator(
                  color: BrowserChrome.accent,
                  value: tab.progress == 0 ? null : tab.progress / 100,
                )
              : const ColoredBox(color: BrowserChrome.outline),
        ),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_webCreated)
                Offstage(
                  offstage: tab.url == null,
                  child: AndroidView(
                    viewType: _viewType,
                    onPlatformViewCreated: _connectWeb,
                  ),
                ),
              if (tab.url == null) _newTabPage(),
            ],
          ),
        ),
        const Divider(height: 1, color: BrowserChrome.outline),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            BrowserActionButton(
              command: BrowserCommand.back,
              onPressed: tab.back
                  ? () => unawaited(_command('back', tab))
                  : null,
            ),
            BrowserActionButton(
              command: BrowserCommand.forward,
              onPressed: tab.forward
                  ? () => unawaited(_command('forward', tab))
                  : null,
            ),
            _button(
              _bookmarked ? Icons.star : Icons.star_border,
              _bookmarked ? '移除书签' : '添加书签',
              tab.url != null ? _toggleBookmark : null,
            ),
            BrowserActionButton(
              command: BrowserCommand.downloads,
              onPressed: _openDownloads,
            ),
            _tabsButton(),
            _browserMenu(),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_showDownloads && !_current.back,
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) return;
      if (_showDownloads) {
        _showWebTab(_selected);
      } else if (_current.back) {
        unawaited(_command('back', _current));
      }
    },
    child: Scaffold(
      backgroundColor: BrowserChrome.surface,
      body: SafeArea(
        bottom: !_showDownloads,
        child: IndexedStack(
          index: _showDownloads ? 1 : 0,
          children: [
            ExcludeFocus(excluding: _showDownloads, child: _browser()),
            Column(
              children: [
                Row(
                  children: [
                    _button(
                      Icons.arrow_back,
                      '返回网页',
                      () => _showWebTab(_selected),
                    ),
                    Expanded(
                      child: Text(
                        '下载',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    _tabsButton(),
                  ],
                ),
                const Divider(height: 1),
                Expanded(child: widget.downloads),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
