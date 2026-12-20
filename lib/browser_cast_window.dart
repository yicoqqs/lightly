part of 'browser_home.dart';

/// Coordinates one Windows browser window. The session belongs to the window,
/// not to the remote tab, which can be opened, closed or detached at any time.
class _DesktopCasting {
  _DesktopCasting(this.home);
  final _BrowserHomeState home;
  static const remoteId = _BrowserHomeState._castRemoteTab;
  static const channel = _BrowserHomeState._channel;
  late final preferences =
      home.widget.castPreferences ?? CastPreferences.instance;
  late final store = CastRecoveryStore(
    home.widget.privateBrowser || home._bookmarkFile == null
        ? null
        : File.fromUri(
            home._bookmarkFile!.parent.uri.resolve('cast-resume.json'),
          ),
  );
  CastSession? get session => home._ownedCastSession;
  bool background = false;
  bool _exiting = false;
  bool _trayBusy = false;
  bool _openingHub = false;
  int? _closingTab;
  ModalRoute<dynamic>? _closePrompt;
  bool get hidingPlayer => _closingTab == _BrowserHomeState._playerTab;
  String? _recordId;
  CastRecovery? interrupted;
  CastRecovery? resuming;
  Timer? _timer;
  String? notice;
  Timer? _noticeDismissal;
  String? _page;
  String? _owner;
  String? _lastSave;
  String? _directUrl;
  String? _fingerprint;
  Map<String, Object?>? _lastState;
  _DetachedBrowserWindow? mini;
  bool pinned = true;
  bool _creatingMini = false;

  void initialize() {
    if (!Platform.isWindows) return;
    preferences.addListener(_configure);
    _configure();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!home.mounted || session != null) return;
      final current = CastManager.instance.session;
      if (current != null && current.active) {
        bind(current);
        if (preferences.autoOpenRemote) home._openCastRemote();
      } else if (store.file != null && home.widget.downloads != null) {
        unawaited(_readInterrupted());
      }
    });
  }

  Future<void> _readInterrupted() async {
    final last = await store.read();
    if (!home.mounted || last == null || session != null || home._castBusy) {
      return;
    }
    if (last.recordId != null) {
      try {
        home._videoPlaybackRecords.refresh();
        if (last.resumeRecord(home._videoPlaybackRecords.records) == null) {
          await store.forget(last.owner);
          return;
        }
      } on FileSystemException {
        return;
      }
    }
    interrupted = last;
    home._updateCastUi();
    if (preferences.checkOnStartup &&
        home.widget.initialVideo == null &&
        home.widget.initialUrl == null &&
        home._active == 0) {
      await openHub(home._active, startup: true);
    }
  }

  void _configure() {
    CastManager.instance
      ..defaultResolution = preferences.originalResolution
          ? CastTranscodeResolution.source
          : CastTranscodeResolution.compatible
      ..restoreSpeed = preferences.restoreSpeed
      ..restoreVolume = preferences.restoreVolume;
    if (session != null) _updateState();
  }

  void reset() {
    preferences.reload();
    interrupted = null;
    _owner = null;
  }

  void dispose() {
    if (!Platform.isWindows) return;
    preferences.removeListener(_configure);
    _noticeDismissal?.cancel();
    _timer?.cancel();
    session?.removeListener(_updateState);
    session?.onEnded = null;
  }

  /// One-way state notifications also let the host intercept Alt+F4 and a
  /// close on the very last tab before Flutter or CEF starts tearing down.
  Future<bool> _native(String method, [Map<String, Object?>? data]) =>
      home._sendTabDrag(method, {'id': remoteId, ...?data});

  void _updateState() {
    final current = session;
    if (current == null || !current.active || !home.mounted || _exiting) return;
    final state = <String, Object?>{
      'active': true,
      'preventSleep': preferences.preventSleep,
      'title': current.title,
      'device': current.device.name,
      'playing': current.diagnostics.transport == 'PLAYING',
      'playlist': (current.playlist?.items.length ?? 0) > 1,
    };
    if (!mapEquals(_lastState, state)) {
      _lastState = state;
      unawaited(
        _native('castWindowState', state).then((ok) {
          if (!ok && identical(_lastState, state)) _lastState = null;
        }),
      );
    }
    if (!current.switching &&
        _directUrl !=
            (current.webMode == WebCastMode.direct ? current.mediaUrl : null)) {
      unawaited(_checkpoint());
    }
  }

  void bind(CastSession current, {String? page, String? recordId}) {
    if (identical(current, session)) return;
    final previous = session;
    home._ownedCastSession = current;
    if (!Platform.isWindows) return;
    _exiting = false;
    previous?.removeListener(_updateState);
    previous?.onEnded = null;
    _timer?.cancel();
    final obsolete = _owner ?? interrupted?.owner;
    if (obsolete != null) unawaited(store.forget(obsolete));
    interrupted = null;
    _page = CastRecovery.publicPage(page);
    _recordId = recordId;
    _owner = store.file == null
        ? null
        : '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}';
    _lastSave = _directUrl = _fingerprint = null;
    current.onEnded = (reason) {
      if (home.mounted && identical(session, current)) {
        unawaited(_rendererEnded(reason));
      }
    };
    current.addListener(_updateState);
    _updateState();
    if (_owner != null) {
      unawaited(_checkpoint());
      _timer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => unawaited(_checkpoint()),
      );
    }
    home._updateCastUi();
  }

  Future<void> _checkpoint() async {
    final owner = _owner;
    final current = session;
    if (owner == null ||
        current == null ||
        !current.active ||
        current.switching) {
      return;
    }
    final direct = current.webMode == WebCastMode.direct
        ? current.mediaUrl
        : null;
    if (_directUrl != direct) {
      _directUrl = direct;
      _fingerprint = null;
      if (direct != null) {
        final digest = await CastManager.mediaFingerprint(direct);
        if (_owner != owner || !current.active || _directUrl != direct) return;
        _fingerprint = digest;
      }
    }
    if (direct != null && _fingerprint == null) return;
    VideoPlaybackRecord? local;
    if (current.webMode == null) {
      final records = home._videoPlaybackRecords;
      if (File(current.media).isAbsolute) {
        local = records.recordForPath(current.media);
      } else {
        // An in-progress download uses a temporary engine URL. Only keep
        // the identifier of the corresponding playback record.
        local = records.records.where((e) => e.id == _recordId).firstOrNull;
      }
    }
    if (local == null && _fingerprint == null && _page == null) {
      if (_lastSave != null) {
        _lastSave = null;
        await store.forget(owner);
      }
      return;
    }
    final last = CastRecovery(
      owner: owner,
      title: current.title,
      device: current.device.name,
      udn: current.device.udn,
      positionMs:
          current.cachedSourcePosition?.inMilliseconds ??
          local?.positionMs ??
          0,
      volume: current.cachedVolume,
      speed: current.playbackSpeed,
      resolution: current.transcodeResolution,
      mode: current.playlist?.mode ?? VideoPlaylistMode.sequential,
      recordId: local?.id,
      recordTime: local?.playedAt.microsecondsSinceEpoch,
      page: _page,
      fingerprint: _fingerprint,
    );
    final encoded = jsonEncode(last.toJson());
    if (_lastSave == encoded) return;
    final first = _lastSave == null;
    _lastSave = encoded;
    await store.save(last, first: first);
  }

  void unbind({bool keepRecovery = false}) {
    if (!Platform.isWindows) return;
    _timer?.cancel();
    session?.removeListener(_updateState);
    session?.onEnded = null;
    final route = _closePrompt;
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
    final owner = _owner;
    _owner = null;
    if (!keepRecovery && owner != null) unawaited(store.forget(owner));
    _lastState = null;
    _directUrl = _fingerprint = _lastSave = null;
    if (!_exiting) unawaited(_native('castWindowState', {'active': false}));
    home._updateCastUi();
  }

  Future<void> _rendererEnded(CastEndReason reason) async {
    final panel = home._castOwner;
    if (panel != null) {
      unawaited(home._publishWebCastState(panel, {'casting': false}));
    }
    final disconnected = reason == CastEndReason.disconnected;
    final error = session?.playlistError;
    final quit = background && preferences.exitAfterCast;
    if (quit) _exiting = true;
    if (disconnected && _lastSave != null) {
      interrupted = CastRecovery.decode(_lastSave!);
    }
    home._clearCastRemote(keepRecovery: disconnected);
    if (quit) {
      await _exit();
    } else {
      background = false;
      _notice(switch (reason) {
        CastEndReason.completed => '投屏播放已结束',
        CastEndReason.replaced => '电视已切换到其他内容，遥控已断开',
        CastEndReason.stopped => '电视已结束投屏',
        CastEndReason.nextUnavailable => error ?? '下一集不可用，投屏已结束',
        CastEndReason.disconnected => '电视长时间未响应，已断开投屏',
      });
    }
  }

  void _notice(String message) {
    if (!home.mounted) return;
    // The CEF child covers the content area, so show feedback in the chrome.
    notice = message;
    home._updateCastUi();
    _noticeDismissal?.cancel();
    _noticeDismissal = Timer(const Duration(seconds: 4), dismissNotice);
  }

  void dismissNotice() {
    notice = null;
    if (home.mounted) home._updateCastUi();
  }

  Future<void> showRemote() async {
    if (await _native('castShow') && home.mounted && session != null) {
      background = false;
      home._openCastRemote();
    }
  }

  Future<void> command(String command) async {
    if (!Platform.isWindows || !home.mounted) return;
    if (command == 'shown') {
      _exiting = false;
      background = false;
      home._updateCastUi();
      return;
    }
    if (_exiting) return;
    if (command == 'open' || command == 'remote') {
      background = false;
      home._updateCastUi();
      if (session != null && (command == 'remote' || mini != null)) {
        home._openCastRemote();
      }
      return;
    }
    if (command == 'close') {
      await _requestClose();
      return;
    }
    final current = session;
    if (current == null || !current.active || home._castBusy) return;
    if (command == 'exit' || command == 'stop') {
      final quit =
          command == 'exit' || (background && preferences.exitAfterCast);
      _exiting = quit;
      home._castBusy = true;
      try {
        // Stopping from the tray must not unpause a hidden player.
        try {
          await CastManager.instance.stop(expected: current);
        } catch (error) {
          // stop() unlinks the session before releasing the HTTP server.
          debugPrint('结束投屏时清理媒体失败：$error');
        }
        if (!home.mounted) return;
        final panel = home._castOwner;
        if (panel != null) {
          unawaited(home._publishWebCastState(panel, {'casting': false}));
        }
        home._clearCastRemote();
        if (quit) await _exit();
        background = false;
      } finally {
        home._castBusy = false;
      }
      return;
    }
    if (_trayBusy || current.switching) return;
    _trayBusy = true;
    try {
      switch (command) {
        case 'toggle':
          if (current.diagnostics.transport == 'PLAYING') {
            await current.pause();
          } else {
            await current.resume();
          }
        case 'previous':
        case 'next':
          final index = current.playlist?.adjacent(forward: command == 'next');
          if (index != null) await current.playPlaylistItem(index);
      }
      _updateState();
    } catch (_) {
      if (!home.mounted || _exiting || session != current || !current.active) {
        return;
      }
      await _native('castShow');
      background = false;
      if (home.mounted && session != null) home._openCastRemote();
      _notice('电视未响应，请检查设备连接');
    } finally {
      _trayBusy = false;
    }
  }

  Future<void> _requestClose() async {
    final current = session;
    if (current == null || !current.active) return;
    if (_closingTab case final id?) {
      if (home._tabNavigators.containsKey(id)) home._select(id);
      return;
    }
    final tabId = _closingTab = home._active;
    try {
      var action = preferences.closeBehavior;
      if (action == CastCloseBehavior.ask) {
        if (hidingPlayer) {
          home._videoTab?.hide();
          home._updateCastUi();
        }
        final choice = await home._showTabDialog<CastCloseChoice>(
          tabId: tabId,
          allowNested: true,
          builder: (context) {
            _closePrompt = ModalRoute.of(context);
            return CastCloseDialog(
              title: current.title,
              device: current.device.name,
              detail: _progress(current),
            );
          },
        );
        _closePrompt = null;
        if (choice == null || !home.mounted || session != current) return;
        action = choice.behavior;
        if (choice.remember) {
          try {
            await preferences.setCloseBehavior(action);
          } on FileSystemException {
            _notice('未能记住关闭时的选择');
          }
        }
      }
      if (!home.mounted || session != current || !current.active) return;
      if (action == CastCloseBehavior.exit) {
        await command('exit');
        return;
      }
      current.savePlaybackProgress();
      unawaited(_checkpoint());
      if (await _native('castHide')) {
        if (home.mounted && session == current) {
          background = true;
          home._updateCastUi();
        }
      } else {
        _notice('无法创建系统托盘图标，轻将保持打开');
      }
    } finally {
      _closePrompt = null;
      _closingTab = null;
      if (tabId == _BrowserHomeState._playerTab) home._updateCastUi();
    }
  }

  Future<void> _exit() async {
    try {
      await Future.wait([home._prepareWindowClose(), store.flush()]);
    } on Exception {
      _notice('未能保存播放记录，请检查数据目录');
    }
    if (!home.mounted) return;
    if (!await _native('castExit')) {
      _exiting = false;
      background = false;
      _notice('未能关闭窗口，投屏已停止');
      await _native('castWindowState', {'active': false});
      await _native('castShow');
    }
  }

  String _progress(CastSession current) => [
    if (current.cachedSourcePosition case final position?)
      if (current.cachedSourceDuration case final duration?)
        '${castClock(position)} / ${castClock(duration)}'
      else
        castClock(position),
    if (current.webMode == null) '倍速 ${current.playbackSpeed.label}',
    if (current.diagnostics.reconnecting) '正在重连',
  ].join(' · ');

  // CEF and the video player are native windows above Flutter. Keep the
  // entire hint beside the button, inside the tab row.
  static Offset _tipPosition(TooltipPositionContext layout) {
    final left = layout.target.dx - layout.targetSize.width / 2;
    return Offset(
      (left - 6 - layout.tooltipSize.width).clamp(4.0, double.infinity),
      layout.target.dy - layout.tooltipSize.height / 2,
    );
  }

  Widget button(int tabId) {
    final current = session;
    if (current == null) {
      return Tooltip(
        message: interrupted == null ? '投屏管理' : '继续上次投屏',
        positionDelegate: _tipPosition,
        child: IconButton(
          visualDensity: VisualDensity.compact,
          color: BrowserChrome.ink,
          icon: Badge(
            isLabelVisible: interrupted != null,
            child: const Icon(Icons.cast, size: 18),
          ),
          onPressed: () => unawaited(openHub(tabId)),
        ),
      );
    }
    return ListenableBuilder(
      listenable: current,
      child: IconButton(
        visualDensity: VisualDensity.compact,
        color: const Color(0xffbb2434),
        icon: const Icon(Icons.cast_connected, size: 19),
        onPressed: () =>
            home._openCastRemote(window: home._detachedTabs[tabId]),
      ),
      builder: (anchor, button) {
        final device = current.device.name;
        final title = current.title;
        final progress = _progress(current);
        return RawTooltip(
          semanticsTooltip: [
            '投屏遥控 · $device',
            if (title.isNotEmpty) title,
            if (progress.isNotEmpty) progress,
          ].join('\n'),
          ignorePointer: true,
          positionDelegate: _tipPosition,
          tooltipBuilder: (_, animation) {
            // Leave room for the screen margin and the gap in _tipPosition.
            final box = anchor.findRenderObject()! as RenderBox;
            final left = box.localToGlobal(Offset.zero).dx;
            return FadeTransition(
              opacity: animation,
              child: _CastToolbarTip(
                width: (left - 10).clamp(0.0, 380.0),
                device: device,
                title: title,
                progress: progress,
              ),
            );
          },
          child: button!,
        );
      },
    );
  }

  Future<void> openHub(int tabId, {bool startup = false}) async {
    if (_openingHub || home._castBusy) return;
    _openingHub = true;
    try {
      final last = interrupted;
      final action = await home._showTabDialog<CastHubAction>(
        tabId: tabId,
        builder: (_) => CastHubDialog(
          recovery: last,
          history: home._showsVideoPlaybackRecords,
          startup: startup,
        ),
      );
      if (!home.mounted ||
          action == null ||
          home._castBusy ||
          session != null) {
        return;
      }
      switch (action) {
        case CastHubAction.history:
          await home._openVideoPlaybackRecords(tabId);
        case CastHubAction.file:
          final paths = await channel.invokeListMethod<String>(
            'pickPlaybackFile',
            {'folder': false, 'initial': ''},
          );
          final path = paths?.firstOrNull;
          if (path == null || !home.mounted || session != null) return;
          if (!isWindowsVideoFileName(path) || !await File(path).exists()) {
            _notice('请选择有效的本地视频');
            return;
          }
          if (!home.mounted) return;
          final record =
              (home._showsVideoPlaybackRecords
                  ? home._videoPlaybackRecords.recordForPath(path)
                  : null) ??
              (
                id: videoPathKey(path),
                path: path,
                title: File(path).uri.pathSegments.last,
                playedAt: DateTime.now(),
                downloadId: null,
                positionMs: null,
                castSettings: null,
              );
          await home._playSelectedRecording(tabId, (
            record: record,
            castDirectly: true,
          ));
        case CastHubAction.wireless:
          final error = await home._openWindowsCast();
          if (error != null) _notice(error);
        case CastHubAction.forget:
          if (last == null || last != interrupted) return;
          interrupted = null;
          home._updateCastUi();
          await store.forget(last.owner);
        case CastHubAction.resume:
          if (last != null && last == interrupted) await _resume(tabId, last);
      }
    } on Exception {
      _notice('无法打开视频，请从播放记录重新选择');
    } finally {
      _openingHub = false;
    }
  }

  Future<void> _resume(int tabId, CastRecovery last) async {
    if (last.recordId != null) {
      home._videoPlaybackRecords.refresh();
      final record = last.resumeRecord(home._videoPlaybackRecords.records);
      if (record == null) {
        _notice('播放记录已更改，请重新选择视频');
        return;
      }
      resuming = last;
      try {
        await home._playSelectedRecording(tabId, (
          record: record,
          castDirectly: true,
        ));
      } finally {
        resuming = null;
      }
      return;
    }
    if (last.fingerprint case final digest?) {
      final manager = CastManager.instance;
      final recent = manager.lastDevice;
      if (recent != null && last.matches(recent)) {
        home._castBusy = true;
        try {
          final joined = await manager.rejoinDirect(
            device: recent,
            mediaFingerprint: digest,
            title: last.title,
          );
          if (!home.mounted) {
            if (joined != null) await manager.detach(expected: joined);
            return;
          }
          if (joined != null) {
            bind(joined);
            home._openCastRemote();
            return;
          }
        } finally {
          home._castBusy = false;
        }
      }
      _notice('未能确认电视仍在播放同一视频，已保留电视当前内容');
      return;
    }
    final source = last.page;
    if (source == null) return;
    final douyin = DouyinLink.parse(source);
    final bili = BilibiliLink.parse(source);
    if (douyin == null && bili == null) return;
    final selection = await home._showTabDialog<VideoSelection>(
      tabId: tabId,
      builder: (_) => douyin != null
          ? DouyinVideoDialog(link: douyin, forCasting: true)
          : BilibiliVideoDialog(
              link: bili!,
              engine: home.widget.downloadEngine?.call(),
              useBrowserSession: true,
              forCasting: true,
            ),
    );
    if (selection == null || !home.mounted || session != null) return;
    await home._showRecordedCastPicker(
      tabId,
      CastStartDialog(
        onDevice: (dialogContext, device, preparation) async {
          if (home._castBusy || session != null) return '已有其他投屏，请先停止';
          home._castBusy = true;
          try {
            final started = await CastManager.instance.start(
              device: device,
              media: selection.url.toString(),
              webVideo: true,
              page: bili == null ? source : 'https://www.bilibili.com/',
              title: selection.title,
              position: Duration(milliseconds: last.positionMs),
              initialSettings: (
                speed: CastPlaybackSpeed.normal,
                volume: last.volume,
              ),
              preparation: preparation,
            );
            if (dialogContext.mounted) {
              Navigator.pop(dialogContext, started);
            } else {
              await CastManager.instance.stop(expected: started);
            }
            return null;
          } finally {
            home._castBusy = false;
          }
        },
      ),
      page: source,
    );
  }

  Future<void> openMini() async {
    if (_creatingMini || session == null || !home._castRemoteOpen) return;
    _creatingMini = true;
    try {
      final result = await channel
          .invokeMapMethod<Object?, Object?>('castMini', {
            'id': remoteId,
            'create': true,
            'topmost': pinned,
            'engineId': ui.PlatformDispatcher.instance.engineId,
            'viewId': 0,
          });
      if (!home.mounted) return;
      if (result case {'viewId': final int viewId, 'window': final int hwnd}) {
        if (session == null || !home._castRemoteOpen) {
          await _native('closeDetachedWindow', {'viewId': viewId});
          return;
        }
        final window = _DetachedBrowserWindow(viewId, hwnd, remoteId);
        mini = window;
        await home._moveTabToWindow(remoteId, window);
      } else {
        _notice('无法打开迷你遥控器');
      }
    } on PlatformException {
      _notice('无法打开迷你遥控器');
    } finally {
      _creatingMini = false;
    }
  }

  Widget miniWindow(_DetachedBrowserWindow window, Widget content) {
    void drag() => home._detachedWindowCommand(window, 'drag');
    return Material(
      child: Column(
        children: [
          Container(
            color: Theme.of(home.context).colorScheme.surfaceContainerLow,
            padding: const EdgeInsets.only(left: 14, right: 4),
            height: 42,
            child: Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (_) => drag(),
                    child: const Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '投屏遥控',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: pinned ? '取消置顶' : '置顶窗口',
                  icon: Icon(
                    pinned ? Icons.push_pin : Icons.push_pin_outlined,
                    size: 17,
                  ),
                  onPressed: () async {
                    final next = !pinned;
                    if (await _native('castMini', {
                          'viewId': window.viewId,
                          'create': false,
                          'topmost': next,
                        }) &&
                        home.mounted &&
                        mini == window) {
                      pinned = next;
                      home._updateCastUi();
                    }
                  },
                ),
                IconButton(
                  tooltip: '返回主窗口',
                  icon: const Icon(Icons.open_in_browser, size: 19),
                  onPressed: () async {
                    if (await _native('assignDetachedTab', {'viewId': 0}) &&
                        home.mounted &&
                        mini == window) {
                      await _native('castShow');
                      if (home.mounted) {
                        await home._moveTabToWindow(remoteId, null);
                      }
                    }
                  },
                ),
                IconButton(
                  tooltip: '关闭迷你遥控器',
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: () => home._close(remoteId),
                ),
              ],
            ),
          ),
          Expanded(child: content),
        ],
      ),
    );
  }
}

class _CastToolbarTip extends StatelessWidget {
  const _CastToolbarTip({
    required this.width,
    required this.device,
    required this.title,
    required this.progress,
  });

  final double width;
  final String device;
  final String title;
  final String progress;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 40),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Container(
          width: width,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0xff393344),
            borderRadius: BorderRadius.circular(8),
          ),
          child: DefaultTextStyle(
            style: Theme.of(context).textTheme.bodySmall!.copyWith(
              fontSize: 12,
              height: 1.3,
              color: Colors.white,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(width < 300 ? device : '投屏遥控 · $device'),
                    ),
                    if (progress.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: width * .58),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            progress,
                            style: const TextStyle(color: Color(0xffe2d6ff)),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                if (title.isNotEmpty)
                  Text(title.replaceAll(RegExp(r'\s+'), ' ')),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
